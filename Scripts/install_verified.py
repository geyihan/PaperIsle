"""Explicit local upgrade from a published, verified release. Never starts or stops an app."""
import argparse
import ctypes
from enum import Enum
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release
from bundle import (ADHOC, DEVELOPER, DIST, INSTALL_DIR, TIMEOUT, Product, check_app,
                    check_volume, inventory, mounted_image, read, require, sha256, tool)
from retention import numeric
from run_scope import Rename
from run_storage import (BUILD, OPEN_DIR, check_idle, directory, identity, remove_verified, snapshot)


class Rule(Enum):
    SETTING = "paperisle.installAfterRelease"
    ROLLBACK = "rollback-{version}-{build}-"
    QUARANTINE = "com.apple.quarantine"
    PROCESSES = ("/bin/ps", "-axww", "-o", "comm=")
    PLIST = "Contents/Info.plist"
    CHANGED = "安装路径或文件已变化"


def check_running(product):
    # Compare executable names across all installations, including development builds.
    result = subprocess.run(Rule.PROCESSES.value, check=True, capture_output=True, timeout=TIMEOUT)
    require(result.stdout.strip() and not result.stderr, "无法确认应用运行状态")
    names = {os.fsencode(name) for name in (product.executable, product.name, product.helper)}
    require(not any(os.path.basename(line.strip()) in names for line in result.stdout.splitlines()),
            "应用或 MCP 助手仍在运行，停止安装，不结束进程")


def check_checkout():
    require(release.run("git", "config", "--local", "--bool", "--get", Rule.SETTING.value) == "true",
            "该仓库未启用本机安装")
    require(not release.run("git", "status", "--porcelain"), "工作区有未提交的改动")
    return release.run("git", "rev-parse", "--verify", "HEAD")


def fingerprints(files):
    result = []
    for path in files:
        require(path.is_file() and not path.is_symlink() and path.resolve(strict=True) == path,
                "发布附件缺失或路径无效")
        result.append((identity(path.lstat()), sha256(path)))
    return result


def verified_source(product):
    head = check_checkout()
    prepared = release.prepare(generate=False)
    cfg, tag, _, _, files = prepared
    app, disk = product.paths(DIST)
    require(tag == cfg["versionPrefix"] + product.version and files[0] == disk, "发布版本不一致")
    require(release.run("git", "branch", "--show-current") == cfg["branch"], "非发布分支")
    marks = fingerprints(files)
    release.verify(*prepared, expected_head=head)
    require(check_checkout() == head and fingerprints(files) == marks, "远端核验期间提交或附件变化")
    signed = check_app(app, product)
    require(signed[0] == (DEVELOPER if product.team else ADHOC), "签名模式与分发配置不符")
    return head, files, marks, signed


def swap(target, staged, parents, pair):
    """Only exchange the two pinned directory entries, never overwrite or unlink the target."""
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    left = os.open(target.parent, OPEN_DIR)
    try:
        right = os.open(staged.parent, OPEN_DIR)
        try:
            require((identity(os.fstat(left)), identity(os.fstat(right))) == parents, Rule.CHANGED.value)
            names = (os.fsencode(target.name), os.fsencode(staged.name))
            require(tuple(identity(os.stat(name, dir_fd=fd, follow_symlinks=False))
                          for name, fd in zip(names, (left, right))) == pair, Rule.CHANGED.value)
            if rename(left, names[0], right, names[1], Rename.SWAP):
                raise OSError(ctypes.get_errno(), "原子交换应用失败")
        finally:
            os.close(right)
    finally:
        os.close(left)


def quarantine(target, expected):
    require(directory(target) == expected, Rule.CHANGED.value)
    key = Rule.QUARANTINE.value
    if key in tool("xattr", "-s", target).splitlines():
        require(directory(target) == expected, Rule.CHANGED.value)
        tool("xattr", "-s", "-d", key, target)
        require(key not in tool("xattr", "-s", target).splitlines(), "应用隔离属性未移除")


def exchange(product, target, staged, parents, pair, previous, current):
    def check_pair(ids):
        require((directory(target.parent), directory(staged.parent)) == parents and
                (directory(target), directory(staged)) == ids, Rule.CHANGED.value)

    check_pair(pair)
    require(check_app(target, product, current=False) == previous and check_app(staged, product) == current,
            Rule.CHANGED.value)
    check_idle(target)
    check_idle(staged)
    check_running(product)
    try:
        swap(target, staged, parents, pair)
        check_pair(pair[::-1])
        require(check_app(target, product) == current, "安装后的签名或内容有变化")
        check_running(product)
        quarantine(target, pair[1])
        check_pair(pair[::-1])
        require(check_app(target, product) == current and inventory(staged) == previous[1],
                "安装后核对未通过")
    except BaseException:
        # A failed syscall can leave the pair untouched. If a signal arrived
        # after the swap, recover by identity rather than by a Python flag.
        if (directory(target), directory(staged)) != pair:
            try:
                check_pair(pair[::-1])
                require(check_app(staged, product, current=False) == previous, "旧版副本发生变化")
                check_idle(target)
                swap(target, staged, parents, pair[::-1])
                check_pair(pair)
                require(check_app(target, product, current=False) == previous, "旧版恢复核验失败")
                print("本机安装未完成，已恢复并核对旧版", file=sys.stderr)
            except BaseException as error:
                raise RuntimeError("自动回退无法安全完成，保留交换现场") from error
        raise


def cleanup(stage, parent, original, staged, expected_id, files):
    require(directory(stage.parent) == parent and directory(stage) == original, Rule.CHANGED.value)
    record = snapshot(stage)
    require(set(stage.iterdir()) <= {staged}, "暂存目录含其他内容")
    if os.path.lexists(staged):
        require(expected_id and directory(staged) == expected_id and inventory(staged) == files,
                "暂存应用未完成核验，保留现场")
    check_idle(stage)
    remove_verified(stage, record)


def install(*, keep_rollback):
    product = Product()
    target = INSTALL_DIR / product.app
    check_running(product)
    base = directory(BUILD)
    apps = directory(INSTALL_DIR)
    require(base[0] == apps[0] and base[-1] == os.getuid(), "构建目录与应用目录不同卷或归属不明")
    old = directory(target)
    require(old[0] == apps[0], "已有应用跨挂载")
    previous = check_app(target, product, current=False)
    info = plistlib.loads(read(target / Rule.PLIST.value))
    version, build = info["CFBundleShortVersionString"], int(info["CFBundleVersion"])
    require(info["CFBundleIdentifier"] == product.identifier and numeric(version) < numeric(product.version)
            and build < int(product.info["CFBundleVersion"]), "应用身份不符、已有同版或不允许降级")
    head, files, marks, current = verified_source(product)
    disk = files[0]
    prefix = Rule.ROLLBACK.value.format(version=version, build=build)
    stage = Path(tempfile.mkdtemp(dir=BUILD, prefix=prefix))
    staged = stage / product.app
    installed = False
    original = new = None
    try:
        original = directory(stage)
        require(directory(BUILD) == base and original[0] == apps[0], Rule.CHANGED.value)
        with mounted_image(disk, product, private_copy=True) as volume:
            require(sha256(volume.parent / disk.name) == marks[0][1], "挂载镜像摘要不符")
            check_volume(volume, product, current[1], current[0])
            require(directory(BUILD) == base and directory(stage) == original and not os.path.lexists(staged),
                    "暂存目的地已变化")
            tool("ditto", volume / product.app, staged)
            new = directory(staged)
        require(check_checkout() == head and fingerprints(files) == marks, "安装前提交或附件变化")
        exchange(product, target, staged, (apps, original), (old, new), previous, current)
        installed = True
        print(f"已按发布镜像安装并核对 {product.name} {product.version} ({product.info['CFBundleVersion']})")
    finally:
        location = stage.relative_to(BUILD.parent)
        if installed and keep_rollback:
            print(f"旧版副本已保留 {location / product.app}")
        else:
            try:
                require(directory(target) == (new if installed else old), Rule.CHANGED.value)
                cleanup(stage, base, original, staged, old if installed else new,
                        previous[1] if installed else current[1])
                print(f"[storage] 已清理 {location}", file=sys.stderr)
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                print(f"[storage] 保留 {location}，{type(error).__name__}", file=sys.stderr)
                if installed:
                    raise RuntimeError("安装核验已通过，旧版副本清理未完成") from error


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--install", required=True, action="store_true", help="核对远端版本并替换现有应用")
    parser.add_argument("--keep-rollback", action="store_true", help="核验后保留本次交换产生的旧版副本")
    arguments = parser.parse_args()
    try:
        install(keep_rollback=arguments.keep_rollback)
    except (ValueError, RuntimeError) as error:
        sys.exit(f"本机安装检查：{error}")
    except (OSError, KeyError, TypeError, AttributeError, plistlib.InvalidFileException,
            subprocess.SubprocessError) as error:
        sys.exit(f"本机安装中止，未执行发布操作 ({type(error).__name__})")
