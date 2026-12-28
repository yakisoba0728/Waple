"""The packaging gate must reject a hung, crashing, unresponsive or incomplete app."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest import TestCase, mock

from scripts.dev.package_smoke import check_app


class PackageSmokeTests(TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.test_root = Path(temporary.name)
        self.app = self.test_root / "packaged binary"

    def run_program(self, source: str, timeout: float = 5) -> None:
        self.app.write_text(f"#!{sys.executable}\n" + """
import os, sys, time
token = os.environ['WAPLE_PACKAGE_SMOKE_TOKEN']
language = os.environ['WAPLE_PACKAGE_SMOKE_LANGUAGE']
assert sys.argv[1:] == ['--waple-package-smoke', '-AppleLanguages', '(en)']
assert 'WAPLE_SMOKE' not in os.environ and 'WAPLE_REAL_PKGS' not in os.environ
assert os.getcwd() == os.environ['HOME'] == os.environ['CFFIXED_USER_HOME']
assert os.path.realpath(os.environ['TMPDIR']).startswith(os.getcwd() + os.sep)
def ready(): print('WAPLE_READY', token, language)
def stopped(): print('WAPLE_TERMINATED', token)
""" + source)
        self.app.chmod(0o700)
        with mock.patch.dict(os.environ, WAPLE_SMOKE="1", WAPLE_REAL_PKGS="/private"):
            check_app(self.app, "en", timeout=timeout)

    def test_isolated_home_and_ordered_handshake(self):
        self.run_program("ready(); stopped()")

    def test_wrong_token_missing_termination_and_crash_all_fail(self):
        for code in ("pass", "ready()", "stopped(); ready()", "ready(); stopped(); sys.exit(1)",
                     "token = 'stale'; ready(); stopped()"):
            with self.subTest(code=code), self.assertRaises(RuntimeError):
                self.run_program(code)

    def test_a_live_but_unresponsive_app_times_out(self):
        with self.assertRaises(subprocess.TimeoutExpired):
            self.run_program("ready(); time.sleep(10)", timeout=0.5)


    def test_packaged_notices_and_every_asset_must_match_their_manifest(self):
        from scripts.dev.package_smoke import check_resources

        resources = self.test_root / "Contents/Resources"
        docs = resources / "spec/assets"
        fonts = resources / "WEAssets/fonts"
        docs.mkdir(parents=True)
        fonts.mkdir(parents=True)
        for name in ("LICENSE", "NOTICE"):
            (resources / name).write_text(name)
        sample = fonts / "sample.txt"
        sample.write_bytes(b"abc")
        manifest = {"weVersion": "fixture", "entries": [
            {"id": "assets.fileHashes", "value": {"fonts/sample.txt": hashlib.sha256(b"abc").hexdigest()[:16]}}]}
        inventory = {"weVersion": "fixture", "entries": [
            {"id": "assets.fileCount", "value": 1}, {"id": "assets.totalBytes", "value": 3}]}
        (docs / "manifest.json").write_text(json.dumps(manifest))
        (docs / "inventory.json").write_text(json.dumps(inventory))
        check_resources(resources)
        for file in [resources / "NOTICE", resources / "LICENSE", docs / "manifest.json", docs / "inventory.json", sample]:
            original = file.read_bytes()
            file.unlink()
            with self.subTest(missing=file.name), self.assertRaises(RuntimeError):
                check_resources(resources)
            file.write_bytes(original)
        sample.write_bytes(b"xyz")
        with self.assertRaises(RuntimeError):
            check_resources(resources)
        sample.write_bytes(b"abc")
        extra = fonts / "unlisted"
        extra.write_bytes(b"")
        with self.assertRaises(RuntimeError):
            check_resources(resources)
        extra.unlink()
        inventory["entries"][1]["value"] = 4
        (docs / "inventory.json").write_text(json.dumps(inventory))
        with self.assertRaises(RuntimeError):
            check_resources(resources)
