"""Run SwiftPM with the active macOS Command Line Tools layout."""
import os
from pathlib import Path
import re
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_scope import run_managed
from test_timeout import DEFAULT_SECONDS, INVALID, TIMEOUT, TIMEOUT_KEY, timeout_seconds


BUILD = Path(__file__).resolve().parents[1] / ".build"
MAPPINGS = "swiftpm-tools"
SWIFT_BUILD_DEFAULT = (6, 4)
VERSION = re.compile(r"\bSwift version (\d+)\.(\d+)")
CLT = "CommandLineTools"
MACRO = "usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
FRAMEWORKS = "Library/Developer/Frameworks"
LIBRARIES = "Library/Developer/usr/lib"
TEST_PATHS = {
    "Developer/Library/Frameworks": FRAMEWORKS,
    "Developer/usr/lib": LIBRARIES,
}
DEVELOPER = "DEVELOPER_DIR"
ISOLATED = "--paperisle-isolated"


def link_tree(root, paths):
    """Share a CLT layout across incremental builds. Never replace existing files."""
    root.mkdir(mode=0o700, exist_ok=True)
    if root.is_symlink():
        raise ValueError(f"Unexpected link at {root}")
    for relative, source in paths.items():
        parent = root
        for part in Path(relative).parent.parts:
            parent /= part
            parent.mkdir(mode=0o700, exist_ok=True)
            if parent.is_symlink():
                raise ValueError(f"Unexpected link at {parent}")
        destination = root / relative
        try:
            destination.symlink_to(source, target_is_directory=True)
        except FileExistsError:
            if not destination.is_symlink() or os.readlink(destination) != str(source):
                raise ValueError(f"Unexpected toolchain mapping at {destination}")


def prepare(action, developer, version, cache):
    if developer.name != CLT:
        return [], {}
    frameworks, libraries = developer / FRAMEWORKS, developer / LIBRARIES
    macro = developer / MACRO
    if not (frameworks / "Testing.framework").is_dir():
        return [], {}
    if version < SWIFT_BUILD_DEFAULT:
        if action != "test" or not macro.is_file():
            return [], {}
        return ["--scratch-path", str(cache / "test"),
                "-Xswiftc", "-load-plugin-library", "-Xswiftc", str(macro),
                "-Xswiftc", "-F", "-Xswiftc", str(frameworks),
                "-Xlinker", f"-F{frameworks}", "-Xlinker", "-rpath", "-Xlinker", str(frameworks),
                "-Xlinker", "-rpath", "-Xlinker", str(libraries)], {}

    # Older CLT SDKs specify Xcode's testing directories in SDKSettings.
    if all((developer / path).is_dir() for path in TEST_PATHS):
        return [], {}
    if not libraries.is_dir() or not (developer / "SDKs").is_dir():
        return [], {}
    cache.mkdir(parents=True, exist_ok=True)
    # Intermediate clang -r links for libraries and @testable executables
    # ignore -Xlinker. Scope the corrected layout to SwiftPM's process tree.
    relative = developer.relative_to(developer.anchor)
    links = {name: developer / name for name in ("SDKs", "usr", "Library")}
    links.update({path: developer / real for path, real in TEST_PATHS.items()})
    link_tree(cache / MAPPINGS, {relative / path: src for path, src in links.items()})
    options = ["--scratch-path", str(cache / "test-swiftbuild")] if action == "test" else []
    return options, {DEVELOPER: str(cache / MAPPINGS / relative)}


def parse_args(argv):
    if not argv or argv[0] not in ("build", "test"):
        raise ValueError("Expected swift build or test")
    action, *args = argv
    isolated = bool(args and args[0] == ISOLATED)
    if isolated:
        args = args[1:]
    flags = args[:args.index("--")] if "--" in args else args
    custom = any(f == "--scratch-path" or f.startswith("--scratch-path=") for f in flags)
    if isolated and (custom or any(f in flags for f in (ISOLATED, "--show-bin-path", "--skip-build"))):
        raise ValueError(f"Invalid options for {ISOLATED}")
    return action, args, isolated, custom


def main(argv):
    action, args, isolated, custom = parse_args(argv)
    timed = action == "test"
    deadline = None
    if timed:
        try:
            deadline = time.monotonic() + timeout_seconds(os.environ.get(TIMEOUT_KEY, str(DEFAULT_SECONDS)))
        except ValueError as error:
            print(error, file=sys.stderr)
            return INVALID

    def probe(*cmd):
        remaining = deadline - time.monotonic() if timed else None
        return subprocess.check_output(cmd, text=True, timeout=remaining, stderr=subprocess.STDOUT).strip()

    if BUILD.is_symlink():
        raise ValueError("Unexpected build root link")
    developer = Path(probe("xcode-select", "-p"))
    if not developer.is_absolute() or not developer.is_dir() or ".." in developer.parts:
        raise ValueError("Invalid active developer directory")
    options, environment = [], {}
    if developer.name == CLT:
        version = VERSION.search(probe("swift", "--version"))
        if not version:
            raise ValueError("Cannot identify Swift toolchain version")
        release = tuple(map(int, version.groups()))
        options, environment = prepare(action, developer, release, BUILD)
    # prepare() puts its cache pair first. Preserve all legacy plugin and linker flags.
    if (isolated or custom) and options[:1] == ["--scratch-path"]:
        options = options[2:]
    return run_managed(["swift", action, *options, *args], env={**os.environ, **environment},
                       timed=timed, isolated=isolated, deadline=deadline)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except subprocess.TimeoutExpired:
        sys.exit(TIMEOUT)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"SwiftPM setup failed: {error}")
