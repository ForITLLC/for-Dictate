#!/usr/bin/env python3
"""Stage source-derived native components; run only within the native executor job.

The retained vendor files are public upstream source and a shipped extension.
This adapter never reads a user's history, installed apps or preferences.
"""
import argparse
from contextlib import contextmanager
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import uuid
import zipfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
OUT = ROOT / "build/tinycast-native-history"


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write(path, value):
    temporary = path.with_name(path.name + "." + uuid.uuid4().hex + ".tmp")
    try:
        temporary.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def utc():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def git(*args):
    return subprocess.check_output(["/usr/bin/git", *args], cwd=ROOT, text=True).strip()


def blob(revision, path):
    return subprocess.check_output(["/usr/bin/git", "show", revision + ":" + str(path)], cwd=ROOT)


def attempt_directory(attempt):
    return OUT / "runs" / str(uuid.UUID(attempt))


@contextmanager
def publication():
    """Serialize this artifact projection only; the kernel releases it on exit."""
    OUT.mkdir(parents=True, exist_ok=True)
    with (OUT / ".publication.lock").open("a+b") as stream:
        fcntl.flock(stream.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(stream.fileno(), fcntl.LOCK_UN)


def begin(attempt):
    output = attempt_directory(attempt)
    record = {"schemaVersion": 1, "attemptID": attempt, "startedUTC": utc(),
              "output": str(output), "status": "PREPARING"}
    pending = {**record, "status": "IN_PROGRESS", "fixtureOrigin": "nonprivate synthetic",
               "liveBenMacAcceptance": False, "images": [], "evidenceArchiveCurrent": False}
    with publication():
        # Claim the identity before creating attempt artifacts or archives. The
        # shell already holds this UUID, so EXIT collection can complete a
        # failed initialization even if no local attempt record was written.
        write(OUT / "attempt.json", record)
        write(OUT / "receipt.json", pending)
        write(OUT / "history-receipt.json", pending)
        output.mkdir(parents=True)
        write(output / "attempt.json", record)
        write(output / "history-receipt.json", pending)
        write(output / "receipt.json", pending)
        publish_locked(output, attempt)


def input_spec(revision):
    adapter = HERE.relative_to(ROOT)
    paths = git("ls-tree", "-r", "--name-only", revision, "--", str(adapter)).splitlines()
    result = [(Path(path), Path(path).relative_to(adapter)) for path in paths]
    manifest = json.loads(blob(revision, adapter / "source-manifest.json"))
    for path in manifest["consumerSourceFiles"]:
        result.append((adapter.parent / path, Path("consumer-source") / path))
    return result


def publish(output, attempt):
    with publication():
        publish_locked(output, attempt)


def publish_locked(output, attempt):
    # Older attempts keep their full custody. A newer attempt owns the projection.
    # Both this check and every following projection write share publication().
    current = json.loads((OUT / "attempt.json").read_text())
    if current["attemptID"] != attempt:
        return
    names = ["history-receipt.json", "receipt.json", "history-evidence.zip", "evidence.zip"]
    if not (output / "evidence.zip").exists():
        with zipfile.ZipFile(output / "evidence.zip", "w", compression=zipfile.ZIP_DEFLATED) as archive:
            archive.write(output / "receipt.json", "receipt.json")
            archive.write(output / "attempt.json", "attempt.json")
        shutil.copyfile(output / "evidence.zip", output / "history-evidence.zip")
    for name in names:
        temporary = OUT / (name + "." + attempt + ".tmp")
        shutil.copyfile(output / name, temporary)
        os.replace(temporary, OUT / name)
    if sha(OUT / "receipt.json") != sha(output / "history-receipt.json"):
        raise ValueError("Published receipt alias differs from this attempt")
    if sha(OUT / "evidence.zip") != sha(output / "history-evidence.zip"):
        raise ValueError("Published evidence alias differs from this attempt")
    write(OUT / "attempt.json", json.loads((output / "attempt.json").read_text()))


def between(source, start, end):
    return source[source.index(start):source.index(end, source.index(start))]


def prepare(attempt):
    output = attempt_directory(attempt)
    revision = git("rev-parse", "HEAD")
    inputs = output / "inputs"
    inputs.mkdir()
    source_inputs = []
    for repository_path, relative in input_spec(revision):
        data = blob(revision, repository_path)
        path = inputs / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        source_inputs.append({"file": str(relative), "repositoryPath": str(repository_path),
                              "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)})
    package = output / "package"
    target = package / "Tests/TinycastHistoryNativeProofTests"
    target.mkdir(parents=True)
    manifest = json.loads((inputs / "source-manifest.json").read_text())
    for item in manifest["files"]:
        if sha(inputs / "vendor" / item["file"]) != item["sha256"]:
            raise ValueError("Retained native input differs from its provenance: " + item["file"])
    shutil.copyfile(inputs / "Package.swift", package / "Package.swift")
    shutil.copyfile(inputs / "NativeRender.swift", target / "NativeRender.swift")
    transformations = []

    def stage(name, text, note):
        path = target / name
        path.write_text(text, encoding="utf-8")
        transformations.append({"file": name, "sha256": sha(path), "transformation": note})

    for name in ["RenderNode.swift", "InterfaceMetrics.swift", "Appearance.swift", "ColorValue.swift", "ColorSpaces.swift", "SectionHeader.swift", "EmptyResults.swift"]:
        stage(name, (inputs / "vendor" / name).read_text(), "Unmodified complete upstream source")
    theme = (inputs / "vendor/Theme.swift").read_text()
    stage("Theme.swift", theme[:theme.index("\nextension View {")],
          "Complete upstream Theme token enum; unrelated frosted/glass view extension omitted")
    image = (inputs / "vendor/ExtensionImage.swift").read_text()
    resolver = image[:image.index("\nextension ExtensionImage {")]
    stage("ExtensionImage.swift", resolver,
          "Unmodified EnvironmentValues and ExtensionImage resolver enum; async image loader omitted")
    icon = image[image.index("struct ExtensionIconView: View {"):]
    icon = icon.replace("    @State private var loaded: NSImage?\n", "")
    task = between(icon, "            // Keyed on appearance", "\n    }\n\n    @ViewBuilder")
    icon = icon.replace(task, "")
    start = icon.index("        case .file, .fileIcon, .remote, .inline:")
    end = icon.index("        case nil:", start)
    icon = icon[:start] + "        case .file, .fileIcon, .remote, .inline:\n            placeholder\n" + icon[end:]
    stage("ExtensionIconView.swift", "import SwiftUI\n" + icon,
          "Exact production symbol/glyph/placeholder drawing; async file/remote/animated image paths omitted. Fixture runtime must emit only symbol/glyph icons.")
    cache = (inputs / "vendor/IconCache.swift").read_text()
    symbol = between(cache, "enum SystemSymbolName {", "\n/// A feature sets one")
    stage("SystemSymbolName.swift", "import AppKit\n" + symbol,
          "Unmodified complete upstream SystemSymbolName enum")
    views = (inputs / "vendor/ExtensionListView.swift").read_text()
    row = between(views, "private struct ExtensionItemRow: View {", "\nprivate struct ExtensionGridCell:")
    row = row.replace("private struct ExtensionItemRow:", "struct ExtensionItemRow:")
    row = row.replace("        .armedHover($hovered)\n", "")
    empty = between(views, "    @ViewBuilder\n    private var emptyState:", "\n    private var rowList:")
    empty = empty.replace("private var emptyState:", "var body:")
    generated = "import SwiftUI\n\n" + row + "\n\nstruct NativeEmptyComponent: View {\n"
    generated += "    @Environment(\\.metrics) private var metrics\n    @Environment(\\.isDarkAppearance) private var isDark\n    let screen: FixtureScreen\n    let assetsPath: String? = nil\n" + empty + "\n}\n"
    stage("NativeComponents.swift", generated,
          "Exact ExtensionItemRow + ExtensionAccessoriesView; row access made internal and pointer-hover modifier omitted. Exact emptyState expression hosted as NativeEmptyComponent with an explicit nil String? assetsPath for the symbol-only synthetic case. No row text/style reconstructed.")
    runtime = (inputs / "vendor/ExtensionRuntime.swift").read_text()
    helper = between(runtime, "    static func jsonArray(from json:", "\n    /// Fragment-tolerant encoding")
    stage("RuntimeJSON.swift", "import Foundation\n\nenum ExtensionRuntime {\n" + helper + "\n}\n",
          "Unmodified upstream jsonArray helper only; product runtime/service is not started")
    write(output / "source-provenance.json", {
        "schemaVersion": 1, "attemptID": attempt, "rendererSourceSHA": revision,
        "upstreamCommit": manifest["upstreamCommit"], "preparedUTC": utc(),
        "sourceInputs": source_inputs,
        "runtimeSHA": sha(inputs / "vendor/RaycastRuntime.generated.js"),
        "commandSHA": sha(inputs / "vendor/search-history.js"),
        "consumerSourceSHA": manifest["consumerSourceCommit"], "fixtureOrigin": "nonprivate synthetic",
        "fixtureSHA256": sha(inputs / "history-fixture.json"),
        "manifestSHA256": sha(inputs / "source-manifest.json"),
        "nativeAdapterSHA256": sha(inputs / "NativeRender.swift"),
        "packageManifestSHA256": sha(package / "Package.swift"),
        "fixtureHostSHA256": sha(inputs / "fixture-host.js"),
        "generatedSources": transformations, "liveBenMacAcceptance": False,
        "scope": "Production native row and empty/error component specimen; full palette/detail/window/interaction not rendered",
    })


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def png_info(path):
    require(path.is_file() and not path.is_symlink(), "Missing original PNG: " + path.name)
    with path.open("rb") as stream:
        header = stream.read(24)
    require(len(header) == 24 and header[:8] == b"\x89PNG\r\n\x1a\n" and header[12:16] == b"IHDR",
            "Invalid PNG: " + path.name)
    width, height = struct.unpack(">II", header[16:24])
    require(width > 0 and height > 0, "PNG has no pixels: " + path.name)
    return {"file": path.name, "sha256": sha(path), "bytes": path.stat().st_size,
            "widthPixels": width, "heightPixels": height}


def instant(value):
    parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(parsed.tzinfo is not None, "Receipt timestamp has no time zone")
    return parsed


def validate(output, attempt, record, native, source):
    require(source["attemptID"] == attempt and native["attemptID"] == attempt,
            "Native/source receipt belongs to another attempt")
    revision = git("rev-parse", "HEAD")
    require(source["rendererSourceSHA"] == revision, "Current commit differs from prepared source")
    inputs = output / "inputs"
    recorded = {item["file"]: item for item in source["sourceInputs"]}
    spec = input_spec(revision)
    require(len(recorded) == len(source["sourceInputs"]) == len(spec), "Input provenance is incomplete or duplicated")
    require(set(recorded) == {str(relative) for _, relative in spec}, "Input provenance has a different source set")
    for repository_path, relative in spec:
        expected = blob(revision, repository_path)
        item = recorded[str(relative)]
        require(item["repositoryPath"] == str(repository_path)
                and item["sha256"] == hashlib.sha256(expected).hexdigest()
                and item["bytes"] == len(expected)
                and sha(inputs / relative) == item["sha256"],
                "Executed input changed or differs from committed source: " + str(relative))
    for name in ["prepare.py", "render-history.sh"]:
        require(sha(HERE / name) == sha(inputs / name), "Running wrapper differs from its committed input: " + name)
    manifest = json.loads((inputs / "source-manifest.json").read_text())
    for item in manifest["files"]:
        require(sha(inputs / "vendor" / item["file"]) == item["sha256"], "Vendor pin mismatch: " + item["file"])
    hashes = {
        "runtimeSHA": "vendor/RaycastRuntime.generated.js", "commandSHA": "vendor/search-history.js",
        "fixtureSHA256": "history-fixture.json", "fixtureHostSHA256": "fixture-host.js",
        "nativeAdapterSHA256": "NativeRender.swift", "manifestSHA256": "source-manifest.json",
    }
    for key, relative in hashes.items():
        require(source[key] == sha(inputs / relative), "Prepared input hash mismatch: " + key)
    require(source["runtimeSHA"] == manifest["runtimeSHA256"]
            and source["commandSHA"] == manifest["commandSHA256"]
            and source["consumerSourceSHA"] == manifest["consumerSourceCommit"]
            and source["upstreamCommit"] == manifest["upstreamCommit"], "Pinned product identity mismatch")
    command_source = b'"use strict";\n' + (inputs / "consumer-source/src/lib.js").read_bytes()
    command_source += (inputs / "consumer-source/src/search-history.js").read_bytes()
    require(hashlib.sha256(command_source).hexdigest() == source["commandSHA"],
            "Retained command differs from the repaired consumer source")
    target = output / "package/Tests/TinycastHistoryNativeProofTests"
    generated = {item["file"]: item for item in source["generatedSources"]}
    require(len(generated) == len(source["generatedSources"]), "Generated source names repeat")
    require({p.name for p in target.glob("*.swift")} == set(generated) | {"NativeRender.swift"},
            "Executed Swift source set differs from provenance")
    for name, item in generated.items():
        require(Path(name).name == name and sha(target / name) == item["sha256"], "Generated source changed: " + name)
    require(sha(target / "NativeRender.swift") == source["nativeAdapterSHA256"]
            and sha(output / "package/Package.swift") == source["packageManifestSHA256"]
            and source["packageManifestSHA256"] == sha(inputs / "Package.swift"), "Executed package/renderer changed")
    require(native["schemaVersion"] == 1 and native["status"] == "RENDERED_COMPONENTS_AWAITING_VISUAL_REVIEW"
            and native["fixtureOrigin"] == "nonprivate synthetic" and native["liveBenMacAcceptance"] is False
            and source["fixtureOrigin"] == "nonprivate synthetic" and source["liveBenMacAcceptance"] is False,
            "Native receipt scope/status mismatch")
    for key in ["rendererSourceSHA", "upstreamCommit", "runtimeSHA", "consumerSourceSHA", "commandSHA", "fixtureSHA256", "fixtureHostSHA256"]:
        require(native[key] == source[key], "Native source metadata mismatch: " + key)
    require(isinstance(native["realHost"], str) and bool(native["realHost"])
            and isinstance(native["OS"], str) and bool(native["OS"])
            and type(native["PID"]) is int and native["PID"] > 0, "Native host/process identity is missing")
    # The native ISO8601DateFormatter records whole seconds. Compare at that
    # recorded precision; the UUID and source hashes bind the exact attempt.
    start = instant(record["startedUTC"]).replace(microsecond=0)
    end = datetime.datetime.now(datetime.timezone.utc)
    require(start <= instant(native["captureUTC"]) <= end, "Native receipt time is outside this attempt")
    fixture = json.loads((inputs / "history-fixture.json").read_text())
    require(fixture["schemaVersion"] == 1 and len(fixture["entries"]) == 3, "Unexpected synthetic fixture")
    descriptions = {item["file"]: item for item in native["images"]}
    require(len(native["images"]) == len(descriptions) == 2
            and set(descriptions) == {"history.png", "history-error.png"}, "Native images are missing or repeated")
    images = []
    for name, expected_rows, expected_error in [("history.png", 3, ""), ("history-error.png", 0, "History Unavailable")]:
        actual = png_info(output / name)
        declared = descriptions[name]
        for key in ["file", "sha256", "bytes", "widthPixels", "heightPixels"]:
            require(declared[key] == actual[key], "Original PNG metadata mismatch: " + name + " " + key)
        require(declared["actualRows"] == expected_rows and declared["error"] == expected_error
                and declared["fixtureOrigin"] == "nonprivate synthetic" and declared["liveBenMacAcceptance"] is False,
                "Native row/error origin mismatch: " + name)
        require(start <= instant(declared["captureUTC"]) <= instant(declared["completedUTC"]) <= end,
                "PNG time is outside this attempt: " + name)
        tree = output / declared["runtimeTreeFile"]
        require(declared["runtimeTreeFile"] == name[:-4] + "-runtime-tree.json"
                and sha(tree) == declared["runtimeTreeSHA256"], "Native runtime tree changed: " + name)
        json.loads(tree.read_text())
        images.append({**declared, **actual})
    require(native["actualRows"] == 3 and native["imageFile"] == "history.png"
            and native["imageSHA256"] == descriptions["history.png"]["sha256"], "Primary image/row binding mismatch")
    return images


def collect(code, attempt):
    output = attempt_directory(attempt)
    output.mkdir(parents=True, exist_ok=True)
    receipt = {"schemaVersion": 1, "attemptID": attempt, "attemptDirectory": str(output),
               "status": "FAILED", "executorExitCode": code, "collectedUTC": utc(),
               "collectorHost": platform.node(), "collectorOS": platform.platform(),
               "fixtureOrigin": "nonprivate synthetic", "liveBenMacAcceptance": False,
               "images": [], "visualReviewPerformed": False, "collectorValidation": "FAILED"}
    record = {"schemaVersion": 1, "attemptID": attempt, "output": str(output)}
    failure = None
    try:
        record = json.loads((output / "attempt.json").read_text())
        require(record["attemptID"] == attempt, "Attempt record identity mismatch")
        source = json.loads((output / "source-provenance.json").read_text())
        native = json.loads((output / "native-history-receipt.json").read_text())
        images = validate(output, attempt, record, native, source)
        receipt.update(native)
        receipt.update(sourceProvenance=source, images=images,
                       nativeReceiptSHA256=sha(output / "native-history-receipt.json"))
        require(code == 0, "Native executor exited with code " + str(code))
        receipt["collectorValidation"] = "PASS"
        receipt["status"] = "RENDERED_COMPONENTS_AWAITING_VISUAL_REVIEW"
    except Exception as error:
        failure = type(error).__name__ + ": " + str(error)
        receipt["status"] = "FAILED"
        receipt["collectorValidation"] = "FAILED"
        receipt["collectionError"] = failure
    record.update(status=receipt["status"], finishedUTC=utc(), exitCode=code)
    write(output / "attempt.json", record)
    write(output / "history-receipt.json", receipt)
    shutil.copyfile(output / "history-receipt.json", output / "receipt.json")
    require(sha(output / "receipt.json") == sha(output / "history-receipt.json"), "Receipt aliases differ")
    files = [p for p in output.iterdir() if p.is_file() and not p.is_symlink() and p.suffix in [".json", ".png", ".log"]]
    # Retain partial input/staging files on failure, not just the success hashes.
    for directory in [output / "inputs", output / "package"]:
        if directory.exists():
            files.extend(p for p in directory.rglob("*") if p.is_file() and not p.is_symlink())
    temporary = output / "evidence.zip.tmp"
    with zipfile.ZipFile(temporary, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for path in files:
            archive.write(path, str(path.relative_to(output)))
    os.replace(temporary, output / "evidence.zip")
    shutil.copyfile(output / "evidence.zip", output / "history-evidence.zip")
    require(sha(output / "evidence.zip") == sha(output / "history-evidence.zip"), "Evidence aliases differ")
    publish(output, attempt)
    if failure:
        raise RuntimeError(failure)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["begin", "path", "prepare", "collect"])
    parser.add_argument("--attempt")
    parser.add_argument("--exit-code", type=int)
    args = parser.parse_args()
    if args.attempt is None:
        parser.error("this action requires --attempt UUID")
    args.attempt = str(uuid.UUID(args.attempt))
    if args.action == "collect":
        if args.exit_code is None:
            parser.error("collect requires --exit-code")
        collect(args.exit_code, args.attempt)
    elif args.exit_code is not None:
        parser.error("only collect accepts --exit-code")
    elif args.action == "begin":
        begin(args.attempt)
    elif args.action == "path":
        print(attempt_directory(args.attempt))
    else:
        prepare(args.attempt)
