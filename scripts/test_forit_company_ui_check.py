"""Portable tests for the Company terms native UI check. Run this module in its
own Python process: its audit guard rejects every process and network operation.
No Swift is compiled and no native main is called.

forit/company-ui-check-contract.json is the contract. These tests fail when the
manifest, the Swift fixture (read as text) and the driver disagree on any mode,
key, phase, reason, schema id or expected value, and when the manifest carries
a key its schema does not allow.
"""

import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import unittest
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
# One digest per contract version, over the manifest's values in their order.
# A change to anything the manifest lists needs a new version and a new row.
CONTRACT_HISTORY = {
    1: "6628dae6f081c2d7d458554bb16e41d48d660b33bbf71343a965d7f844291623",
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
        text = MANIFEST_BYTES.decode("utf-8")
        for data in (b"", b"[]", b"{", b"\xff", MANIFEST_BYTES + b" " * check.CONTRACT_LIMIT, b"[" * 100_000,
                     text.replace('"version": 1,', '"version": 1, "version": 1,', 1).encode("utf-8"),
                     text.replace('"maximumCount": 4096', '"maximumCount": NaN', 1).encode("utf-8")):
            self.refused(data, data[:24])
        self.assertIn('"version": 1,', text)
        self.assertIn('"maximumCount": 4096', text)

    def test_a_missing_or_linked_manifest_is_refused(self):
        with self.assertRaises(ValueError):
            check.load_contract(self.path)
        os.symlink(MANIFEST_PATH, self.path)
        with self.assertRaises(ValueError):
            check.load_contract(self.path)

    def test_any_change_to_the_contract_needs_a_new_version(self):
        digest = hashlib.sha256(json.dumps(MANIFEST, separators=(",", ":")).encode("utf-8")).hexdigest()
        self.assertEqual(sorted(CONTRACT_HISTORY), list(range(1, len(CONTRACT_HISTORY) + 1)))
        self.assertEqual(MANIFEST["version"], max(CONTRACT_HISTORY))
        self.assertEqual(CONTRACT_HISTORY[MANIFEST["version"]], digest,
                         "The contract changed: raise its version and record the new digest in CONTRACT_HISTORY")
        self.assertEqual(len(set(CONTRACT_HISTORY.values())), len(CONTRACT_HISTORY))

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
        self.assertIn('appendingPathComponent(' + quoted(capture[0].parent.name) + ', isDirectory: true)', SWIFT)
        self.assertEqual(capture[0].name, dict(zip(flags, values))["-forit-shot"])
        self.assertEqual([path.name for path in capture[1:]], [capture[0].name + ".receipt.json", capture[0].name + ".mark"])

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
        for text in ("URLSession", "CGEvent", "AXUIElement", "NSWorkspace", "SecItem"):
            self.assertNotIn(text, SWIFT)


class DriverTests(unittest.TestCase):
    """The driver reads the manifest and holds no second copy of what it lists."""

    def test_driver_values_are_the_manifest_values(self):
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
        fixture, results = MANIFEST["fixture"], MANIFEST["results"]
        listed = [*RECORD["reasons"], *MODES, *MANIFEST["modelState"]["states"], *MANIFEST["modelState"]["keys"],
                  *MANIFEST["captureStatus"]["cases"], *fixture["sources"], *fixture["appearances"],
                  *(item for item in fixture["arguments"] if not item.startswith("{")), *results["capture"],
                  *(results[name]["file"] for name in ("cell", "failure", "failureDetail", "receipt", "archive")),
                  results["cell"]["schema"], RECORD["schema"], RECORD["status"], MANIFEST["commonRevision"],
                  fixture["version"], fixture["product"], fixture["bundleIdentifier"], fixture["window"],
                  fixture["largeWindow"], fixture["outputEnvironment"], fixture["captureEnvironment"],
                  MANIFEST["captureStatus"]["prefix"], MANIFEST["entryPoints"]["route"][1]]
        self.assertGreater(len(listed), 100)
        for value in listed:
            if value in ("state", "FAIL"):  # the driver's own receipt status and the plain word, not copies
                continue
            self.assertNotIn(quoted(value), DRIVER, value)
            self.assertNotIn("'" + value + "'", DRIVER, value)
        self.assertEqual(DRIVER.count(MANIFEST["schema"]), 1)
        self.assertEqual(check.CONTRACT_SCHEMA, MANIFEST["schema"])
        for name in MANIFEST["entryPoints"]["requiredEnvironment"]:
            self.assertIn(quoted(name), DRIVER)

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
        self.assertEqual(plan["requiredEnvironment"], MANIFEST["entryPoints"]["requiredEnvironment"])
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
        os.unlink(self.log)
        os.symlink(self.cell / "fixture-result.json", self.log)
        self.assertEqual(self.report(), {"failureReason": "failure_record_unavailable"})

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
        self.write({"hierarchy": [], "interactions": []}, "fixture-failure-detail.json")
        self.write({"other": True}, "unlisted.json")
        receipt = {"cells": []}
        check.archive_evidence(self.output, receipt)
        with zipfile.ZipFile(self.output / "evidence.zip") as zipped:
            self.assertEqual(sorted(zipped.namelist()), [
                "cells/full-light-900x600/fixture-failure-detail.json",
                "cells/full-light-900x600/fixture-failure.json", "screenshots-manifest.json"])
        self.assertEqual(len(receipt["screenshotArchiveSHA256"]), 64)


if __name__ == "__main__":
    unittest.main()
