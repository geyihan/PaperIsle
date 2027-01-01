"""Local release outputs only. Called after the new release passes remote verification."""
from enum import Enum
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

from bundle import DIST, INSTALL_DIR, ROOT, TIMEOUT, VERSION, Product, mounted_image, read, require
from run_storage import BUILD, check_idle, directory, remove_verified, snapshot


class Artifact(Enum):
    BACKUP = rf"(?:previous|rollback)-({VERSION})-\d+(?:[-.][a-zA-Z0-9_-]+)?"
    INSTALL = rf"(?:previous-install|verified-install)-({VERSION})\.[a-zA-Z0-9_-]+"
    STAGED = "staging.app"
    CODESIGN = "/usr/bin/codesign"
    HDIUTIL = "/usr/bin/hdiutil"


def numeric(value):
    require(isinstance(value, str) and re.fullmatch(VERSION, value), "版本号无效")
    return tuple(map(int, value.split(".")))


def old_app(app, product, cutoff):
    require(not app.is_symlink() and app.is_dir(), "应用目录无效")
    info = plistlib.loads(read(app / "Contents/Info.plist"))
    require(info["CFBundleIdentifier"] == product.identifier
            and info["CFBundleExecutable"] == product.executable
            and info["CFBundlePackageType"] == "APPL", "应用身份不符")
    version = numeric(info["CFBundleShortVersionString"])
    require(version < cutoff, "包内版本受保护")
    subprocess.run([Artifact.CODESIGN.value, "--verify", "--deep", "--strict", app],
                   check=True, capture_output=True, timeout=TIMEOUT)
    return version


def candidates(product, cutoff):
    stem = re.escape(product.executable) + rf"-({VERSION})-"
    image = stem + re.escape(product.arch) + r"\.dmg"
    config = stem + r"MCP\.json"
    for folder in (DIST, BUILD):
        if not os.path.lexists(folder):
            continue
        require(directory(folder)[0] == directory(ROOT)[0] and not folder.is_mount(), "存储目录跨挂载")
        for p in folder.iterdir():
            name = p.name
            backup = re.fullmatch(Artifact.BACKUP.value, name)
            if folder == BUILD:
                backup = backup or re.fullmatch(Artifact.INSTALL.value, name)
            if backup:
                version, kind = backup[1], "backup"
            elif folder != DIST:
                continue
            elif re.fullmatch(VERSION, name):
                version, kind = name, "version"
            elif name == product.app:
                yield p, None, "legacy"
                continue
            elif match := re.fullmatch(image, name):
                version, kind = match[1], "image"
            elif match := re.fullmatch(config, name):
                version, kind = match[1], "config"
            else:
                continue
            if numeric(version) < cutoff:
                yield p, version, kind


def verify_artifact(p, version, kind, product, cutoff, server):
    record = snapshot(p)
    if kind == "image":
        require(p.is_file() and p.stat().st_size > 0, "镜像格式不符")
        with mounted_image(p, product, private_copy=True) as volume:
            link = volume / INSTALL_DIR.name
            require({x.name for x in volume.iterdir()} == {product.app, link.name}
                    and link.is_symlink() and os.readlink(link) == str(INSTALL_DIR),
                    "镜像中有其他内容")
            require(old_app(volume / product.app, product, cutoff) == numeric(version),
                    "镜像版本与文件名不符")
    elif kind == "config":
        helper = INSTALL_DIR / product.app / "Contents/Helpers" / product.helper
        expected = {"mcpServers": {server: {"command": str(helper), "args": []}}}
        require(json.loads(read(p)) == expected, "非标准 MCP 配置")
    else:
        app = p
        if kind != "legacy":
            allowed = {product.app, Artifact.STAGED.value} if kind == "backup" else {product.app}
            entries = list(p.iterdir())
            require(len(entries) == 1 and entries[0].name in allowed, "目录含其他资料")
            app = entries[0]
        actual = old_app(app, product, cutoff)
        if version is not None:
            require(actual == numeric(version), "包内版本与目录不符")
    return record


def mounted_paths():
    images = plistlib.loads(subprocess.check_output(
        [Artifact.HDIUTIL.value, "info", "-plist"], timeout=TIMEOUT))
    return {Path(item["image-path"]).resolve() for item in images["images"] if item.get("image-path")}


def after_publish(version, server):
    """Only remove verified artifacts strictly older than this published version."""
    product = Product()
    cutoff = numeric(version)
    require(version == product.version, "发布后项目版本发生变化")
    require(not subprocess.check_output(["git", "ls-files", "-z", "--", "dist", ".build"],
                                        cwd=ROOT, timeout=TIMEOUT), "产物目录中有 Git 跟踪文件")
    plan = {}
    mounted = mounted_paths()
    for p, v, kind in candidates(product, cutoff):
        try:
            require(p not in mounted, "镜像已挂载")
            plan[p] = verify_artifact(p, v, kind, product, cutoff, server)
        except (OSError, ValueError, KeyError, TypeError, AttributeError,
                plistlib.InvalidFileException, subprocess.SubprocessError) as error:
            print(f"[storage] 保留 {p.relative_to(ROOT)} ({type(error).__name__})", file=sys.stderr)
    if not plan:
        return
    require(mounted_paths().isdisjoint(plan), "待清理镜像仍在挂载")
    inodes = {entry[0][1] for path, (_, items) in plan.items()
              if path.parent == DIST for entry in items.values()}
    if inodes:
        check_idle(DIST, inodes)
    for p in plan:
        if p.parent == BUILD:
            check_idle(p)
    for path, record in plan.items():
        remove_verified(path, record)
        print(f"[storage] 已清理 {path.relative_to(ROOT)}", file=sys.stderr)
    print(f"[storage] 已清理 {version} 之前的 {len(plan)} 项本地发布产物", file=sys.stderr)
