"""Portable tests for the Company terms native UI check. Run this module in its
own Python process: its audit guard rejects every process and network operation.
No Swift is compiled and no native main is called.

forit/company-ui-check-contract.json is the contract. These tests fail when the
manifest, the Swift fixture (read as text) and the driver disagree on any mode,
key, phase, reason, schema id or expected value, and when the manifest carries
a key its schema does not allow.
"""

import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import runpy
import sys
import tempfile
import unittest
from unittest import mock
import zipfile


def offline_guard(event, _arguments):
    if event in {"subprocess.Popen", "os.system", "os.exec", "os.posix_spawn", "os.spawn", "os.fork", "os.forkpty"} or event.startswith("socket."):
        raise AssertionError("Offline UI check tests refused a process/network operation: " + event)


sys.addaudithook(offline_guard)
ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("dictate_company_ui_check", Path(__file__).with_name("check-company-dictionary-ui.py"))
check = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check)
MANIFEST_PATH = ROOT / "forit" / "company-ui-check-contract.json"
MANIFEST_BYTES = MANIFEST_PATH.read_bytes()
MANIFEST = json.loads(MANIFEST_BYTES)
DRIVER = Path(check.__file__).read_text(encoding="utf-8")
SWIFT = (ROOT / MANIFEST["fixture"]["source"]).read_text(encoding="utf-8")
RECORD = MANIFEST["failureRecord"]
MODES = MANIFEST["modes"]
OUTCOMES = MANIFEST["outcomes"]
# One SHA-256 per contract version, over the bytes of the manifest file: the
# digest --plan prints. Any change to the file needs a new version and a new row.
CONTRACT_HISTORY = {
    1: "bbe8cf48ec1aac003fedb48304f9178ed40545744cd21d73cc9e64d1b3777d41",
    2: "85f70e775a74f1a6173e0e04d12338ecb3a37c066331b4f85bced7cad73fc02e",
    3: "23136492f8b1bbe0211a4e4613ebe4f5124d0ac0c5b8f13e0d873feffe428378",
}
# One SHA-256 per schema id, over the outline of the driver's CONTRACT_SHAPE.
# A change to the shape of the manifest needs a new schema id and a new row.
SHAPE_HISTORY = {
    "forit.dictate.company-ui-check-contract.v1": "8b391e762a38cdc8718c47ab7a7a4093d177cc7f9ecab61a67ffa08fa5e142d5",
}


def block(opening, closing="\n}\n"):
    start = SWIFT.index(opening) + len(opening)
    return SWIFT[start:SWIFT.index(closing, start)]


def raw_cases(text):
    return re.findall(r'^    case (\w+) = "(\w+)"$', text, re.MULTILINE)


def table(name):
    rows = block(f"    static let {name}: [String: ModelState] = [\n", "    ]\n").splitlines()
    pattern = re.compile(r'"([a-z-]+)": \.init\(state: "(\w+)", terms: (\d+), active: (\d+), included: (\d+)\),')
    parsed = [pattern.fullmatch(row.strip()) for row in rows]
    assert all(parsed), "every model row is one line in the fixed form"
    keys = MANIFEST["modelState"]["keys"]
    return {m[1]: dict(zip(keys, (m[2], int(m[3]), int(m[4]), int(m[5])))) for m in parsed}


def quoted(value):
    return json.dumps(value)


def outline(shape):
    """The manifest's schema as plain values, so that it can be digested."""
    if isinstance(shape, list):
        return [outline(shape[0])]
    if isinstance(shape, check.Each):
        return {"*": outline(shape.shape)}
    if isinstance(shape, dict):
        return {key: outline(item) for key, item in shape.items()}
    return {str: "text", int: "count", bool: "flag", check.CODE: "code", check.MODEL: "model"}[shape]


def function(name, source=None):
    """Source text of one top-level function of the driver."""
    source = DRIVER if source is None else source
    start = source.index("\ndef " + name + "(")
    return source[start:source.index("\n\n\n", start)]


def variant(folder, change):
    """The driver loaded beside a changed copy of the manifest, as a caller at
    another commit would meet it. Everything the driver takes from the manifest
    must follow the change.
    """
    value = copy.deepcopy(MANIFEST)
    change(value)
    root = Path(tempfile.mkdtemp(prefix="variant-", dir=folder))
    target = root / "scripts" / Path(check.__file__).name
    target.parent.mkdir()
    target.write_bytes(Path(check.__file__).read_bytes())
    (root / "forit").mkdir()
    (root / check.CONTRACT_RELATIVE).write_text(json.dumps(value), encoding="utf-8")
    spec = importlib.util.spec_from_file_location("dictate_company_ui_check_" + root.name.replace("-", "_"), target)
    module = importlib.util.module_from_spec(spec)
    with mock.patch.object(sys, "dont_write_bytecode", True):
        spec.loader.exec_module(module)
    return module


class ContractManifestTests(unittest.TestCase):
    """The manifest alone: its schema, its rules and its version."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="dictate-company-ui-contract-")
        self.addCleanup(self.temporary.cleanup)
        self.path = Path(self.temporary.name).resolve() / "contract.json"

    def load(self, value):
        self.path.write_bytes(value if isinstance(value, bytes) else json.dumps(value).encode("utf-8"))
        return check.load_contract(self.path)

    def refused(self, value, note):
        with self.assertRaises(ValueError, msg=note):
            self.load(value)

    def dictionaries(self, value, shape, path=()):
        """Every object in the manifest with the part of the schema that governs it."""
        if isinstance(value, dict):
            yield path, shape
            for key, item in value.items():
                if isinstance(shape, check.Each):
                    inner = shape.shape
                elif isinstance(shape, dict):
                    inner = shape[key]
                else:
                    inner = None
                yield from self.dictionaries(item, inner, path + (key,))

    @staticmethod
    def at(value, path):
        for key in path:
            value = value[key]
        return value

    def test_the_repository_manifest_is_accepted_and_is_what_the_driver_uses(self):
        value, digest = check.load_contract(MANIFEST_PATH)
        self.assertEqual(value, MANIFEST)
        self.assertEqual(digest, hashlib.sha256(MANIFEST_BYTES).hexdigest())
        self.assertEqual(check.CONTRACT, MANIFEST)
        self.assertEqual(check.CONTRACT_SHA256, digest)
        self.assertEqual(ROOT / check.CONTRACT_RELATIVE, MANIFEST_PATH)
        self.assertEqual(MANIFEST["schema"], "forit.dictate.company-ui-check-contract.v1")
        self.assertEqual(self.load(MANIFEST)[0], MANIFEST)

    def test_a_key_the_schema_does_not_allow_is_refused_at_every_level(self):
        places = list(self.dictionaries(MANIFEST, check.CONTRACT_SHAPE))
        self.assertGreater(len(places), 40)
        for path, _ in places:
            value = copy.deepcopy(MANIFEST)
            self.at(value, path)["unlisted"] = True
            self.refused(value, path)
            value = copy.deepcopy(MANIFEST)
            self.at(value, path)["unlisted"] = "synthetic text"
            if path != ("driverReasons",):  # a further driver reason with its meaning is a valid manifest
                self.refused(value, path)

    def test_a_missing_key_is_refused_at_every_fixed_level(self):
        removed = 0
        for path, shape in self.dictionaries(MANIFEST, check.CONTRACT_SHAPE):
            if isinstance(shape, check.Each):
                continue
            for key in self.at(MANIFEST, path):
                value = copy.deepcopy(MANIFEST)
                del self.at(value, path)[key]
                self.refused(value, path + (key,))
                removed += 1
        self.assertGreater(removed, 150)

    def test_values_outside_the_rules_are_refused(self):
        def changed(path, replacement):
            value = copy.deepcopy(MANIFEST)
            self.at(value, path[:-1])[path[-1]] = replacement
            return value

        model = ("modes", "withdrawn", "modelState")
        ended = MODES["withdrawn"]["modelState"]
        cases = (
            (("schema",), "forit.dictate.company-ui-check-contract.v2"), (("version",), 0), (("version",), True),
            (("version",), "1"), (("version",), 1.0), (("commonRevision",), "e914760"),
            (("commonRevision",), "E" * 40), (("entryPoints", "driver"), "/synthetic/driver.py"),
            (("entryPoints", "driver"), "scripts/../driver.py"), (("entryPoints", "route"), []),
            (("entryPoints", "route"), ["/bin/bash", "/bin/bash"]), (("entryPoints", "plan"), "--plan"),
            (("fixture", "version"), ""), (("fixture", "version"), "line\nbreak"),
            (("fixture", "source"), "forit/ui-fixtures/Other.swift"),
            (("fixture", "arguments"), ["-forit-fixture", "{mode}"]),
            (("fixture", "largeWindowModes"), ["full", "unlisted"]), (("fixture", "appearances"), ["light", 1]),
            (("fixture", "window"), "900 by 600"), (("fixture", "window"), "900x"), (("fixture", "window"), "x600"),
            (("fixture", "window"), "0900x600"), (("fixture", "window"), "900x600x2"), (("fixture", "window"), "900X600"),
            (("fixture", "largeWindow"), "1600x"), (("fixture", "largeWindow"), MANIFEST["fixture"]["window"]),
            (("entryPoints", "requiredEnvironment"), list(MANIFEST["entryPoints"]["requiredEnvironment"].values())),
            (("entryPoints", "requiredEnvironment", "gateRun"), MANIFEST["entryPoints"]["requiredEnvironment"]["commonRoot"]),
            (("entryPoints", "requiredEnvironment", "gateRun"), "synthetic name"),
            (("entryPoints", "requiredEnvironment", "sourceCommit"), "SYNTHETIC_OTHER_COMMIT"),
            (("fixture", "sourceCommitEnvironment"), "SYNTHETIC_OTHER_COMMIT"),
            (("fixture", "captureEnvironment"), MANIFEST["fixture"]["outputEnvironment"]),
            (("fixture", "package", "swiftToolsVersion"), "6"), (("fixture", "package", "swiftToolsVersion"), 6.0),
            (("fixture", "package", "platform"), "mac OS"), (("fixture", "package", "minimumPlatformVersion"), "15"),
            (("fixture", "package", "minimumPlatformVersion"), 0), (("fixture", "package", "swiftLanguageMode"), 5.0),
            (("fixture", "package", "commonProduct"), "Synthetic Common"), (("fixture", "product"), "Synthetic/Product"),
            (("fixture", "infoPlist", "LSUIElement"), 1), (("fixture", "infoPlist", "LSUIElement"), "true"),
            (("fixture", "captureDirectory"), "shots"), (("fixture", "captureDirectory"), "native/screen.png"),
            (("fixture", "captureDirectoryRule"), ""),
            (("modes", "Full"), MODES["full"]), (("modes", "full", "meaning"), ["text"]),
            (model, {**ended, "state": "signed-out"}), (model, {**ended, "termCount": -1}),
            (model, {**ended, "termCount": 4097}), (model, {**ended, "termCount": "0"}),
            (model, {**ended, "activeTermCount": False}), (model, {**ended, "extra": 0}),
            (model, {key: ended[key] for key in list(ended)[:-1]}), (model, []),
            (("accessModes", "ended"), "signout"), (("accessModes", "delivered"), "unlisted"),
            (("modelState", "keys"), ["state", "state"]), (("modelState", "states"), []),
            (("modelState", "maximumCount"), 0), (("results", "cell", "file"), "../fixture-result.json"),
            (("results", "capture"), ["native/screen.png"]),
            (("results", "capture"), ["native/screen.png", "other/screen.png.receipt.json", "native/screen.png.mark"]),
            (("results", "archive", "file"), "evidence.zip"), (("results", "failure", "schema"), "forit.dictate.other.v2"),
            (("results", "receipt", "statusKey"), MANIFEST["results"]["receipt"]["cellsKey"]),
            (("results", "receipt", "statusKey"), "failureReason"), (("results", "receipt", "cellsKey"), "failureCell"),
            (("results", "receipt", "cellsKey"), "cell list"), (("results", "receipt", "successStatus"), OUTCOMES["failed"]["status"]),
            (("results", "receipt", "successStatus"), "PASS"), (("results", "receipt", "cellKeys"), ["fixture", "fixture"]),
            (("results", "receipt", "cellKeys"), ["fixture", "size points"]), (("results", "receipt", "cellKeys"), []),
            (("results", "archive", "cellDirectory"), "cells/{mode}-{appearance}"),
            (("results", "archive", "cellDirectory"), "cells/{mode}-{appearance}-{window}-{mode}"),
            (("results", "archive", "cellDirectory"), "cells/{mode}-{appearance}-{window}-{other}"),
            (("results", "archive", "cellDirectory"), "{mode}/{appearance}-{window}"),
            (("results", "archive", "cellDirectory"), "{mode}-{appearance}-{window}"),
            (("results", "archive", "cellDirectory"), "/cells/{mode}-{appearance}-{window}"),
            (("results", "archive", "cellDirectory"), "../{mode}-{appearance}-{window}"),
            (("results", "archive", "cellDirectory"), "cells/more/{mode}-{appearance}-{window}"),
            (("results", "archive", "cellMembers"), ["cell", "receipt"]), (("results", "archive", "cellMembers"), []),
            (("results", "archive", "cellList"), "cells/list.json"), (("results", "archive", "cellList"), "cells"),
            (("outcomes", "captured", "exitCode"), 1), (("outcomes", "failed", "exitCode"), 0),
            (("outcomes", "timedOut", "exitCode"), OUTCOMES["failed"]["exitCode"]),
            (("outcomes", "interrupted", "exitCode"), OUTCOMES["refused"]["exitCode"]),
            (("outcomes", "refused", "exitCode"), 65), (("outcomes", "failed", "exitCode"), 256),
            (("outcomes", "failed", "exitCode"), -1), (("outcomes", "failed", "exitCode"), True),
            (("outcomes", "failed", "exitCode"), "1"), (("outcomes", "failed", "status"), OUTCOMES["captured"]["status"]),
            (("outcomes", "timedOut", "status"), "timed out"), (("outcomes", "captured", "status"), "PASS"),
            (("outcomes", "refused"), {**OUTCOMES["refused"], "status": "REFUSED"}),
            (("results", "cell", "schema"), RECORD["schema"]), (("failureRecord", "optional"), ["fixture", "reason"]),
            (("failureRecord", "phases"), ["Input"]), (("failureRecord", "reasons"), RECORD["reasons"] + ["free text"]),
            (("failureRecord", "reasons"), RECORD["reasons"] + ["cell_timeout"]),
            (("failureRecord", "reasons"), RECORD["reasons"][:-1] + RECORD["reasons"][:1]),
            (("failureRecord", "maximumBytes"), 1 << 21), (("captureStatus", "phase"), "sign-out"),
            (("captureStatus", "cases", "invalidWindow"), "capture_failed"),
            (("driverReasons", "Cell Timeout"), "text"),
        )
        for path, replacement in cases:
            self.refused(changed(path, replacement), (path, replacement))
        # The driver reads these keys of every failure record without asking.
        self.assertEqual(sorted(check.FAILURE_INDEXED), sorted(RECORD["required"]))
        for key in check.FAILURE_INDEXED:
            self.refused(changed(("failureRecord", "required"), [item for item in RECORD["required"] if item != key]), key)
        text = MANIFEST_BYTES.decode("utf-8")
        version = f'"version": {MANIFEST["version"]},'
        for data in (b"", b"[]", b"{", b"\xff", MANIFEST_BYTES + b" " * check.CONTRACT_LIMIT, b"[" * 100_000,
                     text.replace(version, version + version, 1).encode("utf-8"),
                     text.replace('"maximumCount": 4096', '"maximumCount": NaN', 1).encode("utf-8")):
            self.refused(data, data[:24])
        self.assertIn(version, text)
        self.assertIn('"maximumCount": 4096', text)

    def test_a_missing_or_linked_manifest_is_refused(self):
        with self.assertRaises(ValueError):
            check.load_contract(self.path)
        os.symlink(MANIFEST_PATH, self.path)
        with self.assertRaises(ValueError):
            check.load_contract(self.path)

    def test_a_refused_manifest_ends_the_program_with_one_line_and_the_refused_exit_code(self):
        def window(value):
            value["fixture"]["window"] = "900 by 600"

        def record(value):
            value["failureRecord"]["required"].remove("phase")

        def unlisted(value):
            value["results"]["unlisted"] = True

        for change in (window, record, unlisted):
            value = copy.deepcopy(MANIFEST)
            change(value)
            root = Path(tempfile.mkdtemp(prefix="program-", dir=self.temporary.name)).resolve()
            target = root / "scripts" / Path(check.__file__).name
            target.parent.mkdir()
            target.write_bytes(Path(check.__file__).read_bytes())
            (root / "forit").mkdir()
            (root / check.CONTRACT_RELATIVE).write_text(json.dumps(value), encoding="utf-8")
            stream = io.StringIO()
            with contextlib.redirect_stderr(stream), self.assertRaises(SystemExit) as caught:
                runpy.run_path(str(target), run_name="__main__")
            self.assertEqual(caught.exception.code, OUTCOMES["refused"]["exitCode"], change.__name__)
            self.assertRegex(stream.getvalue(), r"\Aforit-company-ui: Contract manifest [^\n]+\n\Z")
            self.assertNotIn("Traceback", stream.getvalue())
            # Imported, the same manifest is an ordinary error for the importer.
            with self.assertRaises(ValueError):
                try:
                    variant(self.temporary.name, change)
                except SystemExit:
                    self.fail("An importer must get the error, not an exit")

    def test_any_change_to_the_contract_needs_a_new_version(self):
        # The same bytes and the same digest --plan prints as contractSHA256, so
        # that no edit, not even of spacing, changes the published digest unseen.
        digest = hashlib.sha256(MANIFEST_BYTES).hexdigest()
        self.assertEqual(sorted(CONTRACT_HISTORY), list(range(1, len(CONTRACT_HISTORY) + 1)))
        self.assertEqual(MANIFEST["version"], max(CONTRACT_HISTORY))
        self.assertEqual(CONTRACT_HISTORY[MANIFEST["version"]], digest,
                         "The contract changed: raise its version and record the new digest in CONTRACT_HISTORY")
        self.assertEqual(len(set(CONTRACT_HISTORY.values())), len(CONTRACT_HISTORY))
        self.assertEqual(check.CONTRACT_SHA256, digest)
        self.assertEqual(check.build_plan("a" * 40, False)["contractSHA256"], CONTRACT_HISTORY[MANIFEST["version"]])
        self.assertEqual(self.load(MANIFEST_BYTES + b"\n")[0], MANIFEST)
        self.assertNotEqual(self.load(MANIFEST_BYTES + b"\n")[1], digest)

    def test_any_change_to_the_shape_needs_a_new_schema_id(self):
        text = json.dumps(outline(check.CONTRACT_SHAPE), sort_keys=True, separators=(",", ":"))
        self.assertEqual(list(SHAPE_HISTORY)[-1], MANIFEST["schema"])
        self.assertEqual(SHAPE_HISTORY[MANIFEST["schema"]], hashlib.sha256(text.encode("utf-8")).hexdigest(),
                         "The shape of the contract changed: give it a new schema id and record its digest in SHAPE_HISTORY")
        self.assertEqual(len(set(SHAPE_HISTORY.values())), len(SHAPE_HISTORY))
        for name in SHAPE_HISTORY:
            self.assertRegex(name, r"\Aforit\.dictate\.company-ui-check-contract\.v[1-9][0-9]*\Z")

    def test_the_manifest_describes_only_this_repository(self):
        fixture, results = MANIFEST["fixture"], MANIFEST["results"]
        for relative in (MANIFEST["entryPoints"]["driver"], fixture["source"], *fixture["sources"],
                         MANIFEST["entryPoints"]["route"][1], MANIFEST["entryPoints"]["plan"][1], check.CONTRACT_RELATIVE):
            path = ROOT / relative
            self.assertTrue(path.is_file() and not path.is_symlink(), relative)
        text = MANIFEST_BYTES.decode("ascii")
        for pattern in (r"://", r"\b\d+\.\d+\.\d+\.\d+\b", r"/home/", r"/Users/", r"@", r"\.invalid\b|\.com\b|\.org\b"):
            self.assertNotRegex(text, pattern)
        self.assertEqual(Path(check.__file__).resolve(), ROOT / MANIFEST["entryPoints"]["driver"])
        wrapper = (ROOT / MANIFEST["entryPoints"]["route"][1]).read_text(encoding="utf-8")
        self.assertIn('"$root/' + MANIFEST["entryPoints"]["driver"] + '"', wrapper)
        self.assertEqual(MANIFEST["entryPoints"]["route"][2:], ["--execute"])
        self.assertEqual(MANIFEST["entryPoints"]["plan"][2:], ["--plan"])
        self.assertIn("--plan|--execute)", wrapper)
        self.assertEqual(results["receipt"]["file"].split("/")[0], "build")
        # The route script cannot read the manifest: its refusals are held equal here.
        self.assertEqual(set(re.findall(r"\bexit (\d+)", wrapper)), {"0", str(OUTCOMES["refused"]["exitCode"])})
        self.assertEqual(wrapper.count("exit 0"), 1)
        for call in (MANIFEST["entryPoints"]["route"], MANIFEST["entryPoints"]["plan"]):
            self.assertTrue(wrapper.startswith("#!" + call[0] + "\n"), call)
            self.assertEqual(len(call), 3)
        self.assertIn("--help) printf", wrapper)

    def test_outcomes_name_one_success_and_distinct_exit_codes(self):
        receipt = MANIFEST["results"]["receipt"]
        self.assertEqual(list(OUTCOMES), ["captured", "failed", "timedOut", "interrupted", "refused"])
        self.assertEqual(receipt["successStatus"], OUTCOMES["captured"]["status"])
        self.assertEqual([name for name, outcome in OUTCOMES.items() if outcome["exitCode"] == 0], ["captured"])
        self.assertNotIn("status", OUTCOMES["refused"])
        codes = [outcome["exitCode"] for outcome in OUTCOMES.values()]
        self.assertEqual(len(set(codes)), len(codes))
        self.assertEqual(check.REFUSED_EXIT, OUTCOMES["refused"]["exitCode"])
        for outcome in OUTCOMES.values():
            self.assertNotIn("\n", outcome["meaning"])

    def test_modes_and_expected_states_are_coherent(self):
        keys, states = MANIFEST["modelState"]["keys"], MANIFEST["modelState"]["states"]
        self.assertEqual(keys, ["state", "termCount", "activeTermCount", "includedTermCount"])
        for name, mode in MODES.items():
            self.assertNotIn("\n", mode["meaning"])
            for model in (mode["initialModelState"], mode["modelState"]):
                self.assertEqual(list(model), keys, name)
                self.assertIn(model["state"], states)
                self.assertTrue(0 <= model["includedTermCount"] <= model["activeTermCount"] == model["termCount"], name)
                if model["state"] in ("loading", "unavailable"):
                    self.assertEqual([model[key] for key in keys[1:]], [0, 0, 0], name)
        # The access pair: delivery holds every term, ended access holds none.
        self.assertEqual(MANIFEST["accessModes"], {"delivered": "full", "ended": "withdrawn"})
        delivered, ended = MODES["full"], MODES["withdrawn"]
        self.assertEqual(delivered["modelState"], {"state": "ready", "termCount": 3, "activeTermCount": 3, "includedTermCount": 3})
        self.assertEqual(delivered["initialModelState"], delivered["modelState"])
        self.assertEqual(ended["initialModelState"], delivered["modelState"])
        self.assertEqual(ended["modelState"], {"state": "unavailable", "termCount": 0, "activeTermCount": 0, "includedTermCount": 0})


class FixtureSourceTests(unittest.TestCase):
    """The Swift fixture must name exactly what the manifest lists."""

    def setUp(self):
        self.reasons = raw_cases(block("private enum FixtureReason: String, Error {\n"))

    def test_phases_and_reasons_match_in_order(self):
        phases = raw_cases(block("private enum FixturePhase: String {\n"))
        self.assertEqual([value for _, value in phases], RECORD["phases"])
        self.assertEqual([value for _, value in self.reasons], RECORD["reasons"])

    def test_every_reason_is_thrown_or_assigned_somewhere(self):
        declaration = block("private enum FixtureReason: String, Error {\n", "\n    /// The shared capture harness")
        remainder = SWIFT.replace(declaration, "")
        for case, _ in self.reasons:
            self.assertRegex(remainder, r"\." + case + r"\b", case)

    def test_modes_and_expected_model_states_match(self):
        allowed = re.search(r"let allowed = \[(.+)\]\n", SWIFT)
        self.assertEqual(re.findall(r'"([a-z-]+)"', allowed[1]), list(MODES))
        self.assertEqual(table("initial"), {name: mode["initialModelState"] for name, mode in MODES.items()})
        self.assertEqual(list(table("initial")), list(MODES))
        self.assertEqual(table("refreshed"), {name: mode["modelState"] for name, mode in MODES.items()
                                              if mode["modelState"] != mode["initialModelState"]})
        self.assertIn('if fixture == "updated" || fixture == "withdrawn" {', SWIFT)
        self.assertEqual(sorted(table("refreshed")), ["updated", "withdrawn"])

    def test_model_state_keys_and_state_names_match(self):
        states = re.findall(r'case \.(\w+): return "(\w+)"', block("    static func name(", "\n    }\n"))
        self.assertEqual([value for _, value in states], MANIFEST["modelState"]["states"])
        self.assertTrue(all(case == value for case, value in states))
        record = re.search(r"var record: \[String: Any\] \{\n\s+\[(.+)\]\n", SWIFT)
        self.assertEqual(re.findall(r'"(\w+)": \w+', record[1]), MANIFEST["modelState"]["keys"])
        self.assertEqual(re.findall(r'"\w+": (\w+)', record[1]), ["state", "terms", "active", "included"])

    def test_capture_status_cases_match(self):
        names = dict(self.reasons)
        mapping = re.findall(r'case "(\w+)": return \.(\w+)', block("    static func harness(", "\n    }\n"))
        self.assertEqual({token: names[case] for token, case in mapping}, MANIFEST["captureStatus"]["cases"])

    def test_failure_record_matches_and_holds_no_free_text(self):
        self.assertEqual(SWIFT.count(quoted(RECORD["schema"])), 1)
        writer = block("    private func writeFailure(_ error: Error) {\n", "\n    }\n")
        closed, detail = writer.split('appendingPathComponent(' + quoted(MANIFEST["results"]["failure"]["file"]) + ')', 1)
        closed = closed.split("guard let ownedOutput else { return }\n", 1)[1]
        self.assertIn('"schema": ' + quoted(RECORD["schema"]) + ', "status": ' + quoted(RECORD["status"]), closed)
        self.assertIn('"phase": phase.rawValue, "reason": reason.rawValue', closed)
        always = set(re.findall(r'"(\w+)": ', closed))
        sometimes = set(re.findall(r'value\["(\w+)"\] = ', closed))
        self.assertEqual(always, set(RECORD["required"]))
        self.assertEqual(sometimes, set(RECORD["optional"]))
        for text in ("localizedDescription", "String(describing", '"error"', "hierarchy", "interactions\""):
            self.assertNotIn(text, closed)
        self.assertIn('appendingPathComponent(' + quoted(MANIFEST["results"]["failureDetail"]["file"]) + ')', detail)
        self.assertNotIn("FixtureFailure", SWIFT)
        # Every throw names a closed reason; none composes a message.
        throws = re.findall(r"\bthrow ([^\n}]+)", SWIFT)
        self.assertGreater(len(throws), 30)
        for thrown in throws:
            self.assertRegex(thrown.strip(), r"\A(FixtureReason\.\w+|reason|FixtureReason\.harness\(error\))\Z")

    def test_result_file_version_and_common_revision_match(self):
        cell = MANIFEST["results"]["cell"]
        evidence = block("        let evidence: [String: Any] = [\n", "\n        ]\n")
        self.assertIn('"schema": ' + quoted(cell["schema"]) + ', "fixture": fixture,', evidence)
        self.assertIn('"fixtureVersion": ' + quoted(MANIFEST["fixture"]["version"]) + ",", evidence)
        self.assertIn('"commonRevision": ' + quoted(MANIFEST["commonRevision"]) + ",", evidence)
        self.assertIn('"modelState": (observedModel ?? currentModel).record, "expectedModelState": currentModel.record', evidence)
        self.assertLessEqual(set(cell["keys"]), set(re.findall(r'"(\w+)": ', evidence)))
        for value in (cell["schema"], MANIFEST["fixture"]["version"], MANIFEST["commonRevision"]):
            self.assertEqual(SWIFT.count(quoted(value)), 1, value)
        self.assertIn('appendingPathComponent(' + quoted(cell["file"]) + ')', SWIFT)
        self.assertEqual(SWIFT.count("company-ui-fixture.v"), 1)

    def test_process_arguments_environment_and_bundle_match(self):
        fixture = MANIFEST["fixture"]
        arguments = fixture["arguments"]
        flags, values = arguments[0::2], arguments[1::2]
        self.assertIn("guard args.count == %d," % (len(arguments) + 1), SWIFT)
        self.assertIn("let keys: Set<String> = [" + ", ".join(map(quoted, flags)) + "]", SWIFT)
        self.assertEqual(flags[0], "-forit-fixture")
        self.assertEqual(values[0], "{mode}")
        self.assertIn('let fixture = options["-forit-fixture"]', SWIFT)
        for flag, value in zip(flags, values):
            if not value.startswith("{"):
                self.assertIn("options[" + quoted(flag) + "] == " + quoted(value), SWIFT)
        self.assertEqual(dict(zip(flags, values))["-forit-appearance"], "{appearance}")
        self.assertEqual(dict(zip(flags, values))["-forit-window"], "{window}")
        self.assertIn("[" + ", ".join(map(quoted, fixture["appearances"])) + "].contains(look)", SWIFT)
        self.assertIn("[" + ", ".join(map(quoted, [fixture["window"], fixture["largeWindow"]])) + "].contains(sizeText)", SWIFT)
        for name in ("outputEnvironment", "captureEnvironment", "sourceCommitEnvironment"):
            self.assertIn("environment[" + quoted(fixture[name]) + "]", SWIFT)
        self.assertEqual(SWIFT.count("Bundle.main.bundleIdentifier == " + quoted(fixture["bundleIdentifier"])), 2)
        capture = [Path(relative) for relative in MANIFEST["results"]["capture"]]
        self.assertEqual({str(path.parent) for path in capture}, {fixture["captureDirectory"]})
        self.assertEqual(capture[0].name, dict(zip(flags, values))["-forit-shot"])
        self.assertEqual([path.name for path in capture[1:]], [capture[0].name + ".receipt.json", capture[0].name + ".mark"])

    def test_capture_directory_is_the_canonical_folder_under_the_output(self):
        fixture = MANIFEST["fixture"]
        run = block("    private func run() async throws {\n", "\n    }\n\n")
        for name, constant in (("outputText", "outputEnvironment"), ("captureText", "captureEnvironment")):
            self.assertIn("let " + name + " = ProcessInfo.processInfo.environment[" + quoted(fixture[constant]) + "],\n"
                          + " " * 14 + name + '.hasPrefix("/")', run)
        setup = run[run.index("let output = URL(fileURLWithPath: outputText, isDirectory: true)"):run.index("let dimensions = ")]
        order = [setup.index(text) for text in (
            "guard output.path == outputText,", "output.resolvingSymlinksInPath().path == outputText,",
            "throw FixtureReason.outputDirectory",
            "let capture = output.appendingPathComponent(" + quoted(fixture["captureDirectory"]) + ", isDirectory: true)",
            "guard capture.path == captureText,", "capture.resolvingSymlinksInPath().path == captureText,",
            "throw FixtureReason.captureDirectory")]
        self.assertEqual(order, sorted(order))
        self.assertEqual(setup.count("?.isDirectory == true else {"), 2)
        self.assertEqual(SWIFT.count("appendingPathComponent(" + quoted(fixture["captureDirectory"])), 1)
        self.assertEqual(SWIFT.count("let capture = "), 1)
        # That folder, and no other, receives the capture and is reported back.
        self.assertIn("outputDirectory: capture,", run)
        self.assertIn('"nativeCaptureDirectory": capture.path,', run)

    def test_capture_phase_is_set_before_the_harness_runs(self):
        phases = raw_cases(block("private enum FixturePhase: String {\n"))
        self.assertEqual([case for case, value in phases if value == MANIFEST["captureStatus"]["phase"]], ["capture"])
        run = block("    private func run() async throws {\n", "\n    }\n\n")
        harness = "ForITStandaloneMacHarness.runIfRequested("
        self.assertEqual(run.count("phase = .capture\n"), 1)
        self.assertEqual(SWIFT.count(harness), 1)
        start = run.index("phase = .capture\n")
        order = [start, run.index("reason: .finalSurfaceTimeout"),
                 run.index('appendingPathComponent(' + quoted(MANIFEST["results"]["cell"]["file"]) + ')'),
                 run.index(harness), run.index("throw FixtureReason.harness(error)"),
                 run.index("throw FixtureReason.harnessUnhandled")]
        self.assertEqual(order, sorted(order))
        # No later phase replaces it, so a harness failure is recorded in this phase.
        self.assertNotIn("phase = ", run[start + 1:].split("\n", 1)[1])
        writer = block("    private func writeFailure(_ error: Error) {\n", "\n    }\n")
        self.assertIn('"phase": phase.rawValue', writer)

    def test_fixture_imports_the_common_product_the_contract_names(self):
        self.assertIn("\nimport " + MANIFEST["fixture"]["package"]["commonProduct"] + "\n", "\n" + SWIFT)
        self.assertEqual(SWIFT.count(MANIFEST["fixture"]["package"]["commonProduct"] + "\n"), 1)

    def test_model_is_compared_before_any_window_exists(self):
        run = block("    private func run() async throws {\n", "\n    }\n\n")
        order = [run.index(text) for text in (
            "phase = .preflight", "try await verifyModel(initial,", "phase = .window",
            "NSHostingView(rootView:", "NSWindow(contentRect:", "phase = .interface", "func verifySummary(")]
        self.assertEqual(order, sorted(order))
        refresh = run[run.index("phase = .refresh"):]
        order = [refresh.index(text) for text in (
            "await dictionary.refresh()", "try await verifyModel(refreshed,", "FixtureReason.modelWithdrawal",
            "phase = .interface", ".previousTermTimeout")]
        self.assertEqual(order, sorted(order))
        verify = block("    private func verifyModel(", "\n    }\n")
        order = [verify.index("FixtureReason." + case) for case in (
            "unexpectedRequest", "modelState", "modelPublication", "modelTermCount", "modelActiveCount",
            "modelIncludedCount")]
        self.assertEqual(order, sorted(order))
        self.assertIn("coverage.activeTermCount", verify)

    def test_fixture_keeps_no_account_interface_and_no_live_input(self):
        self.assertIn('let forbidden = ["connect company dictionary", "sign in", "sign out", "connect account"]', SWIFT)
        self.assertIn("FixtureReason.accountInterface", SWIFT)
        for text in ("URLSession", "CGEvent", "AXUIElement", "NSWorkspace", "SecItem", "AXIsProcessTrusted",
                     "AXObserver", "CGWindowList", "SCShareableContent"):
            self.assertNotIn(text, SWIFT)

    def test_local_activation_precedes_interface_checks_and_keeps_the_status_assertion(self):
        activation = block("    private func activateAccessibility(", "\n    }\n")
        self.assertIn('for step in ["baseline", "swiftUI", "hitTest", "enhancedUI"]', activation)
        self.assertIn(r"surface.environment(\.accessibilityEnabled, true)", activation)
        self.assertIn("host.accessibilityHitTest(point)", activation)
        self.assertLess(activation.index("NSApp.accessibilityIsAttributeSettable"),
                        activation.index("NSApp.accessibilitySetValue"))
        run = block("    private func run() async throws {\n", "\n    }\n\n")
        order = [run.index(text) for text in (
            "reason: .initialSurfaceTimeout", "try await activateAccessibility(", "try await OwnUI.wait(.statusTimeout)",
            'reads("dictate.companyDictionary.status", expected)', "try await OwnUI.wait(.coverageTimeout)")]
        self.assertEqual(order, sorted(order))

    def test_success_and_failure_share_the_host_probe_and_bounded_node_classes(self):
        paths = block("    static func hostPaths(", "\n    }\n")
        for text in ("accessibilityChildren()", "accessibilityChildrenInNavigationOrder()",
                     "accessibilityVisibleChildren()", "accessibilityAttributeValue(.children)",
                     "NSAccessibility.unignoredChildren"):
            self.assertIn(text, paths)
        self.assertIn("in hostPaths(content) { descend(children) }", SWIFT)
        self.assertIn("in OwnUI.hostPaths(host)", SWIFT)
        self.assertIn("children?.count ?? -1", SWIFT)
        self.assertIn("children?.prefix(4)", SWIFT)
        self.assertIn('"class": OwnUI.className(element)', SWIFT)
        self.assertIn("prefix(128)", block("    static func className(", "\n    }\n"))
        self.assertEqual(SWIFT.count('"accessibility": accessibilityDetail('), 2)
        self.assertTrue({"hierarchy", "accessibility"} <= set(MANIFEST["results"]["cell"]["keys"]))

    def test_all_search_queries_have_real_key_codes_and_a_scoped_editor(self):
        codes = block("    static let keyCodes: [String: UInt16] = [\n", "    ]\n")
        mapping = {key: int(code) for key, code in re.findall(r'"(.)": (\d+)', codes)}
        # ANSI key positions in virtual key-code order, with gaps for keys
        # outside the four synthetic queries.
        positions = ("as.fhg...." ".b.wer...2" ".4.5.97..0" ".o..i..l.." ".....nm.. ")
        for query in ("ember wash", "amber wosh", "Fablegrain 279", "Fablegrain 054"):
            self.assertIn(quoted(query), SWIFT)
            for character in query.lower():
                self.assertEqual(positions[mapping[character]], character)
        key = block("    static func key(", "\n    }\n")
        for check_text in ("NSApp.keyWindow === window", "window.firstResponder === editor",
                           "editor.window === window", "keyCode: code", "character.isUppercase", "NSApp.sendEvent(event)"):
            self.assertIn(check_text, key)
        self.assertIn("?.controlView as? NSTextField", SWIFT)
        self.assertIn("field.window === window", SWIFT)

    def test_search_checks_the_query_and_rows_and_retains_attempts_on_failure(self):
        search = block("    private func search(", "\n    }\n")
        self.assertIn('for method in ["keys", "fieldEditor", "accessibilityValue"]', search)
        for text in ("window.makeFirstResponder(control)", "control?.currentEditor()", "try OwnUI.key(",
                     "editor.insertText(query, replacementRange:", "accessibilitySetValue(query, forAttribute: .value)",
                     'facts["afterFocus"]', '"beforeFocus": responder()', 'facts["accessibilityValue"]',
                     'facts["editorValue"]', "prefix(64)", "defer { searchAttempts.append(facts) }",
                     "(value == query || editing == query) && rows == [expectedRow]"):
            self.assertIn(text, search)
        self.assertEqual(SWIFT.count("try await search("), 2)
        self.assertIn("expectedRow: rowPrefix + snapshot.terms[1].id", SWIFT)
        self.assertIn("expectedRow: rowPrefix + excluded.id", SWIFT)
        self.assertIn("reads(excludedPrefix + excluded.id, reason, inWindow: true)", SWIFT)
        for name in ("searchAttempts", "navigationAttempts"):
            self.assertEqual(SWIFT.count(f'"{name}": {name}'), 2)
            self.assertIn(name, MANIFEST["results"]["cell"]["keys"])

    def test_duplicate_segments_require_one_press_and_a_verified_destination(self):
        press = block("    private func selectSection(", "\n    }\n")
        order = [press.index(text) for text in ("segments.prefix(2)", "accessibilityPerformPress()",
                 "else if", "accessibilityPerformAction(.press)", "OwnUI.wait(.sectionTimeout)",
                 "$0.identifier == destination", 'facts["arrived"] = true', "\n            return")]
        self.assertEqual(order, sorted(order))
        self.assertEqual(press.count("$0.window == window.windowNumber"), 2)


class DriverTests(unittest.TestCase):
    """The driver reads the manifest and holds no second copy of what it lists."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="dictate-company-ui-driver-")
        self.addCleanup(self.temporary.cleanup)
        self.folder = Path(self.temporary.name).resolve()

    def test_capture_requires_identified_status_in_the_captured_window(self):
        chrome = {"window": 3, "class": "NSWindow", "identifier": ""}
        status = {"window": 3, "class": "Element", "identifier": "dictate.companyDictionary.status"}
        samples = [{"step": "baseline", "identifiedNodes": 0}, {"step": "swiftUI", "identifiedNodes": 1},
                   {"step": "final", "identifiedNodes": 1, "statusFound": True}]
        trace = {"firstIdentified": "swiftUI", "samples": samples}
        evidence = {"windowNumber": 3, "hierarchy": [chrome, status], "accessibility": trace}
        self.assertTrue(check.valid_accessibility(evidence))
        for nodes in ([chrome], [dict(status, window=4)], [dict(status, **{"class": "x" * 129})],
                      [None], [status] * 4001):
            self.assertFalse(check.valid_accessibility(dict(evidence, hierarchy=nodes)))
        for value in (None, {}, dict(trace, samples=samples * 2), dict(trace, firstIdentified="baseline"),
                      dict(trace, samples=samples[:-1])):
            self.assertFalse(check.valid_accessibility(dict(evidence, accessibility=value)))
        self.assertIn("or not valid_accessibility(evidence)", DRIVER)

    def test_search_evidence_needs_an_exact_value_and_only_the_target_row(self):
        term = {"identifier": "dictate.companyDictionary.term.target", "window": 9}
        failed = {"method": "keys", "filtered": False}
        success = {"method": "fieldEditor", "filtered": True, "entered": True, "expectedRow": term["identifier"],
                   "query": "ember wash", "editorValue": "ember wash", "accessibilityValue": ""}
        evidence = {"windowNumber": 9, "hierarchy": [term, term], "searchAttempts": [failed, success],
                    "navigationAttempts": []}
        self.assertTrue(check.valid_input_attempts(evidence))
        ax = dict(success, method="accessibilityValue", editorValue="", accessibilityValue="ember wash")
        self.assertTrue(check.valid_input_attempts(dict(evidence, searchAttempts=[
            failed, dict(success, filtered=False), ax])))
        for entry in (dict(success, filtered=False), dict(success, editorValue="ember"), dict(success, entered=False),
                      dict(success, expectedRow="other"), dict(success, method="keys"), None):
            self.assertFalse(check.valid_input_attempts(dict(evidence, searchAttempts=[failed, entry])))
        for rows in ([], [dict(term, window=10)], [term, dict(term, identifier="dictate.companyDictionary.term.other")]):
            self.assertFalse(check.valid_input_attempts(dict(evidence, hierarchy=rows)))
        self.assertIn("or not valid_input_attempts(evidence)", DRIVER)

    def test_navigation_evidence_requires_three_completed_transitions(self):
        presses = [{"arrived": True}] * 3
        self.assertTrue(check.valid_input_attempts({"searchAttempts": [], "navigationAttempts": presses}))
        for invalid in (None, presses[:2], presses[:2] + [{"arrived": False}]):
            self.assertFalse(check.valid_input_attempts({"searchAttempts": [], "navigationAttempts": invalid}))

    def test_driver_values_are_the_manifest_values(self):
        self.assertEqual(check.ENVIRONMENT, MANIFEST["entryPoints"]["requiredEnvironment"])
        self.assertEqual(check.PACKAGE, MANIFEST["fixture"]["package"])
        self.assertEqual(check.CAPTURE_DIRECTORY, MANIFEST["fixture"]["captureDirectory"])
        self.assertEqual(check.RECEIPT, MANIFEST["results"]["receipt"])
        self.assertEqual(check.ARCHIVE, MANIFEST["results"]["archive"])
        self.assertEqual(check.OUTCOMES, OUTCOMES)
        self.assertEqual(list(check.FIXTURES), list(MODES))
        self.assertEqual(list(check.SOURCES), MANIFEST["fixture"]["sources"])
        self.assertEqual(check.COMMON_REVISION, MANIFEST["commonRevision"])
        self.assertEqual(check.FAILURE_SCHEMA, RECORD["schema"])
        self.assertEqual(list(check.FAILURE_PHASES), RECORD["phases"])
        self.assertEqual(list(check.FAILURE_REASONS), RECORD["reasons"])
        self.assertEqual(check.FAILURE_RECORD_LIMIT, RECORD["maximumBytes"])
        self.assertEqual(list(check.DRIVER_REASONS), list(MANIFEST["driverReasons"]))
        self.assertEqual(check.HARNESS_LINE, MANIFEST["captureStatus"]["prefix"].encode("utf-8"))
        self.assertEqual(check.HARNESS_REASONS, MANIFEST["captureStatus"]["cases"])
        self.assertEqual(check.CAPTURE_PHASE, MANIFEST["captureStatus"]["phase"])
        self.assertEqual(list(check.MODEL_FIELDS), MANIFEST["modelState"]["keys"])
        self.assertEqual(list(check.MODEL_STATES), MANIFEST["modelState"]["states"])
        for name, mode in MODES.items():
            self.assertEqual(check.initial_model(name), mode["initialModelState"])
            self.assertEqual(check.expected_model(name), mode["modelState"])
            self.assertTrue(check.valid_model(check.expected_model(name)))

    def test_driver_source_holds_no_second_copy(self):
        fixture, results, package = MANIFEST["fixture"], MANIFEST["results"], MANIFEST["fixture"]["package"]
        statuses = [outcome["status"] for outcome in OUTCOMES.values() if "status" in outcome]
        listed = [*MANIFEST["entryPoints"]["requiredEnvironment"].values(), *statuses, package["swiftToolsVersion"],
                  package["platform"], package["commonProduct"], fixture["captureDirectory"],
                  results["receipt"]["cellsKey"], results["receipt"]["successStatus"],
                  results["archive"]["cellDirectory"], results["archive"]["cellList"],
                  *RECORD["reasons"], *MODES, *MANIFEST["modelState"]["states"], *MANIFEST["modelState"]["keys"],
                  *MANIFEST["captureStatus"]["cases"], *fixture["sources"], *fixture["appearances"],
                  *(item for item in fixture["arguments"] if not item.startswith("{")), *results["capture"],
                  *(results[name]["file"] for name in ("cell", "failure", "failureDetail", "receipt", "archive")),
                  results["cell"]["schema"], RECORD["schema"], RECORD["status"], MANIFEST["commonRevision"],
                  fixture["version"], fixture["product"], fixture["bundleIdentifier"], fixture["window"],
                  fixture["largeWindow"], fixture["outputEnvironment"], fixture["captureEnvironment"],
                  MANIFEST["captureStatus"]["prefix"], MANIFEST["entryPoints"]["route"][1]]
        self.assertGreater(len(listed), 115)
        for value in listed:
            self.assertNotIn(quoted(value), DRIVER, value)
            self.assertNotIn("'" + value + "'", DRIVER, value)
        self.assertEqual(DRIVER.count(MANIFEST["schema"]), 1)
        self.assertEqual(check.CONTRACT_SCHEMA, MANIFEST["schema"])
        # Values that sit inside longer text, or under a key that is also a plain word.
        for text in ("swift-tools-version: " + package["swiftToolsVersion"], "." + package["platform"] + "(",
                     ".v%d)" % package["minimumPlatformVersion"], ".v%d]" % package["swiftLanguageMode"],
                     "Sources/" + package["commonProduct"], '"LSUIElement": True', '"LSUIElement": False',
                     "/ " + quoted(Path(results["archive"]["cellDirectory"]).parts[0]),
                     results["receipt"]["statusKey"] + "=", quoted(results["receipt"]["statusKey"]) + ': "',
                     "[" + quoted(results["receipt"]["statusKey"]) + "] = ",
                     "[" + quoted(results["receipt"]["cellsKey"]) + "]"):
            self.assertNotIn(text, DRIVER, text)

    def test_preflight_reads_exactly_the_environment_the_contract_requires(self):
        required = MANIFEST["entryPoints"]["requiredEnvironment"]
        # Both directions: every required name is read, and nothing else is.
        self.assertEqual(re.findall(r'inherited\("(\w+)"\)', function("preflight")), list(required))
        self.assertEqual(DRIVER.count("inherited("), len(required) + 1)
        self.assertEqual(sorted(re.findall(r"os\.environ\b\.?\w*\(([^)]*)\)", DRIVER)),
                         sorted(['"GITHUB_ACTIONS", "false"', 'name, ""', ""]))
        self.assertEqual(DRIVER.count("os.environ"), 3)
        for text in ("FORIT_", "getenv", "environb", "putenv"):
            self.assertNotIn(text, DRIVER)
        self.assertIn("    name = ENVIRONMENT[role]\n    return name, os.environ.get(name, \"\")", function("inherited"))
        self.assertEqual(MANIFEST["fixture"]["sourceCommitEnvironment"], required["sourceCommit"])

    def test_preflight_takes_each_name_from_the_contract(self):
        def renamed(value):
            value["entryPoints"]["requiredEnvironment"] = {
                "sourceCommit": "SYNTHETIC_COMMIT", "gateRun": "SYNTHETIC_GATE", "commonRoot": "SYNTHETIC_COMMON"}
            value["fixture"]["sourceCommitEnvironment"] = "SYNTHETIC_COMMIT"

        gate, common, commit = self.folder / "gate", self.folder / "common", "b" * 40
        gate.mkdir()
        # The gate run directory must hold the one file the driver looks for.
        (gate / re.search(r'\(gate / "(\w+)"\)\.is_file\(\)', DRIVER)[1]).write_text("synthetic\n", encoding="utf-8")
        common.mkdir()
        origin = re.search(r'origin not in \("([^"]+)"', DRIVER)[1]
        other = variant(self.folder, renamed)
        supplied = {}
        for module in (check, other):
            names = module.CONTRACT["entryPoints"]["requiredEnvironment"]
            values = {names["sourceCommit"]: commit, names["gateRun"]: str(gate), names["commonRoot"]: str(common)}
            supplied[module] = values

            def git(root, *arguments, revision=module.COMMON_REVISION):
                return {"status": "", "rev-parse": revision}.get(arguments[0], origin)

            with mock.patch.object(sys, "platform", "darwin"), mock.patch.object(module, "git", git):
                with mock.patch.dict(os.environ, values, clear=True):
                    self.assertEqual(module.preflight(self.folder, commit), common)
                for name in values:
                    partial = {key: value for key, value in values.items() if key != name}
                    with mock.patch.dict(os.environ, partial, clear=True):
                        with self.assertRaisesRegex(RuntimeError, r"\b" + name + r"\b"):
                            module.preflight(self.folder, commit)
                # The names of one contract mean nothing under another.
                foreign = supplied[check] if module is other else {key: "synthetic" for key in ("SYNTHETIC_COMMIT",)}
                with mock.patch.dict(os.environ, foreign, clear=True), self.assertRaises(RuntimeError):
                    module.preflight(self.folder, commit)
        self.assertEqual(sorted(supplied[check]), sorted(MANIFEST["entryPoints"]["requiredEnvironment"].values()))
        self.assertFalse(set(supplied[check]) & set(supplied[other]))

    def test_every_status_and_exit_code_comes_from_the_contract(self):
        key = MANIFEST["results"]["receipt"]["statusKey"]
        for name, outcome in OUTCOMES.items():
            if name == "refused":
                continue
            receipt = {"synthetic": 1}
            self.assertEqual(check.settle(receipt, name, phase="synthetic"), outcome["exitCode"])
            self.assertEqual(receipt, {"synthetic": 1, "phase": "synthetic", key: outcome["status"]})
        for name in ("refused", "unlisted"):
            with self.assertRaises(KeyError):
                check.settle({}, name)

        def changed(value):
            value["results"]["receipt"].update(statusKey="outcome", successStatus="SYNTHETIC_DONE")
            value["outcomes"]["captured"]["status"] = "SYNTHETIC_DONE"
            value["outcomes"]["timedOut"].update(status="SYNTHETIC_LATE", exitCode=75)

        other = variant(self.folder, changed)
        receipt = {}
        self.assertEqual(other.settle(receipt, "timedOut"), 75)
        self.assertEqual(receipt, {"outcome": "SYNTHETIC_LATE"})
        self.assertEqual(other.settle(receipt, "captured"), 0)
        self.assertEqual(receipt, {"outcome": "SYNTHETIC_DONE"})
        # The driver ends in no other way: each exit code is a listed outcome's.
        self.assertEqual(set(re.findall(r'settle\(receipt, "(\w+)"', DRIVER)), set(OUTCOMES) - {"refused"})
        assigned = re.findall(r"\bexit_code = ([^\n]+)", DRIVER)
        self.assertEqual(len(assigned), 6)
        for value in assigned:
            self.assertRegex(value, r'\A(settle\(receipt, "\w+", |OUTCOMES\["failed"\]\["exitCode"\]\Z)')
        self.assertEqual(re.findall(r"\bsys\.exit\(([^\n]+)\)\n", DRIVER), ["REFUSED_EXIT", "main()", "REFUSED_EXIT"])
        self.assertEqual(re.findall(r"\breturn exit_code\b|\breturn \d+\b", function("main") + "\n"), ["return 0", "return exit_code"])
        self.assertEqual(DRIVER.count("REFUSED_EXIT = %d\n" % OUTCOMES["refused"]["exitCode"]), 1)
        for name in ("timedOut", "interrupted"):
            self.assertNotRegex(DRIVER, r"\b%d\b" % OUTCOMES[name]["exitCode"])
        self.assertIn('RECEIPT["statusKey"]: "RUNNING"', DRIVER)
        self.assertNotIn("RUNNING", [outcome.get("status") for outcome in OUTCOMES.values()])

    def test_cell_paths_and_receipt_entries_follow_the_contract(self):
        receipt, archive = MANIFEST["results"]["receipt"], MANIFEST["results"]["archive"]
        self.assertEqual(check.cell_path("full", "light", "900x600"), Path("cells/full-light-900x600"))
        cells = check.cells()
        paths = [check.cell_path(*cell) for cell in cells]
        self.assertEqual(len(set(paths)), len(paths))
        for (mode, look, size), path in zip(cells, paths):
            self.assertEqual(str(path), archive["cellDirectory"].replace("{mode}", mode)
                             .replace("{appearance}", look).replace("{window}", size))
        results = MANIFEST["results"]
        self.assertEqual(archive["cellMembers"], ["cell", "failure", "failureDetail", "capture"])
        self.assertEqual(check.archive_members(), (results["cell"]["file"], results["failure"]["file"],
                                                   results["failureDetail"]["file"], *results["capture"]))
        # The entry the driver builds for a captured cell has exactly the listed keys.
        keys = receipt["cellKeys"]
        entry = DRIVER[DRIVER.index("cell_entry({"):]
        self.assertEqual(re.findall(r'"(\w+)": ', entry[:entry.index("}))")]), keys)
        self.assertEqual(DRIVER.count("cell_entry("), 2)
        values = {key: index for index, key in enumerate(reversed(keys))}
        self.assertEqual(list(check.cell_entry(values)), keys)
        self.assertEqual(check.cell_entry(values), values)
        for wrong in ({**values, "unlisted": 1}, {key: values[key] for key in keys[1:]}, {}):
            with self.assertRaises(RuntimeError):
                check.cell_entry(wrong)
        main = function("main")
        for text in ('receipt[RECEIPT["cellsKey"]].append(cell_entry({', 'RECEIPT["cellsKey"]: []}',
                     "cell = output / cell_path(fixture, appearance, size)", "native_directory = cell / CAPTURE_DIRECTORY",
                     "env[FIXTURE[\"captureEnvironment\"]] = str(native_directory)"):
            self.assertEqual(main.count(text), 1, text)

    def test_archive_takes_the_capture_folder_and_layout_from_the_contract(self):
        def moved(value):
            value["fixture"]["captureDirectory"] = "shots"
            value["results"]["capture"] = [item.replace("native/", "shots/") for item in value["results"]["capture"]]
            value["results"]["archive"].update(cellDirectory="runs/{window}-{mode}-{appearance}", cellList="list.json")
            value["results"]["receipt"]["cellsKey"] = "captured"

        other = variant(self.folder, moved)
        self.assertEqual(str(other.cell_path("full", "light", "900x600")), "runs/900x600-full-light")
        for module, folder in ((check, MANIFEST["fixture"]["captureDirectory"]), (other, "shots")):
            self.assertEqual(module.CAPTURE_DIRECTORY, folder)
            relative = module.cell_path("full", "light", "900x600")
            png = module.RESULTS["capture"][0]
            self.assertEqual(Path(png).parent, Path(folder))
            output = Path(tempfile.mkdtemp(dir=self.folder))
            (output / relative / folder).mkdir(parents=True)
            (output / relative / png).write_bytes(b"synthetic")
            module.archive_evidence(output, {module.RECEIPT["cellsKey"]: [{"synthetic": True}]})
            with zipfile.ZipFile(output / "evidence.zip") as zipped:
                self.assertEqual(sorted(zipped.namelist()), sorted([str(relative / png), module.ARCHIVE["cellList"]]))
                self.assertEqual(json.loads(zipped.read(module.ARCHIVE["cellList"])), [{"synthetic": True}])
            # A linked capture folder is refused under whichever name the contract
            # gives it. A folder name written into the driver would miss this one.
            linked = Path(tempfile.mkdtemp(dir=self.folder))
            (linked / relative).mkdir(parents=True)
            (linked / "elsewhere").mkdir()
            (linked / "elsewhere" / Path(png).name).write_bytes(b"synthetic")
            os.symlink(linked / "elsewhere", linked / relative / folder)
            with self.assertRaisesRegex(RuntimeError, "Unexpected cell or native capture path"):
                module.archive_evidence(linked, {module.RECEIPT["cellsKey"]: []})
        archive = function("archive_evidence")
        self.assertIn("(cell / CAPTURE_DIRECTORY).is_symlink()", archive)
        self.assertIn('(output / Path(ARCHIVE["cellDirectory"]).parent).glob("*")', archive)
        self.assertNotRegex(archive, r'cell / "')
        self.assertNotIn(quoted(MANIFEST["fixture"]["captureDirectory"]), DRIVER)

    def test_package_and_bundle_are_built_from_the_contract(self):
        common = Path("/synthetic/Common-Checkout")
        self.assertEqual(check.package_text("DictateCompanyUIFixture", common), '''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "DictateCompanyUIFixture", platforms: [.macOS(.v15)],
    dependencies: [.package(path: "/synthetic/Common-Checkout")],
    targets: [.executableTarget(name: "DictateCompanyUIFixture", dependencies: [
        .product(name: "ForITCommon", package: "common-checkout")])], swiftLanguageModes: [.v5])
''')
        self.assertEqual(check.bundle_facts("DictateCompanyUIFixture"), {
            "CFBundleIdentifier": "io.forit.dictate.ui-fixture", "CFBundleName": "ForIT Dictate",
            "CFBundleDisplayName": "ForIT Dictate", "CFBundleExecutable": "DictateCompanyUIFixture",
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "0",
            "CFBundleDevelopmentRegion": "en", "LSUIElement": True})
        self.assertEqual(MANIFEST["fixture"]["product"], "DictateCompanyUIFixture")

        def changed(value):
            value["fixture"]["package"] = {"swiftToolsVersion": "6.1", "platform": "macOS", "minimumPlatformVersion": 14,
                                           "swiftLanguageMode": 6, "commonProduct": "SyntheticCommon"}
            value["fixture"]["infoPlist"]["LSUIElement"] = False
            value["fixture"]["bundleIdentifier"] = "invalid.synthetic.fixture"

        other = variant(self.folder, changed)
        text = other.package_text("SyntheticProduct", common)
        self.assertTrue(text.startswith("// swift-tools-version: 6.1\n"))
        for part in ('Package(name: "SyntheticProduct", platforms: [.macOS(.v14)],',
                     '.product(name: "SyntheticCommon", package: "common-checkout")', "swiftLanguageModes: [.v6])\n"):
            self.assertEqual(text.count(part), 1, part)
        facts = other.bundle_facts("SyntheticProduct")
        self.assertIs(facts["LSUIElement"], False)
        self.assertEqual(facts["CFBundleIdentifier"], "invalid.synthetic.fixture")
        main = function("main")
        for part in ('(package / "Package.swift").write_text(package_text(product, common), encoding="utf-8")',
                     'plistlib.dumps(bundle_facts(product))', 'library = "Sources/" + PACKAGE["commonProduct"]',
                     '*sorted((common / library).rglob("*"))', 'git(common, "ls-files", "Package.swift", library)'):
            self.assertEqual(main.count(part), 1, part)

    def test_driver_gives_exactly_the_listed_reasons_and_receipt_keys(self):
        used = set(re.findall(r'failureReason="(\w+)"', DRIVER)) | set(re.findall(r'"failureReason": "(\w+)"', DRIVER))
        used |= set(re.findall(r'reason = "(\w+)"', DRIVER)) | set(re.findall(r'\.get\(token, "(\w+)"\)', DRIVER))
        self.assertEqual(used, set(MANIFEST["driverReasons"]))
        def names(shape):
            inner = shape.shape if isinstance(shape, check.Each) else shape
            return set(inner) | set().union(*map(names, inner.values())) if isinstance(inner, dict) else set()

        # Every failure key the driver writes, apart from the manifest's own key names.
        keys = set(re.findall(r'\b(failure[A-Z]\w+)\b', DRIVER)) - names(check.CONTRACT_SHAPE)
        self.assertEqual(keys, set(MANIFEST["results"]["receipt"]["failureKeys"]))
        loop = DRIVER[DRIVER.index('phase = "capture"'):DRIVER.index('phase = "source-check"')]
        self.assertIn('receipt.update(failureCell=name, failureReason="cell_timeout")', loop)
        self.assertIn("receipt.update(failureCell=name, **failure_report(cell, fixture,", loop)
        self.assertIn('receipt.update(failureCell=name, failureReason="model_result_mismatch")', loop)

    def test_cells_cover_every_mode_in_both_appearances(self):
        fixture = MANIFEST["fixture"]
        cells = check.cells()
        self.assertEqual(len(cells), len(set(cells)))
        self.assertEqual(len(cells), 30)
        standard = [(mode, look, fixture["window"]) for mode in MODES for look in fixture["appearances"]]
        self.assertEqual(cells[:len(standard)], standard)
        self.assertEqual({mode for mode, _, size in cells if size == fixture["largeWindow"]}, set(fixture["largeWindowModes"]))

    def test_plan_prints_what_the_manifest_says(self):
        plan = check.build_plan("a" * 40, False)
        self.assertEqual(json.loads(json.dumps(plan)), plan)
        self.assertEqual(plan["contract"], MANIFEST)
        self.assertEqual(list(plan["contract"]["modes"]), list(MODES))
        self.assertEqual(plan["contractPath"], "forit/company-ui-check-contract.json")
        self.assertEqual(plan["contractSHA256"], hashlib.sha256(MANIFEST_BYTES).hexdigest())
        self.assertEqual(plan["commit"], "a" * 40)
        self.assertIs(plan["nativeExecution"], False)
        self.assertEqual(plan["command"], MANIFEST["entryPoints"]["route"])
        self.assertEqual(plan["requiredEnvironment"], list(MANIFEST["entryPoints"]["requiredEnvironment"].values()))
        self.assertEqual(plan["commonRevision"], MANIFEST["commonRevision"])
        self.assertEqual(plan["common_commit"], MANIFEST["commonRevision"])
        self.assertEqual(plan["fixtures"], list(MODES))
        self.assertEqual(plan["fixtureCount"], 13)
        self.assertEqual(plan["captureCellCount"], 30)
        self.assertEqual(plan["artifactPaths"], [MANIFEST["results"]["receipt"]["file"], MANIFEST["results"]["archive"]["file"]])
        self.assertIs(plan["realSupportAuth"], False)
        self.assertIs(plan["productionAppLaunched"], False)
        for key in ("failureReasons", "failurePhases", "failureSchema", "modelStates"):
            self.assertNotIn(key, plan)  # one copy: inside the contract


class FailureReportTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="dictate-company-ui-offline-")
        self.addCleanup(self.temporary.cleanup)
        self.output = Path(self.temporary.name).resolve()
        self.cell = self.output / "cells" / "full-light-900x600"
        self.cell.mkdir(parents=True)
        self.log = self.output / "full-light-900x600.log"
        self.ready = MODES["full"]["modelState"]
        self.record = {"schema": RECORD["schema"], "status": "FAIL", "phase": "model_preflight",
                       "reason": "model_active_count", "interactionCount": 0, "fixture": "full",
                       "expectedModelState": self.ready, "modelState": {**self.ready, "activeTermCount": 2}}
        self.assertEqual(set(self.record), set(RECORD["required"]) | set(RECORD["optional"]))

    def write(self, value, name="fixture-failure.json"):
        data = value if isinstance(value, bytes) else json.dumps(value).encode("utf-8")
        (self.cell / name).write_bytes(data)

    def report(self):
        report = check.failure_report(self.cell, "full", self.log)
        self.assertLessEqual(set(report), set(MANIFEST["results"]["receipt"]["failureKeys"]))
        return report

    def test_closed_record_is_reported_with_its_model_counts(self):
        self.write(self.record)
        self.assertEqual(self.report(), {
            "failureReason": "model_active_count", "failurePhase": "model_preflight",
            "failureInteractionCount": 0, "failureExpectedModelState": self.ready,
            "failureModelState": {**self.ready, "activeTermCount": 2}})

    def test_record_without_model_state_is_accepted(self):
        for key in RECORD["optional"]:
            del self.record[key]
        self.record.update(phase="input", reason="invalid_input")
        self.write(self.record)
        self.assertEqual(self.report(), {"failureReason": "invalid_input", "failurePhase": "input",
                                         "failureInteractionCount": 0})

    def test_every_listed_reason_and_phase_is_accepted(self):
        for phase in RECORD["phases"]:
            for reason in RECORD["reasons"]:
                self.write({**self.record, "phase": phase, "reason": reason})
                self.assertEqual(self.report()["failureReason"], reason)
                self.assertEqual(self.report()["failurePhase"], phase)

    def test_anything_outside_the_closed_form_is_one_fixed_reason(self):
        changes = (
            {"reason": "Timed out waiting for a synthetic state"}, {"reason": "capture_failed"},
            {"reason": None}, {"reason": ["invalid_input"]}, {"phase": "sign-out"},
            {"schema": "forit.dictate.company-ui-fixture-failure.v1"},
            {"status": "PASS"}, {"error": "free text"}, {"hierarchy": []}, {"interactionCount": True},
            {"interactionCount": -1}, {"interactionCount": RECORD["maximumInteractionCount"] + 1},
            {"interactionCount": 1.0}, {"fixture": "withdrawn"},
            {"modelState": {**self.ready, "state": "signed-out"}},
            {"modelState": {**self.ready, "termCount": "3"}}, {"modelState": {**self.ready, "extra": 1}},
            {"expectedModelState": {**self.ready, "includedTermCount": 4097}},
        )
        for change in changes:
            self.write({**self.record, **change})
            self.assertEqual(self.report(), {"failureReason": "invalid_failure_record"}, change)
        for key in (*RECORD["required"], "modelState", "expectedModelState"):
            value = dict(self.record)
            del value[key]
            self.write(value)
            self.assertEqual(self.report(), {"failureReason": "invalid_failure_record"}, key)
        for data in (b"", b"[]", b"{", b"\xff", b'{"reason": NaN}', b"[" * 100_000,
                     json.dumps(self.record).encode()[:-1] + b', "reason": "invalid_input"}',
                     json.dumps(self.record).encode() + b" " * check.FAILURE_RECORD_LIMIT):
            self.write(data)
            self.assertEqual(self.report(), {"failureReason": "invalid_failure_record"}, data[:24])

    def test_linked_or_unusual_record_is_not_followed(self):
        self.write(self.record, "elsewhere.json")
        os.symlink(self.cell / "elsewhere.json", self.cell / "fixture-failure.json")
        self.assertEqual(self.report(), {"failureReason": "invalid_failure_record"})
        os.unlink(self.cell / "fixture-failure.json")
        (self.cell / "fixture-failure.json").mkdir()
        self.assertEqual(self.report(), {"failureReason": "invalid_failure_record"})

    def test_missing_record_without_a_result_names_no_state(self):
        self.assertEqual(self.report(), {"failureReason": "failure_record_unavailable"})
        self.log.write_bytes(check.HARNESS_LINE + b"invalidWindow\n")
        self.assertEqual(self.report(), {"failureReason": "failure_record_unavailable"})

    def test_missing_record_after_a_result_is_a_capture_failure(self):
        self.write({"schema": MANIFEST["results"]["cell"]["schema"]}, "fixture-result.json")
        self.assertEqual(self.report(), {"failureReason": "capture_failed", "failurePhase": "capture"})
        self.log.write_bytes(b"synthetic line\n" + check.HARNESS_LINE + b"a longer synthetic message\n")
        self.assertEqual(self.report(), {"failureReason": "capture_failed", "failurePhase": "capture"})
        for token, reason in MANIFEST["captureStatus"]["cases"].items():
            self.log.write_bytes(b"synthetic line\n" + check.HARNESS_LINE + token.encode() + b"\n")
            self.assertEqual(self.report(), {"failureReason": reason, "failurePhase": "capture"})

    def test_a_log_that_cannot_be_read_leaves_the_capture_failure_standing(self):
        capture = {"failureReason": "capture_failed", "failurePhase": MANIFEST["captureStatus"]["phase"]}
        named = check.HARNESS_LINE + b"invalidWindow\n"
        self.write({"schema": MANIFEST["results"]["cell"]["schema"]}, "fixture-result.json")
        # At its bound the log is read and names the case; one byte more and it is not read.
        self.log.write_bytes(named + b"x" * (check.LOG_LIMIT - len(named)))
        self.assertEqual(self.report(), {**capture, "failureReason": MANIFEST["captureStatus"]["cases"]["invalidWindow"]})
        self.log.write_bytes(named + b"x" * (check.LOG_LIMIT - len(named) + 1))
        self.assertEqual(self.report(), capture)
        os.unlink(self.log)
        os.symlink(self.cell / "fixture-result.json", self.log)
        self.assertEqual(self.report(), capture)
        os.unlink(self.log)
        self.log.mkdir()
        self.assertEqual(self.report(), capture)
        self.log.rmdir()
        self.log.write_bytes(named)
        with mock.patch.object(check.os, "read", side_effect=[b"{}", b"", OSError(5, "synthetic")]):
            self.assertEqual(self.report(), capture)

    def test_a_result_that_cannot_be_read_names_no_state(self):
        unavailable = {"failureReason": "failure_record_unavailable"}
        self.log.write_bytes(check.HARNESS_LINE + b"invalidWindow\n")
        self.write({"schema": MANIFEST["results"]["cell"]["schema"]}, "elsewhere.json")
        os.symlink(self.cell / "elsewhere.json", self.cell / "fixture-result.json")
        self.assertEqual(self.report(), unavailable)
        os.unlink(self.cell / "fixture-result.json")
        self.write(b" " * (check.RESULT_LIMIT + 1), "fixture-result.json")
        self.assertEqual(self.report(), unavailable)
        self.write(b" " * check.RESULT_LIMIT, "fixture-result.json")
        self.assertEqual(self.report()["failureReason"], MANIFEST["captureStatus"]["cases"]["invalidWindow"])

    def test_a_failed_read_is_the_same_clean_result_as_a_failed_open(self):
        path = self.cell / "bounded"
        path.write_bytes(b"abcd")
        for name in ("open", "fstat", "read"):
            with mock.patch.object(check.os, name, side_effect=OSError(5, "synthetic")):
                with self.assertRaises(ValueError) as caught:
                    check.read_bounded(path, 4)
            self.assertEqual(str(caught.exception), "unreadable", name)
            self.assertNotIsInstance(caught.exception, OSError)
        self.assertEqual(check.read_bounded(path, 4), b"abcd")
        self.write(self.record)
        for name in ("open", "fstat", "read"):
            with mock.patch.object(check.os, name, side_effect=OSError(5, "synthetic")):
                self.assertEqual(check.failure_report(self.cell, "full", self.log), {"failureReason": "invalid_failure_record"}, name)
        # The descriptor is closed after a failed read: the record can be replaced and read again.
        self.assertEqual(self.report()["failureReason"], self.record["reason"])

    def test_reported_values_come_only_from_the_closed_lists(self):
        allowed = set(RECORD["reasons"]) | set(MANIFEST["driverReasons"])
        self.assertIn(self.report()["failureReason"], allowed)
        self.write({**self.record, "reason": "synthetic free text"})
        self.assertIn(self.report()["failureReason"], allowed)
        self.assertNotIn("synthetic free text", json.dumps(self.report()))

    def test_bounded_read(self):
        path = self.cell / "bounded"
        self.assertIsNone(check.read_bounded(path, 4))
        path.write_bytes(b"abcd")
        self.assertEqual(check.read_bounded(path, 4), b"abcd")
        with self.assertRaises(ValueError):
            check.read_bounded(path, 3)

    def test_archive_keeps_the_record_and_its_separate_detail(self):
        self.write(self.record)
        detail = {"hierarchy": [{"class": "NSHostingView"}], "interactions": [],
                  "accessibility": {"firstIdentified": "none", "samples": [
                      {"step": "baseline", "children": -1, "navigation": 0},
                      {"step": "final", "identifiedNodes": 0, "statusFound": False}]}}
        self.write(detail, "fixture-failure-detail.json")
        self.write({"other": True}, "unlisted.json")
        receipt = {"cells": []}
        check.archive_evidence(self.output, receipt)
        with zipfile.ZipFile(self.output / "evidence.zip") as zipped:
            self.assertEqual(json.loads(zipped.read("cells/full-light-900x600/fixture-failure-detail.json")), detail)
            self.assertEqual(sorted(zipped.namelist()), [
                "cells/full-light-900x600/fixture-failure-detail.json",
                "cells/full-light-900x600/fixture-failure.json", "screenshots-manifest.json"])
        self.assertEqual(len(receipt["screenshotArchiveSHA256"]), 64)


if __name__ == "__main__":
    unittest.main()
