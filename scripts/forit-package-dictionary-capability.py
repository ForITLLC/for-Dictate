"""Own the private launcher pipes for the duration of a signed Dictate build."""
import os
import sys

PREFIX = "FORIT_DICTATE_CAPABILITY_"
READY = os.environ.pop(PREFIX + "READY_FD", "")
INPUT = os.environ.pop(PREFIX + "INPUT_FD", "")
FINGERPRINT = os.environ.pop(PREFIX + "FINGERPRINT", "")

import fcntl
import hashlib
import hmac
from pathlib import Path
import plistlib
import re
import resource
import select
import stat
import subprocess
import tempfile
import time

RESOURCE = "ForITCompanyDictionaryCapability.plist"
TENANT = "f0817001-0001-0001-0001-000000000001"
SIGNAL = b"DICTATE-CAPABILITY-READY-1\n"
DEADLINE_SECONDS = 90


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


def release(build):
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    if not re.fullmatch(r"[1-9][0-9]*", build) or not re.fullmatch(r"[a-f0-9]{12}", FINGERPRINT):
        raise ValueError
    root = Path(__file__).resolve().parents[1]
    adapter = ["/bin/bash", "scripts/forit-mini-release.sh", build]
    with os.fdopen(pipe_fd(READY, os.O_WRONLY), "wb", buffering=0) as ready, \
         os.fdopen(pipe_fd(INPUT, os.O_RDONLY), "rb", buffering=0) as source:
        output = root / "build"
        output.mkdir(exist_ok=True)
        if output.resolve(strict=True) != output:
            raise ValueError
        with tempfile.TemporaryDirectory(prefix=".forit-distribution.", dir=output) as folder:
            work = Path(folder) / "payload"
            work.mkdir(mode=0o700)
            env = dict(os.environ, FORIT_DICTATE_RELEASE_WORK=str(work))
            # Neither launcher descriptor nor its metadata enters any child.
            prepare = subprocess.run(adapter, cwd=root, close_fds=True,
                                     env=dict(env, FORIT_DICTATE_RELEASE_PHASE="prepare"))
            if prepare.returncode:
                return prepare.returncode
            commit, version = (work / "prepared").read_text(encoding="ascii").splitlines()
            if not re.fullmatch("[a-f0-9]{40}", commit) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version):
                raise ValueError
            result = 1
            try:
                install(ready, source, work / "image/ForIT Dictate.app/Contents/Resources")
                result = subprocess.run(adapter, cwd=root, close_fds=True,
                                        env=dict(env, FORIT_DICTATE_RELEASE_PHASE="sign",
                                                 FORIT_SOURCE_COMMIT=commit)).returncode
                return result
            finally:
                # Delivery failures and early sign checks occur between the two
                # shell exit traps. Bind their failure to the prepared source.
                ready.close()
                source.close()
                evidence = output / "forit-release"
                if result and not (evidence / "release-evidence.log").exists():
                    subprocess.run([sys.executable, "-I", "-B", "scripts/forit-release-evidence.py",
                                    "--output", str(evidence), "--commit", commit, "--version", version,
                                    "--build", build, "--exit-code", str(max(1, result))],
                                   cwd=root, close_fds=True, check=True)


if __name__ == "__main__":
    try:
        if len(sys.argv) != 2:
            raise ValueError
        sys.exit(release(sys.argv[1]))
    except (OSError, ValueError, OverflowError, subprocess.CalledProcessError):
        sys.exit("Invalid or unavailable private company dictionary release input.")
