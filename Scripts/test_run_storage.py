"""Synthetic fixtures only. Never use installed or workspace products as cleanup targets."""
import io
from contextlib import nullcontext
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import release
import retention
from run_storage import Policy, RunFolder, remove_verified, snapshot
from run_scope import package, run_managed
from test_timeout import TIMEOUT, TIMEOUT_KEY


class TempTests(unittest.TestCase):
    def setUp(self):
        base = tempfile.TemporaryDirectory()
        self.addCleanup(base.cleanup)
        self.root = Path(base.name).resolve()
        redirect = patch("tempfile.gettempdir", return_value=str(self.root))
        redirect.start()
        self.addCleanup(redirect.stop)
        self.original = self.root / "phase-two.original"
        self.original.write_bytes(b"keep")

    def test_success_and_failure_keep_output_and_existing_files(self):
        report = self.root / "report.xml"
        script = ("import sys, tempfile; from pathlib import Path; "
                  "Path(tempfile.gettempdir(), 'copy').write_bytes(b'x'); "
                  "Path(sys.argv[1]).write_text('ok'); sys.exit(int(sys.argv[2]))")
        for code in (0, 7):
            command = [sys.executable, "-I", "-B", "-c", script, str(report), str(code)]
            self.assertEqual(run_managed(command, env=os.environ, timed=False, isolated=False), code)
            self.assertEqual(set(self.root.iterdir()), {report, self.original})
            self.assertEqual(report.read_text(), "ok")
            self.assertEqual(self.original.read_bytes(), b"keep")

    def test_packaging_keeps_tool_temp_outside_staging(self):
        project = self.root / "合成 project"
        build = project / Policy.BUILD.value
        build.mkdir(parents=True)
        paths = []

        def inspect(command, *, env, **kwargs):
            temp = Path(env["TMPDIR"])
            stage = project / command[-1]
            self.assertTrue(temp.is_dir() and stage.is_dir())
            self.assertEqual(stage.parent, build)
            self.assertFalse(temp.is_relative_to(project))
            paths.extend((stage, temp))
            return 7

        with patch("run_storage.BUILD", build), patch("run_scope.BUILD", build), \
                patch("run_scope.ROOT", project), patch("run_scope.supervise", side_effect=inspect):
            self.assertEqual(package("debug", str(build)), 7)
        self.assertEqual(len(paths), 2)
        self.assertFalse(any(path.exists() for path in paths))

    def test_timeout(self):
        command = [sys.executable, "-I", "-B", "-c", "import time; time.sleep(10)"]
        status = run_managed(command, env={**os.environ, TIMEOUT_KEY: "1"}, timed=True, isolated=False)
        self.assertEqual(status, TIMEOUT)
        self.assertEqual(set(self.root.iterdir()), {self.original})

    def test_cancellation(self):
        script = "import os,signal; os.kill(os.getppid(),signal.SIGTERM)"
        result = subprocess.run([sys.executable, "-I", "-B", str(HERE / "run_scope.py"), "dev",
                                 sys.executable, "-I", "-B", "-c", script], timeout=10,
                                env={**os.environ, "TMPDIR": str(self.root)})
        self.assertEqual(result.returncode, 128 + signal.SIGTERM)
        self.assertEqual(set(self.root.iterdir()), {self.original})

    def test_parallel_owners_replacement_and_foreign_file(self):
        one, two = RunFolder(), RunFolder()
        one.child(Policy.TEMP)
        two.child(Policy.TEMP)
        self.assertTrue(one.cleanup())
        self.assertTrue(two.path.exists())
        old = two.path.rename(self.root / "moved")
        two.path.mkdir()
        self.assertFalse(two.cleanup())
        self.assertTrue(old.exists() and two.path.exists())
        three = RunFolder()
        (three.path / "previous.app").mkdir()
        self.assertFalse(three.cleanup())
        self.assertTrue((three.path / "previous.app").is_dir())

    def test_symlink_busy_and_changed_tree(self):
        run = RunFolder()
        tmp = run.child(Policy.TEMP)
        link = tmp / "alias"
        link.symlink_to(self.original)
        self.assertFalse(run.cleanup())
        self.assertEqual(self.original.read_bytes(), b"keep")
        link.unlink()
        with (tmp / "busy").open("w"):
            self.assertFalse(run.cleanup())
        record = snapshot(run.path)
        (tmp / "late").write_text("preserve")
        with self.assertRaises(ValueError):
            remove_verified(run.path, record)
        self.assertTrue((tmp / "late").exists())
        self.assertTrue(run.cleanup())


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        base = tempfile.TemporaryDirectory()
        self.addCleanup(base.cleanup)
        self.root = Path(base.name).resolve()
        self.dist = self.root / "dist"
        self.build = self.root / ".build"
        self.dist.mkdir()
        self.build.mkdir()
        self.product = retention.Product()
        self.product.version = "2.0.11"
        for setting in [
            patch.multiple(retention, ROOT=self.root, DIST=self.dist, BUILD=self.build,
                           INSTALL_DIR=self.root / "Applications"),
            patch.object(retention, "Product", return_value=self.product),
            patch.object(retention, "mounted_image", side_effect=self.mount),
            patch.object(retention, "check_idle"),
            patch.object(retention.subprocess, "run"),
            patch.object(retention.subprocess, "check_output", side_effect=self.output)
        ]:
            setting.start()
            self.addCleanup(setting.stop)
        for v in ("2.0.9", "2.0.10", "2.0.11", "2.0.12"):
            self.release(v)

    def output(self, argv, **kwargs):
        if argv[1] == "ls-files":
            return b""
        if argv[1] == "info":
            return plistlib.dumps({"images": []})
        self.fail(argv)

    def app(self, directory, v):
        p = directory / self.product.app / "Contents"
        p.mkdir(parents=True)
        info = {"CFBundleIdentifier": self.product.identifier,
                "CFBundleExecutable": self.product.executable,
                "CFBundlePackageType": "APPL", "CFBundleShortVersionString": v}
        (p / "Info.plist").write_bytes(plistlib.dumps(info))

    def release(self, v):
        self.app(self.dist / v, v)
        stem = f"{self.product.executable}-{v}-"
        (self.dist / (stem + self.product.arch + ".dmg")).write_bytes(b"koly" + bytes(508))
        helper = retention.INSTALL_DIR / self.product.app / "Contents/Helpers" / self.product.helper
        config = {"mcpServers": {"paperisle": {"command": str(helper), "args": []}}}
        (self.dist / (stem + "MCP.json")).write_text(json.dumps(config))

    def mount(self, path, product, *, private_copy):
        self.assertTrue(private_copy)
        version = path.name.split("-")[1]
        volume = self.root / ("volume-" + version)
        if not volume.exists():
            self.app(volume, version)
            (volume / retention.INSTALL_DIR.name).symlink_to(retention.INSTALL_DIR)
        return nullcontext(volume)

    def prune(self):
        retention.after_publish(self.product.version, release.MCP_SERVER)

    def test_numeric_order_and_only_known_artifacts(self):
        other = self.dist / "PaperIsle-2.0.9-review"
        other.mkdir()
        (other / "review.md").touch()
        self.app(self.dist / "rollback-2.0.9-12", "2.0.9")
        self.app(self.build / "previous-install-2.0.9.example", "2.0.9")
        preserved = self.build / "phase-two.abc"
        preserved.mkdir()
        self.prune()
        self.assertTrue(preserved.is_dir() and (other / "review.md").exists())
        self.assertEqual(set(self.build.iterdir()), {preserved})
        self.assertFalse(any("2.0.9" in p.name for p in self.dist.iterdir() if p != other))
        self.assertEqual(len(list(self.dist.iterdir())), 7)
        for name in ("2.0.11", "2.0.12"):
            self.assertTrue((self.dist / name).exists())
        self.assertFalse((self.dist / "2.0.10").exists())
        self.prune()

    def test_changed_project_version_cannot_advance_cutoff(self):
        before = set(self.root.rglob("*"))
        with self.assertRaises(ValueError):
            retention.after_publish("2.0.12", release.MCP_SERVER)
        self.assertEqual(before, set(self.root.rglob("*")))

    def test_only_publish_after_successful_remote_verification(self):
        cfg = {"repository": "sample/example", "branch": "main", "versionPrefix": "v",
               "visibility": "PUBLIC"}
        def fake_run(*args, **kwargs):
            if args[1] == "branch":
                return cfg["branch"]
            if args[1] == "rev-parse":
                return "commit"
            if args[1] == "ls-remote" and args[-1].startswith("refs/heads/"):
                return "commit " + args[-1]
            return ""

        prepared = (cfg, "v2.0.11", "fixture", "notes", ())
        with patch.object(sys, "stdout", io.StringIO()), patch.object(sys, "stderr", io.StringIO()) as log, \
                patch.object(release, "run", side_effect=fake_run), patch.object(release, "check_remote"), \
                patch.object(release, "verify") as verify, patch.object(retention, "after_publish") as collect:
            verify.side_effect = ValueError("partial publication")
            with self.assertRaises(ValueError):
                release.publish(*prepared)
            collect.assert_not_called()
            verify.side_effect = None
            release.publish(*prepared)
            collect.assert_called_once_with("2.0.11", release.MCP_SERVER)
            collect.side_effect = ValueError("in use")
            release.publish(*prepared)
            self.assertIn("本地历史清理未完成", log.getvalue())

    def test_mounted_image_blocks_removal(self):
        disk = self.dist / f"{self.product.executable}-2.0.9-{self.product.arch}.dmg"
        image_info = plistlib.dumps({"images": [{"image-path": str(disk)}]})
        before = set(self.root.rglob("*"))
        with patch.object(retention.subprocess, "check_output",
                          side_effect=[b"", plistlib.dumps({"images": []}), image_info]), \
                self.assertRaisesRegex(ValueError, "挂载"):
            self.prune()
        self.assertEqual(before, set(self.dist.rglob("*")) | {self.dist, self.build})

    def test_newer_image_disguised_as_an_old_one_is_preserved(self):
        disk = self.dist / f"{self.product.executable}-2.0.9-{self.product.arch}.dmg"
        volume = self.root / "volume-2.0.9"
        self.app(volume, "2.0.11")
        (volume / retention.INSTALL_DIR.name).symlink_to(retention.INSTALL_DIR)
        self.prune()
        self.assertTrue(disk.is_file())

    def test_mixed_backup_modified_config_and_link_are_preserved(self):
        doc = self.dist / "2.0.9" / "manual.swift"
        doc.touch()
        mcp = self.dist / "PaperIsle-2.0.9-MCP.json"
        mcp.write_text("{}")
        self.app(self.dist / "rollback-2.0.9-15", "2.0.11")
        link = self.build / "rollback-2.0.9-123"
        link.symlink_to(self.dist / "2.0.11", target_is_directory=True)
        self.prune()
        self.assertTrue(doc.is_file() and link.is_symlink() and mcp.is_file())
        self.assertTrue((self.dist / "rollback-2.0.9-15").is_dir())


if __name__ == "__main__":
    unittest.main()
