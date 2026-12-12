"""Install the read-only ForIT dictionary capability before signing the distribution app."""
import os
import plistlib
import sys
from pathlib import Path

RESOURCE = "ForITCompanyDictionaryCapability.plist"
TENANT = "f0817001-0001-0001-0001-000000000001"


def install(source, resources):
    with source.open("rb") as release_input:
        data = release_input.read(8193)
    if len(data) > 8192:
        raise ValueError
    grant = plistlib.loads(data)
    if not isinstance(grant, dict) or grant.keys() != {"schemaVersion", "companyId", "readCapability"}:
        raise ValueError
    token = grant["readCapability"]
    if (type(grant["schemaVersion"]) is not int or grant["schemaVersion"] != 1
            or grant["companyId"] != TENANT or not isinstance(token, str)
            or not 1 <= len(token) <= 4096 or not all(33 <= ord(c) <= 126 for c in token)):
        raise ValueError
    with (resources / RESOURCE).open("xb") as output:
        os.fchmod(output.fileno(), 0o644)
        plistlib.dump(grant, output, fmt=plistlib.FMT_BINARY)


if __name__ == "__main__":
    try:
        install(Path(sys.argv[1]), Path(sys.argv[2]))
    except (IndexError, OSError, ValueError, TypeError, plistlib.InvalidFileException):
        sys.exit("Invalid or unavailable private company dictionary release input.")
