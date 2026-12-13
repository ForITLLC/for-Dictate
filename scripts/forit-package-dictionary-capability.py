"""Own the private launcher pipes for the deliver phase of a Dictate release.

The launcher's earlier prepare call built and verified the app without a keychain.
This phase never compiles. It checks what prepare left, installs the grant in the
staged app, runs the sign stage and removes the staging directory on every exit.

Between the two phases the launcher hashes the prepared app and binds it to its job.
`--verify-prepared BUILD` checks the prepared app against those bindings before the
launcher opens the keychain. Deliver repeats the same check before it asks for the grant.
"""
import os
import sys

PREFIX = "FORIT_DICTATE_CAPABILITY_"
# Taken out of the environment before anything else loads, and remembered: the
# prepared-app check refuses to run where any of them was visible, even empty.
SEEN = {name: os.environ.pop(name, None) for name in
        (PREFIX + "READY_FD", PREFIX + "INPUT_FD", PREFIX + "FINGERPRINT", "FORIT_DICTATE_RELEASE_PHASE")}
READY = SEEN[PREFIX + "READY_FD"] or ""
INPUT = SEEN[PREFIX + "INPUT_FD"] or ""
FINGERPRINT = SEEN[PREFIX + "FINGERPRINT"] or ""
PHASE = SEEN["FORIT_DICTATE_RELEASE_PHASE"] or ""

import fcntl
import hashlib
import hmac
import json
from pathlib import Path
import plistlib
import re
import resource
import select
import shutil
import stat
import subprocess
import time

RESOURCE = "ForITCompanyDictionaryCapability.plist"
TENANT = "f0817001-0001-0001-0001-000000000001"
SIGNAL = b"DICTATE-CAPABILITY-READY-1\n"
DEADLINE_SECONDS = 90
APP = "ForIT Dictate.app"
BUNDLE_ID = "io.forit.dictate"
CUSTODY = ("FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY")


def pipe_fd(number, mode):
    if not re.fullmatch(r"[1-9][0-9]*", number):
        raise ValueError
    fd = int(number)
    if fd < 3 or not stat.S_ISFIFO(os.fstat(fd).st_mode):
        raise ValueError
    os.set_inheritable(fd, False)
    if fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE != mode:
        raise ValueError
    os.set_blocking(fd, False)
    return fd


def read_frame(fd, deadline):
    # Bound the entire exchange, including EOF. Never wait for a second frame.
    data = bytearray()
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            raise ValueError
        block = os.read(fd, 261 - len(data))
        if time.monotonic() >= deadline:
            raise ValueError
        if not block:
            break
        data.extend(block)
        if len(data) >= 4:
            size = int.from_bytes(data[:4], "big")
            if not 1 <= size <= 256 or len(data) > 4 + size:
                raise ValueError
    if len(data) < 4 or len(data) != 4 + int.from_bytes(data[:4], "big"):
        raise ValueError
    token = data[4:]
    if not re.fullmatch(rb"fspk_[A-Za-z0-9_-]{27,251}", token):
        raise ValueError
    if not hmac.compare_digest(hashlib.sha256(token).hexdigest()[:12], FINGERPRINT):
        raise ValueError
    return token.decode("ascii")


def install(ready, source, resources):
    if resources.resolve(strict=True) != resources or not resources.is_dir():
        raise ValueError
    target = resources / RESOURCE
    if os.path.lexists(target):
        raise ValueError
    deadline = time.monotonic() + DEADLINE_SECONDS
    if os.write(ready.fileno(), SIGNAL) != len(SIGNAL):
        raise ValueError
    ready.close()
    with source:
        token = read_frame(source.fileno(), deadline)
    # The input is closed before writing the only copy, inside the staged app.
    with target.open("xb") as output:
        os.fchmod(output.fileno(), 0o644)
        plistlib.dump({"schemaVersion": 1, "companyId": TENANT, "readCapability": token},
                      output, fmt=plistlib.FMT_BINARY)


def private_directory(path):
    """A real directory of the job user that nobody else can enter. Links are refused."""
    info = os.lstat(path)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError


def checkout_head(root):
    # Provenance read without inherited Git redirection or replacement objects.
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    result = subprocess.run(["/usr/bin/git", "--no-replace-objects", "-C", str(root), "rev-parse", "HEAD"],
                            env=env, close_fds=True, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)
    if result.returncode:
        raise ValueError
    return result.stdout.decode("ascii").strip()


def file_bytes(path, expected):
    """Blocks of a regular file. The name itself is never followed as a link."""
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or (info.st_dev, info.st_ino) != (expected.st_dev, expected.st_ino):
            raise ValueError
        yield from iter(lambda: stream.read(1 << 20), b"")


def tree_rows(image):
    """One row per entry below the image root: [path, kind, mode, value].

    path is relative to the root with "/" between parts, as the file system decodes it.
    kind is "file", "dir" or "link"; anything else refuses. mode is the entry's own
    permission bits. value is the SHA-256 of a file's bytes, the exact text of a link,
    and empty for a directory. No link is followed. Rows are in code point order of path.
    """
    rows = []
    pending = [(image, "")]
    while pending:
        directory, prefix = pending.pop()
        with os.scandir(directory) as entries:
            names = [entry.name for entry in entries]
        for name in names:
            path = directory + "/" + name
            info = os.lstat(path)
            mode = stat.S_IMODE(info.st_mode)
            if stat.S_ISLNK(info.st_mode):
                rows.append([prefix + name, "link", mode, os.readlink(path)])
            elif stat.S_ISDIR(info.st_mode):
                rows.append([prefix + name, "dir", mode, ""])
                pending.append((path, prefix + name + "/"))
            elif stat.S_ISREG(info.st_mode):
                digest = hashlib.sha256()
                for block in file_bytes(path, info):
                    digest.update(block)
                rows.append([prefix + name, "file", mode, digest.hexdigest()])
            else:
                raise ValueError
    return sorted(rows, key=lambda row: row[0])


def tree_digest(rows):
    return hashlib.sha256(json.dumps(rows, ensure_ascii=True, separators=(",", ":")).encode("ascii")).hexdigest()


def staging_named(root):
    """Exactly the name prepare was given: build/.forit-distribution.<name>/payload in this checkout."""
    output = root / "build"
    named = os.environ.get("FORIT_DICTATE_RELEASE_WORK", "")
    work = Path(named)
    if str(work) != named or work.name != "payload" or work.parent.parent != output or \
            not re.fullmatch(r"\.forit-distribution\.[a-zA-Z0-9_-]+", work.parent.name):
        raise ValueError
    return output, work


def prepared(root, output, work, build):
    """Check what prepare left against the launcher's bindings. Reads only; changes nothing."""
    gate = os.environ.get("FORIT_GATE_RUN", "")
    if not gate.startswith("/") or not os.path.isfile(gate + "/lane"):
        raise ValueError
    source = os.environ.get("FORIT_SOURCE_COMMIT", "")
    job = os.environ.get("FORIT_DICTATE_RELEASE_JOB_ID", "")
    packaging = os.environ.get("FORIT_DICTATE_PACKAGING_COMMIT", "")
    expected = os.environ.get("FORIT_DICTATE_INPUT_SHA256", "")
    if not re.fullmatch(r"[1-9][0-9]*", build) or not re.fullmatch(r"[0-9a-f]{40}", source) or \
            not re.fullmatch(r"apple-for-Dictate-" + source[:12] + r"-[0-9a-f]{12}", job) or \
            not re.fullmatch(r"[0-9a-f]{40}", packaging) or not re.fullmatch(r"[0-9a-f]{64}", expected):
        raise ValueError
    if output.resolve(strict=True) != output:
        raise ValueError
    # Use only what the prepare call created for this job.
    private_directory(work.parent)
    private_directory(work)
    marker = work / "prepared"
    if not stat.S_ISREG(os.lstat(marker).st_mode):
        raise ValueError
    commit, version = marker.read_text(encoding="ascii").splitlines()
    if not re.fullmatch("[a-f0-9]{40}", commit) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version):
        raise ValueError
    # The app was prepared from this checkout's commit, the one the launcher admitted.
    if commit != source or commit != checkout_head(root):
        raise ValueError
    # The image holds the app and nothing else, and its whole tree is the one the launcher hashed.
    image = str(work / "image")
    if not stat.S_ISDIR(os.lstat(image).st_mode) or os.listdir(image) != [APP] or \
            not stat.S_ISDIR(os.lstat(image + "/" + APP).st_mode):
        raise ValueError
    rows = tree_rows(image)
    if not hmac.compare_digest(tree_digest(rows), expected):
        raise ValueError
    entries = {row[0]: row for row in rows}
    plist = entries.get(APP + "/Contents/Info.plist", [None, None])
    if entries.get(APP + "/Contents", [None, None])[1] != "dir" or plist[1] != "file":
        raise ValueError
    path = image + "/" + APP + "/Contents/Info.plist"
    data = b"".join(file_bytes(path, os.lstat(path)))
    if hashlib.sha256(data).hexdigest() != plist[3]:
        raise ValueError
    try:
        info = plistlib.loads(data)
    except Exception:
        raise ValueError from None
    number = info.get("CFBundleVersion") if isinstance(info, dict) else None
    if type(number) not in (str, int) or str(number) != build or info.get("CFBundleIdentifier") != BUNDLE_ID or \
            info.get("CFBundleShortVersionString") != version:
        raise ValueError
    return {"jobID": job, "productCommit": commit, "packagingCommit": packaging, "inputSHA256": expected}, version


def verify(build):
    """The launcher's check between the phases. It asks for nothing, signs nothing and removes nothing."""
    if any(value is not None for value in SEEN.values()) or any(name in os.environ for name in CUSTODY):
        raise ValueError
    root = Path(__file__).resolve().parents[1]
    output, work = staging_named(root)
    proof, _ = prepared(root, output, work, build)
    return json.dumps(dict(status="READY", **proof))


def discard(output, staging):
    """Every exit of deliver removes this job's staging directory, whatever state it is in."""
    try:
        if output.resolve(strict=True) != output:
            return
        if stat.S_ISDIR(os.lstat(staging).st_mode):
            shutil.rmtree(staging, ignore_errors=True)
        else:
            os.unlink(staging)
    except OSError:
        pass


def release(build):
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    # The former single call, pipes without a phase, compiled with the keychain present.
    if PHASE != "deliver":
        raise ValueError
    root = Path(__file__).resolve().parents[1]
    output, work = staging_named(root)
    try:
        return deliver(root, output, work, build)
    finally:
        discard(output, work.parent)


def deliver(root, output, work, build):
    if not re.fullmatch(r"[1-9][0-9]*", build) or not re.fullmatch(r"[a-f0-9]{12}", FINGERPRINT):
        raise ValueError
    if not os.environ.get("FORIT_CODESIGN_KEYCHAIN"):
        raise ValueError
    adapter = ["/bin/bash", "scripts/forit-mini-release.sh", build]
    with os.fdopen(pipe_fd(READY, os.O_WRONLY), "wb", buffering=0) as ready, \
         os.fdopen(pipe_fd(INPUT, os.O_RDONLY), "rb", buffering=0) as source:
        # The same check the launcher ran before it opened the keychain. The grant is
        # requested only for the prepared app the launcher hashed and bound to this job.
        proof, version = prepared(root, output, work, build)
        commit = proof["productCommit"]
        result = 1
        try:
            install(ready, source, work / "image" / APP / "Contents/Resources")
            # Neither launcher descriptor nor its metadata enters the sign stage.
            result = subprocess.run(adapter, cwd=root, close_fds=True,
                                    env=dict(os.environ, FORIT_DICTATE_RELEASE_WORK=str(work),
                                             FORIT_DICTATE_RELEASE_PHASE="sign",
                                             FORIT_SOURCE_COMMIT=commit)).returncode
            return result
        finally:
            # Delivery failures and early sign checks occur outside the
            # shell exit trap. Bind their failure to the prepared source.
            ready.close()
            source.close()
            evidence = output / "forit-release"
            if result and not (evidence / "release-evidence.log").exists():
                subprocess.run([sys.executable, "-I", "-B", "scripts/forit-release-evidence.py",
                                "--output", str(evidence), "--commit", commit, "--version", version,
                                "--build", build, "--exit-code", str(max(1, result)),
                                "--job-id", proof["jobID"], "--packaging-commit", proof["packagingCommit"],
                                "--input-sha256", proof["inputSHA256"]],
                               cwd=root, close_fds=True, check=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--verify-prepared"]:
        try:
            if len(sys.argv) != 3:
                raise ValueError
            ready = verify(sys.argv[2])
        except (OSError, ValueError, OverflowError, subprocess.CalledProcessError):
            # Nothing on standard output and the staging left as it is for the launcher.
            sys.exit("The prepared Dictate app does not match this release job.")
        print(ready)
        sys.exit(0)
    try:
        if len(sys.argv) != 2:
            raise ValueError
        sys.exit(release(sys.argv[1]))
    except (OSError, ValueError, OverflowError, subprocess.CalledProcessError):
        sys.exit("Invalid or unavailable private company dictionary release input.")
