"""Local build gates and explicit, resumable submission of the outer disk image."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sys
import tempfile
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bundle import (ADHOC, APPLE_EVENTS, DEVELOPER, DIST, ENTITLEMENTS, INSTALL_DIR,
                    LIMIT, ROOT, TEAM, Product, check_app, check_plugins, inventory, read, require,
                    sha256, tool, verify_image)
from swiftpm import MAPPINGS

BUILD = ROOT / ".build"
REHEARSAL = "rehearsal"
TARGETS = ("debug", "candidate", REHEARSAL, "release", DEVELOPER)
PROFILE = r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}"
CERTIFICATE = re.compile(r'^\s*\d+\)\s+([A-Fa-f0-9]{40})\s+"Developer ID Application: [^"\n]+ \(('
                         + TEAM + r')\)"\s*$', re.MULTILINE)
RECEIPT = "notary.json"
UPLOAD_TIMEOUT = 900


def validate_profile(value):
    require(isinstance(value, str) and re.fullmatch(PROFILE, value), "公证配置别名格式无效")
    return value


def request_id(value):
    require(isinstance(value, str) and str(uuid.UUID(value)) == value, "公证请求编号无效")
    return value


def unique_fields(items):
    values = dict(items)
    require(len(items) == len(values), "公证回复字段重复")
    return values


def parse_response(raw):
    require(isinstance(raw, str) and 0 < len(raw) <= LIMIT, "公证回复为空或超限")
    obj = json.loads(raw, object_pairs_hook=unique_fields)
    require(isinstance(obj, dict), "公证回复格式无效")
    request_id(obj.get("id"))
    return obj


def require_accepted(raw, expected_id):
    obj = parse_response(raw)
    require(obj["id"] == expected_id, "公证回复与提交编号不符")
    require(obj.get("status") != "In Progress", "仍在处理，只需稍后再次执行 finalize")
    require(obj.get("status") == "Accepted", "公证未通过，保留回执，未装订票据")


def select_identity(raw, team):
    require(team and re.fullmatch(TEAM, team), "未配置 Developer ID 团队")
    candidates = {key.upper() for key, owner in CERTIFICATE.findall(raw) if owner == team}
    require(len(candidates) == 1, "该团队需要唯一可用的 Developer ID Application 签名身份")
    return candidates.pop()


def identity(product):
    return select_identity(tool("security", "find-identity", "-v", "-p", "codesigning"), product.team)


def workspace(path, *, staging=False):
    directory = Path(path).absolute()
    pattern = r"package\.[A-Za-z0-9_]{8}" if staging else r"distribution\.[A-Za-z0-9_-]{8}"
    require(directory.parent == BUILD and re.fullmatch(pattern, directory.name)
            and directory.resolve(strict=True) == directory and directory.is_dir()
            and directory.stat().st_uid == os.getuid() and directory.stat().st_mode & 0o077 == 0,
            "只接受本机打包生成的私有工作目录")
    return directory


def destinations(product):
    app, disk = product.paths(DIST)
    require(not DIST.is_symlink() and not os.path.lexists(app.parent)
            and not os.path.lexists(disk), "版本目录或镜像已存在，禁止覆盖。演练使用 candidate")
    return app, disk


def preflight(product, target):
    # The install step makes a new inode and cannot expose hard links in the source.
    check_plugins(ROOT / "Resources", product.info)
    if target == "release":
        destinations(product)
        if product.team is not None:
            target = DEVELOPER
    if target == DEVELOPER:
        identity(product)
        for name in ("notarytool", "stapler"):
            tool("xcrun", "--find", name)
        require(plistlib.loads(read(ENTITLEMENTS)) == {APPLE_EVENTS: True}, "正式版权限配置不符")
    return target


RPATH = re.compile(r"^\s*path (.+) \(offset [0-9]+\)$", re.MULTILINE)


def remove_mapped_rpaths(binary):
    """Swift Build can add both the real CLT and its local alias to LC_RPATH."""
    commands = tool("otool", "-l", binary)
    paths = RPATH.findall(commands)
    prefix = str(BUILD / MAPPINGS) + os.sep
    aliases = [path for path in paths if path.startswith(prefix)]
    if not aliases:
        return
    # Only staged, single-link copies may be edited. Never drop a unique runtime.
    require(binary.stat().st_nlink == 1 and not binary.is_symlink(), "构建产物不是独立副本")
    options = []
    for alias in aliases:
        original = os.sep + alias[len(prefix):]
        require(original in paths and Path(alias).samefile(original), "开发工具运行路径没有对应的真实目录")
        options.extend(("-delete_rpath", alias))
    if "LC_CODE_SIGNATURE" in commands:
        tool("codesign", "--remove-signature", binary)
    tool("install_name_tool", *options, binary)
    remaining = RPATH.findall(tool("otool", "-l", binary))
    require(remaining == [path for path in paths if path not in aliases], "构建产物运行路径核对失败")


def sign_app(product, target, stage):
    app = stage / product.app
    inventory(app)
    helper = app / "Contents" / "Helpers" / product.helper
    for binary in (app / "Contents" / "MacOS" / product.executable, helper):
        remove_mapped_rpaths(binary)
    if target == DEVELOPER:
        key = identity(product)
        flags = ("--force", "--sign", key, "--timestamp", "--options", "runtime")
        tool("codesign", *flags, "--identifier", product.identifier + ".mcp", helper)
        tool("codesign", *flags, "--entitlements", ENTITLEMENTS, app)
    else:
        for path in (helper, app):
            tool("codesign", "--force", "--sign", "-", "--timestamp=none", path)
    mode, _ = check_app(app, product)
    require(mode == (DEVELOPER if target == DEVELOPER else ADHOC), "签名模式与构建目标不符")
    print(f"主程序、助手和内置示例已核对 · {mode}")


def promote(product, app, disk):
    # Copy both artifacts before reserving either destination. Never replace an old release.
    dest_app, dest_disk = destinations(product)
    DIST.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=DIST) as temp:
        staged_app = Path(temp) / product.app
        staged_disk = Path(temp) / product.image
        tool("ditto", app, staged_app)
        shutil.copyfile(disk, staged_disk)
        require(inventory(staged_app) == inventory(app) and sha256(staged_disk) == sha256(disk),
                "分发副本与核验结果不一致")
        dest_app.parent.mkdir()
        try:
            staged_app.rename(dest_app)
            os.link(staged_disk, dest_disk)
        except OSError:
            if dest_app.exists() and not staged_app.exists():
                dest_app.rename(staged_app)
            dest_app.parent.rmdir()
            raise
    print(f"已生成 dist/{product.image}，未推送或发布")


def package(product, target, stage):
    require(preflight(product, target) == target, "正式签名配置已变化，禁止降级打包")
    app, disk = stage / product.app, stage / "image.dmg"
    signed = target == DEVELOPER
    require(not disk.is_symlink() and disk.is_file(), "打包镜像无效")
    if signed:
        tool("codesign", "--sign", identity(product), "--timestamp",
             "--identifier", product.identifier + ".dmg", disk)
    mode = verify_image(app, disk, product, final=False, rehearse=True)
    require(mode == (DEVELOPER if signed else ADHOC), "镜像签名模式不符")
    if target == REHEARSAL:
        print("已核对只读镜像及模拟安装副本，演练不生成分发副本")
        return
    if target == "release":
        promote(product, app, disk)
        return
    directory = Path(tempfile.mkdtemp(prefix="distribution.", dir=BUILD))
    dest_app, dest_disk = product.paths(directory)
    dest_app.parent.mkdir()
    app.rename(dest_app)
    disk.rename(dest_disk)
    print("已核对只读镜像及模拟安装副本 · " + ("正式签名，尚未提交公证" if signed else "临时签名，未公证"))
    print(directory.relative_to(ROOT))


def candidate(product, directory):
    app, disk = product.paths(directory)
    require(not app.parent.is_symlink(), "候选版本目录不能为链接")
    return app, disk


def notary(action, item, profile):
    arguments = ("--no-wait", "--no-progress") if action == "submit" else ()
    return tool("xcrun", "notarytool", action, item, "--keychain-profile", validate_profile(profile),
                "--output-format", "json", *arguments, timeout=UPLOAD_TIMEOUT)


def submit(disk, receipt, profile):
    validate_profile(profile)
    require(not os.path.lexists(receipt), "已留存提交记录，禁止重复上传。回复缺失时先核对公证历史")
    digest = sha256(disk)
    # Reserve before contacting Apple. A lost response must not trigger another upload.
    with receipt.open("x", encoding="utf8") as output:
        json.dump({"sha256": digest}, output)
        output.flush()
        os.fsync(output.fileno())
        print("正在向 Apple 提交已核对的签名镜像", flush=True)
        response = parse_response(notary("submit", disk, profile))
    with tempfile.NamedTemporaryFile(mode="w", dir=receipt.parent, delete=False) as saved:
        json.dump({"id": response["id"], "sha256": digest}, saved)
    os.replace(saved.name, receipt)
    print("已保存公证回执，使用 finalize 查询同一请求")


def finalize(product, app, disk, receipt, profile, recovery=None):
    record = json.loads(read(receipt), object_pairs_hook=unique_fields)
    require(isinstance(record, dict) and record.get("sha256") == sha256(disk), "镜像与公证回执不符")
    if recovery is None:
        require("id" in record, "未收到公证编号，核对 Apple 公证历史后使用 --recover-id")
        job = request_id(record["id"])
    else:
        require("id" not in record, "已有提交编号，不能替换")
        job = request_id(recovery)
    require_accepted(notary("info", job, profile), job)
    if recovery is not None:
        log = json.loads(tool("xcrun", "notarytool", "log", job, "--keychain-profile", validate_profile(profile)),
                         object_pairs_hook=unique_fields)
        require(isinstance(log, dict) and log.get("jobId") == job
                and log.get("sha256") == record["sha256"], "恢复编号与 Apple 记录的镜像摘要不符")
    with tempfile.TemporaryDirectory(dir=disk.parent) as temp:
        copy = Path(temp) / disk.name
        shutil.copyfile(disk, copy)
        require(sha256(copy) == record["sha256"], "装订前镜像已变化")
        tool("xcrun", "stapler", "staple", copy)
        require(verify_image(app, copy, product, rehearse=True) == DEVELOPER, "装订后签名异常")
        require(sha256(disk) == record["sha256"], "候选镜像有并发修改")
        copy.replace(disk)
    print(f"公证、票据和系统评估通过 · SHA-256 {sha256(disk)}")


def audit(product):
    matches = CERTIFICATE.findall(tool("security", "find-identity", "-v", "-p", "codesigning"))
    print(f"可用 Developer ID Application 身份数 {len(matches)} · 团队配置 {'已设置' if product.team else '未设置'}")
    installed = INSTALL_DIR / product.app
    if os.path.lexists(installed):
        mode, _ = check_app(installed, product, current=False)
        info = plistlib.loads(read(installed / "Contents" / "Info.plist"))
        print(f"已安装版标识、入口和签名核对通过 · {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}) · {mode}")
    else:
        print("未安装，未验证升级连续性")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("audit")
    for action in ("preflight", "sign", "package"):
        command = actions.add_parser(action)
        command.add_argument("target", choices=TARGETS if action != "package" else TARGETS[1:])
        if action != "preflight":
            command.add_argument("stage")
    for action in ("submit", "finalize", "verify", "promote"):
        command = actions.add_parser(action, allow_abbrev=False)
        command.add_argument("directory")
        if action in ("submit", "finalize"):
            command.add_argument("--profile", required=True, type=validate_profile)
        if action == "finalize":
            command.add_argument("--recover-id", type=request_id, help="仅在提交回执丢失时用 Apple 历史编号恢复")
    args = parser.parse_args()
    product = Product()
    if args.action == "audit":
        audit(product)
    elif args.action == "preflight":
        target = preflight(product, args.target)
        print(f"应用标识与打包条件通过 · {target}", file=sys.stderr)
        print(target)
    elif args.action in ("sign", "package"):
        operation = sign_app if args.action == "sign" else package
        operation(product, args.target, workspace(args.stage, staging=True))
    else:
        directory = workspace(args.directory)
        app, disk = candidate(product, directory)
        final = args.action in ("verify", "promote")
        mode = verify_image(app, disk, product, final=final, rehearse=final)
        if args.action == "verify":
            print(f"镜像、应用与模拟安装核对通过 · {mode} · SHA-256 {sha256(disk)}")
            return
        require(mode == DEVELOPER, "临时签名候选包不能公证或转为正式分发")
        receipt = directory / RECEIPT
        if args.action == "submit":
            submit(disk, receipt, args.profile)
        elif args.action == "finalize":
            finalize(product, app, disk, receipt, args.profile, args.recover_id)
        else:
            promote(product, app, disk)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, AttributeError, plistlib.InvalidFileException) as error:
        sys.exit(f"分发检查中止 · {error if isinstance(error, ValueError) else type(error).__name__}")
