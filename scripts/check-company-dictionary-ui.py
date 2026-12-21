#!/usr/bin/env python3
"""Finite synthetic native UI check; --plan is deliberately the default."""
import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import time
import zipfile

MAX_PNG = 16 * 1024 * 1024
MAX_SCREENSHOTS = 32 * 1024 * 1024
# The product-owned contract of this check. Every mode, model key, phase, reason,
# schema id, file name and expected value is read from it; this driver holds no
# second copy. scripts/test_forit_company_ui_check.py holds the Swift fixture
# equal to the same file.
CONTRACT_RELATIVE = "forit/company-ui-check-contract.json"
CONTRACT_SCHEMA = "forit.dictate.company-ui-check-contract.v1"
CONTRACT_LIMIT = 64 * 1024
# Known before the manifest can be read; load_contract holds both equal to it.
REFUSED_EXIT = 64
FAILURE_INDEXED = ("schema", "status", "phase", "reason", "interactionCount")
RESULT_LIMIT = 4 * 1024 * 1024
LOG_LIMIT = 1024 * 1024


def git(root, *arguments):
    return subprocess.check_output(["git", "-C", str(root), *arguments], text=True).strip()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def read_bounded(path, limit):
    """Bytes of an ordinary file no larger than limit; None when it is absent.
    A link, another file type, a larger file or a failed read raises ValueError.
    """
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    except OSError as error:
        raise ValueError("unreadable") from error
    try:
        facts = os.fstat(descriptor)
        if not stat.S_ISREG(facts.st_mode) or facts.st_size > limit:
            raise ValueError("not a bounded ordinary file")
        chunks = []
        remaining = limit + 1
        while remaining:
            chunk = os.read(descriptor, remaining)
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
    except OSError as error:
        raise ValueError("unreadable") from error
    finally:
        os.close(descriptor)
    data = b"".join(chunks)
    if len(data) > limit:
        raise ValueError("grew past its bound")
    return data


def strict_json(data):
    def constant(name):
        raise ValueError(name)

    def pairs(items):
        value = dict(items)
        if len(value) != len(items):
            raise ValueError("duplicate key")
        return value

    return json.loads(data.decode("utf-8"), parse_constant=constant, object_pairs_hook=pairs)


class Each:
    """A mapping with free keys whose values all have one shape."""

    def __init__(self, shape):
        self.shape = shape


# The schema of the contract manifest: every key it may carry, and no other.
MODEL = object()
CODE = object()
OUTCOME = {"status": str, "exitCode": CODE, "meaning": str}
CONTRACT_SHAPE = {
    "schema": str, "version": int, "commonRevision": str,
    "entryPoints": {"route": [str], "plan": [str], "driver": str,
                    "requiredEnvironment": {"sourceCommit": str, "gateRun": str, "commonRoot": str}},
    "fixture": {"version": str, "source": str, "sources": [str], "product": str,
                "package": {"swiftToolsVersion": str, "platform": str, "minimumPlatformVersion": int,
                            "swiftLanguageMode": int, "commonProduct": str},
                "bundleIdentifier": str, "infoPlist": {"LSUIElement": bool},
                "arguments": [str], "outputEnvironment": str, "captureEnvironment": str,
                "captureDirectory": str, "captureDirectoryRule": str,
                "sourceCommitEnvironment": str, "appearances": [str], "window": str, "largeWindow": str,
                "largeWindowModes": [str]},
    "modes": Each({"meaning": str, "initialModelState": MODEL, "modelState": MODEL}),
    "accessModes": {"delivered": str, "ended": str},
    "modelState": {"keys": [str], "states": [str], "maximumCount": int},
    "results": {"cell": {"file": str, "schema": str, "keys": [str]},
                "failure": {"file": str, "schema": str}, "failureDetail": {"file": str},
                "capture": [str],
                "receipt": {"file": str, "statusKey": str, "successStatus": str, "cellsKey": str,
                            "cellKeys": [str], "failureKeys": [str]},
                "archive": {"file": str, "cellDirectory": str, "cellMembers": [str], "cellList": str}},
    "outcomes": {"captured": OUTCOME, "failed": OUTCOME, "timedOut": OUTCOME, "interrupted": OUTCOME,
                 "refused": {"exitCode": CODE, "meaning": str}},
    "failureRecord": {"schema": str, "status": str, "required": [str], "optional": [str],
                      "maximumBytes": int, "maximumInteractionCount": int, "phases": [str], "reasons": [str]},
    "driverReasons": Each(str),
    "captureStatus": {"phase": str, "prefix": str, "cases": Each(str)},
}


def conforms(value, shape):
    if shape is str:
        return isinstance(value, str) and 0 < len(value) <= 512 and value.isprintable()
    if shape is int:
        return type(value) is int and 0 < value <= 1 << 20
    if shape is bool:
        return type(value) is bool
    if shape is CODE:
        return type(value) is int and 0 <= value <= 255
    if shape is MODEL:
        return isinstance(value, dict)
    if isinstance(shape, list):
        return (isinstance(value, list) and 0 < len(value) <= 64 and len(set(map(repr, value))) == len(value)
                and all(conforms(item, shape[0]) for item in value))
    if isinstance(shape, Each):
        return (isinstance(value, dict) and 0 < len(value) <= 64
                and all(conforms(key, str) and conforms(item, shape.shape) for key, item in value.items()))
    return (isinstance(value, dict) and set(value) == set(shape)
            and all(conforms(value[key], item) for key, item in shape.items()))


def model_ok(value, keys, states, limit):
    """The first key names the state; every other key is a bounded count."""
    return (isinstance(value, dict) and set(value) == set(keys) and len(value) == len(keys)
            and isinstance(value[keys[0]], str) and value[keys[0]] in states
            and all(type(value[key]) is int and 0 <= value[key] <= limit for key in keys[1:]))


def load_contract(path):
    """The contract manifest and the SHA-256 of its bytes. A manifest with a key
    or value outside its schema raises ValueError; nothing is guessed.
    """
    data = read_bounded(path, CONTRACT_LIMIT)
    if data is None:
        raise ValueError("Contract manifest is missing")
    try:
        value = strict_json(data)
    except RecursionError as error:
        raise ValueError("Contract manifest is nested too deeply") from error
    if not conforms(value, CONTRACT_SHAPE):
        raise ValueError("Contract manifest has a key or value its schema does not allow")
    fixture, model, record, results = value["fixture"], value["modelState"], value["failureRecord"], value["results"]
    modes, reasons, status = value["modes"], record["reasons"], value["captureStatus"]
    required, package, receipt = value["entryPoints"]["requiredEnvironment"], fixture["package"], results["receipt"]
    archive, outcomes = results["archive"], value["outcomes"]
    token = re.compile(r"[a-z]+(?:_[a-z]+)*")
    word = re.compile(r"[A-Za-z][A-Za-z0-9]*")
    variable = re.compile(r"[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*")
    size = re.compile(r"[1-9][0-9]{1,4}x[1-9][0-9]{1,4}")
    files = [results[name]["file"] for name in ("cell", "failure", "failureDetail", "receipt", "archive")]
    paths = [value["entryPoints"]["driver"], fixture["source"], *fixture["sources"], *results["capture"], *files,
             archive["cellDirectory"], archive["cellList"]]
    captures = [Path(relative) for relative in results["capture"]]
    layout = Path(archive["cellDirectory"]).parts
    variables = [*required.values(), fixture["outputEnvironment"], fixture["captureEnvironment"]]
    ended = [item for name, item in outcomes.items() if name != "refused"]
    codes = [item["exitCode"] for item in outcomes.values()]
    rules = {
        "schema and version": value["schema"] == CONTRACT_SCHEMA,
        "common revision": re.fullmatch(r"[0-9a-f]{40}", value["commonRevision"]),
        "mode names": all(re.fullmatch(r"[a-z]+(?:-[a-z]+)*", name) for name in modes),
        "model states": all(model_ok(mode[key], model["keys"], model["states"], model["maximumCount"])
                            for mode in modes.values() for key in ("initialModelState", "modelState")),
        "access modes": set(value["accessModes"].values()) <= set(modes),
        "large window modes": set(fixture["largeWindowModes"]) <= set(modes),
        "placeholders": [item for item in fixture["arguments"] if item.startswith("{")] == ["{mode}", "{appearance}", "{window}"],
        "window sizes": all(size.fullmatch(fixture[key]) for key in ("window", "largeWindow"))
                        and fixture["window"] != fixture["largeWindow"],
        "environment names": all(variable.fullmatch(name) for name in variables) and len(set(variables)) == len(variables)
                             and fixture["sourceCommitEnvironment"] == required["sourceCommit"],
        "package": re.fullmatch(r"[0-9]+\.[0-9]+", package["swiftToolsVersion"])
                   and all(word.fullmatch(name) for name in (package["platform"], package["commonProduct"], fixture["product"])),
        "fixture source": fixture["source"] in fixture["sources"],
        "relative paths": all(not item.startswith("/") and ".." not in item.split("/") for item in paths),
        "capture files": len(captures) == 3 and len({item.parent for item in captures}) == 1 and len(captures[0].parts) == 2,
        "capture directory": captures[0].parts[:1] == (fixture["captureDirectory"],),
        "artifact folder": Path(results["receipt"]["file"]).parent == Path(results["archive"]["file"]).parent != Path("."),
        "failure schema": record["schema"] == results["failure"]["schema"] != results["cell"]["schema"],
        "failure keys": set(FAILURE_INDEXED) <= set(record["required"])
                        and not set(record["required"]) & set(record["optional"]),
        "receipt keys": receipt["statusKey"] != receipt["cellsKey"]
                        and not {receipt["statusKey"], receipt["cellsKey"]} & set(receipt["failureKeys"])
                        and all(word.fullmatch(name) for name in (receipt["statusKey"], receipt["cellsKey"],
                                                                  *receipt["cellKeys"], *receipt["failureKeys"])),
        "outcomes": receipt["successStatus"] == outcomes["captured"]["status"] and outcomes["captured"]["exitCode"] == 0
                    and len(set(codes)) == len(codes) and len({item["status"] for item in ended}) == len(ended)
                    and all(re.fullmatch(r"[A-Z]+(?:_[A-Z]+)*", item["status"]) for item in ended)
                    and outcomes["refused"]["exitCode"] == REFUSED_EXIT,
        "archive layout": len(layout) == 2 and "{" not in layout[0] and re.fullmatch(r"[a-z{}-]+", layout[1])
                          and sorted(re.findall(r"\{[^{}]*\}", layout[1])) == ["{appearance}", "{mode}", "{window}"]
                          and layout[1].count("{") == layout[1].count("}") == 3
                          and set(archive["cellMembers"]) <= {"cell", "failure", "failureDetail", "capture"}
                          and "/" not in archive["cellList"] and archive["cellList"] != layout[0],
        "closed tokens": all(token.fullmatch(item) for item in [*record["phases"], *reasons, *value["driverReasons"]]),
        "driver reasons": not set(value["driverReasons"]) & set(reasons),
        "capture status": set(status["cases"].values()) <= set(reasons) and status["phase"] in record["phases"],
    }
    for name, met in rules.items():
        if not met:
            raise ValueError("Contract manifest breaks its rule: " + name)
    return value, hashlib.sha256(data).hexdigest()


try:
    CONTRACT, CONTRACT_SHA256 = load_contract(Path(__file__).resolve().parents[1] / CONTRACT_RELATIVE)
except ValueError as error:
    if __name__ != "__main__":
        raise
    print(f"forit-company-ui: {error}", file=sys.stderr)
    sys.exit(REFUSED_EXIT)
COMMON_REVISION = CONTRACT["commonRevision"]
ENVIRONMENT = CONTRACT["entryPoints"]["requiredEnvironment"]
FIXTURE = CONTRACT["fixture"]
PACKAGE = FIXTURE["package"]
CAPTURE_DIRECTORY = FIXTURE["captureDirectory"]
FIXTURES = tuple(CONTRACT["modes"])
SOURCES = tuple(FIXTURE["sources"])
RESULTS = CONTRACT["results"]
RECEIPT = RESULTS["receipt"]
ARCHIVE = RESULTS["archive"]
OUTCOMES = CONTRACT["outcomes"]
FAILURE = CONTRACT["failureRecord"]
FAILURE_SCHEMA = FAILURE["schema"]
FAILURE_RECORD_LIMIT = FAILURE["maximumBytes"]
FAILURE_PHASES = tuple(FAILURE["phases"])
FAILURE_REASONS = tuple(FAILURE["reasons"])
# Reasons only this driver gives, when the fixture process left no usable record.
DRIVER_REASONS = tuple(CONTRACT["driverReasons"])
# The shared capture harness ends the process itself after the fixture result
# is written. Its one status line names a payload-free case; only listed names count.
CAPTURE_PHASE = CONTRACT["captureStatus"]["phase"]
HARNESS_LINE = CONTRACT["captureStatus"]["prefix"].encode("utf-8")
HARNESS_REASONS = CONTRACT["captureStatus"]["cases"]
MODEL_STATES = tuple(CONTRACT["modelState"]["states"])
MODEL_FIELDS = tuple(CONTRACT["modelState"]["keys"])
MODEL_LIMIT = CONTRACT["modelState"]["maximumCount"]


def cells():
    looks = FIXTURE["appearances"]
    result = [(mode, look, FIXTURE["window"]) for mode in FIXTURES for look in looks]
    result += [(mode, look, FIXTURE["largeWindow"]) for mode in FIXTURE["largeWindowModes"] for look in looks]
    return result


def valid_accessibility(evidence):
    """A window with only its chrome cannot establish a successful capture."""
    nodes = evidence.get("hierarchy")
    trace = evidence.get("accessibility")
    window = evidence.get("windowNumber")
    if (type(window) is not int or not isinstance(nodes, list) or not 1 <= len(nodes) <= 4000
            or not isinstance(trace, dict) or not isinstance(trace.get("samples"), list)):
        return False
    samples = trace["samples"]
    if not 2 <= len(samples) <= 5 or not all(isinstance(sample, dict) for sample in samples):
        return False
    first = next((sample.get("step") for sample in samples
                  if type(sample.get("identifiedNodes")) is int and sample["identifiedNodes"] > 0), None)
    return (bool(first) and trace.get("firstIdentified") == first
            and samples[-1].get("step") == "final" and samples[-1].get("statusFound") is True
            and all(isinstance(node, dict) and isinstance(node.get("class"), str)
                    and 1 <= len(node["class"]) <= 128 for node in nodes)
            and any(node.get("window") == window and node.get("identifier") == "dictate.companyDictionary.status"
                    for node in nodes))


def valid_input_attempts(evidence):
    """Require a completed transition and check the final rows independently."""
    attempts = evidence.get("searchAttempts")
    presses = evidence.get("navigationAttempts")
    if (not isinstance(presses, list) or len(presses) not in (0, 3)
            or not all(isinstance(press, dict) and press.get("arrived") is True for press in presses)
            or not isinstance(attempts, list) or len(attempts) > 3
            or not all(isinstance(item, dict) for item in attempts)):
        return False
    if not attempts:
        return True
    methods = ["keys", "fieldEditor", "accessibilityValue"]
    last = attempts[-1]
    query = last.get("query")
    rows = {node["identifier"] for node in evidence["hierarchy"]
            if node.get("window") == evidence["windowNumber"]
            and isinstance(node.get("identifier"), str) and node["identifier"].startswith("dictate.companyDictionary.term.")}
    return (not presses and [item.get("method") for item in attempts] == methods[:len(attempts)]
            and all(item.get("filtered") is False for item in attempts[:-1])
            and last.get("entered") is True and last.get("filtered") is True
            and isinstance(query, str) and 0 < len(query) <= 64
            and query in (last.get("accessibilityValue"), last.get("editorValue"))
            and len(rows) == 1 and isinstance(last.get("expectedRow"), str) and last["expectedRow"] in rows)


def cell_path(fixture, appearance, size):
    """One cell's directory, relative to the artifact folder and inside the archive."""
    chosen = {"{mode}": fixture, "{appearance}": appearance, "{window}": size}
    return Path(re.sub(r"\{[a-z]+\}", lambda found: chosen[found[0]], ARCHIVE["cellDirectory"]))


def cell_entry(values):
    """One entry of the receipt's cell list: exactly the keys the contract lists, in its order."""
    keys = RECEIPT["cellKeys"]
    if set(values) != set(keys):
        raise RuntimeError("Receipt cell entry differs from the contract")
    return {key: values[key] for key in keys}


def settle(receipt, outcome, **facts):
    """Record one listed outcome in the receipt and give its exit code."""
    receipt.update(facts)
    receipt[RECEIPT["statusKey"]] = OUTCOMES[outcome]["status"]
    return OUTCOMES[outcome]["exitCode"]


def archive_members():
    """Relative paths the archive may hold for one cell."""
    members = []
    for name in ARCHIVE["cellMembers"]:
        entry = RESULTS[name]
        members += entry if isinstance(entry, list) else [entry["file"]]
    return tuple(members)


def package_text(product, common):
    """Package.swift of the fixture: the contract's build facts around one Common checkout."""
    tools, platform, floor = PACKAGE["swiftToolsVersion"], PACKAGE["platform"], PACKAGE["minimumPlatformVersion"]
    library, language = json.dumps(PACKAGE["commonProduct"]), PACKAGE["swiftLanguageMode"]
    dependency = json.dumps(str(common))
    identity = json.dumps(common.name.lower())
    return f'''// swift-tools-version: {tools}
import PackageDescription
let package = Package(name: {json.dumps(product)}, platforms: [.{platform}(.v{floor})],
    dependencies: [.package(path: {dependency})],
    targets: [.executableTarget(name: {json.dumps(product)}, dependencies: [
        .product(name: {library}, package: {identity})])], swiftLanguageModes: [.v{language}])
'''


def bundle_facts(product):
    """Info.plist of the fixture's application bundle."""
    return {"CFBundleIdentifier": FIXTURE["bundleIdentifier"], "CFBundleName": "ForIT Dictate",
            "CFBundleDisplayName": "ForIT Dictate", "CFBundleExecutable": product,
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "0",
            "CFBundleDevelopmentRegion": "en", **FIXTURE["infoPlist"]}


def inherited(role):
    """Name and value of one environment variable the contract requires of the caller."""
    name = ENVIRONMENT[role]
    return name, os.environ.get(name, "")


def initial_model(fixture):
    """The model state compared before any window exists."""
    return dict(CONTRACT["modes"][fixture]["initialModelState"])


def expected_model(fixture):
    """The model state a successful cell must report for this fixture."""
    return dict(CONTRACT["modes"][fixture]["modelState"])


def valid_model(value):
    return model_ok(value, MODEL_FIELDS, MODEL_STATES, MODEL_LIMIT)


def failure_report(cell, fixture, log):
    """Closed description of one failed cell: receipt fields whose values come
    only from the fixed lists above. Nothing the fixture process wrote is copied
    unless it is one of those values or a bounded model count.
    """
    required, optional = set(FAILURE["required"]), set(FAILURE["optional"])
    try:
        data = read_bounded(cell / RESULTS["failure"]["file"], FAILURE_RECORD_LIMIT)
    except ValueError:
        return {"failureReason": "invalid_failure_record"}
    if data is None:
        # The fixture wrote no record. With its result present, the capture
        # harness ended the process; otherwise nothing names the unmet state.
        try:
            result = read_bounded(cell / RESULTS["cell"]["file"], RESULT_LIMIT)
        except ValueError:
            result = None
        if result is None:
            return {"failureReason": "failure_record_unavailable"}
        # The log only refines the reason. One that cannot be read within its
        # bound names no case and leaves the capture failure standing.
        try:
            lines = (read_bounded(log, LOG_LIMIT) or b"").splitlines()
        except ValueError:
            lines = []
        reason = "capture_failed"
        for line in lines:
            if line.startswith(HARNESS_LINE):
                token = line[len(HARNESS_LINE):].decode("ascii", "replace")
                reason = HARNESS_REASONS.get(token, "capture_failed")
        return {"failureReason": reason, "failurePhase": CAPTURE_PHASE}
    try:
        record = strict_json(data)
    except (ValueError, RecursionError):
        return {"failureReason": "invalid_failure_record"}
    count = record.get("interactionCount") if isinstance(record, dict) else None
    models = [record[key] for key in ("expectedModelState", "modelState") if key in record] if isinstance(record, dict) else []
    if (not isinstance(record, dict) or not required <= set(record) <= required | optional
            or record["schema"] != FAILURE_SCHEMA or record["status"] != FAILURE["status"]
            or record["phase"] not in FAILURE_PHASES or record["reason"] not in FAILURE_REASONS
            or type(count) is not int or not 0 <= count <= FAILURE["maximumInteractionCount"]
            or record.get("fixture", fixture) != fixture
            or len(models) == 1 or not all(valid_model(model) for model in models)):
        return {"failureReason": "invalid_failure_record"}
    report = {"failureReason": record["reason"], "failurePhase": record["phase"],
              "failureInteractionCount": count}
    if models:
        report.update(failureExpectedModelState=models[0], failureModelState=models[1])
    return report


def build_plan(commit, execute):
    """Run facts of this driver, then the contract manifest itself, unchanged."""
    entry = CONTRACT["entryPoints"]
    return {"app": "for-Dictate", "platform": "macos-ui-check", "commit": commit,
            "nativeExecution": execute, "buildNumberAllocated": False, "signingRequested": False,
            "command": list(entry["route"]), "requiredEnvironment": list(entry["requiredEnvironment"].values()),
            "common_commit": COMMON_REVISION, "commonRevision": COMMON_REVISION,
            "fixtureCount": len(FIXTURES), "captureCellCount": len(cells()),
            "fixtures": list(FIXTURES), "artifactPaths": [RESULTS["receipt"]["file"], RESULTS["archive"]["file"]],
            "automaticLogCollection": "existing suffix collector",
            "maximumEncodedScreenshotBytes": MAX_SCREENSHOTS,
            "maximumArchiveBytes": 40 * 1024 * 1024,
            "compileTimeoutSeconds": 1200, "captureCellTimeoutSeconds": 45,
            "contractPath": CONTRACT_RELATIVE, "contractSHA256": CONTRACT_SHA256, "contract": CONTRACT,
            "realSupportAuth": False, "productionAppLaunched": False,
            "supportTransport": "injected synthetic responses", "credentials": "synthetic fixture only",
            "owner": "existing Apple launcher slot/Common gate/process-group/cleanup; no new schedule"}


def archive_evidence(output, receipt):
    """Whitelist finite outputs, including partial failure evidence. Never ZIP
    unrelated temporary files or overwrite another invocation's archive.
    """
    archive = output / Path(RESULTS["archive"]["file"]).name
    total_png = 0
    allowed = archive_members()
    with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as zipped:
        for cell in sorted((output / Path(ARCHIVE["cellDirectory"]).parent).glob("*")):
            if cell.is_symlink() or not cell.is_dir() or (cell / CAPTURE_DIRECTORY).is_symlink():
                raise RuntimeError("Unexpected cell or native capture path")
            for relative in allowed:
                path = cell / relative
                if not path.exists():
                    continue
                if path.is_symlink() or not path.is_file():
                    raise RuntimeError("Unexpected evidence file type")
                size = path.stat().st_size
                if relative.endswith(".png"):
                    total_png += size
                    if size > MAX_PNG or total_png > MAX_SCREENSHOTS:
                        raise RuntimeError("Encoded screenshot archive budget exceeded")
                elif size > RESULT_LIMIT:
                    raise RuntimeError("Fixture metadata exceeds its finite budget")
                zipped.write(path, path.relative_to(output))
        zipped.writestr(ARCHIVE["cellList"], json.dumps(receipt[RECEIPT["cellsKey"]], indent=2))
    if archive.stat().st_size > 40 * 1024 * 1024:
        # We exclusively created this archive above; do not retain an oversized
        # explicit artifact for the collector. Original owned cell files remain.
        archive.unlink()
        raise RuntimeError("Archive exceeds bounded artifact contract")
    receipt.update(screenshotArchiveSHA256=digest(archive), screenshotArchiveBytes=archive.stat().st_size,
                   encodedScreenshotBytes=total_png)


def run(command, root, log, *, timeout, environment=None, stdout_path=None):
    # No detached group: the maintained Apple launcher owns every descendant.
    with ExitStack() as stack:
        stream = stack.enter_context(log.open("wb"))
        separate_stdout = stack.enter_context(stdout_path.open("xb")) if stdout_path is not None else None
        process = subprocess.Popen(command, cwd=root, env=environment,
                                   stdout=separate_stdout if separate_stdout is not None else stream,
                                   stderr=stream if separate_stdout is not None else subprocess.STDOUT,
                                   start_new_session=False)
        try:
            result = process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise TimeoutError("Owned process group must be reaped by the Apple launcher before collection")
    if result:
        raise RuntimeError(f"Native phase failed ({result}); inspect {log.name}")
    if stdout_path is not None and stdout_path.stat().st_size > 4096:
        raise RuntimeError("Native product-path stdout exceeds its 4096-byte acceptance bound")


def preflight(root, commit):
    if sys.platform != "darwin" or os.environ.get("GITHUB_ACTIONS", "false").lower() == "true":
        raise RuntimeError("Execution requires the maintained Mac, never GitHub Actions")
    name, value = inherited("sourceCommit")
    if value != commit:
        raise RuntimeError(f"Inherited {name} must match the exact checkout")
    name, value = inherited("gateRun")
    gate = Path(value)
    if not gate.is_absolute() or gate.is_symlink() or not (gate / "lane").is_file():
        raise RuntimeError(f"Existing inherited {name} is required")
    if git(root, "status", "--porcelain", "--untracked-files=all"):
        raise RuntimeError("Native fixture source must be clean, including untracked files")
    name, supplied = inherited("commonRoot")
    common = Path(supplied)
    if not common.is_absolute() or common.is_symlink() or common.resolve() != common:
        raise RuntimeError(f"Owner must supply the qualified canonical {name}")
    if git(common, "rev-parse", "HEAD") != COMMON_REVISION or git(common, "status", "--porcelain", "--untracked-files=all"):
        raise RuntimeError("Common must be a clean exact 0.34.0 checkout")
    origin = git(common, "config", "--get", "remote.origin.url").lower().removesuffix(".git")
    if origin not in ("https://github.com/foritllc/for-icommon", "git@github.com:foritllc/for-icommon"):
        raise RuntimeError("Common checkout must retain its official existing origin")
    return common


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--execute", action="store_true")
    action.add_argument("--plan", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    commit = git(root, "rev-parse", "HEAD")
    plan = build_plan(commit, args.execute)
    if not args.execute:
        print(json.dumps(plan, indent=2))
        return 0
    common = preflight(root, commit)
    output = (root / RESULTS["receipt"]["file"]).parent
    build = output.parent
    if build.is_symlink() or output.exists() or output.is_symlink():
        raise RuntimeError("Retain pre-existing or symlinked output for its owner; do not overwrite")
    os.umask(0o077)
    output.mkdir(parents=True)
    receipt = {**plan, RECEIPT["statusKey"]: "RUNNING", "startedUTC": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
               "timeoutCleanupDelegated": False, "acceptanceComplete": False, RECEIPT["cellsKey"]: []}
    phase = "stage"
    exit_code = OUTCOMES["failed"]["exitCode"]
    try:
        inputs = []
        package = output / "package"
        product = FIXTURE["product"]
        source = package / "Sources" / product
        source.mkdir(parents=True)
        for relative in SOURCES:
            original = root / relative
            if original.is_symlink() or not original.is_file():
                raise RuntimeError(f"Missing or symlinked source: {relative}")
            inputs.append({"path": relative, "sha256": digest(original), "byteCount": original.stat().st_size})
            shutil.copyfile(original, source / original.name)
        receipt["sourceFiles"] = inputs
        # Common's library target carries the name of its product.
        library = "Sources/" + PACKAGE["commonProduct"]
        common_sources = [common / "Package.swift", *sorted((common / library).rglob("*"))]
        if any(p.is_symlink() for p in common_sources):
            raise RuntimeError("Unexpected symlink in the qualified Common source closure")
        common_files = [p for p in common_sources if p.is_file()]
        tracked_common = set(git(common, "ls-files", "Package.swift", library).splitlines())
        if {str(p.relative_to(common)) for p in common_files} != tracked_common:
            raise RuntimeError("Common source closure contains omitted or untracked compiler/resource inputs")
        receipt["commonSourceFiles"] = [{"path": str(p.relative_to(common)), "sha256": digest(p)} for p in common_files]
        (package / "Package.swift").write_text(package_text(product, common), encoding="utf-8")
        phase = "toolchain"
        run(["/usr/bin/xcrun", "swift", "--version"], root, output / "swift-version.log", timeout=30)
        run(["/usr/bin/xcrun", "--show-sdk-version"], root, output / "sdk.log", timeout=30)
        phase = "compile"
        run(["/usr/bin/xcrun", "swift", "build", "--package-path", str(package), "--configuration", "debug",
             "--product", product, "--jobs", "1"], root, output / "compile.log", timeout=1200)
        phase = "discover-product"
        product_stdout = output / "show-bin-path.stdout.log"
        run(["/usr/bin/xcrun", "swift", "build", "--package-path", str(package),
             "--configuration", "debug", "--show-bin-path"], root,
            output / "show-bin-path.stderr.log", timeout=30, stdout_path=product_stdout)
        with product_stdout.open("rb") as stream:
            product_bytes = stream.read(4097)
        if not product_bytes or len(product_bytes) > 4096 or product_stdout.stat().st_size != len(product_bytes):
            raise RuntimeError("Native product-path stdout is empty, oversized or changed during its bounded read")
        product_lines = product_bytes.decode("utf-8").splitlines()
        if len(product_lines) != 1 or not product_lines[0] or any(ord(c) < 32 or ord(c) == 127 for c in product_lines[0]):
            raise RuntimeError("Native product-path stdout must contain exactly one absolute path")
        reported_products = Path(product_lines[0])
        if not reported_products.is_absolute():
            raise RuntimeError("Native product path is not absolute")
        owned_package = package.resolve(strict=True)
        products = reported_products.resolve(strict=True)
        if not products.is_dir() or not products.is_relative_to(owned_package):
            raise RuntimeError("Native products directory is outside the owned fixture package")
        executable = (products / product).resolve(strict=True)
        if not executable.is_file() or not executable.is_relative_to(owned_package):
            raise RuntimeError("Native executable is outside the owned fixture package")
        receipt["nativeProductsRelativePath"] = str(products.relative_to(owned_package))
        receipt["nativeExecutableRelativePath"] = str(executable.relative_to(owned_package))
        receipt["productDiscoveryStdoutSHA256"] = hashlib.sha256(product_bytes).hexdigest()
        app = output / "ForIT Dictate UI Fixture.app" / "Contents"
        (app / "MacOS").mkdir(parents=True)
        binary = app / "MacOS" / product
        shutil.copy2(executable, binary)
        # Preserve genuine SwiftPM resource bundles at Bundle.main.bundleURL;
        # the original compiler inputs/build-path fallback also remain retained.
        for bundle in products.glob("*.bundle"):
            if bundle.is_symlink() or not bundle.is_dir():
                raise RuntimeError("Unexpected symlinked resource bundle")
            shutil.copytree(bundle, app.parent / bundle.name)
        (app / "Info.plist").write_bytes(plistlib.dumps(bundle_facts(product)))
        receipt["fixtureExecutableSHA256"] = digest(binary)
        phase = "capture"
        total_png = 0
        for fixture, appearance, size in cells():
            cell = output / cell_path(fixture, appearance, size)
            name = cell.name
            cell.mkdir(parents=True)
            png, native, mark = (cell / relative for relative in RESULTS["capture"])
            native_directory = cell / CAPTURE_DIRECTORY
            native_directory.mkdir(mode=0o700)
            env = os.environ.copy()
            env[FIXTURE["outputEnvironment"]] = str(cell)
            env[FIXTURE["captureEnvironment"]] = str(native_directory)
            chosen = {"{mode}": fixture, "{appearance}": appearance, "{window}": size}
            command = [str(binary), *(chosen.get(argument, argument) for argument in FIXTURE["arguments"])]
            try:
                run(command, cell, output / f"{name}.log", timeout=45, environment=env)
            except TimeoutError:
                receipt.update(failureCell=name, failureReason="cell_timeout")
                raise
            except RuntimeError:
                # Name the first unmet state from the closed record, not from a log.
                receipt.update(failureCell=name, **failure_report(cell, fixture, output / f"{name}.log"))
                raise
            result = cell / RESULTS["cell"]["file"]
            if native_directory.resolve(strict=True) != native_directory or any(
                p.is_symlink() or not p.is_file() for p in (png, native, mark, result)
            ):
                raise RuntimeError(f"Missing genuine native evidence for {name}")
            if not 24 <= png.stat().st_size <= MAX_PNG:
                raise RuntimeError(f"PNG size exceeds its finite input bound for {name}")
            with png.open("rb") as stream:
                raw = stream.read(MAX_PNG + 1)
            if not 24 <= len(raw) <= MAX_PNG or raw[:8] != b"\x89PNG\r\n\x1a\n":
                raise RuntimeError(f"Invalid/bounded PNG for {name}")
            width, height = struct.unpack(">II", raw[16:24])
            facts = json.loads(native.read_text())
            evidence = json.loads(result.read_text())
            if (facts.get("captureKind") != "own-window-server" or facts.get("fixture") != fixture
                    or facts.get("appearance") != appearance or facts.get("requestedWindow") != size
                    or facts.get("surface") != "ordinary-window"
                    or facts.get("pixelWidth") != width or facts.get("pixelHeight") != height
                    or facts.get("pid") != evidence.get("pid") or facts.get("windowNumber") != evidence.get("windowNumber")
                    or [facts.get("contentWidth"), facts.get("contentHeight")] != [int(v) for v in size.split("x")]
                    or evidence.get("nativeCaptureDirectory") != str(native_directory.resolve())
                    or evidence.get("appearance") != appearance or evidence.get("requestedWindow") != size
                    or [evidence.get("contentWidthPoints"), evidence.get("contentHeightPoints")] != [int(v) for v in size.split("x")]
                    or evidence.get("sourceCommit") != commit or evidence.get("commonRevision") != COMMON_REVISION
                    or evidence.get("syntheticOnly") is not True or evidence.get("surfaceIsAttachedSheet") is not False
                    or evidence.get("productionView") != "DictionaryLandingView/CompanyDictionaryView"
                    or evidence.get("schema") != RESULTS["cell"]["schema"] or evidence.get("fixture") != fixture
                    or evidence.get("fixtureVersion") != FIXTURE["version"]
                    or not set(RESULTS["cell"]["keys"]) <= set(evidence)
                    or not valid_accessibility(evidence) or not valid_input_attempts(evidence)):
                raise RuntimeError(f"Native identity/isolation mismatch for {name}")
            model = expected_model(fixture)
            reported = [evidence.get("modelState"), evidence.get("expectedModelState")]
            if not all(valid_model(value) and value == model for value in reported):
                receipt.update(failureCell=name, failureReason="model_result_mismatch")
                raise RuntimeError(f"Synthetic model state mismatch for {name}")
            total_png += len(raw)
            if total_png > MAX_SCREENSHOTS:
                raise RuntimeError("Encoded screenshot archive budget exceeded")
            receipt[RECEIPT["cellsKey"]].append(cell_entry({
                "fixture": fixture, "appearance": appearance, "sizePoints": size,
                "png": str(png.relative_to(output)), "sha256": digest(png),
                "byteCount": len(raw), "pixelWidth": width, "pixelHeight": height,
                "nativeReceiptSHA256": digest(native), "fixtureResultSHA256": digest(result),
                "modelState": model, "interactions": evidence["interactions"]}))
        phase = "source-check"
        if git(root, "rev-parse", "HEAD") != commit or git(root, "status", "--porcelain", "--untracked-files=all"):
            raise RuntimeError("App source changed during native check")
        if git(common, "rev-parse", "HEAD") != COMMON_REVISION or git(common, "status", "--porcelain", "--untracked-files=all"):
            raise RuntimeError("Common source changed during native check")
        if any(digest(root / p["path"]) != p["sha256"] for p in inputs):
            raise RuntimeError("Compiled source bytes changed")
        if any(digest(common / p["path"]) != p["sha256"] for p in receipt["commonSourceFiles"]):
            raise RuntimeError("Common compiler/resource bytes changed")
        # Captures and local interactions are evidence for review, not a visual
        # verdict, source-guard PASS, real authentication or Ben acceptance.
        exit_code = settle(receipt, "captured", encodedScreenshotBytes=total_png,
                           acceptanceComplete=False, phase="complete")
    except TimeoutError as error:
        exit_code = settle(receipt, "timedOut", error=str(error), phase=phase, timeoutCleanupDelegated=True)
    except Exception as error:
        exit_code = settle(receipt, "failed", error=str(error), phase=phase)
    except KeyboardInterrupt:
        exit_code = settle(receipt, "interrupted", phase=phase, timeoutCleanupDelegated=True)
    finally:
        if not receipt["timeoutCleanupDelegated"]:
            try:
                archive_evidence(output, receipt)
            except Exception as error:
                exit_code = settle(receipt, "failed", archiveError=str(error), acceptanceComplete=False)
        receipt["endedUTC"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        write_json(root / RESULTS["receipt"]["file"], receipt)
        write_json(output / "ui-evidence.log", receipt)
    return exit_code


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:
        print(f"forit-company-ui: {error}", file=sys.stderr)
        sys.exit(REFUSED_EXIT)
