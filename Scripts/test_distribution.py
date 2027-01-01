"""No accounts, system installations, signed artifacts or uploads are used here."""
import io
import json
import plistlib
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bundle
import distribution as dist
import release

TEAM = "DEMO123456"
KEY = "A" * 40
JOB = "e70c9e64-5a48-4e76-86db-743c1b3c9f02"
ACCEPTED = json.dumps({"id": JOB, "status": "Accepted"})
PROFILE = "local-test"


class OfflineCase(unittest.TestCase):
    def setUp(self):
        for name in ("sys.stdout", "sys.stderr"):
            output = patch(name, new=io.StringIO())
            output.start()
            self.addCleanup(output.stop)


class Signing(OfflineCase):
    def test_identity_contract(self):
        product = bundle.Product()
        for field, value in (("CFBundleIdentifier", "example.changed"), ("CFBundleExecutable", "../app"),
                             ("PaperIsleMCPExecutable", "other"), ("UTExportedTypeDeclarations", []),
                             ("CFBundleURLTypes", []), ("NSAppleEventsUsageDescription", " "),
                             ("CFBundleVersion", "0"), ("CFBundleShortVersionString", "1.2.3\n")):
            with self.subTest(field=field), self.assertRaises(ValueError):
                bundle.check_identity(dict(product.info, **{field: value}), product.policy)

    def test_calendar_permission_description_required_in_new_build(self):
        product = bundle.Product()
        original = bundle.read
        for value in (None, " ", False):
            info = dict(product.info)
            field = "NSCalendarsFullAccessUsageDescription"
            if value is None:
                del info[field]
            else:
                info[field] = value
            with self.subTest(value=value), patch.object(bundle, "read", side_effect=lambda path:
                    plistlib.dumps(info) if path.name == "Info.plist" else original(path)):
                with self.assertRaisesRegex(ValueError, "日历"):
                    bundle.Product()

    def test_companion_has_its_own_verified_payload(self):
        info = bundle.Product().info
        resources = bundle.ROOT / "Resources"
        bundle.check_plugins(resources, info)
        action = info[bundle.COMPANION_KEY]
        with self.assertRaises(ValueError):
            bundle.check_plugins(resources, {**info, bundle.TIMER_KEY: action,
                                             bundle.COMPANION_KEY: info[bundle.TIMER_KEY]})
        for replacement in (None, info[bundle.TIMER_KEY], dict(action, sha256="0" * 64),
                            dict(action, file="../" + action["file"]), dict(action, identifier="wrong.action")):
            with self.assertRaises(ValueError):
                bundle.check_plugins(resources, {**info, bundle.COMPANION_KEY: replacement})
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / action["file"]).symlink_to(resources / action["file"])
            with self.assertRaises(ValueError):
                bundle.check_action(root, info, bundle.COMPANION_KEY)

    def test_preflight_rejects_hard_linked_source_before_copy(self):
        product = bundle.Product()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            resources = root / "Resources"
            resources.mkdir()
            for key in bundle.ACTION_IDENTIFIERS:
                name = product.info[key]["file"]
                (resources / name).write_bytes((bundle.ROOT / "Resources" / name).read_bytes())
            with patch.object(dist, "ROOT", root):
                self.assertEqual(dist.preflight(product, "debug"), "debug")
                alias = root / "linked"
                alias.hardlink_to(resources / product.info[bundle.COMPANION_KEY]["file"])
                with self.assertRaises(ValueError):
                    dist.preflight(product, "debug")

    def test_timer_resource_and_declared_action_must_match(self):
        info = bundle.Product().info
        timer = info["PaperIsleOmniTimer"]
        resources = bundle.ROOT / "Resources"
        bundle.check_timer(resources, info)
        for field, value in (("file", "../" + timer["file"]), ("file", None),
                             ("identifier", "example.other"), ("version", "99.0"), ("sha256", "a" * 64)):
            with self.subTest(field=field), self.assertRaises(ValueError):
                bundle.check_timer(resources, {"PaperIsleOmniTimer": dict(timer, **{field: value})})
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            payload = directory / timer["file"]
            payload.symlink_to(resources / timer["file"])
            with self.assertRaises(ValueError):
                bundle.check_timer(directory, info)
            payload.unlink()
            payload.write_bytes(b'/*{"type": "action", "targets": ["other"]}*/')
            wrong = dict(timer, sha256=bundle.sha256(payload))
            with self.assertRaises(ValueError):
                bundle.check_timer(directory, {"PaperIsleOmniTimer": wrong})

    def test_no_implicit_team_or_ambiguous_identity(self):
        valid = f'  1) {KEY} "Developer ID Application: Example ({TEAM})"'
        self.assertEqual(dist.select_identity(valid, TEAM), KEY)
        for output, team in (("", TEAM), (valid, None), (valid, "OTHER12345"),
                             (valid.replace("Application", "Installer"), TEAM),
                             (valid + " (CSSMERR_TP_CERT_EXPIRED)", TEAM),
                             (valid + "\n" + valid.replace(KEY, "B" * 40), TEAM)):
            with self.subTest(team=team, output=output), self.assertRaises(ValueError):
                dist.select_identity(output, team)

    def test_signatures_need_exact_identifier_authority_timestamp_and_runtime(self):
        sample = (f"Identifier=example.app\nTeamIdentifier={TEAM}\nTimestamp=2026\n"
                  f"Authority=Developer ID Application: Example ({TEAM})\n"
                  "CodeDirectory v=20500 flags=0x10000(runtime)")
        bundle.check_developer(sample, "example.app", TEAM, runtime=True)
        bundle.check_developer(sample.replace("runtime", ""), "example.app", TEAM, runtime=False)
        for key in ("Identifier=", "Authority=", "Timestamp=", "Application", "TeamIdentifier=", "runtime", TEAM):
            with self.subTest(key=key), self.assertRaises(ValueError):
                bundle.check_developer(sample.replace(key, "invalid"), "example.app", TEAM, runtime=True)

    def test_preflight_stops_before_build(self):
        product = bundle.Product()
        product.team = None
        with patch.object(dist, "tool", return_value=""), self.assertRaises(ValueError):
            dist.preflight(product, bundle.DEVELOPER)
        product.team = TEAM
        with patch.object(dist, "destinations"), patch.object(dist, "tool", return_value=""):
            with self.assertRaises(ValueError):
                dist.preflight(product, "release")
            with patch.object(dist, "identity", return_value=KEY):
                self.assertEqual(dist.preflight(product, "release"), bundle.DEVELOPER)
                with self.assertRaises(ValueError):
                    dist.package(product, "release", None)

    def test_signed_build_only_main_receives_automation_entitlement(self):
        product = bundle.Product()
        with patch.object(dist, "inventory"), patch.object(dist, "remove_mapped_rpaths") as clean, \
                patch.object(dist, "identity", return_value=KEY), \
                patch.object(dist, "tool") as sign, patch.object(dist, "check_app", return_value=(bundle.DEVELOPER, {})):
            dist.sign_app(product, bundle.DEVELOPER, Path("stage"))
        self.assertEqual([call.args[0].name for call in clean.call_args_list], [product.executable, product.helper])
        helper, app = [call.args for call in sign.call_args_list]
        for arguments in (helper, app):
            self.assertIn("--timestamp", arguments)
            self.assertIn("runtime", arguments)
            self.assertIn(KEY, arguments)
        self.assertEqual(helper[-1].name, product.helper)
        self.assertNotIn("--entitlements", helper)
        self.assertEqual(app[-1].name, product.app)
        self.assertIn(bundle.ENTITLEMENTS, app)

    def test_only_duplicate_staged_toolchain_paths_are_removed(self):
        with tempfile.TemporaryDirectory(prefix="tool chain ") as tmp, patch.object(dist, "BUILD", Path(tmp)):
            binary = Path(tmp) / "program"
            binary.touch()
            real = Path(tmp) / "runtime"
            real.mkdir()
            alias = dist.BUILD / dist.MAPPINGS / real.relative_to(real.anchor)
            alias.parent.mkdir(parents=True)
            alias.symlink_to(real, target_is_directory=True)
            def path(value):
                return f"   path {value} (offset 12)\n"
            original = path("@loader_path") + path(real)
            commands = original + path(alias) + "LC_CODE_SIGNATURE"
            with patch.object(dist, "tool", side_effect=[commands, "", "", original]) as call:
                dist.remove_mapped_rpaths(binary)
                self.assertEqual(call.call_args_list[1].args, ("codesign", "--remove-signature", binary))
                self.assertEqual(call.call_args_list[2].args, ("install_name_tool", "-delete_rpath", str(alias), binary))
            with patch.object(dist, "tool", return_value=original) as call:
                dist.remove_mapped_rpaths(binary)
                self.assertEqual(call.call_count, 1)
            with patch.object(dist, "tool", return_value=path(alias)) as call, self.assertRaises(ValueError):
                dist.remove_mapped_rpaths(binary)
            self.assertEqual(call.call_count, 1)
            with patch.object(dist, "tool", side_effect=[commands, "", "", path(real)]), self.assertRaises(ValueError):
                dist.remove_mapped_rpaths(binary)

    def test_reject_duplicate_status(self):
        with self.assertRaises(ValueError):
            dist.require_accepted('{"status":"Invalid",' + ACCEPTED[1:], JOB)


class Isolated(OfflineCase):
    def setUp(self):
        super().setUp()
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.base = Path(root.name).resolve()
        self.product = bundle.Product()
        self.app, self.disk = self.product.paths(self.base)
        self.disk.write_bytes(b"original")
        self.receipt = self.base / dist.RECEIPT
        self.original = {"sha256": bundle.sha256(self.disk)}

    def record(self, **extra):
        self.receipt.write_text(json.dumps(dict(self.original, **extra)), encoding="utf8")

    def finish(self, recovery=None):
        dist.finalize(self.product, self.app, self.disk, self.receipt, PROFILE, recovery)

    def test_candidate_rejects_foreign_path_and_links(self):
        directory = self.base / "distribution.abcdefgh"
        directory.mkdir(mode=0o700)
        with self.assertRaises(ValueError):
            dist.workspace(directory)
        with patch.object(dist, "BUILD", self.base):
            self.assertEqual(dist.workspace(directory), directory)
            link = self.base / "distribution.12345678"
            link.symlink_to(directory)
            with self.assertRaises(ValueError):
                dist.workspace(link)
            directory.chmod(0o755)
            with self.assertRaises(ValueError):
                dist.workspace(directory)

    def test_changed_files_permissions_links_and_hidden_extras(self):
        self.app.mkdir(parents=True)
        contents = self.app / "file"
        contents.write_text("A")
        before = bundle.inventory(self.app)
        contents.chmod(0o755)
        self.assertNotEqual(before, bundle.inventory(self.app))
        contents.write_text("B")
        (self.app / "extra").symlink_to(contents)
        with self.assertRaises(ValueError):
            bundle.inventory(self.app)
        volume = self.app.parent
        link = volume / bundle.INSTALL_DIR.name
        link.symlink_to(bundle.INSTALL_DIR)
        with patch.object(bundle, "check_app", return_value=(bundle.ADHOC, before)):
            bundle.check_volume(volume, self.product, before, bundle.ADHOC)
            (volume / ".extra").touch()
            with self.assertRaises(ValueError):
                bundle.check_volume(volume, self.product, before, bundle.ADHOC)
            (volume / ".extra").unlink()
            link.unlink()
            link.symlink_to(self.base)
            with self.assertRaises(ValueError):
                bundle.check_volume(volume, self.product, before, bundle.ADHOC)

    def test_partial_mount_or_bad_copy_still_detaches(self):
        for failure in ("attach", "content"):
            events = []

            def command(name, action, *args):
                events.append(action)
                if action == "attach":
                    self.assertIn("-readonly", args)
                    if failure == "attach":
                        raise ValueError("partial mount")

            with self.subTest(failure=failure), patch.object(bundle, "tool", command), \
                    patch.object(bundle, "check_app", return_value=(bundle.ADHOC, {})), \
                    patch.object(Path, "is_mount", return_value=True), \
                    patch.object(bundle, "check_volume", side_effect=ValueError("wrong bundle")), \
                    self.assertRaises(ValueError):
                bundle.verify_image(self.app, self.disk, self.product)
            self.assertEqual(events, ["verify", "attach", "detach"])

    def test_no_overwrite_and_rollback(self):
        self.app.mkdir(parents=True)
        out = self.base / "out"
        app, disk = self.product.paths(out)
        with patch.object(dist, "DIST", out), patch.object(dist, "tool", side_effect=lambda *a: a[-1].mkdir()):
            with patch.object(dist.os, "link", side_effect=OSError), self.assertRaises(OSError):
                dist.promote(self.product, self.app, self.disk)
            self.assertFalse(app.parent.exists())
            self.assertFalse(disk.exists())
            dist.promote(self.product, self.app, self.disk)
            self.disk.write_bytes(b"changed")
            with self.assertRaises(ValueError):
                dist.promote(self.product, self.app, self.disk)
            self.assertEqual(disk.read_bytes(), b"original")

    def test_timeout_cannot_resubmit(self):
        with patch.object(dist, "notary", side_effect=ValueError("timeout")) as call:
            for _ in range(2):
                with self.assertRaises(ValueError):
                    dist.submit(self.disk, self.receipt, PROFILE)
            self.assertEqual(call.call_count, 1)
            self.assertEqual(json.loads(self.receipt.read_text()), self.original)
            with self.assertRaises(ValueError):
                self.finish()
            self.assertEqual(call.call_count, 1)

    def test_recovery_requires_matching_apple_log(self):
        self.record()
        log = json.dumps({"jobId": JOB, "sha256": "wrong"})
        with patch.object(dist, "notary", return_value=ACCEPTED), patch.object(dist, "tool", return_value=log) as call:
            with self.assertRaises(ValueError):
                self.finish(JOB)
            self.assertEqual(call.call_count, 1)
            self.assertIn("log", call.call_args.args)

    def test_replaced_image_rejected_before_contact(self):
        self.record(id=JOB)
        self.disk.write_bytes(b"changed")
        with patch.object(dist, "notary") as call, self.assertRaises(ValueError):
            self.finish()
        call.assert_not_called()

    def test_staple_only_accepted_and_replace_only_after_checks(self):
        def staple(*args):
            self.assertIn("staple", args)
            args[-1].write_bytes(b"stapled")

        with patch.object(dist, "notary", return_value=ACCEPTED) as service:
            dist.submit(self.disk, self.receipt, PROFILE)
            self.assertEqual(json.loads(self.receipt.read_text()), dict(self.original, id=JOB))
            service.return_value = json.dumps({"id": JOB, "status": "In Progress"})
            with patch.object(dist, "tool") as call, self.assertRaises(ValueError):
                self.finish()
            call.assert_not_called()
            service.return_value = ACCEPTED
            with patch.object(dist, "tool", side_effect=staple):
                with patch.object(dist, "verify_image", side_effect=ValueError("invalid")), self.assertRaises(ValueError):
                    self.finish()
                self.assertEqual(self.disk.read_bytes(), b"original")
                with patch.object(dist, "verify_image", return_value=bundle.DEVELOPER):
                    self.finish()
            self.assertEqual(self.disk.read_bytes(), b"stapled")
            self.assertEqual([c.args[0] for c in service.call_args_list], ["submit", "info", "info", "info"])

    def test_stale_download_stops_release_before_generating_assets(self):
        repo = json.loads(bundle.read(bundle.CONFIG / "Release.json"))["repository"]
        latest = f"https://{release.HOST}/{repo}/releases/latest"
        stale = latest.replace("/latest", "/tag/v0.0.1")
        wrong = latest.replace(repo, "other/project")
        for targets in ([], [stale], [wrong], [latest, stale], ["<" + latest], [latest + "?v=1"]):
            intro = " · ".join(f"[下载]({url})" for url in targets)
            text = f"# Demo\n\n{intro}\n\n## 旧版记录\n\n[参考]({latest})\n"
            with self.subTest(targets=targets), patch.object(release, "DIST", self.base), \
                    patch.object(release, "verify_image") as check, \
                    patch.object(release, "read", side_effect=lambda path:
                                 text.encode() if path.name == "README.md" else bundle.read(path)):
                for publishing in (False, True):
                    with self.assertRaisesRegex(ValueError, "README"):
                        release.prepare(publishing=publishing)
                check.assert_not_called()
                self.assertEqual(list(self.base.iterdir()), [self.disk])

    def test_download_check_uses_destination_not_wording_or_history(self):
        repo = "demo/sample"
        url = f"https://{release.HOST}/{repo}/releases"
        text = (f'[Get the app](<{url}/latest> "Apple Silicon")\n\n'
                f'![Preview]({url}/download/example/demo.png)\n\n## History\n[Old]({url}/tag/v0.0.1)')
        release.check_download(text, repo)

    def test_candidate_and_verify_are_independent_of_download_link(self):
        with patch.object(release, "DIST", self.base), patch.object(release, "workspace", return_value=self.base), \
                patch.object(release, "verify_image", return_value=bundle.ADHOC), \
                patch.object(release, "read", side_effect=lambda path:
                             b"" if path.name == "README.md" else bundle.read(path)):
            preview = release.prepare(preview=self.base)
            self.assertEqual(preview, release.prepare(generate=False))

    def test_release_message_uses_verified_mode_and_standard_mcp(self):
        with patch.object(release, "DIST", self.base), patch.object(release, "verify_image") as check:
            for mode in (bundle.ADHOC, bundle.DEVELOPER):
                check.return_value = mode
                _, _, _, notes, (_, config) = release.prepare()
                self.assertEqual("xattr" in notes, mode == bundle.ADHOC)
                self.assertEqual("已通过 Apple 公证" in notes, mode == bundle.DEVELOPER)
                command = json.loads(config.read_text())["mcpServers"]["paperisle"]["command"]
                self.assertEqual(command, str(bundle.INSTALL_DIR / self.app.name / "Contents/Helpers" / self.product.helper))
            config.write_text("{}")
            with self.assertRaises(ValueError):
                release.prepare(generate=False)


if __name__ == "__main__":
    unittest.main()
