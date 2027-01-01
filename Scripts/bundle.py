"""Read-only distribution checks shared by packaging, notarization and release."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
from run_storage import RunFolder

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / "Config"
DIST = ROOT / "dist"
INSTALL_DIR = Path("/Applications")
ENTITLEMENTS = CONFIG / "DeveloperID.entitlements"
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
TEAM = r"[A-Z0-9]{10}"
LIMIT = 1024 * 1024
TIMEOUT = 300
ADHOC = "adhoc"
DEVELOPER = "developer"
APPLE_EVENTS = "com.apple.security.automation.apple-events"
# Apple TN3127. Bind the issuing CA and leaf type, not just display names.
DEVELOPER_REQUIREMENT = ('-R=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
                         'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
                         'and certificate leaf[subject.OU] = "{team}"')


def require(valid, reason):
    if not valid:
        raise ValueError(reason)


def read(path):
    require(not path.is_symlink() and path.is_file() and 0 < path.stat().st_size <= LIMIT,
            f"缺少文件或输入超限 {path.name}")
    return path.read_bytes()


def sha256(path):
    checksum = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(LIMIT), b""):
            checksum.update(block)
    return checksum.hexdigest()


def tool(name, *args, diagnostic=False, timeout=TIMEOUT):
    # Never include command arguments, account information or raw tool logs in errors.
    try:
        path = "/usr/sbin/spctl" if name == "spctl" else "/usr/bin/" + name
        result = subprocess.run([path, *args], stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=timeout, check=True)
    except (OSError, subprocess.SubprocessError):
        raise ValueError(f"{name} 失败或超时，已停止当前步骤") from None
    return (result.stderr if diagnostic else result.stdout).decode().strip()


def check_identity(info, policy):
    identifier = policy["identifier"]
    require(re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", identifier), "Bundle ID 格式无效")
    for key, field in (("CFBundleName", "application"), ("CFBundleExecutable", "executable"),
                       ("PaperIsleMCPExecutable", "helper")):
        require(re.fullmatch(r"[\w-]+", info[key]) and info[key] == policy[field],
                f"应用名或可执行文件名变更 {key}")
    require(info["CFBundleIdentifier"] == identifier and info["CFBundlePackageType"] == "APPL",
            "Bundle ID 或应用类型已变更")
    require(re.fullmatch(VERSION, info["CFBundleShortVersionString"])
            and re.fullmatch(r"[1-9][0-9]*", info["CFBundleVersion"]), "版本或构建号无效")
    require(info["CFBundleURLTypes"] == [{"CFBundleURLName": identifier + "." + policy["urlSuffix"],
                                          "CFBundleURLSchemes": [policy["scheme"]]}], "文档深链注册发生变化")
    types = sorted(t["UTTypeIdentifier"] for t in info["UTExportedTypeDeclarations"])
    require(types == sorted(identifier + "." + s for s in policy["typeSuffixes"]), "拖放类型发生变化")
    require(isinstance(info.get("NSAppleEventsUsageDescription"), str)
            and info["NSAppleEventsUsageDescription"].strip(), "缺少自动化权限用途说明")


class Product:
    def __init__(self):
        self.policy = json.loads(read(CONFIG / "Distribution.json"))
        self.info = plistlib.loads(read(CONFIG / "Info.plist"))
        check_identity(self.info, self.policy)
        # Older installations may predate calendar integration. Validate the
        # build being distributed without tightening legacy rollback checks.
        calendar = self.info.get("NSCalendarsFullAccessUsageDescription")
        require(isinstance(calendar, str) and calendar.strip(), "缺少日历权限用途说明")
        self.name = self.info["CFBundleName"]
        self.identifier = self.info["CFBundleIdentifier"]
        self.version = self.info["CFBundleShortVersionString"]
        self.executable = self.info["CFBundleExecutable"]
        self.helper = self.info["PaperIsleMCPExecutable"]
        self.arch = json.loads(read(CONFIG / "Release.json"))["architecture"]
        require(re.fullmatch(r"[a-zA-Z0-9_]+", self.arch), "架构无效")
        self.app = self.name + ".app"
        self.image = f"{self.executable}-{self.version}-{self.arch}.dmg"
        self.team = self.policy["developerTeam"]
        require(self.team is None or re.fullmatch(TEAM, self.team), "开发团队标识格式无效")

    def paths(self, base):
        return base / self.version / self.app, base / self.image


def inventory(root):
    require(not root.is_symlink() and root.is_dir(), "应用目录无效")
    files = {}

    def visit(directory):
        for path in directory.iterdir():
            mode = path.lstat().st_mode
            require(stat.S_ISDIR(mode) or stat.S_ISREG(mode), "包内存在链接或特殊文件")
            files[path.relative_to(root)] = (stat.S_IMODE(mode), sha256(path) if stat.S_ISREG(mode) else None)
            if stat.S_ISDIR(mode):
                visit(path)

    visit(root)
    return files


def check_example(resources):
    example = resources / "ExampleLibrary"
    library = json.loads(read(example / "paperisle.json"))
    demo = json.loads(read(ROOT / "Examples/DemoLibrary.json"))
    require(library["name"] == demo["name"] and library["documents"], "缺少内置示例")
    for group, key in (("documents", "title"), ("folders", "name")):
        require(sorted(x[key] for x in library[group]) == sorted(x[key] for x in demo[group]),
                "内置示例目录或文档不一致")
    for folder, expected in (
        ("Wiki", [d["digest"] for d in library["documents"]]),
        ("Sources", [s["digest"] for d in library["documents"] for s in d["sources"]]),
    ):
        actual = [sha256(p) for p in (example / folder).rglob("*") if p.is_file()]
        require(expected and sorted(actual) == sorted(expected), f"示例 {folder} 缺失或内容有变化")


def signature(path):
    return tool("codesign", "--display", "--verbose=4", path, diagnostic=True)


def check_developer(details, identifier, team, *, runtime):
    require(team and re.fullmatch(TEAM, team), "未配置 Developer ID 团队")
    lines = details.splitlines()
    authorities = [s for s in lines if s.startswith("Authority=")]
    require("Identifier=" + identifier in lines and "TeamIdentifier=" + team in lines
            and authorities and authorities[0].startswith("Authority=Developer ID Application: ")
            and authorities[0].endswith(f" ({team})")
            and any(s.startswith("Timestamp=") and s.split("=", 1)[1].strip() for s in lines),
            "正式签名标识、团队、证书或时间戳不符")
    if runtime:
        require(re.search(r"^CodeDirectory .*flags=0x[\da-fA-F]+\([^)]*\bruntime\b", details, re.M),
                "未启用强化运行时")


def verify_developer(path, details, identifier, team, *, runtime):
    check_developer(details, identifier, team, runtime=runtime)
    tool("codesign", "--verify", "--strict", DEVELOPER_REQUIREMENT.format(team=team), path)


TIMER_KEY = "PaperIsleOmniTimer"
COMPANION_KEY = "PaperIsleOmniCompanion"
ACTION_IDENTIFIERS = {
    TIMER_KEY: "local.of.workhours",
    COMPANION_KEY: "local.paperisle.companion",
}
MAX_PLUGIN_BYTES = LIMIT


def check_timer(resources, info):
    check_action(resources, info, TIMER_KEY)


def check_plugins(resources, info):
    for key in ACTION_IDENTIFIERS:
        check_action(resources, info, key)
    for field in ("file", "identifier"):
        require(info[TIMER_KEY][field] != info[COMPANION_KEY][field], "内置插件身份重复")


def check_action(resources, info, key):
    manifest = info.get(key)
    require(isinstance(manifest, dict) and set(manifest) == {"file", "identifier", "version", "sha256"}
            and all(isinstance(value, str) and 0 < len(value.encode()) <= 255 for value in manifest.values()),
            "插件清单字段无效")
    require(ACTION_IDENTIFIERS.get(key) == manifest["identifier"], "插件动作与清单不匹配")
    require(re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", manifest["identifier"])
            and re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", manifest["version"])
            and re.fullmatch(r"[0-9a-f]{64}", manifest["sha256"]), "插件清单格式无效")
    name = manifest["file"]
    require(re.fullmatch(r"[\w-]+\.omnifocusjs", name), "插件资源名无效")
    require(not resources.is_symlink() and not (resources / name).is_symlink()
            and (resources / name).is_file() and (resources / name).stat().st_nlink == 1, "插件资源路径无效")
    require((resources / name).stat().st_size <= MAX_PLUGIN_BYTES, "插件超过大小上限")
    data = read(resources / name)
    require(hashlib.sha256(data).hexdigest() == manifest["sha256"], "插件校验失败")
    header, end, _ = data.partition(b"*/")
    require(header.startswith(b"/*") and end, "缺少插件清单")
    metadata = json.loads(header[2:])
    require(isinstance(metadata, dict) and metadata.get("type") == "action"
            and metadata.get("targets") == ["omnifocus"] and metadata.get("identifier") == manifest["identifier"]
            and metadata.get("version") == manifest["version"],
            "插件身份或版本不匹配")


def check_app(app, product, *, current=True):
    files = inventory(app)
    contents = app / "Contents"
    info = read(contents / "Info.plist")
    check_identity(plistlib.loads(info), product.policy)
    if current:
        require(info == read(CONFIG / "Info.plist"), "构建信息不一致")
        check_example(contents / "Resources")
        check_plugins(contents / "Resources", product.info)
    helper = contents / "Helpers" / product.helper
    for executable in (contents / "MacOS" / product.executable, helper):
        require(executable.is_file() and os.access(executable, os.X_OK)
                and tool("lipo", "-archs", executable) == product.arch, "主程序或助手架构、权限不符")
    tool("codesign", "--verify", "--strict", helper)
    tool("codesign", "--verify", "--strict", "--deep", app)
    main, nested = signature(app), signature(helper)
    if "Signature=adhoc" in main.splitlines():
        require("Signature=adhoc" in nested.splitlines()
                and "Identifier=" + product.identifier in main.splitlines(), "临时签名不一致")
        return ADHOC, files
    for path, details, suffix, expected in ((helper, nested, ".mcp", {}), (app, main, "", {APPLE_EVENTS: True})):
        verify_developer(path, details, product.identifier + suffix, product.team, runtime=True)
        xml = tool("codesign", "--display", "--entitlements", "-", "--xml", path)
        rights = plistlib.loads(xml.encode()) if xml else {}
        require(rights == expected, "主程序或助手权限不符")
    return DEVELOPER, files


def check_volume(volume, product, files, mode):
    link = volume / INSTALL_DIR.name
    require(link.is_symlink() and os.readlink(link) == str(INSTALL_DIR), "安装快捷方式目标错误")
    require({p.name for p in volume.iterdir()} == {product.app, link.name},
            "镜像顶层内容不符")
    require(check_app(volume / product.app, product) == (mode, files), "镜像与待分发应用的文件或权限不符")


@contextmanager
def mounted_image(disk, product, *, private_copy=False):
    staging = RunFolder()
    expected = {"volume", product.app}
    try:
        if private_copy:
            # On macOS even a read-only attach can update the source image's metadata.
            copy = staging.path / disk.name
            expected.add(copy.name)
            shutil.copyfile(disk, copy)
            require(sha256(copy) == sha256(disk), "镜像副本与原件不符")
            disk = copy
        volume = staging.path / "volume"
        volume.mkdir()
        try:
            tool("hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", volume, "-quiet", disk)
            require(volume.is_mount(), "镜像未挂载到预期位置")
            yield volume
        finally:
            if volume.is_mount():
                try:
                    tool("hdiutil", "detach", "-quiet", volume)
                except (ValueError, OSError):
                    staging.block()
                    raise
    finally:
        cleaned = staging.cleanup(expected=expected)
    require(cleaned, "模拟安装临时目录未清理")


def verify_image(app, disk, product, *, final=True, rehearse=False):
    require(not disk.is_symlink() and disk.is_file() and disk.stat().st_size > 0, "缺少版本镜像")
    original = sha256(disk)
    mode, files = check_app(app, product)
    tool("hdiutil", "verify", "-quiet", disk)
    if mode == DEVELOPER:
        verify_developer(disk, signature(disk), product.identifier + ".dmg", product.team, runtime=False)
        if final:
            tool("xcrun", "stapler", "validate", disk)
            tool("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", disk)
    with mounted_image(disk, product) as volume:
        check_volume(volume, product, files, mode)
        if rehearse:
            copy = volume.parent / product.app
            tool("ditto", volume / product.app, copy)
            require(check_app(copy, product) == (mode, files), "模拟安装后应用不一致")
            if mode == DEVELOPER and final:
                tool("syspolicy_check", "distribution", copy)
    require(not disk.is_symlink() and sha256(disk) == original, "核验期间镜像发生变化")
    return mode
