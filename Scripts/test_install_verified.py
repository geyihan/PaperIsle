"""Synthetic directories only. No system installation, Git operations, networking or real app launches."""
from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import shutil
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import install_verified as install
from retention import Artifact


class InstallTests(unittest.TestCase):
    HEAD = "abc123"
    OLD = "2.0.9"
    NEW = "2.0.10"
    OLD_BUILD = 60
    NEW_BUILD = 61
    CFG = {"versionPrefix": "v", "branch": "test-branch"}

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.apps, self.dist, self.build = (self.root / name for name in ("apps", "output", "合成 build"))
        for path in (self.apps, self.dist, self.build):
            path.mkdir()
        self.product = SimpleNamespace(name="示例", app="示例.app", executable="Fixture",
                                       helper="fixture-helper", identifier="test.fixture", version=self.NEW,
                                       info={"CFBundleVersion": str(self.NEW_BUILD)}, team=None,
                                       paths=lambda base: (base / self.NEW / "示例.app", base / "fixture.dmg"))
        self.app, self.disk = self.product.paths(self.dist)
        self.target = self.apps / self.product.app
        self.create_bundle(self.target, self.OLD, self.OLD_BUILD)
        self.create_bundle(self.app, self.NEW, self.NEW_BUILD)
        self.old_id = install.directory(self.target)
        self.other = self.apps / "unchanged"
        self.other.write_bytes(b"original")
        self.disk.write_bytes(b"published")
        self.config = self.dist / "fixture.json"
        self.config.write_bytes(b"configuration")
        self.prepared = (self.CFG, "v" + self.NEW, "title", "notes", (self.disk, self.config))
        self.volume = self.root / "mounted" / "volume"
        self.quarantined = False
        self.removals = []
        self.verify = self.mock(install.release, "verify")
        self.prepare = self.mock(install.release, "prepare", return_value=self.prepared)
        self.mock(install.release, "run", side_effect=self.git)
        self.mock(install, "Product", return_value=self.product)
        self.mock(install, "check_app", side_effect=self.check_bundle)
        self.mock(install, "mounted_image", side_effect=self.mount)
        self.mock(install, "check_volume", side_effect=self.check_volume)
        self.mock(install, "tool", side_effect=self.tool)
        self.mock(install, "check_idle")
        self.process = self.mock(install.subprocess, "run", return_value=self.process_list())
        for key, value in (("BUILD", self.build), ("DIST", self.dist), ("INSTALL_DIR", self.apps)):
            self.mock(install, key, new=value)

    def mock(self, module, key, **options):
        setting = patch.object(module, key, **options)
        item = setting.start()
        self.addCleanup(setting.stop)
        return item

    @staticmethod
    def process_list(name="unrelated"):
        return SimpleNamespace(stdout=os.fsencode(f"/some path/{name}\n"), stderr=b"")

    def create_bundle(self, path, version, build):
        info = path / install.Rule.PLIST.value
        info.parent.mkdir(parents=True, exist_ok=True)
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": self.product.identifier,
                                       "CFBundleShortVersionString": version, "CFBundleVersion": str(build)}))

    def check_bundle(self, app, product, *, current=True):
        self.assertIs(product, self.product)
        self.assertIn(self.root, app.parents)
        files = install.inventory(app)
        info = plistlib.loads((app / install.Rule.PLIST.value).read_bytes())
        if current:
            install.require(info["CFBundleShortVersionString"] == self.NEW, "wrong version")
        return install.ADHOC, files

    def git(self, command, action, *args):
        self.assertEqual(command, "git")
        return {"config": "true", "status": "", "rev-parse": self.HEAD,
                "branch": self.CFG["branch"]}[action]

    @contextmanager
    def mount(self, disk, product, *, private_copy):
        self.assertTrue(private_copy)
        self.assertEqual(disk, self.disk)
        self.volume.mkdir(parents=True)
        shutil.copyfile(disk, self.volume.parent / disk.name)
        shutil.copytree(self.app, self.volume / product.app)
        yield self.volume

    def check_volume(self, volume, product, files, mode):
        self.assertEqual(volume, self.volume)
        self.assertEqual(self.check_bundle(volume / product.app, product), (mode, files))

    def tool(self, name, *args):
        if name == "ditto":
            source, destination = args
            self.assertEqual(source, self.volume / self.product.app)
            self.assertEqual(destination.parent.parent, self.build)
            shutil.copytree(source, destination)
            return ""
        self.assertEqual(name, "xattr")
        key = install.Rule.QUARANTINE.value
        if "-d" in args:
            self.assertEqual(args, ("-s", "-d", key, self.target))
            self.assertTrue(self.quarantined)
            self.removals.append(self.target)
            self.quarantined = False
            return ""
        self.assertEqual(args, ("-s", self.target))
        return key if self.quarantined else "other.attribute"

    def check_original(self):
        self.assertEqual(install.directory(self.target), self.old_id)
        self.assertEqual(self.other.read_bytes(), b"original")
        self.assertEqual(list(self.build.iterdir()), [])

    def test_installs_only_from_verified_volume_and_preserves_named_rollback(self):
        self.quarantined = True
        install.install(keep_rollback=True)
        self.prepare.assert_called_once_with(generate=False)
        self.verify.assert_called_once_with(*self.prepared, expected_head=self.HEAD)
        self.assertEqual(install.inventory(self.target), install.inventory(self.app))
        self.assertEqual(self.removals, [self.target])
        self.assertEqual(self.other.read_bytes(), b"original")
        backup, = self.build.iterdir()
        self.assertRegex(backup.name, "^" + Artifact.BACKUP.value + "$")
        self.assertEqual(install.directory(backup / self.product.app), self.old_id)

    def test_default_cleans_only_current_backup_and_skips_absent_quarantine(self):
        unrelated = self.build / "independent"
        unrelated.mkdir()
        install.install(keep_rollback=False)
        self.assertEqual(install.inventory(self.target), install.inventory(self.app))
        self.assertEqual(list(self.build.iterdir()), [unrelated])
        self.assertEqual(self.removals, [])

    def test_existing_version_build_identifier_and_symlink_guards(self):
        for version, build in ((self.NEW, self.OLD_BUILD), (self.OLD, self.NEW_BUILD),
                               ("2.1.0", self.OLD_BUILD), (self.OLD, self.NEW_BUILD + 1)):
            self.create_bundle(self.target, version, build)
            with self.assertRaises(ValueError):
                install.install(keep_rollback=False)
            self.check_original()
        self.create_bundle(self.target, self.OLD, self.OLD_BUILD)
        self.product.identifier = "other.app"
        with self.assertRaises(ValueError):
            install.install(keep_rollback=False)
        self.check_original()
        actual = self.target.rename(self.apps / "another")
        self.target.symlink_to(actual, target_is_directory=True)
        with self.assertRaises(ValueError):
            install.install(keep_rollback=False)
        self.assertTrue(self.target.is_symlink())
        self.assertEqual(install.directory(actual), self.old_id)
        self.verify.assert_not_called()

    def test_app_and_helper_running_before_and_during_install(self):
        for name in (self.product.executable, self.product.helper, self.product.name):
            self.process.return_value = self.process_list(name)
            with self.assertRaises(ValueError):
                install.install(keep_rollback=False)
            self.check_original()
        self.verify.assert_not_called()
        self.process.side_effect = [self.process_list(), self.process_list(self.product.helper)]
        with self.assertRaises(ValueError):
            install.install(keep_rollback=True)
        self.check_original()

    def test_changed_remote_or_attachment_stops_before_mounting(self):
        self.verify.side_effect = ValueError("unverified")
        with self.assertRaises(ValueError):
            install.install(keep_rollback=False)
        self.verify.side_effect = lambda *a, **kw: self.config.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            install.install(keep_rollback=False)
        install.mounted_image.assert_not_called()
        self.check_original()

    def test_post_install_error_restores_original(self):
        with patch.object(install, "quarantine", side_effect=ValueError("post-check")):
            with self.assertRaisesRegex(ValueError, "post-check"):
                install.install(keep_rollback=True)
        self.check_original()

    def test_rollback_failure_never_discards_original(self):
        exchange = install.swap

        def once(target, staged, parents, pair):
            if pair[0] != self.old_id:
                raise OSError("busy")
            exchange(target, staged, parents, pair)

        with patch.object(install, "swap", side_effect=once), \
                patch.object(install, "quarantine", side_effect=ValueError("post-check")):
            with self.assertRaises(RuntimeError):
                install.install(keep_rollback=False)
        backup, = self.build.iterdir()
        self.assertEqual(install.directory(backup / self.product.app), self.old_id)
        self.assertEqual(install.inventory(self.target), install.inventory(self.app))

    def test_changed_stage_path_cannot_cover_another_application(self):
        staged = self.build / self.product.app
        shutil.copytree(self.app, staged)
        pair = (install.directory(self.target), install.directory(staged))
        staged.rename(self.build / "elsewhere")
        staged.mkdir()
        with self.assertRaises(ValueError):
            install.swap(self.target, staged, (install.directory(self.apps), install.directory(self.build)), pair)
        self.assertEqual(install.directory(self.target), self.old_id)
        self.assertTrue(staged.is_dir())


if __name__ == "__main__":
    unittest.main()
