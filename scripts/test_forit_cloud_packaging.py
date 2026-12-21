"""Exercise the two release phases, grant validation and cleanup with disposable inputs.

A release is two launcher calls of the adapter in one checkout. Prepare builds without
signing custody; deliver takes the keychain and the private input and never compiles.
Both stages below are synthetic and cannot invoke the Apple release core.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import select
import stat
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent
RESOURCE = "ForITCompanyDictionaryCapability.plist"
FIXTURE = {
    "schemaVersion": 1, "companyId": "f0817001-0001-0001-0001-000000000001",
    "readCapability": "fspk_" + "synthetic" * 8,
}
TOKEN = FIXTURE["readCapability"].encode()
SIGNAL = b"DICTATE-CAPABILITY-READY-1\n"
PRIVATE_INPUT = ["FORIT_DICTATE_CAPABILITY_READY_FD", "FORIT_DICTATE_CAPABILITY_INPUT_FD",
                 "FORIT_DICTATE_CAPABILITY_FINGERPRINT"]
ADAPTER = "forit-mini-release.sh"
HELPER = "forit-package-dictionary-capability.py"
BINDINGS = ["FORIT_DICTATE_RELEASE_JOB_ID", "FORIT_DICTATE_PACKAGING_COMMIT", "FORIT_DICTATE_INPUT_SHA256"]
APP = "ForIT Dictate.app"
# The stub build and the stub sign stage. Each call appends its phase to "phases".
STAGE = """
import hashlib, os, plistlib
from pathlib import Path
assert not any(x.startswith("FORIT_DICTATE_CAPABILITY_") for x in os.environ)
for fd in map(int, filter(None, os.environ["TEST_FDS"].split(","))):
    try:
        os.fstat(fd)
    except OSError:
        continue
    raise AssertionError("inherited descriptor")
phase = os.environ["FORIT_DICTATE_RELEASE_PHASE"]
with open("phases", "a") as log:
    log.write(phase + "\\n")
work = Path(os.environ["FORIT_DICTATE_RELEASE_WORK"])
resources = work / "image/ForIT Dictate.app/Contents/Resources"
if phase == "prepare":
    assert "FORIT_CODESIGN_KEYCHAIN" not in os.environ and "NOTARY_KEY" not in os.environ
    if os.environ["TEST_EARLY"] == "1":
        raise SystemExit(7)
    Path("build").mkdir(exist_ok=True)
    work.parent.mkdir(mode=0o700)
    work.mkdir(mode=0o700)
    resources.mkdir(parents=True)
    contents = resources.parent
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": os.environ.get("TEST_BUNDLE", "io.forit.dictate"),
        "CFBundleVersion": os.environ.get("TEST_BUILD", "1860"), "CFBundleShortVersionString": "1.0.0"}))
    (contents / "MacOS").mkdir()
    (contents / "MacOS/ForIT Dictate").write_bytes(b"synthetic executable")
    os.chmod(contents / "MacOS/ForIT Dictate", 0o755)
    os.symlink("MacOS", contents / "Current")
    (work / "prepared").write_text(os.environ["TEST_PREPARED"])
    Path("build/forit-release").mkdir()
else:
    assert phase == "sign"
    assert os.environ["FORIT_SOURCE_COMMIT"] == os.environ["TEST_HEAD"]
    assert os.environ["FORIT_CODESIGN_KEYCHAIN"] == os.environ["TEST_KEYCHAIN"]
    # The launcher's bindings reach the sign stage unchanged, for the release evidence.
    assert os.environ["FORIT_DICTATE_INPUT_SHA256"] == os.environ["TEST_DIGEST"]
    assert os.environ["FORIT_DICTATE_RELEASE_JOB_ID"] == "apple-for-Dictate-" + os.environ["TEST_HEAD"][:12] + "-0123456789ab"
    assert os.environ["FORIT_DICTATE_PACKAGING_COMMIT"] == "c" * 40
    if os.environ["TEST_FAIL_SIGN"] == "1":
        raise SystemExit(23)
    value = plistlib.loads((resources / "ForITCompanyDictionaryCapability.plist").read_bytes())
    assert value.pop("schemaVersion") == 1
    assert value.pop("companyId") == "f0817001-0001-0001-0001-000000000001"
    assert hashlib.sha256(value.pop("readCapability").encode()).hexdigest() == os.environ["TEST_HASH"]
    assert not value
    Path("signed").touch()
"""


def git(root, *arguments):
    environment = {"PATH": "/usr/bin:/bin", "HOME": str(root), "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["/usr/bin/git", "-C", str(root), "-c", "user.name=Synthetic",
                           "-c", "user.email=synthetic@example.invalid", *arguments],
                          env=environment, check=True, capture_output=True, text=True).stdout.strip()


def commit(root):
    git(root, "commit", "-q", "--allow-empty", "-m", "synthetic")
    return git(root, "rev-parse", "HEAD")


def image_digest(image):
    """What the launcher computes after prepare. Written here independently of the product code."""
    rows = []

    def visit(folder, prefix):
        for name in os.listdir(folder):
            path = os.path.join(folder, name)
            info = os.lstat(path)
            mode = stat.S_IMODE(info.st_mode)
            if stat.S_ISLNK(info.st_mode):
                rows.append([prefix + name, "link", mode, os.readlink(path)])
            elif stat.S_ISDIR(info.st_mode):
                rows.append([prefix + name, "dir", mode, ""])
                visit(path, prefix + name + "/")
            elif stat.S_ISREG(info.st_mode):
                rows.append([prefix + name, "file", mode, hashlib.sha256(Path(path).read_bytes()).hexdigest()])
            else:
                rows.append([prefix + name, "other", mode, ""])

    if not os.path.isdir(image) or os.path.islink(image):
        return "0" * 64
    visit(str(image), "")
    rows.sort()
    return hashlib.sha256(json.dumps(rows, ensure_ascii=True, separators=(",", ":")).encode("ascii")).hexdigest()


def supervisor():
    spec = importlib.util.spec_from_file_location("forit_package_dictionary_capability", SCRIPTS / HELPER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def release_core(start, end):
    source = (SCRIPTS / "forit-release.sh").read_text()
    begin = source.index(start)
    return source[begin:source.index(end, begin)]


def shell(body, root, **environment):
    prelude = "set -euo pipefail\nfail() { printf '%s\\n' \"$*\" >&2; exit 1; }\n"
    return subprocess.run(["/bin/bash", "-c", prelude + body], cwd=root, capture_output=True, text=True,
                          env=dict(PATH="/usr/bin:/bin", **environment))


class Harness(unittest.TestCase):
    """A disposable checkout with the real supervisor, the real entry and a stub build and sign stage."""

    def checkout(self, keep_open=False):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name).resolve()
        scripts = root / "scripts"
        scripts.mkdir()
        source = (SCRIPTS / HELPER).read_text()
        if keep_open:
            source = source.replace("DEADLINE_SECONDS = 90", "DEADLINE_SECONDS = 0.2")
        (scripts / HELPER).write_text(source)
        # The launcher's active gate run, with its lane marker.
        (root / "gate").mkdir()
        (root / "gate/lane").write_text("synthetic\n")
        collector = "forit-release-evidence.py"
        (scripts / collector).write_bytes((SCRIPTS / collector).read_bytes())
        # The collector reads the expected test count from the source manifest, as in a real checkout.
        manifest = Path("forit/integration-tests/sources.json")
        (root / manifest.parent).mkdir(parents=True)
        (root / manifest).write_bytes((SCRIPTS.parent / manifest).read_bytes())
        # Exercise the real entry up to the first host command.
        entry, marker, _ = (SCRIPTS / ADAPTER).read_text().partition("REPO_ROOT=")
        self.assertTrue(marker)
        (scripts / ADAPTER).write_text(entry + 'exec /usr/bin/python3 -I scripts/stage.py\n')
        (scripts / "stage.py").write_text(STAGE)
        git(root, "init", "-q")
        return root, commit(root)

    def work(self, root, name="job-1"):
        return root / "build" / (".forit-distribution." + name) / "payload"

    def staged(self, root):
        return sorted(path.name for path in (root / "build").glob(".forit-distribution.*"))

    def phases(self, root):
        log = root / "phases"
        return log.read_text().split() if log.exists() else []

    def image(self, root, name="job-1"):
        return self.work(root, name) / "image"

    def bound(self, root, head, name="job-1", digest=None):
        """The launcher's gate and its three bindings for the app prepare left under this name."""
        return {"FORIT_GATE_RUN": str(root / "gate"),
                "FORIT_DICTATE_RELEASE_JOB_ID": "apple-for-Dictate-" + head[:12] + "-0123456789ab",
                "FORIT_DICTATE_PACKAGING_COMMIT": "c" * 40,
                "FORIT_DICTATE_INPUT_SHA256": digest or image_digest(self.image(root, name))}

    def snapshot(self, root):
        if not (root / "build").exists():
            return None
        seen = []
        for folder, folders, files in os.walk(root / "build"):
            for path in (Path(folder) / name for name in folders + files):
                seen.append((str(path.relative_to(root)), path.lstat().st_mode,
                             os.readlink(path) if path.is_symlink() else path.read_bytes() if path.is_file() else b""))
        return sorted(seen)

    def verify(self, root, head, *, name="job-1", build="1860", digest=None, change=None, arguments=None):
        """The launcher's call between the phases. It never changes anything, whatever it answers."""
        environment = dict(PATH="/usr/bin:/bin", FORIT_DICTATE_RELEASE_WORK=str(self.work(root, name)),
                           FORIT_SOURCE_COMMIT=head, **self.bound(root, head, name, digest))
        for key, value in (change or {}).items():
            if value is None:
                environment.pop(key)
            else:
                environment[key] = value
        before = self.snapshot(root)
        result = subprocess.run(["/usr/bin/python3", "-I", "-B", "scripts/" + HELPER,
                                 *(["--verify-prepared", build] if arguments is None else arguments)],
                                cwd=root, env=environment, capture_output=True, text=True, timeout=10)
        self.assertEqual(self.snapshot(root), before)
        self.assertFalse((root / "signed").exists())
        return result

    def prepare(self, root, head, *, name="job-1", early=False, prepared=None, change=None):
        environment = dict(PATH="/usr/bin:/bin", TEST_FDS="", TEST_EARLY="1" if early else "0",
                           TEST_PREPARED=head + "\n1.0.0\n" if prepared is None else prepared,
                           FORIT_DICTATE_RELEASE_PHASE="prepare",
                           FORIT_DICTATE_RELEASE_WORK=str(self.work(root, name)), FORIT_SOURCE_COMMIT=head)
        environment.update(change or {})
        return subprocess.run(["/bin/bash", "scripts/" + ADAPTER, "1860"], cwd=root, env=environment,
                              capture_output=True, text=True, timeout=10)

    def deliver(self, root, head, token=TOKEN, *, name="job-1", frame=None, pin=None, refused=False,
                keep_open=False, fail_sign=False, change=None, proof=None):
        """Run the deliver call. Returns its exit code and output; asserts when it signals."""
        ready, writer = os.pipe()
        reader, send = os.pipe()
        digest = hashlib.sha256(token).hexdigest()
        bound = self.bound(root, head, name, proof)
        keychain = str(root / "synthetic.keychain")
        environment = dict(PATH="/usr/bin:/bin", TEST_HASH=digest, TEST_HEAD=head, TEST_FDS=f"{writer},{reader}",
                           TEST_FAIL_SIGN="1" if fail_sign else "0", TEST_KEYCHAIN=keychain,
                           FORIT_DICTATE_RELEASE_PHASE="deliver",
                           FORIT_DICTATE_RELEASE_WORK=str(self.work(root, name)),
                           FORIT_SOURCE_COMMIT=head, FORIT_CODESIGN_KEYCHAIN=keychain,
                           FORIT_DICTATE_CAPABILITY_READY_FD=str(writer),
                           FORIT_DICTATE_CAPABILITY_INPUT_FD=str(reader),
                           FORIT_DICTATE_CAPABILITY_FINGERPRINT=digest[:12] if pin is None else pin,
                           TEST_DIGEST=bound["FORIT_DICTATE_INPUT_SHA256"], **bound)
        for key, value in (change or {}).items():
            if value is None:
                environment.pop(key)
            else:
                environment[key] = value
        with os.fdopen(ready, "rb") as signal, os.fdopen(send, "wb", buffering=0) as payload, \
             subprocess.Popen(["/bin/bash", "scripts/" + ADAPTER, "1860"], cwd=root,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=environment,
                              pass_fds=(writer, reader)) as job:
            os.close(writer)
            os.close(reader)
            try:
                # The grant is requested only after every check of the prepared app passed.
                self.assertTrue(select.select([ready], [], [], 5)[0])
                self.assertEqual(os.read(ready, 28), b"" if refused else SIGNAL)
                self.assertTrue(select.select([ready], [], [], 5)[0])
                self.assertEqual(os.read(ready, 1), b"")
                if not refused:
                    payload.write(len(token).to_bytes(4, "big") + token if frame is None else frame)
                if not keep_open:
                    payload.close()
                out, err = job.communicate(timeout=5)
            finally:
                if job.poll() is None:
                    job.kill()
        self.assertNotIn(token, out + err)
        return job.returncode, out, err

    def exchange(self, token=TOKEN, *, valid=False, refused=False, early=False, spoil=None, kept=(),
                 keep_open=False, fail_sign=False, built=None, **options):
        root, head = self.checkout(keep_open)
        prepared = self.prepare(root, head, early=early, change=built)
        self.assertEqual(prepared.returncode, 7 if early else 0, prepared.stderr)
        # The launcher hashes the prepared app here, before anything else can touch it.
        proof = image_digest(self.image(root))
        if spoil:
            moved = spoil(root, head)
            head = moved if isinstance(moved, str) else head
        code, _, _ = self.deliver(root, head, token, refused=refused or early, keep_open=keep_open,
                                  fail_sign=fail_sign, proof=proof, **options)
        self.assertEqual(code == 0, valid)
        self.assertEqual((root / "signed").exists(), valid)
        # Deliver never compiles: the build ran once, in the call that had no keychain.
        attempted = valid or fail_sign
        self.assertEqual(self.phases(root), ["prepare"] + (["sign"] if attempted else []))
        # Every exit of deliver removes the staging directory it was given.
        self.assertEqual(self.staged(root) if (root / "build").exists() else [], list(kept))
        if not valid and not refused and not early:
            evidence = (root / "build/forit-release/release-evidence.log").read_bytes()
            self.assertNotIn(token, evidence)
            receipt = json.loads(evidence)
            self.assertEqual(receipt["status"], "FAIL")
            self.assertEqual(receipt["request"]["commit"], head)
            self.assertEqual(receipt["exitCode"], 23 if fail_sign else 1)
            # A failure after the prepared app was verified knows all four bindings.
            self.assertEqual({name: receipt[name] for name in ("jobID", "productCommit", "packagingCommit",
                                                               "inputSHA256")},
                             {"jobID": "apple-for-Dictate-" + head[:12] + "-0123456789ab", "productCommit": head,
                              "packagingCommit": "c" * 40, "inputSHA256": proof})
        return root


class TwoPhaseReleaseTests(Harness):

    def test_prepare_then_deliver_signs_the_prepared_app_without_inheritance(self):
        for token in [TOKEN, b"fspk_" + b"-" * 27, b"fspk_" + b"_" * 251]:
            self.exchange(token, valid=True)

    def test_prepare_leaves_a_private_staging_directory_for_the_deliver_call(self):
        root, head = self.checkout()
        self.assertEqual(self.prepare(root, head).returncode, 0)
        work = self.work(root)
        for directory in (work.parent, work):
            self.assertEqual(stat.S_IMODE(directory.lstat().st_mode), 0o700)
        self.assertEqual((work / "prepared").read_text(), head + "\n1.0.0\n")
        self.assertEqual(self.phases(root), ["prepare"])
        self.assertFalse((root / "signed").exists())

    def test_failed_prepare_never_signals(self):
        self.exchange(early=True)

    def test_deliver_without_a_prepare_call_refuses_and_builds_nothing(self):
        root, head = self.checkout()
        code, _, _ = self.deliver(root, head, refused=True)
        self.assertNotEqual(code, 0)
        self.assertEqual(self.phases(root), [])
        self.assertFalse((root / "build").exists())
        self.assertFalse((root / "signed").exists())

    def test_early_sign_failure_records_prepared_source(self):
        self.exchange(fail_sign=True)

    def test_missing_or_malformed_fingerprint_never_signals(self):
        for pin in ["", "invalid", "A" * 12, "0" * 13]:
            self.exchange(pin=pin, refused=True)
        self.exchange(refused=True, change={PRIVATE_INPUT[2]: None})

    def test_missing_descriptor_or_keychain_never_signals(self):
        for name in PRIVATE_INPUT[:2]:
            for value in [None, "", "0", "2", "x"]:
                with self.subTest(name=name, value=value):
                    self.exchange(refused=True, change={name: value})
        for value in [None, ""]:
            with self.subTest(keychain=value):
                self.exchange(refused=True, change={"FORIT_CODESIGN_KEYCHAIN": value})

    def test_deliver_refuses_staging_that_is_not_the_private_directory_prepare_made(self):
        def mode(path, value):
            return lambda root, head: os.chmod(self.work(root).parent / path, value)

        def linked_staging(root, head):
            staging = self.work(root).parent
            staging.rename(root / "elsewhere")
            staging.symlink_to(root / "elsewhere")

        def linked_payload(root, head):
            work = self.work(root)
            work.rename(work.parent / "real")
            work.symlink_to(work.parent / "real")

        def no_payload(root, head):
            self.work(root).rename(root / "moved")

        for spoil in [mode(".", 0o755), mode(".", 0o750), mode(".", 0o770), mode("payload", 0o755),
                      mode("payload", 0o711), linked_staging, linked_payload, no_payload]:
            root = self.exchange(refused=True, spoil=spoil)
            if spoil is linked_staging:
                # Only the link is removed; nothing outside the staging name is touched.
                self.assertTrue((root / "elsewhere/payload/prepared").is_file())

    def test_deliver_refuses_an_app_prepared_from_another_commit(self):
        def prepared(text):
            return lambda root, head: (self.work(root) / "prepared").write_text(text)

        def moved_head(root, head):
            return commit(root)

        def missing(root, head):
            (self.work(root) / "prepared").unlink()

        for spoil in [prepared("a" * 40 + "\n1.0.0\n"), prepared("\n1.0.0\n"), prepared("1.0.0\n"),
                      prepared("a" * 40 + "\n1.0.0\nextra\n"), prepared("A" * 40 + "\n1.0.0\n"),
                      missing, moved_head]:
            self.exchange(refused=True, spoil=spoil)
        # The launcher admitted another commit than the one prepared and checked out.
        for admitted in ["a" * 40, "", None]:
            self.exchange(refused=True, change={"FORIT_SOURCE_COMMIT": admitted})
        self.exchange(refused=True, change={"FORIT_SOURCE_COMMIT": "a" * 40,
                                            BINDINGS[0]: "apple-for-Dictate-" + "a" * 12 + "-0123456789ab"})

    def test_checkout_moved_after_prepare_is_refused_even_when_the_launcher_names_the_old_commit(self):
        root, head = self.checkout()
        self.assertEqual(self.prepare(root, head).returncode, 0)
        commit(root)
        code, _, _ = self.deliver(root, head, refused=True)
        self.assertNotEqual(code, 0)
        self.assertEqual(self.phases(root), ["prepare"])
        self.assertEqual(self.staged(root), [])

    def test_deliver_takes_only_a_staging_name_inside_this_checkout(self):
        root, head = self.checkout()
        self.assertEqual(self.prepare(root, head).returncode, 0)
        outside = root.parent / (root.name + "-outside")
        for work in [str(self.work(root).parent), str(self.work(root)) + "/", str(root / "build/.forit-distribution.a.b/payload"),
                     str(root / "build/.forit-distribution./payload"), str(root / "build/other/payload"),
                     str(outside / "build/.forit-distribution.job-1/payload"), "build/.forit-distribution.job-1/payload",
                     str(root / "build/.forit-distribution.job-1/../.forit-distribution.job-1/payload"), "", None]:
            with self.subTest(work=work):
                code, _, _ = self.deliver(root, head, refused=True, change={"FORIT_DICTATE_RELEASE_WORK": work})
                self.assertNotEqual(code, 0)
                self.assertFalse((root / "signed").exists())
        # Another job's name is not this job's staging: it refuses and the launcher removes the real one.
        code, _, _ = self.deliver(root, head, name="job-2", refused=True)
        self.assertNotEqual(code, 0)
        self.assertEqual(self.phases(root), ["prepare"])

    def test_former_single_call_with_private_input_and_no_phase_refuses(self):
        root, head = self.checkout()
        for phase in [None, "", "sign", "prepare"]:
            with self.subTest(phase=phase):
                change = {"FORIT_DICTATE_RELEASE_PHASE": phase}
                if phase == "prepare":
                    change["FORIT_CODESIGN_KEYCHAIN"] = None
                code, out, err = self.deliver(root, head, refused=True, change=change)
                self.assertEqual(code, 64)
                self.assertEqual(out, b"")
                self.assertIn(b"private input is accepted only in the deliver phase", err)
                self.assertEqual(self.phases(root), [])
                self.assertFalse((root / "build").exists())

    def test_prepare_refuses_visible_signing_custody_or_private_input(self):
        root, head = self.checkout()
        for name, message in [("FORIT_CODESIGN_KEYCHAIN", "refuses a visible signing keychain or notary key"),
                              ("NOTARY_KEY", "refuses a visible signing keychain or notary key"),
                              (BINDINGS[2], "the prepare phase refuses FORIT_DICTATE_INPUT_SHA256"),
                              *((name, "private input is accepted only in the deliver phase") for name in PRIVATE_INPUT)]:
            for value in ["/synthetic/value", ""]:
                with self.subTest(name=name, value=value):
                    result = self.prepare(root, head, change={name: value})
                    self.assertEqual(result.returncode, 64)
                    self.assertEqual(result.stdout, "")
                    self.assertIn(message, result.stderr)
                    self.assertEqual(self.phases(root), [])
                    self.assertFalse((root / "build").exists())

    def test_invalid_frame_or_fingerprint_never_signs(self):
        framed = len(TOKEN).to_bytes(4, "big") + TOKEN
        for frame in [b"", b"abc", bytes(4), framed[:-1], framed + b"x", framed + framed,
                      (257).to_bytes(4, "big") + b"a" * 257]:
            self.exchange(frame=frame)
        for invalid in [b"wrong-prefix" * 5, b"fspk_short", TOKEN + b"\n", TOKEN + b"+", TOKEN + b"\xff"]:
            self.exchange(invalid)
        self.exchange(pin="0" * 12)
        self.exchange(keep_open=True)


class TreeDigestTests(unittest.TestCase):
    """The digest both sides compute over the prepared image."""
    EMPTY = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.image = Path(folder.name).resolve() / "image"
        self.code = supervisor()

    def fixture(self):
        contents = self.image / APP / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Resources").mkdir()
        files = {"Info.plist": (b"synthetic plist\n", 0o644), "MacOS/ForIT Dictate": (b"\x00\x01binary", 0o755),
                 "Resources/Gr\u00f6\u00dfe \U0001f642.txt": ("n\u00e9\n".encode("utf-8"), 0o600),
                 "Resources/\uff5e": (b"", 0o644), "Resources/\U0001f642": (b"", 0o644)}
        for name, (data, mode) in files.items():
            (contents / name).write_bytes(data)
            (contents / name).chmod(mode)
        # Sorts between "Contents" and "Contents/...": a walk in directory order would misplace it.
        (self.image / APP / "Contents-x").write_bytes(b"")
        (self.image / APP / "Contents-x").chmod(0o644)
        os.symlink("MacOS", contents / "Current")
        for folder, mode in ((self.image / APP, 0o755), (contents, 0o755), (contents / "MacOS", 0o755),
                             (contents / "Resources", 0o700)):
            folder.chmod(mode)
        return contents

    def digest(self):
        return self.code.tree_digest(self.code.tree_rows(str(self.image)))

    def test_digest_of_a_fixture_tree_equals_the_value_written_out_by_hand(self):
        contents = self.fixture()
        # A link's own permission bits differ by system: 0777 on Linux, 0755 on macOS by default.
        link = stat.S_IMODE(os.lstat(contents / "Current").st_mode)
        # The exact bytes that are hashed: no spaces, no newline, non-ASCII as JSON escapes,
        # the image root left out, the app directory first, paths in code point order.
        by_hand = (
            '['
            '["ForIT Dictate.app","dir",493,""],'
            '["ForIT Dictate.app/Contents","dir",493,""],'
            '["ForIT Dictate.app/Contents-x","file",420,"' + self.EMPTY + '"],'
            '["ForIT Dictate.app/Contents/Current","link",' + str(link) + ',"MacOS"],'
            '["ForIT Dictate.app/Contents/Info.plist","file",420,'
            '"cee40473dccaca6eeae63db19aff77ace9e09c2f291d9d18a74a37a467342e72"],'
            '["ForIT Dictate.app/Contents/MacOS","dir",493,""],'
            '["ForIT Dictate.app/Contents/MacOS/ForIT Dictate","file",493,'
            '"f8c1ccc7df7243da4740c5b7875f88b70e3f935d99c7b37a5f7239d152d994e6"],'
            '["ForIT Dictate.app/Contents/Resources","dir",448,""],'
            r'["ForIT Dictate.app/Contents/Resources/Gr\u00f6\u00dfe \ud83d\ude42.txt","file",384,'
            '"9f8aa52f24100ff479a39365dc8e7f691f435006b610381220ee69b2745d2b67"],'
            r'["ForIT Dictate.app/Contents/Resources/\uff5e","file",420,"' + self.EMPTY + '"],'
            r'["ForIT Dictate.app/Contents/Resources/\ud83d\ude42","file",420,"' + self.EMPTY + '"]'
            ']')
        rows = self.code.tree_rows(str(self.image))
        self.assertEqual(json.dumps(rows, ensure_ascii=True, separators=(",", ":")), by_hand)
        self.assertEqual(self.digest(), hashlib.sha256(by_hand.encode("ascii")).hexdigest())
        known = {0o777: "f39c786078dfdc5a54a150417fbcb225a4748b6a9c14556c0269fe2b82a8e15e",
                 0o755: "6f1133cc03a14792b20caa5a2b96aee5eea658a85881f651c00f1ba6659b56da"}
        self.assertIn(link, known)
        self.assertEqual(self.digest(), known[link])
        self.assertEqual(image_digest(self.image), known[link])
        # U+FF5E sorts before U+1F642 by code point; by UTF-16 unit it would be the other way round.
        self.assertEqual([row[0].rsplit("/", 1)[1] for row in rows[-2:]], ["\uff5e", "\U0001f642"])

    def test_every_field_of_every_row_moves_the_digest(self):
        contents = self.fixture()
        seen = {self.digest()}

        def changed():
            value = self.digest()
            self.assertNotIn(value, seen)
            seen.add(value)

        (contents / "Info.plist").write_bytes(b"synthetic plist\n ")
        changed()
        (contents / "Info.plist").chmod(0o600)
        changed()
        (contents / "Resources").chmod(0o755)
        changed()
        (contents / "Current").unlink()
        os.symlink("Resources", contents / "Current")
        changed()
        (contents / "Resources/.DS_Store").write_bytes(b"")
        changed()
        (contents / "Resources/.DS_Store").rename(contents / "Resources/.ds_store")
        changed()
        (contents / "MacOS/ForIT Dictate").unlink()
        changed()
        (contents / "MacOS").rmdir()
        changed()
        (contents / "MacOS").write_bytes(b"")
        changed()
        # Times are not in the digest.
        os.utime(contents / "Info.plist", (1, 1))
        self.assertIn(self.digest(), seen)

    def test_no_link_is_followed(self):
        contents = self.fixture()
        outside = self.image.parent / "outside"
        outside.mkdir()
        (outside / "secret").write_bytes(b"first")
        os.symlink(str(outside), contents / "Frameworks")
        os.symlink(str(outside / "secret"), contents / "Resources/linked")
        os.symlink("absent", contents / "Resources/dangling")
        rows = {row[0]: row for row in self.code.tree_rows(str(self.image))}
        self.assertEqual(rows[APP + "/Contents/Frameworks"][1::2], ["link", str(outside)])
        self.assertEqual(rows[APP + "/Contents/Resources/linked"][1::2], ["link", str(outside / "secret")])
        self.assertEqual(rows[APP + "/Contents/Resources/dangling"][1::2], ["link", "absent"])
        self.assertFalse([path for path in rows if "secret" in path.rsplit("/", 1)[-1]])
        before = self.digest()
        (outside / "secret").write_bytes(b"second")
        (outside / "more").write_bytes(b"")
        self.assertEqual(self.digest(), before)

    def test_anything_but_a_file_a_directory_or_a_link_refuses(self):
        contents = self.fixture()
        os.mkfifo(contents / "Resources/pipe")
        with self.assertRaises(ValueError):
            self.code.tree_rows(str(self.image))
        (contents / "Resources/pipe").unlink()
        self.code.tree_rows(str(self.image))
        # A file that was swapped for a link after it was listed is not read through the link.
        target = contents / "Info.plist"
        info = os.lstat(target)
        (contents / "copy").write_bytes(target.read_bytes())
        target.unlink()
        os.symlink("copy", target)
        with self.assertRaises(OSError):
            list(self.code.file_bytes(str(target), info))
        with self.assertRaises(ValueError):
            list(self.code.file_bytes(str(contents / "copy"), info))

    def test_undecodable_name_is_hashed_as_the_file_system_decodes_it(self):
        contents = self.fixture()
        try:
            with open(os.fsencode(str(contents / "Resources")) + b"/\xff.bin", "wb"):
                pass
        except OSError:
            self.skipTest("this file system accepts only valid UTF-8 names")
        rows = self.code.tree_rows(str(self.image))
        text = json.dumps(rows, ensure_ascii=True, separators=(",", ":"))
        self.assertIn(r'"ForIT Dictate.app/Contents/Resources/\udcff.bin","file"', text)
        self.assertEqual(self.digest(), hashlib.sha256(text.encode("ascii")).hexdigest())
        self.assertEqual(self.digest(), image_digest(self.image))


class PreparedProofTests(Harness):
    """The launcher's check of the prepared app between the phases, and deliver's repeat of it."""
    MESSAGE = "The prepared Dictate app does not match this release job.\n"

    def ready(self, **built):
        root, head = self.checkout()
        result = self.prepare(root, head, change=built or None)
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, head

    def refused(self, result):
        # Nothing on standard output, one line on standard error, a non-zero exit.
        self.assertEqual((result.returncode, result.stdout, result.stderr), (1, "", self.MESSAGE))

    def accepted(self, result, root, head):
        self.assertEqual((result.returncode, result.stderr), (0, ""), result.stdout)
        self.assertEqual(result.stdout.count("\n"), 1)
        bound = self.bound(root, head)
        self.assertEqual(list(json.loads(result.stdout).items()), [
            ("status", "READY"), ("jobID", bound[BINDINGS[0]]), ("productCommit", head),
            ("packagingCommit", bound[BINDINGS[1]]), ("inputSHA256", bound[BINDINGS[2]])])

    def contents(self, root):
        return self.image(root) / APP / "Contents"

    def test_verify_prints_only_the_ready_object_and_changes_nothing(self):
        root, head = self.ready()
        self.accepted(self.verify(root, head), root, head)
        # It can be asked again: nothing was consumed, signed or removed.
        self.accepted(self.verify(root, head), root, head)
        self.assertEqual(self.phases(root), ["prepare"])
        self.assertEqual(self.staged(root), [".forit-distribution.job-1"])
        self.assertEqual(os.listdir(self.image(root)), [APP])

    def test_verify_then_deliver_on_a_stub_build(self):
        root, head = self.ready()
        proof = image_digest(self.image(root))
        ready = self.verify(root, head, digest=proof)
        self.accepted(ready, root, head)
        self.assertEqual(json.loads(ready.stdout)["inputSHA256"], proof)
        code, out, _ = self.deliver(root, head, proof=proof)
        self.assertEqual((code, out), (0, b""))
        self.assertTrue((root / "signed").exists())
        self.assertEqual(self.phases(root), ["prepare", "sign"])
        self.assertEqual(self.staged(root), [])
        (root / "signed").unlink()
        # Nothing prepared is left to verify or to deliver a second time.
        self.refused(self.verify(root, head, digest=proof))
        code, _, _ = self.deliver(root, head, proof=proof, refused=True)
        self.assertNotEqual(code, 0)
        self.assertEqual(self.phases(root), ["prepare", "sign"])

    def test_verify_refuses_where_a_phase_custody_or_private_input_is_visible(self):
        root, head = self.ready()
        seen = [("FORIT_DICTATE_RELEASE_PHASE", value) for value in ("prepare", "deliver", "sign", "")]
        seen += [(name, value) for name in ["FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY", *PRIVATE_INPUT]
                 for value in ("/synthetic/value", "3", "")]
        for name, value in seen:
            with self.subTest(name=name, value=value):
                self.refused(self.verify(root, head, change={name: value}))
        self.accepted(self.verify(root, head), root, head)

    def test_verify_refuses_missing_or_malformed_bindings(self):
        root, head = self.ready()
        bound = self.bound(root, head)
        job, digest = bound[BINDINGS[0]], bound[BINDINGS[2]]
        other = ("0" if head[0] != "0" else "1") + head[1:12]
        cases = {
            BINDINGS[0]: [None, "", job[:-1], job + "0", job.upper(), job + "\n", "x" + job, job.replace("-", "_"),
                          "apple-for-Dictate-" + other + "-0123456789ab", "apple-for-Dictate-" + head[:12],
                          "apple-for-Notes-" + head[:12] + "-0123456789ab", "apple-for-Dictate-" + head[:12] + "-0123456789AB"],
            BINDINGS[1]: [None, "", "c" * 39, "c" * 41, "C" * 40, "c" * 64, "main", "c" * 40 + "\n"],
            BINDINGS[2]: [None, "", "0" * 64, digest[:-1], digest + "0", digest.upper(), digest + "\n",
                          digest[:-1] + ("0" if digest[-1] != "0" else "1")],
            "FORIT_SOURCE_COMMIT": [None, "", head[:12], head.upper(), "a" * 40, head + "\n"],
            "FORIT_GATE_RUN": [None, "", "gate", str(root / "absent"), str(root / "scripts"), str(root / "gate/lane"),
                               str(root / "gate") + "/lane/.."],
        }
        for name, values in cases.items():
            for value in values:
                with self.subTest(name=name, value=value):
                    self.refused(self.verify(root, head, change={name: value}))
        # Another commit with a job named for it is still not the commit that was prepared.
        self.refused(self.verify(root, head, change={
            "FORIT_SOURCE_COMMIT": "a" * 40, BINDINGS[0]: "apple-for-Dictate-" + "a" * 12 + "-0123456789ab"}))
        (root / "gate/lane").unlink()
        (root / "gate/lane").mkdir()
        self.refused(self.verify(root, head))

    def test_verify_refuses_another_build_or_other_arguments(self):
        root, head = self.ready()
        for build in ["1861", "186", "0", "01860", "abc", "", "1860\n", " 1860", "-1860"]:
            with self.subTest(build=build):
                self.refused(self.verify(root, head, build=build))
        for arguments in [["--verify-prepared"], ["--verify-prepared", "1860", "1860"],
                          ["--verify-prepared", "1860", "--plan"]]:
            with self.subTest(arguments=arguments):
                self.refused(self.verify(root, head, arguments=arguments))
        # Without the option this is the deliver entry, which has no phase here and refuses too.
        for arguments in [[], ["1860"], ["1860", "--verify-prepared"], ["--verify"]]:
            with self.subTest(arguments=arguments):
                result = self.verify(root, head, arguments=arguments)
                self.assertEqual((result.returncode, result.stdout), (1, ""))
                self.assertEqual(result.stderr.count("\n"), 1)
        self.accepted(self.verify(root, head), root, head)

    def test_verify_refuses_an_image_root_that_holds_anything_but_the_app(self):
        def stray(name):
            return lambda root: (self.image(root) / name).write_bytes(b"")

        def folder(root):
            (self.image(root) / "Extra.app").mkdir()

        def applications(root):
            os.symlink("/Applications", self.image(root) / "Applications")

        def missing(root):
            (self.image(root) / APP).rename(self.work(root) / "moved.app")

        def renamed(root):
            (self.image(root) / APP).rename(self.image(root) / "ForIT Dictate 2.app")

        def linked_app(root):
            missing(root)
            os.symlink("../moved.app", self.image(root) / APP)

        def file_app(root):
            missing(root)
            (self.image(root) / APP).write_bytes(b"")

        def linked_image(root):
            self.image(root).rename(self.work(root) / "real-image")
            os.symlink("real-image", self.image(root))

        def no_image(root):
            self.image(root).rename(self.work(root) / "real-image")

        for spoil in [stray(".DS_Store"), stray("LICENSE (GPLv3).txt"), folder, applications, missing, renamed,
                      linked_app, file_app, linked_image, no_image]:
            with self.subTest(spoil=spoil.__name__):
                root, head = self.ready()
                spoil(root)
                # The digest offered is the one of the spoiled image, so only the root rule can refuse.
                self.refused(self.verify(root, head))
                self.refused(self.verify(root, head, digest=image_digest(self.work(root) / "real-image")))

    def test_verify_refuses_an_entry_that_is_not_a_file_a_directory_or_a_link(self):
        root, head = self.ready()
        os.mkfifo(self.contents(root) / "Resources/pipe")
        self.refused(self.verify(root, head))
        (self.contents(root) / "Resources/pipe").unlink()
        self.accepted(self.verify(root, head), root, head)

    def test_verify_refuses_an_app_that_changed_after_the_launcher_hashed_it(self):
        def content(root):
            (self.contents(root) / "MacOS/ForIT Dictate").write_bytes(b"synthetic executablf")

        def mode(root):
            (self.contents(root) / "MacOS/ForIT Dictate").chmod(0o700)

        def folder_mode(root):
            (self.contents(root) / "Resources").chmod(0o711)

        def added(root):
            (self.contents(root) / "Resources/ForITCompanyDictionaryCapability.plist").write_bytes(b"early")

        def removed(root):
            (self.contents(root) / "MacOS/ForIT Dictate").unlink()

        def retargeted(root):
            (self.contents(root) / "Current").unlink()
            os.symlink("Resources", self.contents(root) / "Current")

        def swapped(root):
            target = self.contents(root) / "MacOS/ForIT Dictate"
            target.rename(self.contents(root) / "MacOS/real")
            os.symlink("real", target)

        def renamed(root):
            (self.contents(root) / "MacOS/ForIT Dictate").rename(self.contents(root) / "MacOS/ForIT dictate")

        for spoil in [content, mode, folder_mode, added, removed, retargeted, swapped, renamed]:
            with self.subTest(spoil=spoil.__name__):
                root, head = self.ready()
                proof = image_digest(self.image(root))
                self.accepted(self.verify(root, head, digest=proof), root, head)
                spoil(root)
                self.refused(self.verify(root, head, digest=proof))
        # A time stamp is not part of the app.
        root, head = self.ready()
        proof = image_digest(self.image(root))
        os.utime(self.contents(root) / "Info.plist", (1, 1))
        self.accepted(self.verify(root, head, digest=proof), root, head)

    def test_verify_checks_the_bundle_identifier_version_and_build_of_the_prepared_app(self):
        def plist(**values):
            def write(root):
                value = {"CFBundleIdentifier": "io.forit.dictate", "CFBundleVersion": "1860",
                         "CFBundleShortVersionString": "1.0.0"}
                value.update(values)
                (self.contents(root) / "Info.plist").write_bytes(
                    plistlib.dumps({key: item for key, item in value.items() if item is not None}))
            return write

        def raw(data):
            return lambda root: (self.contents(root) / "Info.plist").write_bytes(data)

        def absent(root):
            (self.contents(root) / "Info.plist").unlink()

        def linked(root):
            target = self.contents(root) / "Info.plist"
            target.rename(self.contents(root) / "Real.plist")
            os.symlink("Real.plist", target)

        def folder(root):
            absent(root)
            (self.contents(root) / "Info.plist").mkdir()

        def linked_contents(root):
            self.contents(root).rename(self.image(root) / APP / "Real")
            os.symlink("Real", self.contents(root))

        refusals = [plist(CFBundleIdentifier="io.forit.other"), plist(CFBundleIdentifier=None),
                    plist(CFBundleIdentifier="io.forit.dictate "), plist(CFBundleVersion="1861"),
                    plist(CFBundleVersion="01860"), plist(CFBundleVersion=None), plist(CFBundleVersion=True),
                    plist(CFBundleVersion=1860.0), plist(CFBundleShortVersionString="1.0.1"),
                    plist(CFBundleShortVersionString=None), raw(b""), raw(b"<plist"), raw(b"bplist00"),
                    raw(plistlib.dumps(["io.forit.dictate", "1860"])), absent, linked, folder, linked_contents]
        for index, spoil in enumerate(refusals):
            with self.subTest(case=index):
                root, head = self.ready()
                spoil(root)
                # The digest offered matches the spoiled tree, so only the bundle check can refuse.
                self.refused(self.verify(root, head))
        # Either plist format is read, and a build written as an integer is the same build.
        root, head = self.ready()
        (self.contents(root) / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": "io.forit.dictate", "CFBundleVersion": 1860, "CFBundleShortVersionString": "1.0.0"},
            fmt=plistlib.FMT_BINARY))
        self.accepted(self.verify(root, head), root, head)
        # The build number is the caller's argument, not whatever the app says.
        root, head = self.ready(TEST_BUILD="1861")
        self.refused(self.verify(root, head))
        self.accepted(self.verify(root, head, build="1861"), root, head)
        root, head = self.ready(TEST_BUNDLE="io.forit.other")
        self.refused(self.verify(root, head))

    def test_verify_refuses_staging_a_marker_or_a_checkout_that_is_not_this_job(self):
        def mode(path, value):
            return lambda root, head: os.chmod(self.work(root).parent / path, value)

        def linked_staging(root, head):
            staging = self.work(root).parent
            staging.rename(root / "elsewhere")
            staging.symlink_to(root / "elsewhere")

        def marker(text):
            return lambda root, head: (self.work(root) / "prepared").write_text(text)

        def linked_marker(root, head):
            target = self.work(root) / "prepared"
            target.rename(self.work(root) / "real")
            os.symlink("real", target)

        def no_marker(root, head):
            (self.work(root) / "prepared").unlink()

        def moved_head(root, head):
            commit(root)

        for index, spoil in enumerate([mode(".", 0o755), mode(".", 0o750), mode("payload", 0o755), linked_staging,
                                       marker("a" * 40 + "\n1.0.0\n"), marker("\n1.0.0\n"), marker("1.0.0\n"),
                                       linked_marker, no_marker, moved_head]):
            with self.subTest(case=index):
                root, head = self.ready()
                proof = image_digest(self.image(root))
                spoil(root, head)
                self.refused(self.verify(root, head, digest=proof))
        root, head = self.ready()
        outside = root.parent / (root.name + "-outside")
        for work in [str(self.work(root).parent), str(self.work(root)) + "/", str(root / "build/other/payload"),
                     str(root / "build/.forit-distribution.a.b/payload"), "build/.forit-distribution.job-1/payload",
                     str(outside / "build/.forit-distribution.job-1/payload"), str(self.work(root, "job-2")), "", None]:
            with self.subTest(work=work):
                self.refused(self.verify(root, head, change={"FORIT_DICTATE_RELEASE_WORK": work}))
        # The version in the marker is the one the prepared app carries.
        (self.work(root) / "prepared").write_text(head + "\n1.0.1\n")
        self.refused(self.verify(root, head))

    def test_deliver_refuses_without_each_binding_and_never_asks_for_the_grant(self):
        for name in BINDINGS:
            for value in [None, "", "synthetic"]:
                with self.subTest(name=name, value=value):
                    self.exchange(refused=True, change={name: value})
        self.exchange(refused=True, change={BINDINGS[2]: "0" * 64})
        self.exchange(refused=True, change={BINDINGS[1]: "C" * 40})
        self.exchange(refused=True, change={BINDINGS[0]: "apple-for-Dictate-" + "a" * 12 + "-0123456789ab"})
        for gate in [None, "", "gate"]:
            with self.subTest(gate=gate):
                self.exchange(refused=True, change={"FORIT_GATE_RUN": gate})

    def test_deliver_refuses_an_app_that_changed_after_the_launcher_hashed_it(self):
        def content(root, head):
            (self.contents(root) / "MacOS/ForIT Dictate").write_bytes(b"synthetic executablf")

        def early_grant(root, head):
            (self.contents(root) / "Resources/ForITCompanyDictionaryCapability.plist").write_bytes(b"early")

        def stray(root, head):
            (self.image(root) / ".DS_Store").write_bytes(b"")

        def mode(root, head):
            (self.contents(root) / "MacOS/ForIT Dictate").chmod(0o700)

        def pipe(root, head):
            os.mkfifo(self.contents(root) / "Resources/pipe")

        for spoil in [content, early_grant, stray, mode, pipe]:
            with self.subTest(spoil=spoil.__name__):
                self.exchange(refused=True, spoil=spoil)

    def test_deliver_refuses_another_bundle_or_build_than_the_one_named(self):
        # Hashed as built, so the digest matches and only the bundle check can refuse.
        self.exchange(refused=True, built={"TEST_BUNDLE": "io.forit.other"})
        self.exchange(refused=True, built={"TEST_BUILD": "1861"})

    def test_prepare_does_not_read_the_job_or_the_packaging_commit(self):
        root, head = self.checkout()
        result = self.prepare(root, head, change={BINDINGS[0]: "not a job", BINDINGS[1]: "not a commit"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.phases(root), ["prepare"])
        source = (SCRIPTS / "forit-release.sh").read_text()
        prepare = source[source.index("\nif [[ $PHASE == prepare ]]; then\nchanges="):
                         source.index("\n[[ $PHASE == sign ]] || fail 'invalid release phase'\n")]
        for name in BINDINGS:
            self.assertNotIn(name, prepare)


class ReleaseCoreTests(unittest.TestCase):
    """Shell fragments of the release core that decide custody, staging and cleanup."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()

    def refusal(self, result):
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def staging(self, phase, work=None, name="job-1"):
        body = release_core("WORK=${FORIT_DICTATE_RELEASE_WORK", 'STAGE="$WORK/image"') + \
            release_core("if [[ $PHASE == prepare ]]; then\n  [[ ! -L $REPO_ROOT/build ]]", "trap finish EXIT")
        if work is None:
            work = str(self.root / "build" / (".forit-distribution." + name) / "payload")
        return shell(body + "\necho reached", self.root, REPO_ROOT=str(self.root), PHASE=phase,
                     FORIT_DICTATE_RELEASE_WORK=work)

    def test_prepare_creates_the_private_staging_directory_itself(self):
        for name in ["job-1", "a", "A_b-9", "0" * 40]:
            with self.subTest(name=name):
                result = self.staging("prepare", name=name)
                self.assertEqual((result.returncode, result.stdout), (0, "reached\n"), result.stderr)
                staging = self.root / "build" / (".forit-distribution." + name)
                self.assertEqual([path.name for path in staging.iterdir()], ["payload"])
                for directory in (staging, staging / "payload"):
                    self.assertFalse(directory.is_symlink())
                    self.assertEqual(stat.S_IMODE(directory.lstat().st_mode), 0o700)
                self.assertEqual(list((staging / "payload").iterdir()), [])

    def test_prepare_never_adopts_existing_staging(self):
        staging = self.root / "build/.forit-distribution.job-1"
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()

        def directory():
            (staging / "payload").mkdir(parents=True)
            (staging / "payload/prepared").write_text("earlier")

        for existing in [directory, lambda: staging.mkdir(parents=True), lambda: staging.write_text("file"),
                         lambda: staging.symlink_to(elsewhere), lambda: staging.symlink_to(self.root / "absent")]:
            (self.root / "build").mkdir(exist_ok=True)
            existing()
            result = self.staging("prepare")
            self.refusal(result)
            self.assertIn("release staging already exists", result.stderr)
            self.assertEqual(list(elsewhere.iterdir()), [])
            if staging.is_dir() and not staging.is_symlink() and (staging / "payload").exists():
                self.assertEqual((staging / "payload/prepared").read_text(), "earlier")
            subprocess.run(["/bin/rm", "-rf", str(staging)], check=True)

    def test_prepare_refuses_a_linked_build_directory(self):
        (self.root / "elsewhere").mkdir()
        (self.root / "build").symlink_to(self.root / "elsewhere")
        result = self.staging("prepare")
        self.refusal(result)
        self.assertEqual(list((self.root / "elsewhere").iterdir()), [])

    def test_only_a_staging_name_inside_this_checkout_is_accepted(self):
        root = str(self.root)
        for work in ["", "build/.forit-distribution.job-1/payload", root + "/build/.forit-distribution.job-1",
                     root + "/build/.forit-distribution.job-1/payload/", root + "/build/.forit-distribution.job-1/other",
                     root + "/build/.forit-distribution./payload", root + "/build/.forit-distribution.a.b/payload",
                     root + "/build/.forit-distribution.a b/payload", root + "/build/.forit-distribution.a/b/payload",
                     root + "/build/.forit-distribution.a/../.forit-distribution.a/payload",
                     root + "-outside/build/.forit-distribution.job-1/payload", root + "/build/other/payload"]:
            for phase in ["prepare", "sign"]:
                with self.subTest(work=work, phase=phase):
                    result = self.staging(phase, work=work)
                    self.refusal(result)
                    self.assertFalse((self.root / "build").exists())

    def test_sign_stage_uses_only_what_prepare_left(self):
        result = self.staging("sign")
        self.refusal(result)
        self.assertIn("release staging unavailable", result.stderr)
        self.assertFalse((self.root / "build").exists())
        self.assertEqual(self.staging("prepare").returncode, 0)
        self.assertEqual(self.staging("sign").stdout, "reached\n")
        staging = self.root / "build/.forit-distribution.job-1"
        staging.rename(self.root / "moved")
        staging.symlink_to(self.root / "moved")
        result = self.staging("sign")
        self.refusal(result)
        self.assertTrue((self.root / "moved/payload").is_dir())

    def test_prepare_starts_only_without_signing_custody_or_private_input(self):
        body = release_core("PHASE=${FORIT_DICTATE_RELEASE_PHASE:-}", "# The launcher only chooses the staging name")
        ready = shell(body + "\necho reached", self.root, FORIT_DICTATE_RELEASE_PHASE="prepare")
        self.assertEqual((ready.returncode, ready.stdout), (0, "reached\n"), ready.stderr)
        for name in ["FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY", *PRIVATE_INPUT, BINDINGS[2]]:
            for value in ["/synthetic/value", "d" * 64, ""]:
                with self.subTest(name=name, value=value):
                    result = shell(body + "\necho reached", self.root, FORIT_DICTATE_RELEASE_PHASE="prepare",
                                   **{name: value})
                    self.refusal(result)
                    self.assertIn("prepare refuses", result.stderr)
        # The job and the packaging commit are not read before the sign stage.
        ready = shell(body + "\necho reached", self.root, FORIT_DICTATE_RELEASE_PHASE="prepare",
                      **{BINDINGS[0]: "not a job", BINDINGS[1]: "not a commit"})
        self.assertEqual((ready.returncode, ready.stdout), (0, "reached\n"), ready.stderr)
        for phase in ["", "deliver", "release", "Prepare"]:
            with self.subTest(phase=phase):
                result = shell(body + "\necho reached", self.root, FORIT_DICTATE_RELEASE_PHASE=phase)
                self.refusal(result)
                self.assertIn("invalid release phase", result.stderr)

    def test_sign_stage_starts_only_with_the_three_bindings_of_this_commit(self):
        body = "security() { echo \"$FORIT_CODESIGN_IDENTITY\"; }\n" + \
            release_core("PHASE=${FORIT_DICTATE_RELEASE_PHASE:-}", "# The launcher only chooses the staging name")
        commit = "ab12" * 10
        bound = {BINDINGS[0]: "apple-for-Dictate-" + commit[:12] + "-0123456789ab", BINDINGS[1]: "c" * 40,
                 BINDINGS[2]: "d" * 64}

        def start(**change):
            environment = dict(FORIT_DICTATE_RELEASE_PHASE="sign", COMMIT=commit, FORIT_SKIP_NOTARIZE="1",
                               FORIT_CODESIGN_IDENTITY="Synthetic Identity", FORIT_CODESIGN_KEYCHAIN="/synthetic", **bound)
            for name, value in change.items():
                if value is None:
                    environment.pop(name)
                else:
                    environment[name] = value
            return shell(body + "\necho reached", self.root, **environment)

        ready = start()
        self.assertEqual((ready.returncode, ready.stdout), (0, "reached\n"), ready.stderr)
        job = bound[BINDINGS[0]]
        cases = {BINDINGS[0]: [None, "", job[:-1], job + "0", job.upper(), "x" + job,
                               "apple-for-Dictate-" + "cd34" * 3 + "-0123456789ab"],
                 BINDINGS[1]: [None, "", "c" * 39, "c" * 41, "C" * 40, "main"],
                 BINDINGS[2]: [None, "", "d" * 63, "d" * 65, "D" * 64, "sha256:" + "d" * 57]}
        for name, values in cases.items():
            for value in values:
                with self.subTest(name=name, value=value):
                    result = start(**{name: value})
                    self.refusal(result)
                    self.assertEqual(result.stderr.count("\n"), 1)
                    self.assertIn("the sign stage requires", result.stderr)
                    self.assertIn(name, result.stderr)
        # The bindings are checked before the keychain is asked for anything.
        source = release_core("PHASE=${FORIT_DICTATE_RELEASE_PHASE:-}", "# The launcher only chooses the staging name")
        for name in BINDINGS:
            self.assertLess(source.index("${" + name + ":-}"), source.index("security find-identity"))
            self.assertLess(source.index("${" + name + ":-}"), source.index("FORIT_CODESIGN_IDENTITY"))

    def test_before_signing_both_staged_executables_must_be_arm64_only(self):
        check = release_core("require_arm64() {", "# --- Sign every nested piece")
        check = check.replace("/usr/libexec/PlistBuddy", "fixture_plist").replace("/usr/bin/lipo", "fixture_lipo")
        body = """
APP="ForIT Dictate.app"
XPC="$APP/Contents/XPCServices/VoiceInkRefineXPC.xpc"
fixture_plist() {
  case $3 in
    "$APP/Contents/Info.plist") echo VoiceInk ;;
    "$XPC/Contents/Info.plist") echo VoiceInkRefineXPC ;;
    *) return 2 ;;
  esac
}
fixture_lipo() {
  [[ $1 == -archs ]] || return 2
  case $2 in
    "$APP/Contents/MacOS/VoiceInk") echo "$MAIN"; return "$MAIN_EXIT" ;;
    "$XPC/Contents/MacOS/VoiceInkRefineXPC") echo "$HELPER"; return "$HELPER_EXIT" ;;
    *) return 2 ;;
  esac
}
""" + check + 'echo "$APP_ARCH $REFINE_ARCH"'
        good = dict(MAIN="arm64", HELPER="arm64", MAIN_EXIT="0", HELPER_EXIT="0")
        result = shell(body, self.root, **good)
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "arm64 arm64"), result.stderr)
        for target in ("MAIN", "HELPER"):
            for change in ({target: "x86_64"}, {target: "arm64 x86_64"}, {target: ""}, {target + "_EXIT": "1"}):
                with self.subTest(change=change):
                    self.refusal(shell(body, self.root, **{**good, **change}))

    def test_prepare_compiles_and_sign_never_does(self):
        source = (SCRIPTS / "forit-release.sh").read_text()
        prepare, marker, sign = source.partition("\n[[ $PHASE == sign ]] || fail 'invalid release phase'\n")
        self.assertTrue(marker)
        self.assertTrue(prepare.rstrip().endswith("trap - EXIT\nexit 0\nfi"))
        for compiler in ['"$FORIT_XCODEBUILD"', "xcodebuild_within", "scripts/forit-whisper.sh",
                         "check-dictate-integrations.py", "api.github.com"]:
            self.assertIn(compiler, prepare)
            self.assertNotIn(compiler, sign)
        for custody in ["codesign --force", "notarytool submit", "hdiutil create", "stapler staple"]:
            self.assertIn(custody, sign)
            self.assertNotIn(custody, prepare)
        self.assertIn('[[ $(head -n 1 "$WORK/prepared" 2>/dev/null) == "$COMMIT" ]] || fail', sign)
        self.assertIn("|| fail 'source changed during preparation'", sign)

    def test_failed_release_removes_its_whole_staging_directory_and_only_that(self):
        cleanup = release_core("finish() {", "RESOLVED=")
        (self.root / "scripts").mkdir()
        (self.root / "scripts/forit-release-evidence.py").write_text("import sys; sys.exit(0)")
        staging = self.root / "build/.forit-distribution.job-1"
        work = staging / "payload"
        work.mkdir(parents=True, mode=0o700)
        other = self.root / "build/.forit-distribution.job-2"
        other.mkdir()
        out = self.root / "output"
        out.mkdir()
        for file in (work / RESOURCE, work / "app-for-notary.zip", work / "prepared", staging / "stray",
                     out / "fixture.dmg", out / "fixture.dmg.sha256"):
            file.write_bytes(b"synthetic")
        keep = out / "receipt.json"
        keep.write_text(json.dumps({"test": True}))
        result = shell(cleanup + "\ntrap finish EXIT\nexit 7", self.root, WORK=str(work), STAGING=str(staging),
                       OUT=str(out), BASENAME="fixture", COMMIT="synthetic", BUILD="1", VERSION="1.0", PHASE="prepare")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(list((self.root / "build").iterdir()), [other])
        self.assertEqual(list(out.iterdir()), [keep])

    def test_only_the_sign_stage_hands_the_bindings_to_the_release_evidence(self):
        cleanup = release_core("finish() {", "RESOLVED=")
        (self.root / "scripts").mkdir()
        (self.root / "scripts/forit-release-evidence.py").write_text(
            "import json, sys\nopen('collector.json', 'w').write(json.dumps(sys.argv[1:]))\n")
        common = ["--output", "/synthetic/out", "--commit", "ab12", "--build", "1860", "--version", "1.0"]
        bound = {BINDINGS[0]: "apple-for-Dictate-ab12-0123456789ab", BINDINGS[1]: "c" * 40, BINDINGS[2]: "d" * 64}
        flags = ["--job-id", bound[BINDINGS[0]], "--packaging-commit", bound[BINDINGS[1]],
                 "--input-sha256", bound[BINDINGS[2]]]
        for phase, code, extra, environment in [("sign", 0, flags, bound), ("sign", 9, flags, bound),
                                                ("prepare", 9, [], {}),
                                                ("prepare", 9, [], {BINDINGS[0]: "not a job", BINDINGS[1]: "x"})]:
            with self.subTest(phase=phase, code=code):
                result = shell(cleanup + "\ntrap finish EXIT\nexit " + str(code), self.root,
                               STAGING=str(self.root / "absent"), OUT="/synthetic/out", BASENAME="fixture",
                               COMMIT="ab12", BUILD="1860", VERSION="1.0", PHASE=phase, **environment)
                self.assertEqual((result.returncode, result.stderr), (code, ""))
                self.assertEqual(json.loads((self.root / "collector.json").read_text()),
                                 common + ["--exit-code", str(code)] + extra)

    def test_the_app_carries_no_replay_tool_and_no_anchor(self):
        """The replay tool is built by its own builder and signed elsewhere; it never rides in the app."""
        for name in ["forit-release.sh", ADAPTER, HELPER, "forit-release-evidence.py"]:
            source = (SCRIPTS / name).read_text().lower()
            for word in ["replay", "anchors"]:
                self.assertNotIn(word, source, name)
        project = (SCRIPTS.parent / "VoiceInk.xcodeproj/project.pbxproj").read_text().lower()
        self.assertNotIn("replay", project)
        self.assertNotIn("anchors", project)
        tracked = subprocess.run(["git", "ls-files", "-z"], cwd=SCRIPTS.parent, capture_output=True, text=True,
                                 check=True).stdout.split("\0")
        self.assertIn("scripts/forit-build-replay.sh", tracked)
        self.assertIn("forit/replay/anchors.sha256", tracked)
        self.assertNotIn("forit/replay/anchors.json", tracked)
        self.assertEqual([name for name in tracked if name.rsplit("/", 1)[-1] == "anchors.json"], [])
        self.assertEqual([name for name in tracked if name.startswith(("VoiceInk/", "VoiceInk.xcodeproj/"))
                          and ("replay" in name.lower() or "anchors" in name.lower())], [])
        # Everything the release puts into the app image or the output, in order.
        core = (SCRIPTS / "forit-release.sh").read_text().splitlines()
        staged = [line for line in core if not line.lstrip().startswith("#") and (
            "$STAGE" in line or line.startswith(("ditto ", "cp ", "mv ", "ln ")))]
        self.assertEqual(staged, [
            'APP="$STAGE/$APP_NAME.app"',
            'mkdir "$STAGE"',
            'cp "$RESOLVED" "$OUT/Package.resolved"',
            'ditto "$BUILT_APP" "$APP"',
            'ln -s /Applications "$STAGE/Applications"',
            'cp LICENSE "$STAGE/LICENSE (GPLv3).txt"',
            'hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"',
            'mv "$DMG" "$OUT/$BASENAME.dmg"'])
        # The app image holds the app alone until the launcher has hashed it and deliver has verified it.
        text = "\n".join(core)
        sign = text.index("\n[[ $PHASE == sign ]] || fail 'invalid release phase'\n")
        self.assertLess(text.index('ditto "$BUILT_APP" "$APP"'), sign)
        for later in ['ln -s /Applications "$STAGE/Applications"', 'cp LICENSE "$STAGE/LICENSE (GPLv3).txt"']:
            self.assertGreater(text.index(later), sign)


if __name__ == "__main__":
    unittest.main()
