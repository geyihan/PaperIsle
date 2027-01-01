"""Exercise CI checks in isolation from the user's test processes."""
from collections import Counter
import os
from pathlib import Path
import runpy
import select
import signal
import subprocess
import sys
import unittest

HERE = Path(__file__).resolve().parent
WATCH = HERE / "test_timeout.py"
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


class DiagnosticTests(unittest.TestCase):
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
