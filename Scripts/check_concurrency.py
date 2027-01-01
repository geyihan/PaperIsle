"""Compare a fresh strict Swift build with the reviewed warning budget."""
import collections
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "Config" / "ConcurrencyBaseline.json"
UNKNOWN = "<unknown>"
DIAGNOSTIC = re.compile(
    r"^(?:.*?Sources/(?P<file>[^:]+\.swift)|(?P<unknown><unknown>))"
    r":(?P<line>\d+)(?::(?P<column>\d+))?: warning: (?P<message>.+)$")
SUFFIX = re.compile(r"(?:; this is an error in the Swift 6 language mode)?(?: \[#[^\]]+\])?$")
# Swift 6.3 and 6.4 describe the same closure transfer diagnostic differently.
# Match the complete message. Each file and source location still counts.
SENDING_CLOSURE = ("passing closure as a 'sending' parameter risks causing data races between code in the "
                   "current isolation context and concurrent execution of the closure")
DIAGNOSTIC_ALIASES = {
    SENDING_CLOSURE.replace("current isolation context", "current task"): SENDING_CLOSURE,
}
# The compiler must also reject diagnostics with no file location or whose
# text is interleaved with the progress output from parallel build jobs.
BUILD = (sys.executable, "-I", "-B", str(ROOT / "Scripts" / "swiftpm.py"), "build",
         "-Xswiftc", "-strict-concurrency=complete", "-Xswiftc", "-warnings-as-errors",
         "--scratch-path")


def diagnostics(lines):
    # Swift batch compilation can repeat the same diagnostic many times.
    # Preserve distinct locations, then compare counts independently of line shifts.
    seen = set()
    for line in lines:
        result = DIAGNOSTIC.match(line.rstrip())
        if result:
            path = result["file"] or UNKNOWN
            message = SUFFIX.sub("", result["message"])
            message = DIAGNOSTIC_ALIASES.get(message, message)
            seen.add((path, message, result["line"], result["column"]))
    return collections.Counter((path, message) for path, message, _, _ in seen)


def budget(config):
    if not isinstance(config, dict):
        raise ValueError("Invalid concurrency baseline")
    maximum = collections.Counter()
    for path, messages in config.items():
        if not isinstance(messages, dict) or not messages or not path:
            raise ValueError("Invalid warning group")
        for message, count in messages.items():
            if type(count) is not int or count <= 0 or not message.strip():
                raise ValueError("Invalid warning count or text")
            maximum[path, message] = count
    return maximum


def main():
    allowed = budget(json.loads(BASELINE.read_text(encoding="utf-8")))
    scratch = ROOT / ".build"
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch, prefix="strict-") as folder:
        result = subprocess.run([*BUILD, folder], cwd=ROOT, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, errors="replace")
        if result.returncode:
            print(result.stdout, file=sys.stderr)
            return result.returncode if result.returncode > 0 else 1
        lines = result.stdout.splitlines()
        for line in lines:
            if "warning:" in line:
                print(line, file=sys.stderr)
        current = diagnostics(lines)
    new = current - allowed
    removed = allowed - current
    print(f"Strict build: {sum(current.values())} source diagnostics, "
          f"{sum(new.values())} added, {sum(removed.values())} absent.")
    for (path, message), count in sorted(new.items()):
        print(f"+{count} {path}: {message}", file=sys.stderr)
    return int(bool(new))


if __name__ == "__main__":
    sys.exit(main())
