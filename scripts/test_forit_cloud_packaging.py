"""Exercise release grant validation and cleanup with disposable inputs."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent
RESOURCE = "ForITCompanyDictionaryCapability.plist"
FIXTURE = {
    "schemaVersion": 1, "companyId": "f0817001-0001-0001-0001-000000000001",
    "readCapability": "fspk_" + "synthetic" * 8,
}


class CloudPackagingTests(unittest.TestCase):
    def test_only_scoped_grant_shape_enters_bundle(self):
        valid = FIXTURE["readCapability"].encode()
        for token in (valid, b"wrong-prefix" * 5, b"fspk_short", b"fspk_" + b"x" * 9000, valid + b"\n"):
            with self.subTest(length=len(token)), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                result = subprocess.run([sys.executable, SCRIPTS / "forit-package-dictionary-capability.py", root],
                                        input=token, capture_output=True)
                self.assertEqual(result.returncode == 0, token == valid)
                self.assertNotIn(valid, result.stdout + result.stderr)
                target = root / RESOURCE
                self.assertEqual(target.exists(), token == valid)
                if target.exists():
                    self.assertEqual(plistlib.loads(target.read_bytes()), FIXTURE)

    def test_failed_release_removes_only_its_private_intermediates(self):
        source = (SCRIPTS / "forit-release.sh").read_text()
        cleanup = source[source.index("finish() {"):source.index("trap finish EXIT")]
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "scripts").mkdir()
            (root / "scripts/forit-release-evidence.py").write_text("import sys; sys.exit(0)")
            work = root / "private-work"
            work.mkdir(mode=0o700)
            out = root / "output"
            out.mkdir()
            for file in (work / RESOURCE, work / "app-for-notary.zip", out / "fixture.dmg", out / "fixture.dmg.sha256"):
                file.write_bytes(b"synthetic")
            keep = out / "receipt.json"
            keep.write_text(json.dumps({"test": True}))
            environment = dict(os.environ, WORK=str(work), OUT=str(out), BASENAME="fixture",
                               COMMIT="synthetic", BUILD="1", VERSION="1.0")
            result = subprocess.run(["bash", "-c", cleanup + "\ntrap finish EXIT\nexit 7"], cwd=root, env=environment)
            self.assertEqual(result.returncode, 7)
            self.assertFalse(work.exists())
            self.assertEqual(list(out.iterdir()), [keep])


if __name__ == "__main__":
    unittest.main()
