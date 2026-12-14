"""Portable tests for the Company terms native UI check. Run this module in its
own Python process: its audit guard rejects every process and network operation.
No Swift is compiled and no native main is called; the fixture source is read
as text and compared with the driver's closed lists.
"""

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
SWIFT = (ROOT / "forit" / "ui-fixtures" / "CompanyDictionaryUIFixture.swift").read_text(encoding="utf-8")
READY = {"state": "ready", "termCount": 3, "activeTermCount": 3, "includedTermCount": 3}
ENDED = {"state": "unavailable", "termCount": 0, "activeTermCount": 0, "includedTermCount": 0}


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
    return {m[1]: (m[2], int(m[3]), int(m[4]), int(m[5])) for m in parsed}


class FixtureSourceTests(unittest.TestCase):
    """The Swift fixture and the driver must name the same closed values."""

    def setUp(self):
        self.reasons = raw_cases(block("private enum FixtureReason: String, Error {\n"))

    def test_phases_and_reasons_match_in_order(self):
        phases = raw_cases(block("private enum FixturePhase: String {\n"))
        self.assertEqual(tuple(value for _, value in phases), check.FAILURE_PHASES)
        self.assertEqual(tuple(value for _, value in self.reasons), check.FAILURE_REASONS)
        self.assertEqual(len(set(check.FAILURE_REASONS)), len(check.FAILURE_REASONS))
        self.assertFalse(set(check.FAILURE_REASONS) & set(check.DRIVER_REASONS))
        for value in check.FAILURE_PHASES + check.FAILURE_REASONS + check.DRIVER_REASONS:
            self.assertRegex(value, r"\A[a-z]+(_[a-z]+)*\Z")

    def test_every_reason_is_thrown_or_assigned_somewhere(self):
        declaration = block("private enum FixtureReason: String, Error {\n", "\n    /// The shared capture harness")
        remainder = SWIFT.replace(declaration, "")
        for case, _ in self.reasons:
            self.assertRegex(remainder, r"\." + case + r"\b", case)

    def test_fixture_names_and_model_tables_match(self):
        allowed = re.search(r"let allowed = \[(.+)\]\n", SWIFT)
        self.assertEqual(tuple(re.findall(r'"([a-z-]+)"', allowed[1])), check.FIXTURES)
        self.assertEqual(table("initial"), check.INITIAL_MODEL)
        self.assertEqual(table("refreshed"), check.REFRESHED_MODEL)
        self.assertEqual(tuple(check.INITIAL_MODEL), check.FIXTURES)
        states = re.findall(r'case \.(\w+): return "(\w+)"', block("    static func name(", "\n    }\n"))
        self.assertEqual(tuple(value for _, value in states), check.MODEL_STATES)
        self.assertTrue(all(case == value for case, value in states))
        fields = re.search(r'\["state": state, "termCount": terms, "activeTermCount": active, "includedTermCount": included\]', SWIFT)
        self.assertIsNotNone(fields)
        self.assertEqual(check.MODEL_FIELDS, ("state", "termCount", "activeTermCount", "includedTermCount"))

    def test_model_tables_are_coherent(self):
        for row in list(check.INITIAL_MODEL.values()) + list(check.REFRESHED_MODEL.values()):
            state, terms, active, included = row
            self.assertIn(state, check.MODEL_STATES)
            self.assertTrue(0 <= included <= active == terms <= 4096, row)
            if state in ("loading", "unavailable"):
                self.assertEqual((terms, active, included), (0, 0, 0))
        # Ended access is the state with nothing held, active or included.
        self.assertEqual(check.expected_model("withdrawn"), ENDED)
        self.assertEqual(check.expected_model("updated")["activeTermCount"], 1)
        self.assertEqual(check.expected_model("full"), READY)

    def test_harness_cases_match(self):
        names = dict(self.reasons)
        mapping = re.findall(r'case "(\w+)": return \.(\w+)', block("    static func harness(", "\n    }\n"))
        self.assertEqual({token: names[case] for token, case in mapping}, check.HARNESS_REASONS)
        self.assertTrue(set(check.HARNESS_REASONS.values()) < set(check.FAILURE_REASONS))

    def test_failure_record_has_a_schema_and_no_free_text(self):
        self.assertEqual(SWIFT.count(json.dumps(check.FAILURE_SCHEMA)), 1)
        writer = block("    private func writeFailure(_ error: Error) {\n", "\n    }\n")
        closed, detail = writer.split('appendingPathComponent("fixture-failure.json")', 1)
        closed = closed.split("guard let ownedOutput else { return }\n", 1)[1]
        self.assertIn('"status": "FAIL"', closed)
        self.assertIn('"phase": phase.rawValue, "reason": reason.rawValue', closed)
        keys = set(re.findall(r'"(\w+)"\]? ?[:=] ', closed)) | set(re.findall(r'value\["(\w+)"\]', closed))
        self.assertEqual(keys, {"schema", "status", "phase", "reason", "interactionCount", "fixture",
                                "expectedModelState", "modelState"})
        for text in ("localizedDescription", "String(describing", '"error"', "hierarchy", "interactions\""):
            self.assertNotIn(text, closed)
        self.assertIn("fixture-failure-detail.json", detail)
        self.assertNotIn("FixtureFailure", SWIFT)
        # Every throw names a closed reason; none composes a message.
        throws = re.findall(r"\bthrow ([^\n}]+)", SWIFT)
        self.assertGreater(len(throws), 30)
        for thrown in throws:
            self.assertRegex(thrown.strip(), r"\A(FixtureReason\.\w+|reason|FixtureReason\.harness\(error\))\Z")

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


class FailureReportTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="dictate-company-ui-offline-")
        self.addCleanup(self.temporary.cleanup)
        self.output = Path(self.temporary.name).resolve()
        self.cell = self.output / "cells" / "full-light-900x600"
        self.cell.mkdir(parents=True)
        self.log = self.output / "full-light-900x600.log"
        self.record = {"schema": check.FAILURE_SCHEMA, "status": "FAIL", "phase": "model_preflight",
                       "reason": "model_active_count", "interactionCount": 0, "fixture": "full",
                       "expectedModelState": READY, "modelState": {**READY, "activeTermCount": 2}}

    def write(self, value, name="fixture-failure.json"):
        data = value if isinstance(value, bytes) else json.dumps(value).encode("utf-8")
        (self.cell / name).write_bytes(data)

    def report(self):
        return check.failure_report(self.cell, "full", self.log)

    def test_closed_record_is_reported_with_its_model_counts(self):
        self.write(self.record)
        self.assertEqual(self.report(), {
            "failureReason": "model_active_count", "failurePhase": "model_preflight",
            "failureInteractionCount": 0, "failureExpectedModelState": READY,
            "failureModelState": {**READY, "activeTermCount": 2}})

    def test_record_without_model_state_is_accepted(self):
        for key in ("expectedModelState", "modelState", "fixture"):
            del self.record[key]
        self.record.update(phase="input", reason="invalid_input")
        self.write(self.record)
        self.assertEqual(self.report(), {"failureReason": "invalid_input", "failurePhase": "input",
                                         "failureInteractionCount": 0})

    def test_every_listed_reason_and_phase_is_accepted(self):
        for phase in check.FAILURE_PHASES:
            for reason in check.FAILURE_REASONS:
                self.write({**self.record, "phase": phase, "reason": reason})
                self.assertEqual(self.report()["failureReason"], reason)
                self.assertEqual(self.report()["failurePhase"], phase)

    def test_anything_outside_the_closed_form_is_one_fixed_reason(self):
        changes = (
            {"reason": "Timed out waiting for a synthetic state"}, {"reason": "capture_failed"},
            {"reason": None}, {"phase": "sign-out"}, {"schema": "forit.dictate.company-ui-fixture-failure.v1"},
            {"status": "PASS"}, {"error": "free text"}, {"hierarchy": []}, {"interactionCount": True},
            {"interactionCount": -1}, {"interactionCount": 65}, {"interactionCount": 1.0},
            {"fixture": "withdrawn"}, {"modelState": {**READY, "state": "signed-out"}},
            {"modelState": {**READY, "termCount": "3"}}, {"modelState": {**READY, "extra": 1}},
            {"expectedModelState": {**READY, "includedTermCount": 4097}},
        )
        for change in changes:
            self.write({**self.record, **change})
            self.assertEqual(self.report(), {"failureReason": "invalid_failure_record"}, change)
        for key in ("schema", "status", "phase", "reason", "interactionCount", "modelState", "expectedModelState"):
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
        self.write({"schema": "forit.dictate.company-ui-fixture.v1"}, "fixture-result.json")
        self.assertEqual(self.report(), {"failureReason": "capture_failed", "failurePhase": "capture"})
        self.log.write_bytes(b"synthetic line\n" + check.HARNESS_LINE + b"a longer synthetic message\n")
        self.assertEqual(self.report(), {"failureReason": "capture_failed", "failurePhase": "capture"})
        for token, reason in check.HARNESS_REASONS.items():
            self.log.write_bytes(b"synthetic line\n" + check.HARNESS_LINE + token.encode() + b"\n")
            self.assertEqual(self.report(), {"failureReason": reason, "failurePhase": "capture"})
        os.unlink(self.log)
        os.symlink(self.cell / "fixture-result.json", self.log)
        self.assertEqual(self.report(), {"failureReason": "failure_record_unavailable"})

    def test_reported_values_come_only_from_the_closed_lists(self):
        allowed = set(check.FAILURE_REASONS) | set(check.DRIVER_REASONS)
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


class PlanTests(unittest.TestCase):
    def test_plan_publishes_the_closed_lists_and_expected_states(self):
        plan = check.build_plan("a" * 40, False)
        self.assertEqual(json.loads(json.dumps(plan)), plan)
        self.assertEqual(plan["commit"], "a" * 40)
        self.assertIs(plan["nativeExecution"], False)
        self.assertEqual(plan["failureSchema"], check.FAILURE_SCHEMA)
        self.assertEqual(plan["failurePhases"], list(check.FAILURE_PHASES))
        self.assertEqual(plan["failureReasons"], list(check.FAILURE_REASONS))
        self.assertEqual(plan["driverFailureReasons"], list(check.DRIVER_REASONS))
        self.assertEqual(plan["fixtureCount"], 13)
        self.assertEqual(plan["captureCellCount"], 30)
        self.assertEqual(list(plan["initialModelStates"]), list(check.FIXTURES))
        self.assertEqual(plan["initialModelStates"]["withdrawn"], READY)
        self.assertEqual(plan["finalModelStates"]["withdrawn"], ENDED)
        self.assertEqual(plan["finalModelStates"]["term-budget"],
                         {"state": "ready", "termCount": 280, "activeTermCount": 280, "includedTermCount": 256})
        self.assertTrue(all(check.valid_model(value) for value in plan["finalModelStates"].values()))
        self.assertIs(plan["realSupportAuth"], False)
        self.assertIs(plan["productionAppLaunched"], False)

    def test_driver_names_a_reason_for_each_failed_cell(self):
        source = Path(check.__file__).read_text(encoding="utf-8")
        loop = source[source.index('phase = "capture"'):source.index('phase = "source-check"')]
        self.assertIn('receipt.update(failureCell=name, failureReason="cell_timeout")', loop)
        self.assertIn("receipt.update(failureCell=name, **failure_report(cell, fixture,", loop)
        self.assertIn('receipt.update(failureCell=name, failureReason="model_result_mismatch")', loop)
        for reason in re.findall(r'failureReason="(\w+)"', source) + re.findall(r'"failureReason": "(\w+)"', source):
            self.assertIn(reason, check.DRIVER_REASONS)


if __name__ == "__main__":
    unittest.main()
