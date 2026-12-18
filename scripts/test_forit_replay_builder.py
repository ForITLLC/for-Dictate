"""Offline checks of the replay builder contract. No Apple tool, compiler or real anchor is used.

Every anchors file here is invented for the test and pinned by the test. The real
anchors are private and never enter this repository.
"""
import base64
import contextlib
import errno
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
ENTRY = ROOT / "scripts/forit-build-replay.sh"
spec = importlib.util.spec_from_file_location("builder", ROOT / "scripts/forit-replay-builder.py")
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)
REFERENCE = json.loads((ROOT / "forit/replay/reference.json").read_bytes())
GENERATED = "Sources/DictateReplay/Build.swift"
HEAD = "a" * 40
MACHO = struct.pack("<8I", 0xfeedfacf, 0x0100000c, 0, 2, 0, 0, 0, 0) + b"synthetic candidate"


def invented(text):
    return hashlib.sha256(text.encode()).hexdigest()


SYNTHETIC = (json.dumps([
    {"key": 1, "id": "invented-one", "left": 19, "right": 14, "prefix": invented("An invented prefix "),
     "target": invented("qwertzuiop"), "suffix": invented(" for the test.")},
    {"key": 2, "id": "invented-two", "left": 4, "right": 1, "prefix": invented("Not "),
     "target": invented("asdfghjkl"), "suffix": invented("!")},
], indent=2) + "\n").encode()
PIN = hashlib.sha256(SYNTHETIC).hexdigest()


def worktree(path):
    return (ROOT / path).read_bytes()


class Folder(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name).resolve()


class StageTests(Folder):
    def test_reviewed_packet_is_reproduced_around_supplied_anchors(self):
        evidence = builder.stage(self.folder, REFERENCE["source"], worktree, SYNTHETIC)
        expected = dict(REFERENCE["packetSources"])
        found = dict(evidence["packetSources"])
        # The generated record depends on the anchors, and these are not the real ones.
        self.assertNotEqual(found.pop(GENERATED), expected.pop(GENERATED))
        self.assertEqual(found, expected)
        self.assertEqual(evidence["bindingSHA256"], REFERENCE["admissionSHA256"])
        self.assertEqual(len(evidence["appFiles"]), 11)
        self.assertEqual(len(evidence["packetSources"]), 23)
        self.assertEqual(sum(p.is_file() for p in self.folder.rglob("*")), 24)
        self.assertFalse((self.folder / "company-fixture.json").exists())

    def test_generated_record_carries_exactly_the_supplied_anchors(self):
        builder.stage(self.folder, HEAD, worktree, SYNTHETIC)
        generated = (self.folder / GENERATED).read_text()
        encoded = re.search(r'static let anchorData = "([A-Za-z0-9+/=]+)"', generated).group(1)
        self.assertEqual(json.loads(base64.b64decode(encoded)), json.loads(SYNTHETIC))
        self.assertIn(f'static let source = "{HEAD}"', generated)

    def test_shipping_changes_require_review(self):
        for changed in (builder.ASR, builder.LOCK, next(iter(REFERENCE["appFiles"])),
                        "forit/replay/Sources/DictateReplay/Replay.swift"):
            def read(path):
                return worktree(path) + (b" " if path == changed else b"")
            with self.subTest(path=changed), tempfile.TemporaryDirectory() as folder:
                with self.assertRaisesRegex(ValueError, "changed"):
                    builder.stage(Path(folder), HEAD, read, SYNTHETIC)


class AnchorTests(Folder):
    def setUp(self):
        super().setUp()
        self.source = self.folder / "launcher/anchors.json"
        self.source.parent.mkdir()
        self.source.write_bytes(SYNTHETIC)
        self.work = self.folder / "work"
        self.work.mkdir()
        self.copy = self.work / "anchors.json"

    def refused(self, location, message, pin=PIN):
        with self.assertRaisesRegex(ValueError, message):
            builder.private_anchors(location, self.copy, pin)

    def test_pinned_bytes_are_copied_into_the_work_directory(self):
        self.assertEqual(builder.private_anchors(str(self.source), self.copy, PIN), SYNTHETIC)
        self.assertEqual(self.copy.read_bytes(), SYNTHETIC)
        self.assertEqual(self.source.read_bytes(), SYNTHETIC)

    def test_missing_or_relative_location_is_refused(self):
        for location in (None, "", "anchors.json", "launcher/anchors.json", "./anchors.json"):
            with self.subTest(location=location):
                self.refused(location, "absolute path")
        self.assertFalse(self.copy.exists())

    def test_anything_but_a_regular_file_is_refused(self):
        link = self.folder / "link.json"
        link.symlink_to(self.source)
        pipe = self.folder / "pipe"
        os.mkfifo(pipe)
        for location in (link, pipe, self.source.parent, self.folder / "absent.json"):
            with self.subTest(location=location.name):
                self.refused(str(location), "readable regular file")
        self.assertFalse(self.copy.exists())

    def test_other_bytes_than_the_pinned_ones_are_refused(self):
        for data in (SYNTHETIC + b"\n", SYNTHETIC[:-1], b"[]\n", b""):
            with self.subTest(size=len(data)):
                self.source.write_bytes(data)
                self.refused(str(self.source), "does not match the digest pinned")
                self.copy.unlink()

    def test_oversized_file_is_refused_before_it_is_copied(self):
        with mock.patch.object(builder, "ANCHORS_LIMIT", len(SYNTHETIC) - 1):
            self.refused(str(self.source), "too large")
        self.assertFalse(self.copy.exists())

    def test_malformed_pin_is_refused(self):
        for pin in ("", PIN[:-1], PIN.upper(), PIN + "\n", "sha256:" + PIN):
            with self.subTest(pin=pin):
                self.refused(str(self.source), "pinned anchors digest is malformed", pin=pin)
        self.assertFalse(self.copy.exists())

    def test_product_pin_is_one_whole_file_digest(self):
        self.assertRegex(worktree("forit/replay/anchors.sha256").decode(), r"\A[0-9a-f]{64}\n\Z")


class BuildTests(Folder):
    def setUp(self):
        super().setUp()
        self.job = self.folder / "job"
        self.job.mkdir(mode=0o700)
        self.output = self.job / "standalone"
        self.output.mkdir(mode=0o700)
        self.output.chmod(0o700)
        self.anchors = self.folder / "packaging/anchors.json"
        self.anchors.parent.mkdir()
        self.anchors.write_bytes(SYNTHETIC)
        self.head = HEAD
        self.changes = b""
        self.pin = PIN
        self.product = MACHO
        self.libraries = "DictateReplay:\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)"
        self.identity = None
        self.selftest = "SELFTEST candidate"
        self.revision = None
        self.during = None
        binding = json.loads(worktree("forit/replay/qualification.json"))
        binding["candidateSource"] = HEAD
        self.sdk = binding["sdks"]["candidate"]
        self.binding = builder.sha(builder.canonical(binding) + b"\n")
        mock.patch.object(builder, "git", side_effect=self.git).start()
        self.runner = mock.patch.object(builder, "run", side_effect=self.tool).start()
        self.addCleanup(mock.patch.stopall)

    def git(self, root, *args):
        self.assertEqual(root, ROOT)
        if args == ("rev-parse", "HEAD"):
            return self.head.encode() + b"\n"
        if args == ("status", "--porcelain", "--untracked-files=all"):
            return self.changes
        self.assertEqual(args[:2], ("cat-file", "blob"))
        commit, _, path = args[2].partition(":")
        self.assertEqual(commit, HEAD)
        if path == "forit/replay/anchors.sha256":
            return self.pin.encode() + b"\n"
        return worktree(path)

    def tool(self, work, *args):
        # The package is compiled inside this run's private sibling of the output directory.
        self.assertEqual(work.parent.parent, self.job)
        self.assertTrue(work.parent.name.startswith(".replay-"))
        self.assertEqual(stat.S_IMODE(work.parent.stat().st_mode), 0o700)
        self.assertEqual(list(self.output.iterdir()), [])
        if args[:3] == ("/usr/bin/xcrun", "swift", "build"):
            self.assertEqual((work.parent / "anchors.json").read_bytes(), SYNTHETIC)
            if self.product is not None:
                product = work / ".build/release/DictateReplay"
                product.parent.mkdir(parents=True)
                product.write_bytes(self.product)
            if self.revision:
                lock = json.loads((work / "Package.resolved").read_bytes())
                lock["pins"][0]["state"]["revision"] = self.revision
                (work / "Package.resolved").write_text(json.dumps(lock))
            return ""
        if args[0] == "/usr/bin/otool":
            return self.libraries
        self.assertEqual(args[0], str(work / "DictateReplay"))
        if args[-1] == "--identity":
            return self.identity or f"IDENTITY candidate {HEAD} {self.sdk} {self.binding}"
        self.assertEqual(args[-1], "--self-test")
        if self.during:
            self.during()
        return self.selftest

    def build(self, commit=HEAD, output=None, anchors=None):
        return builder.build(ROOT, commit, output or self.output, str(anchors or self.anchors))

    def refused(self, message, compiled=False, **arguments):
        with self.assertRaisesRegex(ValueError, message):
            self.build(**arguments)
        self.assertEqual(self.runner.call_count > 0, compiled)
        # No executable and no work directory is left behind.
        self.assertEqual(list(self.output.iterdir()), [])
        self.assertEqual([path.name for path in self.job.iterdir()], ["standalone"])

    def test_qualified_candidate_is_the_only_file_in_the_output_directory(self):
        evidence = self.build()
        self.assertEqual([path.name for path in self.output.iterdir()], ["DictateReplay"])
        published = self.output / "DictateReplay"
        info = published.lstat()
        self.assertTrue(stat.S_ISREG(info.st_mode))
        self.assertEqual((stat.S_IMODE(info.st_mode), info.st_nlink), (0o700, 1))
        self.assertEqual(published.read_bytes(), MACHO)
        self.assertEqual(evidence["unsignedSHA256"], builder.sha(MACHO))
        self.assertEqual(evidence["unsignedBytes"], len(MACHO))
        self.assertEqual(evidence["source"], HEAD)
        self.assertEqual(evidence["bindingSHA256"], self.binding)
        self.assertEqual(self.runner.call_count, 4)
        self.assertEqual([path.name for path in self.job.iterdir()], ["standalone"])
        self.assertEqual(self.anchors.read_bytes(), SYNTHETIC)

    def test_anchor_refusals_happen_before_anything_is_compiled(self):
        self.pin = "0" * 64
        self.refused("does not match the digest pinned")
        self.pin = "not a digest"
        self.refused("pinned anchors digest is malformed")
        self.pin = PIN
        self.anchors.write_bytes(SYNTHETIC + b" ")
        self.refused("does not match the digest pinned")
        self.anchors.unlink()
        self.refused("readable regular file")
        with self.assertRaisesRegex(ValueError, "absolute path"):
            builder.build(ROOT, HEAD, self.output, None)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_failed_qualification_leaves_the_output_directory_empty(self):
        cases = {
            "missing or external": dict(product=None),
            "thin arm64": dict(product=struct.pack("<8I", 0xfeedfacf, 0x01000007, 0, 2, 0, 0, 0, 0)),
            "thin arm64 ": dict(product=struct.pack("<8I", 0xfeedfacf, 0x0100000c, 0, 6, 0, 0, 0, 0)),
            "thin arm64  ": dict(product=MACHO[:31]),
            "unexpected replay dependency": dict(libraries="DictateReplay:\n\t@rpath/Other.dylib"),
            "unexpected replay dependency ": dict(libraries="DictateReplay:"),
            "identity mismatch": dict(identity=f"IDENTITY candidate {'b' * 40} {self.sdk} {self.binding}"),
            "self-test failed": dict(selftest="SELFTEST failed"),
            "differ from production": dict(revision="c" * 40),
        }
        for message, change in cases.items():
            with self.subTest(message=message.strip()):
                saved = {name: getattr(self, name) for name in change}
                vars(self).update(change)
                self.runner.reset_mock()
                self.refused(message.strip(), compiled=True)
                vars(self).update(saved)

    def test_failed_compiler_leaves_the_output_directory_empty(self):
        self.runner.side_effect = ValueError("xcrun failed during replay preparation")
        self.refused("xcrun failed", compiled=True)

    def test_candidate_changed_while_it_ran_is_not_published(self):
        def rewrite():
            (next(self.job.glob(".replay-*")) / "package/DictateReplay").write_bytes(MACHO + b"later")
        self.during = rewrite
        self.refused("changed during qualification", compiled=True)

    def test_output_directory_that_gains_a_file_is_not_used(self):
        self.during = lambda: (self.output / "stray").write_bytes(b"not ours")
        with self.assertRaisesRegex(ValueError, "output directory changed"):
            self.build()
        self.assertEqual([path.name for path in self.output.iterdir()], ["stray"])
        self.assertEqual(sorted(path.name for path in self.job.iterdir()), ["standalone"])

    def test_only_an_empty_private_directory_is_accepted(self):
        with self.assertRaisesRegex(ValueError, "absolute output directory"):
            self.build(output=Path("standalone"))
        elsewhere = self.job / "elsewhere"
        elsewhere.mkdir(mode=0o700)
        link = self.job / "link"
        link.symlink_to(elsewhere, target_is_directory=True)
        regular = self.job / "regular"
        regular.write_bytes(b"")
        for output in (self.job / "absent", link, regular):
            with self.subTest(output=output.name), self.assertRaisesRegex(ValueError, "empty private output"):
                self.build(output=output)
        for mode in (0o755, 0o750, 0o770, 0o500):
            self.output.chmod(mode)
            with self.subTest(mode=oct(mode)), self.assertRaisesRegex(ValueError, "empty private output"):
                self.build()
        self.output.chmod(0o700)
        (self.output / "DictateReplay").write_bytes(MACHO)
        with self.assertRaisesRegex(ValueError, "empty private output"):
            self.build()
        self.assertEqual((self.output / "DictateReplay").read_bytes(), MACHO)
        self.assertEqual(self.runner.call_count, 0)
        self.assertEqual(list(elsewhere.iterdir()), [])

    def test_checkout_must_be_the_clean_named_commit(self):
        for commit in (None, "", "a" * 39, "A" * 40, "main", HEAD + "\n"):
            with self.subTest(commit=commit):
                self.refused("FORIT_SOURCE_COMMIT must be the full product commit", commit=commit)
        self.head = "b" * 40
        self.refused("not at FORIT_SOURCE_COMMIT")
        self.head = HEAD
        self.changes = b"?? scripts/extra.py\n"
        self.refused("dirty product checkout")

    def test_publication_is_a_rename_and_never_a_copy_across_file_systems(self):
        def other_file_system(*_arguments, **_named):
            raise OSError(errno.EXDEV, "Invalid cross-device link")

        with mock.patch.object(builder.os, "rename", side_effect=other_file_system), \
                mock.patch.object(builder.shutil, "copy2") as copy2, mock.patch.object(builder.shutil, "move") as move:
            self.refused("could not be renamed into the output directory", compiled=True)
        copy2.assert_not_called()
        move.assert_not_called()
        source = (ROOT / "scripts/forit-replay-builder.py").read_text()
        publish = source[source.index("def publish("):source.index("def qualify(")]
        self.assertIn("os.rename(candidate, NAME, dst_dir_fd=fd)", publish)
        for copying in ("shutil", "copy", "write_bytes", "sendfile"):
            self.assertNotIn(copying, publish.replace("it never copies", ""))

    def test_work_directory_is_private_and_removed_on_every_way_out(self):
        seen = []
        opened = []
        real = builder.tempfile.mkdtemp

        def made(**named):
            self.assertEqual(named, {"dir": self.job, "prefix": ".replay-"})
            path = real(**named)
            seen.append((Path(path), stat.S_IMODE(os.lstat(path).st_mode)))
            if opened:
                os.chmod(path, opened[0])
            return path

        with mock.patch.object(builder.tempfile, "mkdtemp", side_effect=made):
            self.build()
            (self.output / "DictateReplay").unlink()
            self.product = None
            self.refused("missing or external", compiled=True)
            # A mode other than 0700 is refused before anything is staged in it.
            for mode in (0o755, 0o750, 0o701):
                opened[:] = [mode]
                self.runner.reset_mock()
                self.refused("private work directory unavailable")
        self.assertEqual(len(seen), 5)
        for path, mode in seen:
            self.assertEqual(path.parent, self.job)
            self.assertTrue(path.name.startswith(".replay-"))
            self.assertEqual(mode, 0o700)
            self.assertFalse(os.path.lexists(path))

    def stoppable(self):
        previous = {each: signal.getsignal(each) for each in builder.SIGNALS}
        self.addCleanup(lambda: [signal.signal(each, handler) for each, handler in previous.items()])
        self.addCleanup(builder.STOP.clear)
        builder.STOP.clear()
        builder.guard()

    def left_nothing(self):
        self.assertEqual(list(self.output.iterdir()), [])
        self.assertEqual([path.name for path in self.job.iterdir()], ["standalone"])

    def test_stop_signal_removes_the_work_directory_and_leaves_the_output_empty(self):
        for number in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            with self.subTest(signal=number):
                self.stoppable()
                self.runner.reset_mock()
                # The signal arrives while the candidate runs its self-test, and then twice more.
                self.during = lambda: [os.kill(os.getpid(), each) for each in (number, number, signal.SIGTERM)]
                with self.assertRaises(builder.Stopped) as stopped:
                    self.build()
                self.assertEqual(stopped.exception.args, (number,))
                self.assertEqual(self.runner.call_count, 4)
                self.left_nothing()

    def test_stop_signal_at_any_step_leaves_nothing_behind(self):
        """Every place the build asks whether it was stopped, the first one and the last included."""
        self.stoppable()
        real = builder.check
        asked = []
        with mock.patch.object(builder, "check", side_effect=lambda: asked.append(1)):
            self.build()
        (self.output / "DictateReplay").unlink()
        self.assertGreaterEqual(len(asked), 3)
        for step in range(len(asked)):
            with self.subTest(step=step):
                builder.STOP.clear()
                count = []

                def stopped_here():
                    count.append(1)
                    if len(count) == step + 1:
                        os.kill(os.getpid(), signal.SIGTERM)
                    real()

                with mock.patch.object(builder, "check", side_effect=stopped_here), \
                        self.assertRaises(builder.Stopped):
                    self.build()
                self.assertEqual(len(count), step + 1)
                self.left_nothing()

    def test_stop_signal_after_publication_takes_the_executable_out_again(self):
        self.stoppable()
        real = builder.remove
        seen = []

        def interrupted(path):
            # The qualified executable is already in the output directory.
            seen.append([entry.name for entry in self.output.iterdir()])
            os.kill(os.getpid(), signal.SIGTERM)
            return real(path)

        with mock.patch.object(builder, "remove", side_effect=interrupted), self.assertRaises(builder.Stopped):
            self.build()
        self.assertEqual(seen, [["DictateReplay"]])
        self.left_nothing()

    def test_stop_signal_never_interrupts_a_step(self):
        self.stoppable()
        # The handler only notes the signal; the removal it may arrive in runs to its end.
        os.kill(os.getpid(), signal.SIGTERM)
        os.kill(os.getpid(), signal.SIGINT)
        self.assertEqual(builder.STOP, [signal.SIGTERM, signal.SIGINT])
        work = self.job / ".replay-fixture"
        (work / "package").mkdir(parents=True)
        builder.remove(str(work))
        self.assertFalse(os.path.lexists(work))
        with self.assertRaises(builder.Stopped) as stopped:
            builder.check()
        self.assertEqual(stopped.exception.args, (signal.SIGTERM,))
        # Nothing is started once a stop is noted.
        with self.assertRaises(builder.Stopped):
            self.build()
        self.runner.assert_not_called()
        self.left_nothing()
        source = (ROOT / "scripts/forit-replay-builder.py").read_text()
        handler = source[source.index("def stop("):source.index("def guard(")]
        self.assertNotIn("raise", handler)
        self.assertNotIn("SIG_IGN", source)
        self.assertNotIn("SIG_DFL", source)

    def test_removal_resets_read_only_entries_and_retries(self):
        work = self.job / ".replay-fixture"
        (work / "locked/deeper").mkdir(parents=True)
        (work / "locked/file").write_bytes(b"synthetic")
        (work / "locked/deeper/file").write_bytes(b"synthetic")
        os.symlink(str(self.output), work / "link")
        (work / "locked/deeper").chmod(0o500)
        (work / "locked").chmod(0o000)
        work.chmod(0o500)
        self.job.chmod(0o750)
        builder.remove(str(work))
        self.assertFalse(os.path.lexists(work))
        # A work directory that is already gone is not an error, and nothing outside it was changed.
        builder.remove(str(work))
        self.assertEqual(stat.S_IMODE(self.job.stat().st_mode), 0o750)
        self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o700)
        self.assertEqual([path.name for path in self.job.iterdir()], ["standalone"])
        # What cannot be removed is reported; the run does not end as if it had been.
        with mock.patch.object(builder.shutil, "rmtree"), mock.patch.object(builder.time, "sleep") as waited:
            work.mkdir()
            with self.assertRaisesRegex(ValueError, "private work directory could not be removed"):
                builder.remove(str(work))
        self.assertEqual(waited.call_count, 49)

    def test_publication_removes_a_file_it_cannot_vouch_for(self):
        candidate = self.job / "candidate"
        candidate.write_bytes(MACHO)
        candidate.chmod(0o700)
        fd = os.open(self.output, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        with self.assertRaisesRegex(ValueError, "changed while it was published"):
            builder.publish(candidate, fd, "0" * 64)
        self.assertEqual(list(self.output.iterdir()), [])
        for mode, links in ((0o755, 1), (0o700, 2)):
            candidate.write_bytes(MACHO)
            candidate.chmod(mode)
            if links == 2:
                os.link(candidate, self.job / "second-name")
            with self.subTest(mode=oct(mode), links=links), self.assertRaisesRegex(ValueError, "output directory"):
                builder.publish(candidate, fd, builder.sha(MACHO))
            self.assertEqual(list(self.output.iterdir()), [])


class EntryTests(Folder):
    def setUp(self):
        super().setUp()
        self.output = self.folder / "standalone"
        self.output.mkdir(mode=0o700)
        self.environment = {"HOME": str(self.folder), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.folder),
                            "FORIT_SOURCE_COMMIT": HEAD, "FORIT_REPLAY_ANCHORS": str(self.folder / "anchors.json")}

    def entry(self, *arguments, cwd=ROOT, script="scripts/forit-build-replay.sh"):
        return subprocess.run(["/bin/bash", script, *arguments], cwd=cwd, env=self.environment,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)

    def test_exactly_one_absolute_directory_is_accepted(self):
        for arguments in ([], ["standalone"], ["./standalone"], [str(self.output), "extra"],
                          [str(self.output), str(self.output)], ["--help"], [""]):
            with self.subTest(arguments=arguments):
                result = self.entry(*arguments)
                self.assertEqual(result.returncode, 64)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr, "Expected one absolute output directory.\n")
        self.assertEqual(list(self.output.iterdir()), [])

    def test_refusal_is_one_plain_line_and_no_file(self):
        if sys.platform == "darwin":
            self.skipTest("the refusal used here is the one for hosts other than the Mac")
        for cwd, script in ((ROOT, "scripts/forit-build-replay.sh"), (ROOT / "scripts", "forit-build-replay.sh"),
                            (self.folder, str(ENTRY))):
            with self.subTest(script=script):
                result = self.entry(str(self.output), cwd=cwd, script=script)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr, "Replay qualification failed: replay qualification requires macOS\n")
        self.assertEqual(list(self.output.iterdir()), [])

    def main(self, *arguments, platform="darwin", **extra):
        with mock.patch.object(builder.sys, "argv", ["forit-replay-builder.py", *arguments]), \
                mock.patch.object(builder.sys, "platform", platform), \
                mock.patch.dict(builder.os.environ, dict(self.environment, **extra), clear=True), \
                mock.patch.object(builder, "build") as build, contextlib.redirect_stdout(io.StringIO()) as stdout:
            try:
                builder.main()
            finally:
                self.assertEqual(stdout.getvalue(), "")
        return build

    def test_entry_reports_a_stop_as_one_line_and_the_signal_exit(self):
        previous = {each: signal.getsignal(each) for each in builder.SIGNALS}
        self.addCleanup(lambda: [signal.signal(each, handler) for each, handler in previous.items()])
        self.addCleanup(builder.STOP.clear)

        def stopped():
            # The handlers are in place before anything else runs.
            self.assertEqual([signal.getsignal(each) for each in builder.SIGNALS], [builder.stop] * 3)
            os.kill(os.getpid(), signal.SIGTERM)
            builder.check()

        for effect, code, line in ((stopped, 128 + signal.SIGTERM, "stopped by signal %d" % signal.SIGTERM),
                                   (ValueError("synthetic  refusal"), 1, "synthetic refusal"),
                                   (RuntimeError("detail"), 1, "unexpected RuntimeError"), (None, 0, None)):
            builder.STOP.clear()
            with self.subTest(code=code, line=line), mock.patch.object(builder, "main", side_effect=effect), \
                    contextlib.redirect_stderr(io.StringIO()) as stderr, \
                    contextlib.redirect_stdout(io.StringIO()) as stdout:
                self.assertEqual(builder.entry(), code)
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(stderr.getvalue(), "Replay qualification failed: " + line + "\n" if line else "")

    def test_main_passes_only_the_launcher_values_to_the_build(self):
        build = self.main(str(self.output))
        build.assert_called_once_with(ROOT, HEAD, self.output, str(self.folder / "anchors.json"))

    def test_main_refuses_wrong_argument_count_and_other_hosts(self):
        for arguments in ([], [str(self.output), "extra"]):
            with self.subTest(arguments=arguments), self.assertRaisesRegex(ValueError, "single output directory"):
                self.main(*arguments)
        with self.assertRaisesRegex(ValueError, "requires macOS"):
            self.main(str(self.output), platform="linux")

    def test_main_refuses_to_start_where_custody_or_private_input_is_visible(self):
        self.assertEqual(set(builder.CUSTODY), {
            "FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY", "FORIT_DICTATE_CAPABILITY_READY_FD",
            "FORIT_DICTATE_CAPABILITY_INPUT_FD", "FORIT_DICTATE_CAPABILITY_FINGERPRINT"})
        for name in builder.CUSTODY:
            for value in ("/synthetic/value", ""):
                with self.subTest(name=name, value=value), self.assertRaisesRegex(ValueError, "is visible"):
                    self.main(str(self.output), **{name: value})

    def test_tools_and_candidate_receive_a_fixed_small_environment(self):
        inherited = dict(self.environment, DEVELOPER_DIR="/synthetic/Xcode.app", LANG="C",
                         FORIT_GATE_RUN="/synthetic/gate", GIT_DIR="/elsewhere/.git", SWIFTPM_SETTING="1",
                         FORIT_REPLAY_ANCHORS="/synthetic/anchors.json")
        real = subprocess.Popen
        with mock.patch.dict(builder.os.environ, inherited, clear=True), \
                mock.patch.object(builder.subprocess, "Popen", side_effect=real) as started:
            shown = builder.run(self.folder, "/usr/bin/env")
            self.assertEqual(builder.run(self.folder, "/bin/sh", "-c", "echo ' output '; pwd; echo hidden >&2"),
                             "output \n" + str(self.folder))
            with self.assertRaisesRegex(ValueError, "sh failed during replay preparation"):
                builder.run(self.folder, "/bin/sh", "-c", "echo partial; exit 3")
        expected = {"HOME": str(self.folder), "TMPDIR": str(self.folder), "LANG": "C",
                    "DEVELOPER_DIR": "/synthetic/Xcode.app", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
        self.assertEqual(dict(line.split("=", 1) for line in shown.splitlines()), expected)
        (argv,), options = started.call_args_list[0]
        self.assertEqual(argv, ("/usr/bin/env",))
        self.assertEqual(options["env"], expected)
        self.assertEqual(options["cwd"], self.folder)
        self.assertEqual((options["stdin"], options["stderr"]), (subprocess.DEVNULL, subprocess.DEVNULL))
        self.assertTrue(options["start_new_session"])

    def stopped_tool(self, script):
        """Run a tool that starts a child of its own, and stop the build while both run."""
        previous = {each: signal.getsignal(each) for each in builder.SIGNALS}
        self.addCleanup(lambda: [signal.signal(each, handler) for each, handler in previous.items()])
        self.addCleanup(builder.STOP.clear)
        builder.STOP.clear()
        builder.guard()
        ready = self.folder / "ready"
        real = builder.check

        def stop_once_both_run():
            if ready.exists() and not builder.STOP:
                os.kill(os.getpid(), signal.SIGTERM)
            real()

        started = time.monotonic()
        with mock.patch.dict(builder.os.environ, self.environment, clear=True), \
                mock.patch.object(builder, "check", side_effect=stop_once_both_run):
            with self.assertRaises(builder.Stopped):
                builder.run(self.folder, "/bin/sh", "-c", script)
        self.assertLess(time.monotonic() - started, 20)
        return [int(number) for number in (self.folder / "pids").read_text().split()]

    def gone(self, pid):
        for _ in range(100):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return True
            # A killed child of a killed tool is collected by the system a moment later.
            try:
                if Path("/proc/%d/stat" % pid).read_text().rsplit(")", 1)[1].split()[0] == "Z":
                    return True
            except OSError:
                pass
            time.sleep(0.1)
        return False

    def test_stop_takes_a_running_tool_and_everything_it_started(self):
        tool, child = self.stopped_tool(
            "/bin/sleep 300 & echo $$ $! > pids.new; mv pids.new pids; : > ready; wait; echo finished > finished")
        self.assertTrue(self.gone(tool))
        self.assertTrue(self.gone(child))
        self.assertFalse((self.folder / "finished").exists())
        # The tool ran in a process group of its own, not in the group of the build.
        self.assertNotEqual(tool, os.getpgrp())

    def test_stop_noted_as_a_tool_ends_still_stops_the_build(self):
        # The tool ends by itself in the same moment; its success does not hide the stop.
        self.stopped_tool("echo $$ $$ > pids; : > ready; exit 0")

    def test_provenance_reads_drop_git_redirection_and_replacement_objects(self):
        inherited = {"PATH": "/usr/bin:/bin", "GIT_DIR": "/elsewhere/.git", "GIT_WORK_TREE": "/elsewhere",
                     "GIT_OBJECT_DIRECTORY": "/elsewhere/objects", "GIT_CONFIG_COUNT": "1"}
        done = subprocess.CompletedProcess([], 0, b"blob", b"")
        with mock.patch.dict(builder.os.environ, inherited, clear=True), \
                mock.patch.object(builder.subprocess, "run", return_value=done) as run:
            self.assertEqual(builder.git(Path("/checkout"), "cat-file", "blob", HEAD + ":x"), b"blob")
        (argv,), options = run.call_args
        self.assertEqual(argv, ["/usr/bin/git", "--no-replace-objects", "-C", "/checkout",
                                "cat-file", "blob", HEAD + ":x"])
        self.assertEqual(options["env"], {"PATH": "/usr/bin:/bin", "GIT_TERMINAL_PROMPT": "0"})
        failed = subprocess.CompletedProcess([], 128, b"", b"")
        with mock.patch.object(builder.subprocess, "run", return_value=failed):
            with self.assertRaisesRegex(ValueError, "could not read the product checkout"):
                builder.git(Path("/checkout"), "rev-parse", "HEAD")


class PublicSourceTests(unittest.TestCase):
    """This repository is public. The replay files in it hold source and whole-file digests only."""
    FILES = ("Package.swift", "README.md", "Sources/DictateReplay/CompanyArm.swift",
             "Sources/DictateReplay/DecoderSpanEvidence.swift", "Sources/DictateReplay/Imports.swift",
             "Sources/DictateReplay/Replay.swift", "Sources/DictateReplay/StageCounts.swift",
             "alias-text/main.swift", "anchors.sha256", "qualification.json", "reference.json")

    def test_replay_folder_holds_the_reviewed_files_and_no_anchors(self):
        folder = ROOT / "forit/replay"
        found = sorted(str(path.relative_to(folder)) for path in folder.rglob("*") if path.is_file())
        self.assertEqual(found, sorted(self.FILES))

    def test_builder_reads_anchors_only_from_the_launcher_location(self):
        source = (ROOT / "scripts/forit-replay-builder.py").read_text()
        self.assertNotIn('RECIPE + "anchors.json"', source)
        self.assertIn('read(RECIPE + "anchors.sha256")', source)
        for name in ("codesign", "notarytool", "security ", "FORIT_CODESIGN_IDENTITY"):
            self.assertNotIn(name, source)

    def test_replay_files_name_no_internal_location(self):
        internal = re.compile(r"\b10\.\d{1,3}\.\d{1,3}\.\d{1,3}\b|/home/|/Users/|handoffs|msg_[0-9a-f]|"
                              r"ctx_[0-9a-f]|[A-Za-z0-9._-]+@[A-Za-z0-9-]+\.[a-z]{2,}")
        paths = [ROOT / "forit/replay" / name for name in self.FILES]
        paths += [ROOT / "scripts" / name for name in ("forit-build-replay.sh", "forit-replay-builder.py")]
        for path in paths:
            with self.subTest(path=path.name):
                self.assertIsNone(internal.search(path.read_text()))


if __name__ == "__main__":
    unittest.main()
