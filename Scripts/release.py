"""Prepare local release notes, publish via Git and gh, or verify an existing release."""
import argparse
from enum import Enum
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bundle import (CONFIG, DEVELOPER, DIST, INSTALL_DIR, ROOT, TIMEOUT, Product,
                    read, require, sha256, verify_image)
from distribution import candidate, workspace

HOST = "github.com"
RELEASES = "/releases/"
README_LINK = re.compile(r'(?<!!)\[[^\[\]\n]+\]\(\s*(<[^<>\s]+>|[^\s<>)]+)(?:\s+"[^"\n]*")?\s*\)')
MCP_SERVER = "paperisle"
GIT_REMOTE = "origin"
WRITE_ROLES = {"ADMIN", "MAINTAIN", "WRITE"}


class ReleaseVisibility(str, Enum):
    PUBLIC = "PUBLIC"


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


def check_download(text, repo):
    # Historical links below the introduction do not serve as the main download.
    intro = text.partition("\n## ")[0]
    expected = f"https://{HOST}/{repo}{RELEASES}latest"
    targets = {url.strip("<>") for url in README_LINK.findall(intro) if RELEASES in url}
    require(targets == {expected}, f"README 首页下载链接应指向 {expected}")


def mcp_asset(path, bundle, helper, generate):
    command = INSTALL_DIR / bundle.name / "Contents/Helpers" / helper
    expected = {"mcpServers": {MCP_SERVER: {"command": str(command), "args": []}}}
    if generate and not path.exists() and not path.is_symlink():
        with path.open("x", encoding="utf-8") as output:
            json.dump(expected, output, ensure_ascii=False, sort_keys=True, indent=2)
        print(f"已生成 {path.name}", file=sys.stderr)
    require(json.loads(read(path)) == expected, "MCP 配置包含非标准路径或多余字段")


def prepare(*, generate=True, preview=None, publishing=False):
    cfg = json.loads(read(CONFIG / "Release.json"))
    product = Product()
    info = product.info
    repo, branch = cfg["repository"], cfg["branch"]
    version, name, exe = info["CFBundleShortVersionString"], info["CFBundleName"], info["CFBundleExecutable"]
    require(re.fullmatch(r"[a-zA-Z0-9_-]+/[a-zA-Z0-9_-]+", repo) and
            re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_-]*", branch), "仓库或分支配置无效")
    require(cfg.get("visibility") == ReleaseVisibility.PUBLIC, "发布配置必须指定公开仓库")
    require(cfg["versionPrefix"] == "v", "版本前缀异常")
    tag = cfg["versionPrefix"] + version
    notes = section(read(ROOT / "CHANGELOG.md").decode(), version, cfg["sections"])
    require(preview is None or not publishing, "候选目录仅供预览")
    if preview is None and (generate or publishing):
        check_download(read(ROOT / "README.md").decode(), repo)
    base = DIST if preview is None else workspace(preview)
    require(not base.is_symlink(), "分发目录不能为链接")
    bundle, disk = candidate(product, base)
    json_path = base / f"{exe}-{version}-MCP.json"
    mode = verify_image(bundle, disk, product, rehearse=True)
    require(not publishing or product.team is None or mode == DEVELOPER, "禁止降级发布临时签名")
    mcp_asset(json_path, bundle, info["PaperIsleMCPExecutable"], generate)
    template = cfg["notarized"] if mode == DEVELOPER else cfg
    distribution = template["distribution"].format(minimum=info["LSMinimumSystemVersion"])
    notes += f"\n\n{distribution}\n\n{disk.name} SHA-256 \x60{sha256(disk)}\x60"
    first_launch = template.get("firstLaunch")
    require(isinstance(first_launch, list) and first_launch
            and all(isinstance(part, str) and part.strip() for part in first_launch),
            "首次打开说明为空或格式无效")
    notes += "\n\n" + "\n\n".join(first_launch).format(app=INSTALL_DIR / bundle.name)
    return cfg, tag, f"{name} {version}", notes, (disk, json_path)


def check_remote(cfg, *, writing):
    repo = cfg["repository"]
    url = f"https://{HOST}/{repo}.git"
    require(run("git", "remote", "get-url", "--push", "--all", GIT_REMOTE) == url
            and run("git", "remote", "get-url", GIT_REMOTE) == url, "远端地址与版本配置不一致")
    meta = json.loads(run("gh", "repo", "view", f"{HOST}/{repo}", "--json", "nameWithOwner,visibility,viewerPermission"))
    require(meta["nameWithOwner"] == repo, "远端仓库归属与版本配置不一致")
    require(meta["visibility"] == cfg["visibility"], "远端仓库未处于配置要求的公开状态")
    require(not writing or meta["viewerPermission"] in WRITE_ROLES, "当前 GitHub CLI 账户没有仓库写入权限")


def verify(cfg, tag, title, notes, files, *, expected_head=None):
    check_remote(cfg, writing=False)
    ref = f"refs/tags/{tag}"
    require(run("git", "tag", "--list", tag) == tag,
            f"本机缺少标签 {tag}，执行 git fetch {GIT_REMOTE} tag {tag} 后重新运行 --verify")
    local = run("git", "rev-parse", "--verify", ref)
    require(run("git", "ls-remote", "--tags", GIT_REMOTE, ref).split() == [local, ref], "远端标签与本机不一致")
    if expected_head:
        require(run("git", "rev-parse", f"{ref}^{{commit}}") == expected_head, "标签与构建提交不匹配")
    release = json.loads(run("gh", "release", "view", tag, "--repo", f"{HOST}/{cfg['repository']}",
                             "--json", "tagName,name,body,assets,isDraft,url"))
    require(release["tagName"] == tag and release["name"] == title and not release["isDraft"]
            and release["body"].replace("\r\n", "\n").strip() == notes, "远端版本或说明核对失败")
    expected = {p.name: (p.stat().st_size, "sha256:" + sha256(p)) for p in files}
    assets = release["assets"]
    require(len(assets) == len(expected)
            and {a["name"]: (a["size"], a.get("digest")) for a in assets} == expected,
            "远端附件名称、大小或 SHA-256 核对失败")
    print(f"已核对 {tag} 的版本说明、标签和 {len(assets)} 个附件 {release['url']}")


def publish(cfg, tag, title, notes, files):
    repo, branch = cfg["repository"], cfg["branch"]
    require(run("git", "branch", "--show-current") == branch and not run("git", "status", "--porcelain"),
            "发布分支不符或工作区有未提交改动")
    check_remote(cfg, writing=True)
    ref = f"refs/heads/{branch}"
    head = run("git", "rev-parse", "HEAD")
    require(not run("git", "ls-remote", "--tags", GIT_REMOTE, f"refs/tags/{tag}")
            and not run("git", "tag", "--list", tag), "同名标签已存在，禁止覆盖")
    print(f"推送 {repo} {branch} {head}", flush=True)
    run("git", "push", GIT_REMOTE, f"{head}:{ref}")
    require(run("git", "ls-remote", GIT_REMOTE, ref).split() == [head, ref], "远端提交与待发布版本不符")
    print(f"已推送，正在创建 {tag} 并上传附件", flush=True)
    url = run("gh", "release", "create", tag, *(str(p) for p in files), "--repo", f"{HOST}/{repo}",
              "--target", head, "--title", title, "--notes-file", "-", content=notes)
    print(f"已创建 {tag}，正在核对标签和附件 {url}", flush=True)
    run("git", "fetch", GIT_REMOTE, "tag", tag)
    verify(cfg, tag, title, notes, files, expected_head=head)
    # Keep read-only verification and failed publication free of cleanup side effects.
    try:
        from retention import after_publish
        after_publish(tag.removeprefix(cfg["versionPrefix"]), MCP_SERVER)
    except (ImportError, OSError, KeyError, TypeError, ValueError, AttributeError,
            plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        print(f"发布已核验，本地历史清理未完成。{error}", file=sys.stderr)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--candidate", help="只在隔离目录预览分发说明与 MCP 配置")
    action.add_argument("--publish", action="store_true", help="推送已提交的版本，在指定公开仓库创建 Release 并核对附件")
    action.add_argument("--verify", action="store_true", help="只读核对已经发布的版本、标签和附件")
    options = parser.parse_args()
    try:
        prepared = prepare(generate=not options.verify, preview=options.candidate, publishing=options.publish)
        if options.publish:
            publish(*prepared)
        elif options.verify:
            verify(*prepared)
        else:
            print(prepared[3])
    except (OSError, KeyError, TypeError, ValueError, AttributeError, plistlib.InvalidFileException,
            subprocess.SubprocessError) as error:
        sys.exit(f"发布检查中止，未覆盖已有版本。{error}")

