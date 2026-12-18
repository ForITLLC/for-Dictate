"""Build and qualify the DictateReplay candidate of this product commit.

Entry: scripts/forit-build-replay.sh OUTPUT. The launcher runs it in a fresh product
checkout before any signing keychain exists, with FORIT_SOURCE_COMMIT naming that
checkout's commit and FORIT_REPLAY_ANCHORS naming the private anchors file. Everything is
built and checked in a private work directory beside OUTPUT. Only a qualified executable
is moved into OUTPUT, as its one file, by a rename on the same file system. On any failure
OUTPUT stays empty. The work directory is removed on every way out, a stop signal included.
"""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import struct
import sys
import subprocess
import tempfile
import time


RECIPE = "forit/replay/"
LOCK = "VoiceInk.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
ASR = "VoiceInk/Infrastructure/Providers/Transcription/FluidAudio/FluidAudioTranscriptionService.swift"
TARGET = "Sources/DictateReplay/"
HELPERS = ("CompanyArm", "StageCounts", "Replay", "DecoderSpanEvidence", "Imports")
ALIAS = ("CompanyDictionarySnapshot", "CompanySpellingRules", "SharedVocabulary", "SharedVocabularyCatalogLock")
NAME = "DictateReplay"
ANCHORS = "FORIT_REPLAY_ANCHORS"
ANCHORS_LIMIT = 1024 * 1024
# This step compiles and runs fresh code. It refuses to start where signing custody,
# a notary key or the private app input is visible.
CUSTODY = ("FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY", "FORIT_DICTATE_CAPABILITY_READY_FD",
           "FORIT_DICTATE_CAPABILITY_INPUT_FD", "FORIT_DICTATE_CAPABILITY_FINGERPRINT")


POLL_SECONDS = 0.2
SIGNALS = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
STOP = []


class Stopped(Exception):
    """A stop signal arrived. Unwinding removes the work directory and leaves OUTPUT empty."""


def stop(number, _frame):
    # Only note it. Nothing is interrupted at an arbitrary point, so no step of the
    # removal can be cut short: the build asks at each step and while a tool runs.
    STOP.append(number)


def guard():
    for each in SIGNALS:
        signal.signal(each, stop)


def check():
    if STOP:
        raise Stopped(STOP[0])


def remove(path):
    """Remove this run's work directory. A tool that is still exiting may write once more."""
    def writable(_function, target, _error):
        # Open a closed directory inside the work directory for the next pass. Nothing
        # outside the work directory is changed.
        try:
            if target != path:
                os.chmod(os.path.dirname(target), 0o700)
            if os.path.isdir(target) and not os.path.islink(target):
                os.chmod(target, 0o700)
        except OSError:
            pass
    for attempt in range(50):
        if not os.path.lexists(path):
            return
        if attempt:
            time.sleep(0.1)
        shutil.rmtree(path, onerror=writable)
    require(not os.path.lexists(path), "the private work directory could not be removed")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def private_anchors(location, copy, pin):
    """Copy the anchors into the work directory and accept only the pinned bytes.

    The anchors are private and are not part of this repository. Product source pins
    their whole-file SHA-256 and nothing finer.
    """
    require(re.fullmatch("[0-9a-f]{64}", pin), "the pinned anchors digest is malformed")
    require(isinstance(location, str) and location.startswith("/"),
            ANCHORS + " must be the absolute path of the anchors file")
    refusal = ANCHORS + " does not name a readable regular file"
    try:
        fd = os.open(location, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        raise ValueError(refusal) from None
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), refusal)
        data = b""
        while len(data) <= ANCHORS_LIMIT:
            block = os.read(fd, ANCHORS_LIMIT + 1 - len(data))
            if not block:
                break
            data += block
    finally:
        os.close(fd)
    require(len(data) <= ANCHORS_LIMIT, "the anchors file is too large")
    with open(copy, "xb") as target:
        target.write(data)
    # Judge the private copy, the bytes the build will use, not the launcher's file.
    data = copy.read_bytes()
    require(sha(data) == pin, "the anchors file does not match the digest pinned in product source")
    return data


def stage(work, source, read, anchor_data):
    """Read only reviewed blobs. The source in the qualification protocol is this job's commit."""
    require(re.fullmatch("[0-9a-f]{40}", source), "invalid source")
    reference = json.loads(read(RECIPE + "reference.json"))
    binding = json.loads(read(RECIPE + "qualification.json"))
    binding["candidateSource"] = source
    sdk = binding["sdks"]["candidate"]
    anchors = json.loads(anchor_data)
    lock_bytes = read(LOCK)
    require(sha(lock_bytes) == reference["appLockSHA256"] and
            sha(read(ASR)) == reference["productionASRSHA256"], "production ASR or lock changed")
    lock = json.loads(lock_bytes)
    lock["pins"] = [pin for pin in lock["pins"] if pin["identity"] == "fluidaudio"]
    require(len(lock["pins"]) == 1 and lock["pins"][0]["state"]["revision"] == sdk,
            "production SDK differs from replay")
    (work / "Package.resolved").write_bytes(canonical(lock) + b"\n")
    (work / TARGET).mkdir(parents=True)
    (work / "alias-text").mkdir()
    for path in ["Package.swift", "alias-text/main.swift"] + [TARGET + name + ".swift" for name in HELPERS]:
        (work / path).write_bytes(read(RECIPE + path))
    for path, expected in reference["appFiles"].items():
        data = read(path)
        require(sha(data) == expected, "shipping source changed: " + path)
        name = Path(path).name
        (work / TARGET / name).write_bytes(data)
        if Path(path).stem in ALIAS:
            (work / "alias-text" / name).write_bytes(data)

    # Regenerate the two source-dependent records. The only fixture data here are digests.
    admission = sha(canonical(binding) + b"\n")
    fields = dict(role="candidate", source=source, sdk=sdk, dto=binding["dtoSHA256"],
                  binding=admission, decoderPlan=binding["decoderPlanSHA256"],
                  anchorData=base64.b64encode(canonical(anchors)).decode("ascii"))
    declarations = "; ".join(f'static let {key} = "{value}"' for key, value in fields.items())
    generated = TARGET + "Build.swift"
    (work / generated).write_text("enum Build { " + declarations + " }\n")
    files = {str(p.relative_to(work)): sha(p.read_bytes()) for p in work.rglob("*.swift")}
    expected = reference["packetSources"]
    require(len(reference["appFiles"]) == 11 and len(files) == 23 and files.keys() == expected.keys(),
            "replay source set changed")
    require(all(files[k] == expected[k] for k in files if k != generated), "replay source changed")
    return {"source": source, "binding": binding, "bindingSHA256": admission,
            "packetSources": files, "appFiles": reference["appFiles"],
            "appLockSHA256": reference["appLockSHA256"], "productionASRSHA256": reference["productionASRSHA256"]}


def run(work, *args):
    # Never pass the anchors location, distribution inputs or signing configuration to
    # SwiftPM or the candidate.
    env = {k: os.environ[k] for k in ("HOME", "TMPDIR", "DEVELOPER_DIR", "LANG") if k in os.environ}
    env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    check()
    # Its own process group: a stop takes the tool and everything it started, so nothing
    # is left writing into the work directory while it is removed.
    with subprocess.Popen(args, cwd=work, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, start_new_session=True) as process:
        try:
            while True:
                try:
                    output = process.communicate(timeout=POLL_SECONDS)[0]
                    break
                except subprocess.TimeoutExpired:
                    check()
        except BaseException:
            # Not yet collected, so the group number still belongs to this tool.
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except OSError:
                    process.kill()
            raise
    check()
    require(process.returncode == 0, Path(args[0]).name + " failed during replay preparation")
    return output.decode().strip()


def git(root, *args):
    # Provenance reads ignore inherited Git redirection and replacement objects.
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env["GIT_TERMINAL_PROMPT"] = "0"
    result = subprocess.run(["/usr/bin/git", "--no-replace-objects", "-C", str(root), *args],
                            env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)
    require(result.returncode == 0, "git could not read the product checkout")
    return result.stdout


def build(root, commit, output, anchors):
    require(isinstance(commit, str) and re.fullmatch("[0-9a-f]{40}", commit),
            "FORIT_SOURCE_COMMIT must be the full product commit")
    require(output.is_absolute(), "absolute output directory required")
    try:
        fd = os.open(output, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        raise ValueError("expected an empty private output directory") from None
    published = False
    try:
        check()
        info = os.fstat(fd)
        require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700
                and not os.listdir(fd), "expected an empty private output directory")
        require(git(root, "rev-parse", "HEAD").decode().strip() == commit,
                "the checkout is not at FORIT_SOURCE_COMMIT")
        require(not git(root, "status", "--porcelain", "--untracked-files=all"), "dirty product checkout")

        def read(path):
            return git(root, "cat-file", "blob", commit + ":" + path)

        # A private sibling of the output directory, so the final move is a rename.
        tmp = tempfile.mkdtemp(dir=output.parent, prefix=".replay-")
        try:
            private = Path(tmp).resolve()
            require(stat.S_IMODE(os.lstat(private).st_mode) == 0o700, "private work directory unavailable")
            pin = read(RECIPE + "anchors.sha256").decode("ascii", "replace").strip()
            anchor_data = private_anchors(anchors, private / "anchors.json", pin)
            work = private / "package"
            work.mkdir()
            evidence = qualify(work, commit, read, anchor_data)
            check()
            published = True
            publish(work / NAME, fd, evidence["unsignedSHA256"])
        finally:
            remove(tmp)
        # A stop noted at any moment up to here ends the run with nothing left behind.
        check()
        return evidence
    except BaseException:
        # A failed or stopped run never leaves an executable behind, even one it had just moved in.
        if published:
            try:
                os.unlink(NAME, dir_fd=fd)
            except OSError:
                pass
        raise
    finally:
        os.close(fd)


def publish(candidate, fd, digest):
    """Move the qualified executable in as the only file, then check it through the held directory.

    The move is a rename. Across file systems a rename fails and the run refuses; it never copies.
    """
    expected = candidate.lstat()
    require(not os.listdir(fd), "output directory changed during the build")
    try:
        os.rename(candidate, NAME, dst_dir_fd=fd)
    except OSError:
        raise ValueError("the qualified executable could not be renamed into the output directory") from None
    try:
        found = os.stat(NAME, dir_fd=fd, follow_symlinks=False)
        require((found.st_dev, found.st_ino) == (expected.st_dev, expected.st_ino)
                and stat.S_ISREG(found.st_mode) and found.st_nlink == 1
                and stat.S_IMODE(found.st_mode) == 0o700 and os.listdir(fd) == [NAME],
                "output directory changed during the build")
        held = os.open(NAME, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=fd)
        with os.fdopen(held, "rb") as stream:
            require(sha(stream.read()) == digest, "candidate changed while it was published")
    except (OSError, ValueError):
        # Never leave an executable this run cannot vouch for.
        try:
            os.unlink(NAME, dir_fd=fd)
        except OSError:
            pass
        raise


def qualify(work, commit, read, anchor_data):
    evidence = stage(work, commit, read, anchor_data)
    sdk = evidence["binding"]["sdks"]["candidate"]
    run(work, "/usr/bin/xcrun", "swift", "build", "--disable-keychain", "-c", "release", "--jobs", "2")
    pins = json.loads((work / "Package.resolved").read_bytes())["pins"]
    allowed = {p["identity"]: (p["location"], p["state"]["revision"])
               for p in json.loads(read(LOCK))["pins"]}
    require([p["state"]["revision"] for p in pins if p["identity"] == "fluidaudio"] == [sdk]
            and all(allowed.get(p["identity"]) == (p["location"], p["state"]["revision"])
                    for p in pins), "resolved replay dependencies differ from production")
    built = work / ".build/release" / NAME
    require(built.is_file() and not built.is_symlink() and work in built.resolve().parents,
            "missing or external replay executable")
    output = work / NAME
    with built.open("rb") as src, output.open("xb") as dst:
        shutil.copyfileobj(src, dst)
    output.chmod(0o700)
    with output.open("rb") as stream:
        header = stream.read(32)
    require(len(header) == 32 and struct.unpack_from("<II4xI", header) == (0xfeedfacf, 0x0100000c, 2),
            "expected a thin arm64 Mach-O executable")
    unsigned = sha(output.read_bytes())
    libraries = run(work, "/usr/bin/otool", "-L", str(output)).splitlines()[1:]
    require(libraries and all(line.strip().startswith(("/usr/lib/", "/System/Library/"))
                              for line in libraries), "unexpected replay dependency")
    identity = f'IDENTITY candidate {commit} {sdk} {evidence["bindingSHA256"]}'
    require(run(work, str(output), "--identity") == identity, "replay identity mismatch")
    require(run(work, str(output), "--self-test") == "SELFTEST candidate", "replay self-test failed")
    require(not output.is_symlink() and output.stat().st_nlink == 1 and sha(output.read_bytes()) == unsigned,
            "candidate changed during qualification")
    evidence["unsignedSHA256"] = unsigned
    evidence["unsignedBytes"] = output.stat().st_size
    return evidence


def main():
    require(len(sys.argv) == 2, "expected a single output directory")
    require(sys.platform == "darwin", "replay qualification requires macOS")
    require(not any(name in os.environ for name in CUSTODY),
            "signing custody or private app input is visible; the replay build runs before either exists")
    build(Path(__file__).resolve().parents[1], os.environ.get("FORIT_SOURCE_COMMIT"), Path(sys.argv[1]),
          os.environ.get(ANCHORS))


def entry():
    guard()
    try:
        main()
    except Stopped as stopped:
        print("Replay qualification failed: stopped by signal", int(stopped.args[0]), file=sys.stderr)
        return 128 + int(stopped.args[0])
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        print("Replay qualification failed:", " ".join(str(error).split()), file=sys.stderr)
        return 1
    except Exception as error:  # One plain line, whatever went wrong.
        print("Replay qualification failed: unexpected", type(error).__name__, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(entry())
