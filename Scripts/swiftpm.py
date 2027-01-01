"""Run SwiftPM with the active macOS Command Line Tools layout."""
import os
from pathlib import Path
import re
import subprocess
import sys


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


def main(argv):
    if not argv or argv[0] not in ("build", "test"):
        raise ValueError("Expected swift build or test")
    action, *args = argv
    developer = Path(subprocess.check_output(["xcode-select", "-p"], text=True).strip())
    if not developer.is_absolute() or not developer.is_dir() or ".." in developer.parts:
        raise ValueError("Invalid active developer directory")
    if developer.name != CLT:
        os.execvp("swift", ["swift", *argv])
    version = VERSION.search(subprocess.check_output(["swift", "--version"], text=True, stderr=subprocess.STDOUT))
    if not version:
        raise ValueError("Cannot identify Swift toolchain version")
    release = tuple(map(int, version.groups()))
    options, environment = prepare(action, developer, release, BUILD)
    os.execvpe("swift", ["swift", action, *options, *args], {**os.environ, **environment})


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"SwiftPM setup failed: {error}")
