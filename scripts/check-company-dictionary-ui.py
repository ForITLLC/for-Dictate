#!/usr/bin/env python3
"""Finite synthetic native UI check; --plan is deliberately the default."""
import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import time
import zipfile

COMMON_REVISION = "e914760c390c7cc7cb407741229514ae1d4eec1e"
FIXTURES = ("full", "loading", "unavailable", "offline", "empty", "search", "observed-search", "longnames", "term-budget", "byte-budget", "updated", "withdrawn", "navigation")
SOURCES = (
    "VoiceInk/Features/Dictionary/Workflows/SharedVocabulary.swift",
    "VoiceInk/Features/Dictionary/Workflows/CompanySpellingRules.swift",
    "VoiceInk/Features/Dictionary/Workflows/WordReplacementVariants.swift",
    "VoiceInk/Infrastructure/Persistence/Models/WordReplacement.swift",
    "VoiceInk/Features/Dictionary/Workflows/SharedVocabularyCatalogLock.swift",
    "VoiceInk/Features/Dictionary/Workflows/SharedVocabularyService.swift",
    "VoiceInk/Infrastructure/Persistence/Models/VocabularyWord.swift",
    "VoiceInk/Features/Dictionary/Workflows/CompanyDictionarySnapshot.swift",
    "VoiceInk/Features/Dictionary/Workflows/CompanyDictionaryTransport.swift",
    "VoiceInk/Features/Dictionary/Workflows/SupportCompanyDictionary.swift",
    "VoiceInk/Features/Dictionary/Views/CompanyDictionaryView.swift",
    "VoiceInk/Features/Dictionary/Views/DictionaryLandingView.swift",
    "forit/ui-fixtures/CompanyDictionaryUIFixture.swift",
)
MAX_PNG = 16 * 1024 * 1024
MAX_SCREENSHOTS = 32 * 1024 * 1024

# Closed failure vocabulary, in the fixture's own order. A fixture process that
# fails writes one phase and one reason from these lists to fixture-failure.json
# and no free text. scripts/test_forit_company_ui_check.py compares these lists
# and tables with forit/ui-fixtures/CompanyDictionaryUIFixture.swift.
FAILURE_SCHEMA = "forit.dictate.company-ui-fixture-failure.v2"
FAILURE_RECORD_LIMIT = 64 * 1024
FAILURE_PHASES = ("input", "model_preflight", "window", "interface", "model_refresh", "capture")
FAILURE_REASONS = (
    "invalid_input", "output_directory", "capture_directory", "synthetic_data",
    "unexpected_request", "model_state", "model_publication", "model_term_count",
    "model_active_count", "model_included_count", "model_exclusion", "model_withdrawal",
    "surface_not_ordinary", "initial_surface_timeout", "status_timeout", "coverage_timeout",
    "term_timeout", "empty_list_timeout", "previous_term_timeout", "updated_term_timeout",
    "search_unavailable", "key_window_missing", "key_event_unavailable", "search_timeout",
    "exclusion_timeout", "section_unavailable", "press_unavailable", "section_timeout",
    "account_interface_present", "final_surface_timeout", "result_write",
    "harness_arguments", "harness_fixture", "harness_surface", "harness_window",
    "harness_directory", "harness_output_exists", "harness_write", "harness_other",
    "harness_unhandled", "other_error",
)
# Reasons only this driver can give, when the fixture process left no usable record.
DRIVER_REASONS = ("capture_failed", "failure_record_unavailable", "invalid_failure_record",
                  "model_result_mismatch", "cell_timeout")
# The shared capture harness ends the process itself after the fixture result
# is written. Its one status line names a payload-free case; only these names count.
HARNESS_LINE = b"forit-shot: FAIL standalone own surface: "
HARNESS_REASONS = {
    "invalidArguments": "harness_arguments", "unknownFixture": "harness_fixture",
    "wrongSurface": "harness_surface", "invalidWindow": "harness_window",
    "invalidOutputDirectory": "harness_directory", "outputExists": "harness_output_exists",
    "outputWriteFailed": "harness_write",
}
MODEL_STATES = ("loading", "unavailable", "offline", "ready")
MODEL_FIELDS = ("state", "termCount", "activeTermCount", "includedTermCount")
# Fixture -> (state, held terms, active terms, included terms). One row per line.
INITIAL_MODEL = {
    "full": ("ready", 3, 3, 3),
    "loading": ("loading", 0, 0, 0),
    "unavailable": ("unavailable", 0, 0, 0),
    "offline": ("offline", 3, 3, 3),
    "empty": ("ready", 0, 0, 0),
    "search": ("ready", 3, 3, 3),
    "observed-search": ("ready", 3, 3, 3),
    "longnames": ("ready", 1, 1, 0),
    "term-budget": ("ready", 280, 280, 256),
    "byte-budget": ("ready", 55, 55, 41),
    "updated": ("ready", 3, 3, 3),
    "withdrawn": ("ready", 3, 3, 3),
    "navigation": ("ready", 3, 3, 3),
}
# After the second synthetic response. Withdrawal is the state in which access
# has ended: nothing held, nothing active, nothing included.
REFRESHED_MODEL = {
    "updated": ("ready", 1, 1, 1),
    "withdrawn": ("unavailable", 0, 0, 0),
}


def git(root, *arguments):
    return subprocess.check_output(["git", "-C", str(root), *arguments], text=True).strip()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def cells():
    result = [(fixture, appearance, "900x600") for fixture in FIXTURES for appearance in ("light", "dark")]
    result += [(fixture, appearance, "1600x1000") for fixture in ("full", "longnames") for appearance in ("light", "dark")]
    return result


def model_record(row):
    return dict(zip(MODEL_FIELDS, row))


def expected_model(fixture):
    """The model state a successful cell must report for this fixture."""
    return model_record(REFRESHED_MODEL.get(fixture, INITIAL_MODEL[fixture]))


def valid_model(value):
    return (isinstance(value, dict) and tuple(sorted(value)) == tuple(sorted(MODEL_FIELDS))
            and value["state"] in MODEL_STATES
            and all(type(value[key]) is int and 0 <= value[key] <= 4096 for key in MODEL_FIELDS[1:]))


def read_bounded(path, limit):
    """Bytes of an ordinary file no larger than limit; None when it is absent.
    A link, another file type or a larger file raises ValueError.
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


def failure_report(cell, fixture, log):
    """Closed description of one failed cell: receipt fields whose values come
    only from the fixed lists above. Nothing the fixture process wrote is copied
    unless it is one of those values or a bounded model count.
    """
    required = {"schema", "status", "phase", "reason", "interactionCount"}
    optional = {"fixture", "expectedModelState", "modelState"}
    try:
        data = read_bounded(cell / "fixture-failure.json", FAILURE_RECORD_LIMIT)
    except ValueError:
        return {"failureReason": "invalid_failure_record"}
    if data is None:
        # The fixture wrote no record. With its result present, the capture
        # harness ended the process; otherwise nothing names the unmet state.
        try:
            result = read_bounded(cell / "fixture-result.json", 4 * 1024 * 1024)
            lines = (read_bounded(log, 1024 * 1024) or b"").splitlines()
        except ValueError:
            return {"failureReason": "failure_record_unavailable"}
        if result is None:
            return {"failureReason": "failure_record_unavailable"}
        reason = "capture_failed"
        for line in lines:
            if line.startswith(HARNESS_LINE):
                token = line[len(HARNESS_LINE):].decode("ascii", "replace")
                reason = HARNESS_REASONS.get(token, "capture_failed")
        return {"failureReason": reason, "failurePhase": "capture"}
    try:
        record = strict_json(data)
    except (ValueError, RecursionError):
        return {"failureReason": "invalid_failure_record"}
    count = record.get("interactionCount") if isinstance(record, dict) else None
    models = [record[key] for key in ("expectedModelState", "modelState") if key in record] if isinstance(record, dict) else []
    if (not isinstance(record, dict) or not required <= set(record) <= required | optional
            or record["schema"] != FAILURE_SCHEMA or record["status"] != "FAIL"
            or record["phase"] not in FAILURE_PHASES or record["reason"] not in FAILURE_REASONS
            or type(count) is not int or not 0 <= count <= 64
            or record.get("fixture", fixture) != fixture
            or len(models) == 1 or not all(valid_model(model) for model in models)):
        return {"failureReason": "invalid_failure_record"}
    report = {"failureReason": record["reason"], "failurePhase": record["phase"],
              "failureInteractionCount": count}
    if models:
        report.update(failureExpectedModelState=models[0], failureModelState=models[1])
    return report


def build_plan(commit, execute):
    return {"app": "for-Dictate", "platform": "macos-ui-check", "commit": commit,
            "nativeExecution": execute, "buildNumberAllocated": False, "signingRequested": False,
            "command": ["/bin/bash", "scripts/forit-mini-ui-check.sh", "--execute"],
            "requiredEnvironment": ["FORIT_SOURCE_COMMIT", "FORIT_GATE_RUN", "FORIT_COMMON_ROOT"],
            "common_commit": COMMON_REVISION, "commonRevision": COMMON_REVISION,
            "fixtureCount": len(FIXTURES), "captureCellCount": len(cells()),
            "fixtures": list(FIXTURES), "artifactPaths": ["build/forit-ui-check/receipt.json",
                "build/forit-ui-check/evidence.zip"], "automaticLogCollection": "existing suffix collector",
            "maximumEncodedScreenshotBytes": MAX_SCREENSHOTS,
            "maximumArchiveBytes": 40 * 1024 * 1024,
            "compileTimeoutSeconds": 1200, "captureCellTimeoutSeconds": 45,
            "failureSchema": FAILURE_SCHEMA, "failurePhases": list(FAILURE_PHASES),
            "failureReasons": list(FAILURE_REASONS), "driverFailureReasons": list(DRIVER_REASONS),
            "modelStates": list(MODEL_STATES),
            "initialModelStates": {name: model_record(INITIAL_MODEL[name]) for name in FIXTURES},
            "finalModelStates": {name: expected_model(name) for name in FIXTURES},
            "realSupportAuth": False, "productionAppLaunched": False,
            "supportTransport": "injected synthetic responses", "credentials": "synthetic fixture only",
            "owner": "existing Apple launcher slot/Common gate/process-group/cleanup; no new schedule"}


def archive_evidence(output, receipt):
    """Whitelist finite outputs, including partial failure evidence. Never ZIP
    unrelated temporary files or overwrite another invocation's archive.
    """
    archive = output / "evidence.zip"
    total_png = 0
    allowed = ("fixture-result.json", "fixture-failure.json", "fixture-failure-detail.json",
               "native/screen.png", "native/screen.png.receipt.json", "native/screen.png.mark")
    with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as zipped:
        for cell in sorted((output / "cells").glob("*")):
            if cell.is_symlink() or not cell.is_dir() or (cell / "native").is_symlink():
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
                elif size > 4 * 1024 * 1024:
                    raise RuntimeError("Fixture metadata exceeds its finite budget")
                zipped.write(path, path.relative_to(output))
        zipped.writestr("screenshots-manifest.json", json.dumps(receipt["cells"], indent=2))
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
    if os.environ.get("FORIT_SOURCE_COMMIT") != commit:
        raise RuntimeError("Inherited FORIT_SOURCE_COMMIT must match the exact checkout")
    gate = Path(os.environ.get("FORIT_GATE_RUN", ""))
    if not gate.is_absolute() or gate.is_symlink() or not (gate / "lane").is_file():
        raise RuntimeError("Existing inherited FORIT_GATE_RUN is required")
    if git(root, "status", "--porcelain", "--untracked-files=all"):
        raise RuntimeError("Native fixture source must be clean, including untracked files")
    supplied = os.environ.get("FORIT_COMMON_ROOT", "")
    common = Path(supplied)
    if not common.is_absolute() or common.is_symlink() or common.resolve() != common:
        raise RuntimeError("Owner must supply the qualified canonical FORIT_COMMON_ROOT")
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
    build = root / "build"
    output = build / "forit-ui-check"
    if build.is_symlink() or output.exists() or output.is_symlink():
        raise RuntimeError("Retain pre-existing or symlinked output for its owner; do not overwrite")
    os.umask(0o077)
    output.mkdir(parents=True)
    receipt = {**plan, "status": "RUNNING", "startedUTC": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
               "timeoutCleanupDelegated": False, "acceptanceComplete": False, "cells": []}
    phase = "stage"
    exit_code = 0
    try:
        inputs = []
        package = output / "package"
        source = package / "Sources" / "DictateCompanyUIFixture"
        source.mkdir(parents=True)
        for relative in SOURCES:
            original = root / relative
            if original.is_symlink() or not original.is_file():
                raise RuntimeError(f"Missing or symlinked source: {relative}")
            inputs.append({"path": relative, "sha256": digest(original), "byteCount": original.stat().st_size})
            shutil.copyfile(original, source / original.name)
        receipt["sourceFiles"] = inputs
        common_sources = [common / "Package.swift", *sorted((common / "Sources" / "ForITCommon").rglob("*"))]
        if any(p.is_symlink() for p in common_sources):
            raise RuntimeError("Unexpected symlink in the qualified Common source closure")
        common_files = [p for p in common_sources if p.is_file()]
        tracked_common = set(git(common, "ls-files", "Package.swift", "Sources/ForITCommon").splitlines())
        if {str(p.relative_to(common)) for p in common_files} != tracked_common:
            raise RuntimeError("Common source closure contains omitted or untracked compiler/resource inputs")
        receipt["commonSourceFiles"] = [{"path": str(p.relative_to(common)), "sha256": digest(p)} for p in common_files]
        dependency = json.dumps(str(common))
        identity = json.dumps(common.name.lower())
        manifest = f'''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "DictateCompanyUIFixture", platforms: [.macOS(.v15)],
    dependencies: [.package(path: {dependency})],
    targets: [.executableTarget(name: "DictateCompanyUIFixture", dependencies: [
        .product(name: "ForITCommon", package: {identity})])], swiftLanguageModes: [.v5])
'''
        (package / "Package.swift").write_text(manifest, encoding="utf-8")
        phase = "toolchain"
        run(["/usr/bin/xcrun", "swift", "--version"], root, output / "swift-version.log", timeout=30)
        run(["/usr/bin/xcrun", "--show-sdk-version"], root, output / "sdk.log", timeout=30)
        phase = "compile"
        run(["/usr/bin/xcrun", "swift", "build", "--package-path", str(package), "--configuration", "debug",
             "--product", "DictateCompanyUIFixture", "--jobs", "1"], root, output / "compile.log", timeout=1200)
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
        executable = (products / "DictateCompanyUIFixture").resolve(strict=True)
        if not executable.is_file() or not executable.is_relative_to(owned_package):
            raise RuntimeError("Native executable is outside the owned fixture package")
        receipt["nativeProductsRelativePath"] = str(products.relative_to(owned_package))
        receipt["nativeExecutableRelativePath"] = str(executable.relative_to(owned_package))
        receipt["productDiscoveryStdoutSHA256"] = hashlib.sha256(product_bytes).hexdigest()
        app = output / "ForIT Dictate UI Fixture.app" / "Contents"
        (app / "MacOS").mkdir(parents=True)
        binary = app / "MacOS" / "DictateCompanyUIFixture"
        shutil.copy2(executable, binary)
        # Preserve genuine SwiftPM resource bundles at Bundle.main.bundleURL;
        # the original compiler inputs/build-path fallback also remain retained.
        for bundle in products.glob("*.bundle"):
            if bundle.is_symlink() or not bundle.is_dir():
                raise RuntimeError("Unexpected symlinked resource bundle")
            shutil.copytree(bundle, app.parent / bundle.name)
        (app / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "io.forit.dictate.ui-fixture", "CFBundleName": "ForIT Dictate",
            "CFBundleDisplayName": "ForIT Dictate", "CFBundleExecutable": "DictateCompanyUIFixture",
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "0",
            "CFBundleDevelopmentRegion": "en", "LSUIElement": True}))
        receipt["fixtureExecutableSHA256"] = digest(binary)
        phase = "capture"
        total_png = 0
        for fixture, appearance, size in cells():
            name = f"{fixture}-{appearance}-{size}"
            cell = output / "cells" / name
            cell.mkdir(parents=True)
            native_directory = cell / "native"
            native_directory.mkdir(mode=0o700)
            env = os.environ.copy()
            env["FORIT_COMPANY_UI_OUTPUT"] = str(cell)
            env["FORIT_COMPANY_UI_CAPTURE"] = str(native_directory)
            command = [str(binary), "-forit-fixture", fixture, "-forit-shot", "screen.png",
                       "-forit-appearance", appearance, "-forit-window", size, "-forit-settle", "3"]
            try:
                run(command, cell, output / f"{name}.log", timeout=45, environment=env)
            except TimeoutError:
                receipt.update(failureCell=name, failureReason="cell_timeout")
                raise
            except RuntimeError:
                # Name the first unmet state from the closed record, not from a log.
                receipt.update(failureCell=name, **failure_report(cell, fixture, output / f"{name}.log"))
                raise
            png = native_directory / "screen.png"
            native = native_directory / "screen.png.receipt.json"
            mark = native_directory / "screen.png.mark"
            result = cell / "fixture-result.json"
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
                    or evidence.get("productionView") != "DictionaryLandingView/CompanyDictionaryView"):
                raise RuntimeError(f"Native identity/isolation mismatch for {name}")
            model = expected_model(fixture)
            reported = [evidence.get("modelState"), evidence.get("expectedModelState")]
            if not all(valid_model(value) and value == model for value in reported):
                receipt.update(failureCell=name, failureReason="model_result_mismatch")
                raise RuntimeError(f"Synthetic model state mismatch for {name}")
            total_png += len(raw)
            if total_png > MAX_SCREENSHOTS:
                raise RuntimeError("Encoded screenshot archive budget exceeded")
            receipt["cells"].append({"fixture": fixture, "appearance": appearance, "sizePoints": size,
                                      "png": str(png.relative_to(output)), "sha256": digest(png),
                                      "byteCount": len(raw), "pixelWidth": width, "pixelHeight": height,
                                      "nativeReceiptSHA256": digest(native), "fixtureResultSHA256": digest(result),
                                      "modelState": model, "interactions": evidence["interactions"]})
        phase = "source-check"
        if git(root, "rev-parse", "HEAD") != commit or git(root, "status", "--porcelain", "--untracked-files=all"):
            raise RuntimeError("App source changed during native check")
        if git(common, "rev-parse", "HEAD") != COMMON_REVISION or git(common, "status", "--porcelain", "--untracked-files=all"):
            raise RuntimeError("Common source changed during native check")
        if any(digest(root / p["path"]) != p["sha256"] for p in inputs):
            raise RuntimeError("Compiled source bytes changed")
        if any(digest(common / p["path"]) != p["sha256"] for p in receipt["commonSourceFiles"]):
            raise RuntimeError("Common compiler/resource bytes changed")
        receipt.update(status="CAPTURED_SCOPED", encodedScreenshotBytes=total_png,
                       acceptanceComplete=False, phase="complete")
        # Captures and local interactions are evidence for review, not a visual
        # verdict, source-guard PASS, real authentication or Ben acceptance.
        exit_code = 0
    except TimeoutError as error:
        receipt.update(status="TIMEOUT", error=str(error), phase=phase, timeoutCleanupDelegated=True)
        exit_code = 124
    except Exception as error:
        receipt.update(status="FAIL", error=str(error), phase=phase)
        exit_code = 1
    except KeyboardInterrupt:
        receipt.update(status="INTERRUPTED", phase=phase, timeoutCleanupDelegated=True)
        exit_code = 130
    finally:
        if not receipt["timeoutCleanupDelegated"]:
            try:
                archive_evidence(output, receipt)
            except Exception as error:
                receipt.update(status="FAIL", archiveError=str(error), acceptanceComplete=False)
                exit_code = 1
        receipt["endedUTC"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        write_json(output / "receipt.json", receipt)
        write_json(output / "ui-evidence.log", receipt)
    return exit_code


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:
        print(f"forit-company-ui: {error}", file=sys.stderr)
        sys.exit(64)
