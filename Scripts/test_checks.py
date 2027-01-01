"""Exercise CI checks in isolation from the user's test processes."""
from collections import Counter
import json
import os
from pathlib import Path
import runpy
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
WATCH = HERE / "test_timeout.py"
SWIFTPM = HERE / "swiftpm.py"
watch = runpy.run_path(str(WATCH))
checks = runpy.run_path(str(HERE / "check_concurrency.py"))
PYTHON = [sys.executable, "-I", "-B"]
COMMAND = [*PYTHON, str(WATCH)]
MAX_WAIT = watch["GRACE_SECONDS"] + 6


def environment(seconds):
    return {**os.environ, watch["TIMEOUT_KEY"]: str(seconds)}


class TimeoutTests(unittest.TestCase):
    def run_command(self, seconds, *argv):
        return subprocess.run([*COMMAND, *argv], env=environment(seconds),
                              capture_output=True, timeout=MAX_WAIT)

    def test_reject_before_spawn(self):
        for raw in ("", "0", "-1", "+1", "５", " 1", "1.0", "1" * 1000, watch["MAX_SECONDS"] + 1):
            result = self.run_command(raw, *PYTHON, "-c", "print('started')")
            self.assertEqual(result.returncode, watch["INVALID"])
            self.assertFalse(result.stdout)
        self.assertEqual(self.run_command(1).returncode, watch["INVALID"])
        self.assertEqual(watch["timeout_seconds"](str(watch["MAX_SECONDS"])), watch["MAX_SECONDS"])

    def test_forward_arguments_and_status(self):
        value = "a b; $(echo no)"
        result = self.run_command(MAX_WAIT, *PYTHON, "-c", "import sys; print(sys.argv[1]); sys.exit(7)", value)
        self.assertEqual(result.returncode, 7)
        self.assertEqual(result.stdout.decode().strip(), value)
        result = self.run_command(MAX_WAIT, *PYTHON, "-c", "import os, signal; os.kill(os.getpid(), signal.SIGTERM)")
        self.assertEqual(result.returncode, watch["SIGNAL_BASE"] + signal.SIGTERM)

    def test_timeout_kills_descendant_after_driver_exit(self):
        # The grandchild holds stdout open even after the test driver dies.
        worker = ("import time,signal; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                  f"print('ready', flush=True); time.sleep({MAX_WAIT * 2})")
        driver = f"import subprocess; subprocess.run({[*PYTHON, '-c', worker]!r})"
        result = self.run_command(2, *PYTHON, "-c", driver)
        self.assertEqual(result.returncode, watch["TIMEOUT"])
        self.assertEqual(result.stdout.strip(), b"ready")

    def test_cancel(self):
        script = f"import time; print('ready', flush=True); time.sleep({MAX_WAIT * 2})"
        with subprocess.Popen([*COMMAND, *PYTHON, "-c", script], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=environment(MAX_WAIT)) as proc:
            self.assertTrue(select.select([proc.stdout], [], [], MAX_WAIT)[0])
            self.assertEqual(proc.stdout.readline().strip(), b"ready")
            proc.terminate()
            proc.communicate(timeout=MAX_WAIT)
            self.assertEqual(proc.returncode, watch["SIGNAL_BASE"] + signal.SIGTERM)


class SwiftPMTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="swift pm ")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.dev = self.root / "CommandLineTools"
        self.cache = self.root / "cache"
        self.frameworks = self.dev / "Library/Developer/Frameworks"
        self.libs = self.dev / "Library/Developer/usr/lib"
        self.macro = self.dev / "usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
        for directory in (self.frameworks / "Testing.framework", self.libs, self.macro.parent, self.dev / "SDKs"):
            directory.mkdir(parents=True)
        self.macro.touch()
        self.redirects = {"Developer/Library/Frameworks": self.frameworks, "Developer/usr/lib": self.libs}
        self.prepare = runpy.run_path(str(SWIFTPM))["prepare"]

    def test_default_toolchains_need_no_overrides(self):
        xcode = self.root / "Xcode.app/Contents/Developer"
        xcode.mkdir(parents=True)
        incomplete = self.root / "empty" / self.dev.name
        incomplete.mkdir(parents=True)
        for relative in self.redirects:
            (self.dev / relative).mkdir(parents=True)
        for developer in (xcode, incomplete, self.dev):
            for action in ("test", "build"):
                self.assertEqual(self.prepare(action, developer, (6, 4), self.cache), ([], {}))

    def test_modern_clt_redirects_only_inside_reusable_cache(self):
        original = set(self.dev.rglob("*"))
        args, env = self.prepare("test", self.dev, (6, 4), self.cache)
        self.assertEqual(self.prepare("build", self.dev, (6, 4), self.cache), ([], env))
        self.assertEqual(self.prepare("test", self.dev, (6, 4), self.cache), (args, env))
        self.assertEqual(args[:-1], ["--scratch-path"])
        scratch = Path(args[-1])
        self.assertIn(self.cache, scratch.parents)
        legacy, _ = self.prepare("test", self.dev, (6, 3), self.cache)
        self.assertNotEqual(scratch, Path(legacy[legacy.index("--scratch-path") + 1]))
        mapped = Path(env["DEVELOPER_DIR"])
        self.assertEqual(mapped.name, self.dev.name)
        self.assertIn(self.cache, mapped.parents)
        for source in (self.macro, self.dev / "SDKs", self.frameworks):
            self.assertTrue((mapped / source.relative_to(self.dev)).samefile(source))
        for relative, source in self.redirects.items():
            self.assertTrue((mapped / relative).samefile(source))
        self.assertEqual(set(self.dev.rglob("*")), original)

    def test_refuses_unexpected_cache_link_without_overwriting_it(self):
        _, env = self.prepare("test", self.dev, (6, 4), self.cache)
        path = Path(env["DEVELOPER_DIR"]) / next(iter(self.redirects))
        path.unlink()
        path.symlink_to(self.libs, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.prepare("build", self.dev, (6, 4), self.cache)
        self.assertTrue(path.samefile(self.libs))

    def test_switching_clt_keeps_independent_mappings(self):
        other = shutil.copytree(self.dev, self.root / "another install" / self.dev.name)
        _, first = self.prepare("build", self.dev, (6, 4), self.cache)
        _, second = self.prepare("build", other, (6, 4), self.cache)
        self.assertNotEqual(first, second)
        for dev, env in ((self.dev, first), (other, second)):
            for relative, source in self.redirects.items():
                mapped = Path(env["DEVELOPER_DIR"]) / relative
                self.assertTrue(mapped.samefile(dev / source.relative_to(self.dev)))

    def test_older_clt_keeps_testing_plugin_and_runtime_paths(self):
        self.assertEqual(self.prepare("build", self.dev, (6, 3), self.cache), ([], {}))
        args, env = self.prepare("test", self.dev, (6, 3), self.cache)
        self.assertEqual(env, {})
        self.assertNotIn("--build-system", args)
        self.assertEqual([v for flag, v in zip(args, args[1:]) if flag == "-Xswiftc"],
                         ["-load-plugin-library", str(self.macro), "-F", str(self.frameworks)])
        self.assertEqual([v for flag, v in zip(args, args[1:]) if flag == "-Xlinker"],
                         ["-F" + str(self.frameworks), "-rpath", str(self.frameworks), "-rpath", str(self.libs)])

    def test_forward_arguments_and_failure(self):
        script = self.root / "Scripts" / SWIFTPM.name
        script.parent.mkdir()
        script.write_bytes(SWIFTPM.read_bytes())
        for name, body in {
            "xcode-select": '[ "$1" = -p ] && echo "$TOOLS"',
            "swift": 'if [ "$1" = --version ]; then echo "Apple Swift version $VERSION"; exit 0; fi\n'
                     'printf "%s\\n" "$DEVELOPER_DIR" "$@"\nexit 7',
        }.items():
            executable = self.root / name
            executable.write_text("#!/bin/sh\n" + body + "\n", encoding="utf-8")
            executable.chmod(0o700)
        for version, modern in (("6.3.0", False), ("6.4.4", True)):
            env = {"PATH": str(self.root), "TOOLS": str(self.dev), "VERSION": version}
            for action, options in (("test", ["--skip-build", "--no-parallel", "--filter", "One|Two words"]),
                                    ("build", ["-c", "release", "--show-bin-path"])):
                result = subprocess.run([*PYTHON, str(script), action, *options], cwd=self.root,
                                        env=env, capture_output=True, text=True, timeout=MAX_WAIT)
                self.assertEqual(result.returncode, 7, result.stderr)
                developer, *argv = result.stdout.splitlines()
                self.assertEqual(argv[0], action)
                self.assertEqual(argv[-len(options):], options)
                self.assertEqual(bool(developer), modern)
                if action == "build":
                    self.assertEqual(argv, [action, *options])
                self.assertEqual("-load-plugin-library" in argv, not modern and action == "test")


class DiagnosticTests(unittest.TestCase):
    def test_production_build_rejects_all_swift_warnings(self):
        build = checks["BUILD"]
        options = {option for flag, option in zip(build, build[1:]) if flag == "-Xswiftc"}
        self.assertIn("-strict-concurrency=complete", options)
        self.assertIn("-warnings-as-errors", options)
        self.assertEqual(json.loads(checks["BASELINE"].read_text(encoding="utf-8")), {})

    def test_sending_closure_wording_shares_one_location_budget(self):
        old = ("passing closure as a 'sending' parameter risks causing data races between code in the "
               "current task and concurrent execution of the closure")
        current = checks["SENDING_CLOSURE"]
        path = "Example/Transport.swift"
        location = f"Sources/{path}:10:2: warning: "
        baseline = checks["budget"]({path: {current: 1}})
        line = location + old + "; this is an error in the Swift 6 language mode [#Sending]"
        parse = checks["diagnostics"]
        self.assertEqual(parse([line, line]), baseline)
        self.assertEqual(parse([line, location.replace(":10:", ":11:") + current]) - baseline, baseline)
        self.assertTrue(parse([line.replace(path, "Example/Other.swift")]) - baseline)
        self.assertTrue(parse([location + old + " changed"]) - baseline)

    def test_location_count_and_unknown_diagnostics(self):
        issue = "not Sendable"
        first = f"/a b/Sources/Example/Model.swift:10:2: warning: {issue}"
        lines = [first, first, first.replace(":10:", ":11:"),
                 f"<unknown>:0: warning: {issue}; this is an error in the Swift 6 language mode [#Note]",
                 "  |      |- warning: duplicate", "ld: warning: SDK message"]
        result = checks["diagnostics"](lines)
        baseline = checks["budget"]({"Example/Model.swift": {issue: 1}, "<unknown>": {issue: 1}})
        self.assertEqual(result - baseline, Counter({("Example/Model.swift", issue): 1}))
        self.assertFalse(checks["diagnostics"]([first.replace(":10:", ":22:")]) - baseline)
        self.assertTrue(checks["diagnostics"]([first + " changed"]) - baseline)

    def test_invalid_budget(self):
        for config in ([], {"file": {}}, {"file": {"sample": False}}, {"file": {"sample": -1}}):
            with self.assertRaises(ValueError):
                checks["budget"](config)


if __name__ == "__main__":
    unittest.main()
