"""Run development, SwiftPM and packaging work in fresh, disposable workspaces."""
import ctypes
from enum import IntEnum
import os
from pathlib import Path
import plistlib
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_storage import BUILD, ROOT, Policy, RunFolder, check, directory
from test_timeout import CLEANUP_FAILED, main as supervise


class Rename(IntEnum):
    # Darwin sys/stdio.h. Both operations are atomic on the build volume.
    SWAP = 2
    EXCL = 4


def promote_debug(stage, product, destination, original):
    from bundle import read
    bundle = stage.path / product.app
    new = directory(bundle)
    check(directory(stage.path) == stage.original and directory(BUILD) == stage.parent,
          "打包目录已变化")
    if original:
        check(directory(destination) == original, "调试目标并发变化")
        info = plistlib.loads(read(destination / "Contents/Info.plist"))
        check(info["CFBundleIdentifier"] == product.identifier, "旧调试包标识不符")
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    if rename(os.fsencode(bundle), os.fsencode(destination), Rename.SWAP if original else Rename.EXCL):
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number))
    stage.blocked = True
    check(directory(destination) == new and
          (directory(bundle) == original if original else not os.path.lexists(bundle)),
          "调试包交换期间目标已变化，保留现场")
    stage.blocked = False
    print(f"已构建 {destination.relative_to(ROOT)}")


def run_managed(command, *, env, timed, isolated, deadline=None, on_live_group=None):
    """Keep explicit outputs and normal incremental caches outside this invocation."""
    folder = RunFolder()
    try:
        temporary = folder.child(Policy.TEMP)
        if isolated:
            scratch = folder.child(Policy.SCRATCH)
            command = [*command[:2], "--scratch-path", str(scratch), *command[2:]]
        child = {**env, "TMPDIR": str(temporary) + os.sep}

        def block_cleanup():
            folder.block()
            if on_live_group is not None:
                on_live_group()

        status = supervise(command, env=child, timed=timed, on_live_group=block_cleanup, deadline=deadline)
    finally:
        cleaned = folder.cleanup()
    return status if status or cleaned else CLEANUP_FAILED


def package(target, bin_path):
    from distribution import TARGETS, Product
    check(target in TARGETS and Path(bin_path).is_absolute() and Path(bin_path).is_dir(),
          "无效打包目标或构建路径")
    product = Product()
    destination = BUILD / (product.name + "-debug.app")
    original = None
    if target == "debug" and os.path.lexists(destination):
        original = directory(destination)
    stage = RunFolder(stage=True)
    expected = {product.app, "volume", "image.dmg", "App.iconset"}
    try:
        command = ["/bin/bash", str(ROOT / "Scripts/package_stage.sh"), target,
                   bin_path, str(stage.path.relative_to(ROOT))]
        # Swift tools can trap with TMPDIR inside the project. Stage the
        # bundle on its destination volume, but run tools in a private
        # system temp directory. A live worker pins both directories.
        status = run_managed(command, env=os.environ, timed=False, isolated=False, on_live_group=stage.block)
        if not status and target == "debug" and not stage.blocked:
            promote_debug(stage, product, destination, original)
    finally:
        cleaned = stage.cleanup(expected=expected)
    return status if status or cleaned else CLEANUP_FAILED


if __name__ == "__main__":
    args = sys.argv[1:]
    try:
        if len(args) >= 2 and args[0] == "dev":
            sys.exit(run_managed(args[1:], env=os.environ, timed=False, isolated=False))
        if len(args) == 3 and args[0] == "package":
            sys.exit(package(*args[1:]))
        sys.exit("用法：run_scope.py dev <command> [args...]")
    except (ValueError, OSError) as exc:
        sys.exit(f"[storage] 本轮工作中止。{exc}")
