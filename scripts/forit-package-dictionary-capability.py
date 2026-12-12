"""Install the read-only ForIT dictionary capability before signing the distribution app."""
import os
import plistlib
import sys
from pathlib import Path

RESOURCE = "ForITCompanyDictionaryCapability.plist"
TENANT = "f0817001-0001-0001-0001-000000000001"


def read_grant(stream):
    data = stream.read(4097)
    if not 32 <= len(data) <= 4096 or not data.startswith(b"fspk_"):
        raise ValueError
    if any(byte < 33 or byte > 126 for byte in data):
        raise ValueError
    return {"schemaVersion": 1, "companyId": TENANT, "readCapability": data.decode("ascii")}


def install(stream, resources):
    grant = read_grant(stream)
    with (resources / RESOURCE).open("xb") as output:
        os.fchmod(output.fileno(), 0o644)
        plistlib.dump(grant, output, fmt=plistlib.FMT_BINARY)


if __name__ == "__main__":
    try:
        if len(sys.argv) != 2:
            raise ValueError
        install(sys.stdin.buffer, Path(sys.argv[1]))
    except (OSError, ValueError):
        sys.exit("Invalid or unavailable private company dictionary release input.")
