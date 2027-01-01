"""Guard deletion of private run directories and individually verified release assets."""
from enum import Enum
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile


class Policy(Enum):
    BUILD = ".build"
    RUN = "pi-"
    STAGE = "package."
    SCRATCH = "scratch"
    TEMP = "tmp"
    BLOCK_BYTES = 512
    TIMEOUT = 30
    LSOF = "/usr/sbin/lsof"


OPEN_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / Policy.BUILD.value


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def identity(s):
    return s.st_dev, s.st_ino, s.st_mode, s.st_uid


def stamp(s):
    return identity(s), s.st_size, s.st_mtime_ns, s.st_ctime_ns, s.st_nlink, s.st_blocks


def check_idle(path, candidates=None):
    """lsof can return 1 even with matches. Never ignore warnings or unknown records."""
    cmd = [Policy.LSOF.value, "-nP", "-F0i", "+D", str(path)]
    p = subprocess.run(cmd, capture_output=True, timeout=Policy.TIMEOUT.value)
    check(p.returncode in (0, 1) and not p.stderr, "无法确认文件占用")
    if not p.stdout:
        check(p.returncode == 1, "文件占用检查异常")
        return
    fields = [s.strip() for s in p.stdout.split(b"\0")]
    inodes = [int(s[1:]) for s in fields if s.startswith(b"i")]
    check(candidates is not None and len(inodes) == sum(s.startswith(b"f") for s in fields)
          and inodes and candidates.isdisjoint(inodes), "文件正在使用或无法确认空闲")


def directory(path):
    s = path.lstat()
    check(stat.S_ISDIR(s.st_mode) and path.resolve(strict=True) == path, "路径替换或链接")
    return identity(s)


def snapshot(path, allowed_link=None):
    """Only inspect plain, same-owner items. Record links themselves, never their targets."""
    parent = directory(path.parent)
    items = {}

    def visit(item):
        s = item.lstat()
        check(s.st_dev == parent[0] and s.st_uid == os.getuid(), "跨挂载或所有者不符")
        key = item.relative_to(path)
        items[key] = stamp(s)
        if stat.S_ISDIR(s.st_mode):
            for child in item.iterdir():
                visit(child)
        elif stat.S_ISLNK(s.st_mode):
            check(allowed_link and allowed_link(key, os.readlink(item)), "非预期链接")
        else:
            check(stat.S_ISREG(s.st_mode) and s.st_nlink == 1, "特殊文件或硬链接")
    visit(path)
    return parent, items


def remove_verified(path, record):
    """Recheck the complete inventory before unlinking via pinned parent descriptors."""
    parent, items = record
    check(directory(path.parent) == parent, "父目录已变更")

    def traverse(fd, name, key, remove):
        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
        check(key in items and stamp(info) == items[key], "待清理内容有变化")
        if stat.S_ISDIR(info.st_mode):
            nested = os.open(name, OPEN_DIR, dir_fd=fd)
            try:
                check(stamp(os.fstat(nested)) == stamp(info), "目录已替换")
                for child in os.listdir(nested):
                    traverse(nested, child, key / child, remove)
            finally:
                os.close(nested)
            if remove:
                check(identity(os.stat(name, dir_fd=fd, follow_symlinks=False)) == identity(info),
                      "目录已替换")
                os.rmdir(name, dir_fd=fd)
        elif remove:
            os.unlink(name, dir_fd=fd)

    parentfd = os.open(path.parent, OPEN_DIR)
    try:
        check(identity(os.fstat(parentfd)) == parent, "父目录已替换")
        for remove in (False, True):
            traverse(parentfd, path.name, Path(), remove)
    finally:
        os.close(parentfd)
    check(not os.path.lexists(path), "清理后路径仍存在")


class RunFolder:
    """The only constructor creates a fresh private directory. No adopt-by-path API."""
    def __init__(self, *, stage=False):
        base = BUILD if stage else Path(tempfile.gettempdir()).resolve(strict=True)
        self.parent = directory(base)
        prefix = Policy.STAGE.value if stage else Policy.RUN.value
        self.path = Path(tempfile.mkdtemp(dir=base, prefix=prefix))
        self.original = directory(self.path)
        self.stage = stage
        self.owned = {}
        self.blocked = False

    def child(self, kind):
        check(kind in (Policy.TEMP, Policy.SCRATCH), "无效临时目录类型")
        path = self.path / kind.value
        path.mkdir(mode=0o700)
        self.owned[path.name] = directory(path)
        return path

    def block(self):
        self.blocked = True

    def allowed_link(self, key, target):
        if self.stage:
            return key == Path("volume/Applications") and target == "/Applications"
        return (key.parent == Path(Policy.SCRATCH.value) and key.name in ("debug", "release")
                and not os.path.isabs(target) and ".." not in Path(target).parts)

    def cleanup(self, *, expected=()):
        try:
            check(not self.blocked, "子进程状态未确认")
            check(directory(self.path.parent) == self.parent and directory(self.path) == self.original,
                  "临时目录身份发生变化")
            for name, item in self.owned.items():
                check(directory(self.path / name) == item, "工作子目录已替换")
            record = snapshot(self.path, self.allowed_link)
            check(set(os.listdir(self.path)) <= set(self.owned).union(expected), "含未登记文件")
            check_idle(self.path)
            remove_verified(self.path, record)
        except (OSError, ValueError, subprocess.SubprocessError, RecursionError) as exc:
            reason = str(exc) if isinstance(exc, ValueError) else type(exc).__name__
            print(f"[storage] 保留 {self.path.name}，{reason}", file=sys.stderr)
            return False
        size = sum(item[-1] for item in record[1].values()) * Policy.BLOCK_BYTES.value
        print(f"[storage] 已清理 {self.path.name}，占用 {size} 字节", file=sys.stderr)
        return True
