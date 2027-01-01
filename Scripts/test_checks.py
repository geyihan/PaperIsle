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
reports = runpy.run_path(str(HERE / "check_swift_tests.py"))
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

    def install_toolchain(self):
        scripts = self.root / "Scripts"
        scripts.mkdir()
        for name in (SWIFTPM.name, "run_scope.py", "run_storage.py", "test_timeout.py"):
            (scripts / name).write_bytes((HERE / name).read_bytes())
        for name, body in {
            "xcode-select": '[ "$1" = -p ] && echo "$TOOLS"',
            "swift": 'if [ "$1" = --version ]; then echo "Apple Swift version $VERSION"; exit 0; fi\n'
                     'printf "%s\\n" "$DEVELOPER_DIR" "$@"\nexit 7',
        }.items():
            executable = self.root / name
            executable.write_text("#!/bin/sh\n" + body + "\n", encoding="utf-8")
            executable.chmod(0o700)
        return scripts / SWIFTPM.name

    def test_forward_arguments_and_failure(self):
        script = self.install_toolchain()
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

    def test_isolated_mode_forwards_options_and_strips_wrapper_flag(self):
        script = self.install_toolchain()
        xcode = self.root / "Xcode.app/Contents/Developer"
        xcode.mkdir(parents=True)
        cache = self.root / ".build"
        generated = {cache / "test", cache / "test-swiftbuild"}
        toolchains = (
            (xcode, "6.4.4", False, False),
            (self.dev, "6.3.0", True, False),
            (self.dev, "6.4.4", False, True),
        )
        tail = ["--", "--show-bin-path", "--skip-build", "--scratch-path", "/app", "--paperisle-isolated"]
        for tools, version, legacy_flags, mapped_dev in toolchains:
            env = {"PATH": str(self.root), "TOOLS": str(tools), "VERSION": version}
            for action, options in (
                ("test", ["--no-parallel", "--filter", "One|Two words", *tail]),
                ("build", ["-c", "release", *tail]),
            ):
                result = subprocess.run([*PYTHON, str(script), action, "--paperisle-isolated", *options],
                                        cwd=self.root, env=env, capture_output=True, text=True, timeout=MAX_WAIT)
                self.assertEqual(result.returncode, 7, result.stderr)
                developer, *argv = result.stdout.splitlines()
                self.assertEqual(argv[0], action)
                self.assertEqual(argv[1], "--scratch-path")
                scratch = Path(argv[2])
                self.assertTrue(scratch.is_absolute())
                self.assertNotIn(scratch, generated)
                self.assertEqual(argv[-len(options):], options)
                extra = argv[3:-len(options)]
                self.assertNotIn("--scratch-path", extra)
                self.assertNotIn("--paperisle-isolated", extra)
                self.assertEqual(bool(developer), mapped_dev)
                if legacy_flags and action == "test":
                    self.assertEqual([v for flag, v in zip(extra, extra[1:]) if flag == "-Xswiftc"],
                                     ["-load-plugin-library", str(self.macro), "-F", str(self.frameworks)])
                    self.assertEqual([v for flag, v in zip(extra, extra[1:]) if flag == "-Xlinker"],
                                     ["-F" + str(self.frameworks), "-rpath", str(self.frameworks),
                                      "-rpath", str(self.libs)])
                else:
                    self.assertEqual(extra, [])

    def test_isolated_mode_rejects_conflicts(self):
        script = self.install_toolchain()
        env = {"PATH": str(self.root), "TOOLS": str(self.dev), "VERSION": "6.4.4"}
        custom = self.root / "custom scratch"
        conflicts = (
            ["--paperisle-isolated"],
            ["--filter", "One", "--paperisle-isolated"],
            ["--scratch-path", str(custom)],
            [f"--scratch-path={custom}"],
            ["--show-bin-path"],
            ["--skip-build"],
        )
        for action in ("build", "test"):
            for options in conflicts:
                result = subprocess.run([*PYTHON, str(script), action, "--paperisle-isolated", *options],
                                        cwd=self.root, env=env, capture_output=True, text=True, timeout=MAX_WAIT)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("SwiftPM setup failed:", result.stderr)

    def test_explicit_scratch_path_and_late_flag_passthrough(self):
        script = self.install_toolchain()
        xcode = self.root / "Xcode.app/Contents/Developer"
        xcode.mkdir(parents=True)
        custom = self.root / "custom scratch"
        for tools, version, legacy_flags, mapped_dev in (
            (xcode, "6.4.4", False, False),
            (self.dev, "6.3.0", True, False),
            (self.dev, "6.4.4", False, True),
        ):
            env = {"PATH": str(self.root), "TOOLS": str(tools), "VERSION": version}
            for options in (["--scratch-path", str(custom)], [f"--scratch-path={custom}"]):
                result = subprocess.run([*PYTHON, str(script), "test", *options], cwd=self.root,
                                        env=env, capture_output=True, text=True, timeout=MAX_WAIT)
                self.assertEqual(result.returncode, 7, result.stderr)
                developer, *argv = result.stdout.splitlines()
                self.assertEqual(argv[0], "test")
                self.assertEqual(argv[-len(options):], options)
                self.assertEqual(sum(1 for a in argv if a == "--scratch-path" or a.startswith("--scratch-path=")), 1)
                self.assertEqual(bool(developer), mapped_dev)
                self.assertEqual("-load-plugin-library" in argv, legacy_flags)
        env = {"PATH": str(self.root), "TOOLS": str(self.dev), "VERSION": "6.4.4"}
        late = ["--filter", "One", "--paperisle-isolated"]
        result = subprocess.run([*PYTHON, str(script), "test", *late], cwd=self.root,
                                env=env, capture_output=True, text=True, timeout=MAX_WAIT)
        self.assertEqual(result.returncode, 7, result.stderr)
        developer, *argv = result.stdout.splitlines()
        self.assertTrue(developer)
        self.assertEqual(argv[0], "test")
        self.assertEqual(argv[1:3], ["--scratch-path", str(self.root / ".build" / "test-swiftbuild")])
        self.assertEqual(argv[3:], late)
        post_sep = ["--", "--scratch-path", str(custom)]
        result = subprocess.run([*PYTHON, str(script), "test", *post_sep], cwd=self.root,
                                env=env, capture_output=True, text=True, timeout=MAX_WAIT)
        self.assertEqual(result.returncode, 7, result.stderr)
        _, *argv = result.stdout.splitlines()
        self.assertEqual(argv, ["test", "--scratch-path", str(self.root / ".build" / "test-swiftbuild"), *post_sep])

    def test_setup_errors_fail_before_spawn(self):
        script = self.install_toolchain()
        for argv, tools, version in (
            (["run"], self.dev, "6.4.4"),
            ([], self.dev, "6.4.4"),
            (["test"], "relative/Developer", "6.4.4"),
            (["test"], self.dev, "unknown"),
        ):
            env = {"PATH": str(self.root), "TOOLS": str(tools), "VERSION": version}
            result = subprocess.run([*PYTHON, str(script), *argv], cwd=self.root,
                                    env=env, capture_output=True, text=True, timeout=MAX_WAIT)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertIn("SwiftPM setup failed:", result.stderr)


class ModuleBoundaryTests(unittest.TestCase):
    DOMAINS = {"IsleMarkdown", "IslePlanning"}
    LANGUAGE = "6"

    @classmethod
    def setUpClass(cls):
        data = subprocess.check_output(["swift", "package", "dump-package"],
                                       cwd=HERE.parent, timeout=MAX_WAIT * 4)
        cls.manifest = json.loads(data)
        cls.targets = {entry["name"]: entry for entry in cls.manifest["targets"]}

    def dependencies(self, target):
        return {next(iter(item.values()))[0] for item in self.targets[target]["dependencies"]}

    def test_package_language_includes_tools_and_tests(self):
        self.assertEqual(self.manifest["swiftLanguageVersions"], [self.LANGUAGE])
        for name, target in self.targets.items():
            for setting in target["settings"]:
                if setting["tool"] == "swift":
                    kind = setting["kind"]
                    self.assertNotIn("swiftLanguageMode", kind, name)
                    self.assertNotIn("-swift-version", json.dumps(kind), name)

    def test_domains_do_not_depend_on_the_app_or_storage(self):
        self.assertTrue(self.DOMAINS <= self.dependencies("PaperIsle"))
        for name in self.DOMAINS:
            self.assertEqual(self.targets[name]["type"], "regular")
            self.assertEqual(self.dependencies(name), {"IsleCore"})
            tests = name + "Tests"
            self.assertEqual(self.targets[tests]["type"], "test")
            self.assertIn(name, self.dependencies(tests))
            self.assertTrue(self.dependencies(tests) <= {name, "IsleCore"})


class ReportTests(unittest.TestCase):
    first = "AppTests.SettingsTests/save()"
    second = "AppTests.PlansTests/day(_:)"
    third = "ModelTests.CalendarTests/zone()"
    inventory = (first, second, third)
    plans = "PlansTests|CalendarTests"

    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="swift reports ")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.tests = self.root / "Tests"
        for target in ("AppTests", "ModelTests"):
            folder = self.tests / target
            folder.mkdir(parents=True)
            (folder / "Suite.swift").touch()
        self.discovery = self.root / reports["INVENTORY"]
        self.discovery.write_text("\n".join(self.inventory))
        self.write("full", self.inventory)
        self.write("settings", [self.first])
        self.write("plans", [self.third, self.second])

    def write(self, group, cases, status=""):
        rows = []
        for case in cases:
            owner, name = case.split("/")
            rows.append(f'<testcase classname="{owner}" name="{name}">{status}</testcase>')
        xml = f'<testsuites><testsuite tests="{len(rows)}">{"".join(rows)}</testsuite></testsuites>'
        (self.root / (group + ".xml")).write_text(xml)

    def verify(self, pattern=plans):
        reports["verify"](self.root, "SettingsTests", pattern, self.tests)

    def test_combined_and_split_reports_allow_different_order(self):
        self.verify()
        self.write("full", ())
        self.write("full-swift-testing", reversed(self.inventory))
        self.write("plans", [self.second])
        self.write("plans-swift-testing", [self.third])
        self.verify()

    def test_missing_duplicate_extra_or_empty_report(self):
        for cases in ((), [self.second], [self.second, self.second], [self.second, self.first], self.inventory):
            self.write("plans", cases)
            with self.subTest(cases=cases), self.assertRaises(ValueError):
                self.verify()
        (self.root / "plans.xml").unlink()
        with self.assertRaises(ValueError):
            self.verify()
        self.write("full", self.inventory[:-1])
        with self.assertRaisesRegex(ValueError, "full missing"):
            self.verify()

    def test_skip_failure_and_inconsistent_count(self):
        for tag in ("error", "failure", "skipped"):
            self.write("settings", [self.first], f"<{tag}/>")
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                self.verify()
        for marker in ('skipped="1"', 'errors="1"', 'failures="1"', 'tests="2"'):
            (self.root / "settings.xml").write_text(
                f'<testsuite {marker}><testcase classname="AppTests.SettingsTests" name="save()"/></testsuite>')
            with self.subTest(marker=marker), self.assertRaises(ValueError):
                self.verify()

    def test_empty_filter_branch_or_undiscovered_target(self):
        for pattern in ("", "PlansTests||CalendarTests", self.plans + "|MissingTests", ".*"):
            with self.subTest(pattern=pattern), self.assertRaises(ValueError):
                self.verify(pattern)
        self.discovery.write_text("\n".join(self.inventory[:-1]))
        self.write("full", self.inventory[:-1])
        with self.assertRaisesRegex(ValueError, "target mismatch"):
            self.verify()

    def test_invalid_inventory_or_report(self):
        for text in ("", "no suite", "\n".join((*self.inventory, self.first))):
            self.discovery.write_text(text)
            with self.assertRaises(ValueError):
                self.verify()
        self.discovery.write_text("\n".join(self.inventory))
        path = self.root / "settings.xml"
        for data in ("", "<foo/>", "<!DOCTYPE testsuite><testsuite/>"):
            path.write_text(data)
            with self.assertRaises(ValueError):
                self.verify()
        path.unlink()
        path.symlink_to(self.root / "full.xml")
        with self.assertRaises(ValueError):
            self.verify()


class DiagnosticTests(unittest.TestCase):
    def test_production_build_rejects_all_swift_warnings(self):
        build = checks["BUILD"]
        options = {option for flag, option in zip(build, build[1:]) if flag == "-Xswiftc"}
        build_index = build.index("build")
        self.assertEqual(build[build_index + 1], "--paperisle-isolated")
        self.assertNotIn("--scratch-path", build)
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
