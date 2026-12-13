"""Validate a packaged release. Network operations require --publish."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / "Config"
DIST = ROOT / "dist"
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
LIMIT = 1024 * 1024
TIMEOUT = 300
HOST = "github.com"


def require(valid, reason):
    if not valid:
        raise ValueError(reason)


def read(path):
    require(not path.is_symlink() and path.is_file() and 0 < path.stat().st_size <= LIMIT,
            f"缺少文件或输入超限 {path.name}")
    return path.read_bytes()


def run(*args, content=None):
    return subprocess.run(args, cwd=ROOT, check=True, input=content, text=True,
                          stdout=subprocess.PIPE, timeout=TIMEOUT).stdout.strip()


def section(text, version, titles):
    headings = list(re.finditer(r"^## (.+)$", text, flags=re.MULTILINE))
    require(headings and headings[0].group(1) == version
            and sum(h.group(1) == version for h in headings) == 1, "日志首版与应用不符或有重复版本")
    body = text[headings[0].end():headings[1].start() if len(headings) > 1 else None].strip()
    parts = re.split(r"^### (.+)$", body, flags=re.MULTILINE)
    require(not parts[0].strip() and parts[1::2] == titles, "缺少更新、修复说明或顺序错误")
    for part in parts[2::2]:
        require(re.search(r"^- [^\s].*$", part, re.MULTILINE), "发布说明缺少具体条目")
    return body


def prepare():
    cfg = json.loads(read(CONFIG / "Release.json"))
    info = plistlib.loads(read(CONFIG / "Info.plist"))
    repo, branch = cfg["repository"], cfg["branch"]
    version, name, exe = info["CFBundleShortVersionString"], info["CFBundleName"], info["CFBundleExecutable"]
    require(re.fullmatch(r"[a-zA-Z0-9_-]+/[a-zA-Z0-9_-]+", repo) and
            re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_-]*", branch) and cfg["visibility"] == "PRIVATE",
            "仓库、分支或可见性配置无效")
    require(re.fullmatch(VERSION, version) and re.fullmatch(r"[1-9][0-9]*", info["CFBundleVersion"])
            and all(re.fullmatch(r"[\w-]+", x) for x in (name, exe, cfg["architecture"], info["PaperIsleMCPExecutable"]))
            and cfg["versionPrefix"] == "v", "版本或应用元数据异常")
    tag = cfg["versionPrefix"] + version
    notes = section(read(ROOT / "CHANGELOG.md").decode(), version, cfg["sections"])
    bundle = DIST / version / (name + ".app")
    prefix = f"{exe}-{version}"
    disk = DIST / f"{prefix}-{cfg['architecture']}.dmg"
    json_path = DIST / f"{prefix}-MCP.json"
    require(disk.is_file() and not disk.is_symlink() and disk.stat().st_size > 0, "缺少版本镜像")
    require(read(bundle / "Contents/Info.plist") == read(CONFIG / "Info.plist"), "构建信息不一致")
    command = Path("/Applications") / bundle.name / "Contents/Helpers" / info["PaperIsleMCPExecutable"]
    require(json.loads(read(json_path)) == {"mcpServers": {"paperisle": {"command": str(command), "args": []}}},
            "MCP 配置包含非标准路径或多余字段")
    run("codesign", "--verify", "--strict", "--deep", str(bundle))
    run("hdiutil", "verify", "-quiet", str(disk))
    distribution = cfg["distribution"].format(minimum=info["LSMinimumSystemVersion"])
    checksum = hashlib.sha256()
    with disk.open("rb") as source:
        for block in iter(lambda: source.read(LIMIT), b""):
            checksum.update(block)
    notes += f"\n\n{distribution}\n\n{disk.name} SHA-256 \x60{checksum.hexdigest()}\x60"
    return cfg, tag, f"{name} {version}", notes, (disk, json_path)


def publish(cfg, tag, title, notes, files):
    repo, branch = cfg["repository"], cfg["branch"]
    require(run("git", "branch", "--show-current") == branch and not run("git", "status", "--porcelain"),
            "发布分支不符或工作区有未提交改动")
    url = f"https://{HOST}/{repo}.git"
    require(run("git", "remote", "get-url", "--push", "--all", "origin") == url, "推送地址与版本配置不一致")
    meta = json.loads(run("gh", "repo", "view", f"{HOST}/{repo}", "--json", "nameWithOwner,visibility"))
    require(meta["nameWithOwner"] == repo and meta["visibility"] == cfg["visibility"], "仓库归属或可见性发生变化")
    ref = f"refs/heads/{branch}"
    head = run("git", "rev-parse", "HEAD")
    require(not run("git", "ls-remote", "--tags", url, f"refs/tags/{tag}"), "同名标签已存在，禁止覆盖")
    print(f"推送 {repo} {branch} {head}", flush=True)
    run("git", "push", "origin", f"{head}:{ref}")
    require(run("git", "ls-remote", url, ref).split() == [head, ref], "远端提交与待发布版本不符")
    print(run("gh", "release", "create", tag, *(str(p) for p in files), "--repo", f"{HOST}/{repo}",
              "--target", head, "--title", title, "--notes-file", "-", content=notes))
    release = json.loads(run("gh", "release", "view", tag, "--repo", f"{HOST}/{repo}",
                             "--json", "tagName,body,assets,isDraft"))
    require(release["tagName"] == tag and not release["isDraft"] and release["body"].strip() == notes
            and {a["name"]: a["size"] for a in release["assets"]} == {p.name: p.stat().st_size for p in files},
            "远端说明或附件核对失败")
    run("git", "fetch", "origin", "tag", tag)
    require(run("git", "rev-parse", f"{tag}^{{commit}}") == head, "标签与构建提交不匹配")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--publish", action="store_true", help="推送已提交的版本，创建私有 Release 并核对附件")
    options = parser.parse_args()
    try:
        prepared = prepare()
        if options.publish:
            publish(*prepared)
        else:
            print(prepared[3])
    except (OSError, KeyError, TypeError, ValueError, AttributeError, plistlib.InvalidFileException,
            subprocess.SubprocessError) as error:
        sys.exit(f"发布检查中止，未覆盖已有版本。{error}")

