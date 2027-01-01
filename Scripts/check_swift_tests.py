"""Compare SwiftPM discovery and xUnit by test identity, independent of execution order."""
import argparse
from pathlib import Path
import re
from xml.etree import ElementTree


TESTS = Path(__file__).resolve().parents[1] / "Tests"
INVENTORY = "discovered.txt"
REPORT_SUFFIXES = (".xml", "-swift-testing.xml")
GROUPS = ("full", "settings", "plans")
BAD_RESULTS = {"failure", "error", "skipped"}
BAD_COUNTS = ("failures", "errors", "skipped")
FILTER = re.compile(r"\w+(?:\|\w+)*")
MAX_BYTES = 16 * 1024 * 1024
SAMPLE = 3


def read(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Expected a regular file for {path.name}")
    with path.open("rb") as stream:
        data = stream.read(MAX_BYTES + 1)
    if not data or len(data) > MAX_BYTES:
        raise ValueError(f"Empty or oversized {path.name}")
    return data.decode("utf-8-sig")


def insert(cases, owner, name, source):
    if not owner.strip() or not name.strip():
        raise ValueError(f"Missing test identity in {source}")
    # SwiftPM can list suite components with '/' while xUnit uses dots.
    identity = owner.replace("/", ".") + "/" + name
    if identity in cases:
        raise ValueError(f"Duplicate test in {source}: {identity}")
    cases.add(identity)


def discovered(folder, targets):
    cases = set()
    for line in read(folder / INVENTORY).splitlines():
        if line.strip():
            owner, _, name = line.rpartition("/")
            insert(cases, owner, name, INVENTORY)
    actual = {case.partition("/")[0].partition(".")[0] for case in cases}
    if not targets or actual != targets:
        raise ValueError(f"Test target mismatch: missing={sorted(targets - actual)}, extra={sorted(actual - targets)}")
    return cases


def reported(folder, group):
    cases = set()
    for suffix in REPORT_SUFFIXES:
        path = folder / (group + suffix)
        if not path.exists() and not path.is_symlink():
            continue
        data = read(path)
        if "<!DOCTYPE" in data:
            raise ValueError(f"Unexpected XML declaration in {path.name}")
        root = ElementTree.fromstring(data)
        if root.tag not in {"testsuite", "testsuites"}:
            raise ValueError(f"Unexpected report format in {path.name}")
        for entry in root.iter():
            if entry.tag in BAD_RESULTS:
                raise ValueError(f"Test marked {entry.tag} in {path.name}")
            if entry.tag in {"testsuite", "testsuites"}:
                if any(int(entry.get(key, "0")) != 0 for key in BAD_COUNTS):
                    raise ValueError(f"Failed or skipped tests in {path.name}")
                if "tests" in entry.attrib and int(entry.get("tests")) != sum(1 for _ in entry.iter("testcase")):
                    raise ValueError(f"Inconsistent test count in {path.name}")
            if entry.tag == "testcase":
                insert(cases, entry.get("classname", ""), entry.get("name", ""), path.name)
    if not cases:
        raise ValueError(f"No tests executed for {group}")
    return cases


def selected(cases, pattern):
    # The workflow filters are unions of literal suite fragments. Ensure
    # that a renamed suite does not silently disable one of the branches.
    if not FILTER.fullmatch(pattern):
        raise ValueError("Expected test name fragments separated by |")
    result = set()
    for part in pattern.split("|"):
        matches = {case for case in cases if part in case}
        if not matches:
            raise ValueError(f"No tests discovered for {part}")
        result.update(matches)
    return result


def verify(folder, settings, plans, tests=TESTS):
    targets = {path.name for path in tests.glob("*Tests") if path.is_dir() and any(path.rglob("*.swift"))}
    cases = discovered(folder, targets)
    print(f"Discovered {len(cases)} tests across {len(targets)} targets")
    for group, pattern in zip(GROUPS, (None, settings, plans)):
        expected = cases if pattern is None else selected(cases, pattern)
        actual = reported(folder, group)
        if actual != expected:
            missing, extra = sorted(expected - actual), sorted(actual - expected)
            raise ValueError(f"{group} missing {len(missing)} {missing[:SAMPLE]}, extra {len(extra)} {extra[:SAMPLE]}")
        print(f"{group} matched {len(actual)} tests, none skipped")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("settings_filter")
    parser.add_argument("plans_filter")
    args = parser.parse_args()
    try:
        verify(args.folder, args.settings_filter, args.plans_filter)
    except (OSError, ValueError, ElementTree.ParseError) as error:
        parser.exit(1, f"Swift report check failed: {error}\n")
