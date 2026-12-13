"""Exercise release grant validation and cleanup with disposable inputs."""
import hashlib
import json
import os
from pathlib import Path
import select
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
    def exchange(self, token, *, frame=None, pin=None, early=False, keep_open=False, valid=False, fail_sign=False):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            scripts = root / "scripts"
            scripts.mkdir()
            helper = "forit-package-dictionary-capability.py"
            source = (SCRIPTS / helper).read_text()
            if keep_open:
                source = source.replace("DEADLINE_SECONDS = 90", "DEADLINE_SECONDS = 0.2")
            (scripts / helper).write_text(source)
            collector = "forit-release-evidence.py"
            (scripts / collector).write_bytes((SCRIPTS / collector).read_bytes())
            # Exercise the real entry up to the first host command. Both child
            # stages are synthetic and cannot invoke the Apple release core.
            adapter = "forit-mini-release.sh"
            entry, marker, _ = (SCRIPTS / adapter).read_text().partition("REPO_ROOT=")
            self.assertTrue(marker)
            (scripts / adapter).write_text(entry + 'exec /usr/bin/python3 -I scripts/stage.py\n')
            (scripts / "stage.py").write_text("""
import hashlib, os, plistlib
from pathlib import Path
assert not any(x.startswith("FORIT_DICTATE_CAPABILITY_") for x in os.environ)
for fd in map(int, os.environ["TEST_FDS"].split(",")):
    try:
        os.fstat(fd)
    except OSError:
        continue
    raise AssertionError("inherited descriptor")
resources = Path(os.environ["FORIT_DICTATE_RELEASE_WORK"]) / "image/ForIT Dictate.app/Contents/Resources"
if os.environ["FORIT_DICTATE_RELEASE_PHASE"] == "prepare":
    if os.environ["TEST_EARLY"] == "1":
        raise SystemExit(7)
    resources.mkdir(parents=True)
    (Path(os.environ["FORIT_DICTATE_RELEASE_WORK"]) / "prepared").write_text("a" * 40 + "\\n1.0.0\\n")
    Path("build/forit-release").mkdir()
else:
    assert os.environ["FORIT_SOURCE_COMMIT"] == "a" * 40
    if os.environ["TEST_FAIL_SIGN"] == "1":
        raise SystemExit(23)
    value = plistlib.loads((resources / "ForITCompanyDictionaryCapability.plist").read_bytes())
    assert value.pop("schemaVersion") == 1
    assert value.pop("companyId") == "f0817001-0001-0001-0001-000000000001"
    assert hashlib.sha256(value.pop("readCapability").encode()).hexdigest() == os.environ["TEST_HASH"]
    assert not value
    Path("signed").touch()
""")
            ready, writer = os.pipe()
            reader, send = os.pipe()
            digest = hashlib.sha256(token).hexdigest()
            env = dict(PATH="/usr/bin:/bin", TEST_HASH=digest, TEST_FDS=f"{writer},{reader}",
                       TEST_FAIL_SIGN="1" if fail_sign else "0",
                       TEST_EARLY="1" if early and pin is None else "0", FORIT_DICTATE_CAPABILITY_READY_FD=str(writer),
                       FORIT_DICTATE_CAPABILITY_INPUT_FD=str(reader),
                       FORIT_DICTATE_CAPABILITY_FINGERPRINT=digest[:12] if pin is None else pin)
            with os.fdopen(ready, "rb") as signal, os.fdopen(send, "wb", buffering=0) as payload, \
                 subprocess.Popen(["/bin/bash", "scripts/" + adapter, "1860"], cwd=root,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
                                  pass_fds=(writer, reader)) as job:
                os.close(writer)
                os.close(reader)
                try:
                    expected = b"" if early else b"DICTATE-CAPABILITY-READY-1\n"
                    self.assertTrue(select.select([ready], [], [], 5)[0])
                    self.assertEqual(os.read(ready, 28), expected)
                    self.assertTrue(select.select([ready], [], [], 5)[0])
                    self.assertEqual(os.read(ready, 1), b"")
                    if not early:
                        payload.write(len(token).to_bytes(4, "big") + token if frame is None else frame)
                    if not keep_open:
                        payload.close()
                    out, err = job.communicate(timeout=5)
                finally:
                    if job.poll() is None:
                        job.kill()
                self.assertNotIn(token, out + err)
                self.assertEqual(job.returncode == 0, valid)
                self.assertEqual((root / "signed").exists(), valid)
                self.assertFalse(list((root / "build").glob(".forit-distribution.*")))
                if not valid and not early:
                    evidence = (root / "build/forit-release/release-evidence.log").read_bytes()
                    self.assertNotIn(token, evidence)
                    receipt = json.loads(evidence)
                    self.assertEqual(receipt["status"], "FAIL")
                    self.assertEqual(receipt["request"]["commit"], "a" * 40)
                    self.assertEqual(receipt["exitCode"], 23 if fail_sign else 1)

    def test_ready_after_build_and_single_delivery_without_inheritance(self):
        for token in [FIXTURE["readCapability"].encode(), b"fspk_" + b"-" * 27, b"fspk_" + b"_" * 251]:
            self.exchange(token, valid=True)

    def test_failed_build_never_signals(self):
        self.exchange(FIXTURE["readCapability"].encode(), early=True)

    def test_early_sign_failure_records_prepared_source(self):
        self.exchange(FIXTURE["readCapability"].encode(), fail_sign=True)

    def test_missing_or_malformed_fingerprint_never_signals(self):
        for pin in ["", "invalid", "A" * 12, "0" * 13]:
            self.exchange(FIXTURE["readCapability"].encode(), pin=pin, early=True)

    def test_invalid_frame_or_fingerprint_never_signs(self):
        token = FIXTURE["readCapability"].encode()
        framed = len(token).to_bytes(4, "big") + token
        for frame in [b"", b"abc", bytes(4), framed[:-1], framed + b"x", framed + framed,
                      (257).to_bytes(4, "big") + b"a" * 257]:
            self.exchange(token, frame=frame)
        for invalid in [b"wrong-prefix" * 5, b"fspk_short", token + b"\n", token + b"+", token + b"\xff"]:
            self.exchange(invalid)
        self.exchange(token, pin="0" * 12)
        self.exchange(token, keep_open=True)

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
