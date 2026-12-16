#!/usr/bin/env python3
"""Offline adapter contract tests. No production core, launcher, credentials or Mac is used.

The byte-identical adapter runs only in an owned synthetic checkout. PATH contains
metadata-only shims and deny stubs; the two possible core targets are inert sentinels.
Parent Python rejects every subprocess except the current exact Bash adapter argv.
These tests deliberately never provide a gate run or signing keychain.
"""

import ast
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


REPO = Path(__file__).resolve().parents[1]
ADAPTER = REPO / "scripts/forit-mini-release.sh"
PREPARE = {"FORIT_DICTATE_RELEASE_PHASE": "prepare"}
PRIVATE_INPUT = ["FORIT_DICTATE_CAPABILITY_READY_FD", "FORIT_DICTATE_CAPABILITY_INPUT_FD",
                 "FORIT_DICTATE_CAPABILITY_FINGERPRINT"]
MANIFEST = REPO / "forit/integration-tests/sources.json"
# The plan program is sandboxed to json/sys and cannot read the manifest, so its
# literal count is checked against the one declared in the manifest here.
EXPECTED_TESTS = json.loads(MANIFEST.read_text())["expectedTestCount"]
_ORIGINAL_POPEN = subprocess.Popen
_ALLOWED_LAUNCH = None
_PATCHES = []


def _deny(*args, **kwargs):
    raise AssertionError("Network and unrelated subprocess access are forbidden in adapter contract tests")


def _guarded_popen(command, *args, **kwargs):
    allowed = _ALLOWED_LAUNCH
    if allowed is None or args or tuple(command) != allowed["command"]:
        return _deny()
    if kwargs.get("shell", False) or kwargs.get("executable") is not None:
        return _deny()
    if kwargs.get("env") != allowed["environment"] or kwargs.get("cwd") != allowed["cwd"]:
        return _deny()
    environment = kwargs["env"]
    if environment.get("HOME") != allowed["home"] or environment.get("PATH") != allowed["path"]:
        return _deny()
    if "FORIT_GATE_RUN" in environment or "FORIT_CODESIGN_KEYCHAIN" in environment:
        return _deny()
    return _ORIGINAL_POPEN(command, **kwargs)


def setUpModule():
    for name in ["socket", "create_connection", "getaddrinfo", "gethostbyname", "gethostbyname_ex", "gethostbyaddr"]:
        _PATCHES.append(mock.patch.object(socket, name, _deny))
    _PATCHES.append(mock.patch.object(subprocess, "Popen", _guarded_popen))
    for patch in _PATCHES:
        patch.start()


def tearDownModule():
    global _ALLOWED_LAUNCH
    _ALLOWED_LAUNCH = None
    for patch in reversed(_PATCHES):
        patch.stop()
    _PATCHES.clear()


def _source_head():
    """Read this checkout's HEAD without launching Git or consulting user configuration."""
    dotgit = REPO / ".git"
    if dotgit.is_file():
        pointer = dotgit.read_text().strip()
        if not pointer.startswith("gitdir: "):
            raise AssertionError("Unsupported checkout metadata")
        gitdir = (REPO / pointer.removeprefix("gitdir: ")).resolve()
    else:
        gitdir = dotgit
    head = (gitdir / "HEAD").read_text().strip()
    if head.startswith("ref: "):
        reference = head.removeprefix("ref: ")
        if not re.fullmatch(r"refs/[A-Za-z0-9_./-]+", reference) or ".." in reference.split("/"):
            raise AssertionError("Unsupported HEAD reference")
        common = gitdir
        if (gitdir / "commondir").is_file():
            common = (gitdir / (gitdir / "commondir").read_text().strip()).resolve()
        for directory in [gitdir, common]:
            if (directory / reference).is_file():
                head = (directory / reference).read_text().strip()
                break
        else:
            head = ""
            packed = common / "packed-refs"
            if packed.is_file():
                with packed.open() as stream:
                    for line in stream:
                        fields = line.strip().split()
                        if len(fields) == 2 and fields[1] == reference:
                            head = fields[0]
                            break
    if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", head):
        raise AssertionError("Could not resolve the source checkout's HEAD")
    return head


def _validate_adapter(source):
    """Reject absolute escape routes before allowing even the synthetic adapter copy to run."""
    code = "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("#"))
    if any(value in code for value in ["/dev/tcp", "/dev/udp", "eval ", "source "]):
        raise AssertionError("Adapter introduced a command execution escape route")
    absolute_commands = set(re.findall(r"(?<![A-Za-z0-9_$])/(?:usr/(?:bin|sbin)|bin|sbin)/[A-Za-z0-9_.-]+", code))
    if absolute_commands - {"/bin/bash", "/usr/bin/python3"}:
        raise AssertionError("Adapter introduced an unguarded absolute command")
    allowed_execs = {
        "exec /usr/bin/python3 scripts/check-dictate-integrations.py --output build/forit-release/integration-tests",
        'exec /usr/bin/python3 -I -S -B "${0%/*}/forit-package-dictionary-capability.py" "$BUILD"',
        "exec /bin/bash scripts/forit-release.sh",
    }
    for line in code.splitlines():
        if line.strip().startswith("exec ") and line.strip() not in allowed_execs:
            raise AssertionError("Adapter introduced an unguarded exec target")


# This interpreter starts with -S: no user/global sitecustomize code is loaded. It
# never starts another process. Git/dirname/uname return narrowly controlled metadata;
# python3 accepts only the adapter's JSON plan program, checked and sandboxed below.
_SHIM = r'''
import ast, json, os, re, sys, types
name = os.path.basename(sys.argv[0])
arguments = sys.argv[1:]
def record(kind):
    with open(os.environ["FORIT_TEST_COMMAND_LOG"], "a", encoding="utf-8") as stream:
        stream.write(json.dumps({"kind": kind, "command": name, "argv": arguments}) + "\n")
def denied():
    record("denied")
    raise SystemExit(97)
if name == "dirname" and arguments == [os.environ["FORIT_TEST_ADAPTER"]]:
    record("metadata")
    print(os.path.dirname(arguments[0]))
elif name == "git" and arguments == ["rev-parse", "HEAD"]:
    record("metadata")
    print(os.environ["FORIT_TEST_SOURCE_HEAD"])
elif name == "uname" and arguments == ["-s"] and os.environ["FORIT_TEST_UNAME"] in ["Linux", "Darwin"]:
    record("metadata")
    print(os.environ["FORIT_TEST_UNAME"])
elif name == "python3" and len(arguments) == 3 and arguments[:2] == ["-", os.environ["FORIT_TEST_SOURCE_HEAD"]] and re.fullmatch(r"[1-9][0-9]*", arguments[2]):
    program = sys.stdin.read(65537)
    if len(program) > 65536:
        denied()
    try:
        tree = ast.parse(program)
    except SyntaxError:
        denied()
    nodes = (ast.Module, ast.Import, ast.alias, ast.Expr, ast.Call, ast.Name, ast.Load,
             ast.Attribute, ast.Dict, ast.Constant, ast.Subscript, ast.List, ast.keyword)
    for node in ast.walk(tree):
        if not isinstance(node, nodes):
            denied()
        if isinstance(node, ast.Import) and any(alias.name not in {"json", "sys"} or alias.asname for alias in node.names):
            denied()
        if isinstance(node, ast.Attribute) and not (isinstance(node.value, ast.Name) and
                (node.value.id, node.attr) in {("json", "dumps"), ("sys", "argv")}):
            denied()
        if isinstance(node, ast.Call) and not ((isinstance(node.func, ast.Name) and node.func.id == "print") or
                (isinstance(node.func, ast.Attribute) and isinstance(node.func.value, ast.Name) and
                 node.func.value.id == "json" and node.func.attr == "dumps")):
            denied()
    modules = {"json": types.SimpleNamespace(dumps=json.dumps), "sys": types.SimpleNamespace(argv=arguments)}
    def restricted_import(module, *args, **kwargs):
        if module not in modules:
            denied()
        return modules[module]
    record("metadata")
    exec(compile(tree, "<owned-adapter-plan>", "exec"),
         {"__builtins__": {"__import__": restricted_import, "print": print}, "__name__": "__main__"})
else:
    denied()
'''


class MiniReleaseContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = ADAPTER.read_bytes()
        _validate_adapter(cls.source.decode())
        cls.head = _source_head()
        cls.interpreter = str(Path(sys.executable).resolve())
        if not cls.interpreter.startswith("/") or any(char.isspace() for char in cls.interpreter):
            raise AssertionError("A safe absolute Python interpreter path is required")

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="dictate-mini-contract-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.home = self.root / "home"
        self.shims = self.root / "shims"
        self.scripts = self.root / "checkout/scripts"
        for directory in [self.home, self.shims, self.scripts, self.root / "tmp"]:
            directory.mkdir(parents=True, mode=0o700)
        self.adapter = self.scripts / ADAPTER.name
        self.adapter.write_bytes(self.source)
        self.command_log = self.root / "commands.jsonl"
        # Even an erroneous gate bypass can reach only owned deny sentinels, never a real core.
        (self.scripts / "forit-release.sh").write_text(
            '#!/bin/bash\nprintf \'%s\\n\' \'{"kind":"denied","command":"release-core"}\' >> "$FORIT_TEST_COMMAND_LOG"\nexit 98\n')
        (self.scripts / "check-dictate-integrations.py").write_text(
            'raise SystemExit("DENIED: unexpected integration helper invocation")\n')
        commands = {
            "dirname", "git", "uname", "python3", "python", "ssh", "scp", "sftp", "curl", "wget", "rsync",
            "security", "codesign", "xcrun", "xcodebuild", "swift", "clang", "clang++", "cmake", "make",
            "hdiutil", "ditto", "notarytool", "stapler", "spctl", "open", "osascript", "launchctl", "defaults",
            "nc", "netcat", "ncat", "env", "bash", "sh", "node", "npm", "kill", "pkill", "pgrep", "sleep",
        }
        for command in commands:
            shim = self.shims / command
            shim.write_text(f"#!{self.interpreter} -S\n" + _SHIM)
            shim.chmod(0o700)
        self.environment = {
            "HOME": str(self.home), "PATH": str(self.shims), "TMPDIR": str(self.root / "tmp"),
            "LANG": "C", "LC_ALL": "C", "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1",
            "FORIT_TEST_COMMAND_LOG": str(self.command_log), "FORIT_TEST_ADAPTER": str(self.adapter),
            "FORIT_TEST_SOURCE_HEAD": self.head, "FORIT_TEST_UNAME": "Linux",
        }

    def invoke(self, *arguments, system="Linux", actions=None, source_commit=None, extra=None):
        global _ALLOWED_LAUNCH
        environment = dict(self.environment, FORIT_TEST_UNAME=system, **(extra or {}))
        if actions is not None:
            environment["GITHUB_ACTIONS"] = actions
        if source_commit is not None:
            environment["FORIT_SOURCE_COMMIT"] = source_commit
        command = ("/bin/bash", str(self.adapter), *arguments)
        _ALLOWED_LAUNCH = {"command": command, "environment": environment, "cwd": str(self.scripts.parent),
                           "home": str(self.home), "path": str(self.shims)}
        try:
            result = subprocess.run(command, cwd=str(self.scripts.parent), env=environment,
                                    capture_output=True, text=True, timeout=5, check=False)
        finally:
            _ALLOWED_LAUNCH = None
        records = [json.loads(line) for line in self.command_log.read_text().splitlines()] if self.command_log.exists() else []
        self.assertFalse([record for record in records if record["kind"] == "denied"], records)
        self.assertNotIn("DENIED:", result.stderr)
        return result, records

    def rejected(self, arguments, message, **kwargs):
        result, records = self.invoke(*arguments, **kwargs)
        self.assertEqual(result.returncode, 64, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertNotIn("python3", [record["command"] for record in records])
        return result, records

    def test_plan_reports_source_head_and_explicit_build(self):
        result, _ = self.invoke("1901", "--plan")
        self.assertEqual(result.returncode, 0, result.stderr)
        plan = json.loads(result.stdout)
        self.assertEqual(plan["commit"], self.head)
        self.assertEqual(plan["build"], "1901")
        self.assertEqual(plan["app"], "for-Dictate")
        self.assertEqual(plan["platform"], "macos")
        self.assertEqual(plan["outerOwner"], "forit-build-submit apple")

    def test_plan_is_metadata_only_without_native_or_upload(self):
        result, records = self.invoke("1901", "--plan")
        self.assertEqual(result.returncode, 0, result.stderr)
        plan = json.loads(result.stdout)
        self.assertIs(plan["nativeExecution"], False)
        self.assertIs(plan["upload"], False)
        self.assertEqual(plan["tests"], EXPECTED_TESTS)
        self.assertEqual(plan["channel"], "Developer ID notarized DMG")
        self.assertEqual(plan["requiredEnvironment"], ["FORIT_GATE_RUN", "FORIT_CODESIGN_KEYCHAIN", "FORIT_DICTATE_CAPABILITY_READY_FD", "FORIT_DICTATE_CAPABILITY_INPUT_FD", "FORIT_DICTATE_CAPABILITY_FINGERPRINT"])
        self.assertEqual([record["command"] for record in records], ["dirname", "git", "python3"])
        self.assertFalse((self.scripts.parent / "build").exists())

    def test_matching_inherited_full_source_is_accepted_without_replacing_it(self):
        result, records = self.invoke("1901", "--plan", source_commit=self.head)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["commit"], self.head)
        self.assertEqual([record["command"] for record in records], ["dirname", "git", "python3"])
        self.assertFalse((self.scripts.parent / "build").exists())

    def test_mismatched_inherited_full_source_fails_before_plan_or_native_preflight(self):
        different = ("0" if self.head[0] != "0" else "1") + self.head[1:]
        for mode in [[], ["--plan"], ["--check-only"]]:
            with self.subTest(mode=mode):
                _, records = self.rejected(["1901", *mode], "does not match checkout HEAD", system="Darwin",
                                           source_commit=different, extra=None if mode else PREPARE)
                self.assertEqual(set(record["command"] for record in records), {"dirname", "git"})
                self.assertFalse((self.scripts.parent / "build").exists())

    def test_invalid_inherited_source_fails_before_plan_or_native_preflight(self):
        for value in ["a" * 39, "a" * 41, "A" * 40, "g" * 40, " ", "a" * 40 + "\n"]:
            for mode in [[], ["--plan"], ["--check-only"]]:
                with self.subTest(value=value, mode=mode):
                    _, records = self.rejected(["1901", *mode], "full lowercase 40-hex SHA", system="Darwin",
                                               source_commit=value, extra=None if mode else PREPARE)
                    self.assertEqual(set(record["command"] for record in records), {"dirname", "git"})
                    self.assertFalse((self.scripts.parent / "build").exists())

    def test_empty_inherited_source_keeps_metadata_plan_head_fallback(self):
        result, records = self.invoke("1901", "--plan", source_commit="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["commit"], self.head)
        self.assertEqual([record["command"] for record in records], ["dirname", "git", "python3"])

    def test_plan_preserves_each_positive_explicit_build(self):
        for build in ["1", "1902", "999999"]:
            with self.subTest(build=build):
                result, _ = self.invoke(build, "--plan")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)["build"], build)

    def test_help_never_reads_source_or_starts_native_tools(self):
        result, records = self.invoke("--help")
        self.assertEqual(result.returncode, 0)
        self.assertIn("Usage:", result.stdout)
        self.assertEqual(records, [])

    def test_missing_build_is_rejected(self):
        self.rejected([], "explicit positive integer BUILD")

    def test_flag_cannot_replace_build(self):
        self.rejected(["--plan"], "explicit positive integer BUILD")

    def test_invalid_build_values_are_rejected(self):
        for value in ["", "0", "-1", "001", "1.5", "abc", "1;curl invalid", "$(curl invalid)"]:
            with self.subTest(build=value):
                self.rejected([value, "--plan"], "explicit positive integer BUILD")

    def test_upload_is_rejected_in_all_modes(self):
        for arguments in [["1901", "--upload"], ["1901", "--plan", "--upload"], ["1901", "--check-only", "--upload"]]:
            with self.subTest(arguments=arguments):
                self.rejected(arguments, "does not upload to TestFlight")

    def test_unknown_arguments_are_rejected(self):
        for flag in ["--unknown", "--release", "extra", "--plan=true"]:
            with self.subTest(flag=flag):
                self.rejected(["1901", flag], "unsupported argument")

    def test_conflicting_modes_are_rejected(self):
        for modes in [["--plan", "--check-only"], ["--check-only", "--plan"]]:
            with self.subTest(modes=modes):
                self.rejected(["1901", *modes], "choose one mode")

    def test_repeated_modes_are_rejected(self):
        for flag in ["--plan", "--check-only"]:
            with self.subTest(flag=flag):
                self.rejected(["1901", flag, flag], "choose one mode")

    def test_github_actions_rejects_plan(self):
        self.rejected(["1901", "--plan"], "GitHub Actions are retired", actions="true")

    def test_github_actions_rejects_native_modes(self):
        for arguments in [["1901"], ["1901", "--check-only"]]:
            with self.subTest(arguments=arguments):
                self.rejected(arguments, "GitHub Actions are retired", actions="true")

    def test_linux_release_fails_before_native_build(self):
        self.rejected(["1901"], "native execution requires the maintained Mac", system="Linux", extra=PREPARE)

    def test_linux_checks_fail_before_native_execution(self):
        self.rejected(["1901", "--check-only"], "native execution requires the maintained Mac", system="Linux")

    def test_darwin_release_requires_missing_gate(self):
        self.rejected(["1901"], "inherited active Common gate run is required", system="Darwin", extra=PREPARE)

    def test_darwin_checks_require_missing_gate(self):
        self.rejected(["1901", "--check-only"], "inherited active Common gate run is required", system="Darwin")

    def test_plan_names_both_release_phases_and_their_environment_as_the_manifest_does(self):
        result, _ = self.invoke("1901", "--plan")
        self.assertEqual(result.returncode, 0, result.stderr)
        plan = json.loads(result.stdout)
        manifest = json.loads((REPO / "forit/apple-release-adapter.json").read_text())
        self.assertEqual(plan["releasePhases"], ["prepare", "deliver"])
        self.assertEqual(manifest["releasePhases"], plan["releasePhases"])
        self.assertEqual(manifest["phaseEnvironment"], plan["phaseEnvironment"])
        prepare, deliver = (plan["phaseEnvironment"][phase] for phase in plan["releasePhases"])
        self.assertEqual(prepare["refused"], ["FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY", *PRIVATE_INPUT,
                                              "FORIT_DICTATE_INPUT_SHA256"])
        # The prepared-app proof: the three bindings travel with deliver and with the verify call.
        bindings = ["FORIT_DICTATE_RELEASE_JOB_ID", "FORIT_DICTATE_PACKAGING_COMMIT", "FORIT_DICTATE_INPUT_SHA256"]
        self.assertEqual(deliver["required"][-3:], bindings)
        self.assertFalse(set(bindings) & set(prepare["required"]))
        proof = plan["preparedProof"]
        self.assertEqual(manifest["preparedProof"], proof)
        self.assertEqual(proof["command"], ["/usr/bin/python3", "-I", "-B",
                                            "scripts/forit-package-dictionary-capability.py", "--verify-prepared", "{build}"])
        self.assertEqual((proof["after"], proof["before"]), ("prepare", "deliver"))
        self.assertEqual(proof["required"], ["FORIT_DICTATE_RELEASE_WORK", "FORIT_SOURCE_COMMIT", "FORIT_GATE_RUN", *bindings])
        self.assertEqual(proof["refused"], ["FORIT_DICTATE_RELEASE_PHASE", "FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY",
                                            *PRIVATE_INPUT])
        self.assertEqual(proof["prints"], ["status", "jobID", "productCommit", "packagingCommit", "inputSHA256"])
        self.assertFalse(set(prepare["required"]) & set(prepare["refused"]))
        self.assertLessEqual({"FORIT_CODESIGN_KEYCHAIN", "FORIT_SOURCE_COMMIT", *PRIVATE_INPUT}, set(deliver["required"]))
        for phase in (prepare, deliver):
            self.assertLessEqual({"FORIT_DICTATE_RELEASE_PHASE", "FORIT_DICTATE_RELEASE_WORK", "FORIT_GATE_RUN"},
                                 set(phase["required"]))

    def test_release_without_a_phase_refuses_before_reading_anything(self):
        for system in ["Linux", "Darwin"]:
            for phase in [None, "", "release", "Prepare", "prepare ", "build"]:
                with self.subTest(system=system, phase=phase):
                    extra = None if phase is None else {"FORIT_DICTATE_RELEASE_PHASE": phase}
                    _, records = self.rejected(["1901"], "needs FORIT_DICTATE_RELEASE_PHASE prepare, then deliver",
                                               system=system, extra=extra)
                    self.assertEqual(records, [])

    def test_former_single_call_with_private_input_and_no_phase_refuses(self):
        # Before the two phases one call took the pipes and compiled with the keychain present.
        everything = {name: "7" for name in PRIVATE_INPUT}
        for extra in [everything, *({name: "7"} for name in PRIVATE_INPUT), {PRIVATE_INPUT[0]: ""}]:
            for mode in [[], ["--plan"], ["--check-only"]]:
                with self.subTest(extra=sorted(extra), mode=mode):
                    _, records = self.rejected(["1901", *mode], "private input is accepted only in the deliver phase",
                                               system="Darwin", extra=extra)
                    self.assertEqual(records, [])
                    self.assertFalse((self.scripts.parent / "build").exists())

    def test_prepare_refuses_private_input_and_a_visible_notary_key(self):
        for name in PRIVATE_INPUT:
            with self.subTest(name=name):
                _, records = self.rejected(["1901"], "private input is accepted only in the deliver phase",
                                           system="Darwin", extra=dict(PREPARE, **{name: "7"}))
                self.assertEqual(records, [])
        # The harness never lets a keychain variable reach a child; the packaging tests cover it.
        for value in ["/synthetic/key.p8", ""]:
            with self.subTest(value=value):
                _, records = self.rejected(["1901"], "prepare phase refuses a visible signing keychain or notary key",
                                           system="Darwin", extra=dict(PREPARE, NOTARY_KEY=value))
                self.assertEqual(records, [])

    def test_prepare_refuses_a_prepared_app_digest_and_ignores_the_other_bindings(self):
        for value in ["c" * 64, ""]:
            with self.subTest(value=value):
                _, records = self.rejected(["1901"], "the prepare phase refuses FORIT_DICTATE_INPUT_SHA256",
                                           system="Darwin", extra=dict(PREPARE, FORIT_DICTATE_INPUT_SHA256=value))
                self.assertEqual(records, [])
        # The job and packaging commit are not read in prepare: it goes on to its next check.
        self.rejected(["1901"], "inherited active Common gate run is required", system="Darwin",
                      extra=dict(PREPARE, FORIT_DICTATE_RELEASE_JOB_ID="not a job",
                                 FORIT_DICTATE_PACKAGING_COMMIT="not a commit"))

    def test_a_phase_is_refused_outside_a_release(self):
        for phase in ["prepare", "deliver", "sign"]:
            for mode in ["--plan", "--check-only"]:
                with self.subTest(phase=phase, mode=mode):
                    _, records = self.rejected(["1901", mode], "a release phase is only accepted for a release",
                                               system="Darwin", extra={"FORIT_DICTATE_RELEASE_PHASE": phase})
                    self.assertEqual(records, [])

    def test_prepare_exports_no_signing_identity_or_notary_default(self):
        source = self.source.decode()
        block = source[source.index("if [[ $PHASE != prepare ]]; then"):source.index("if [[ $MODE == plan ]]")]
        for name in ["FORIT_CODESIGN_IDENTITY", "NOTARY_KEY", "NOTARY_KEY_ID", "NOTARY_ISSUER"]:
            self.assertEqual(source.count("export " + name + "="), 1)
            self.assertIn("export " + name + "=", block)

    def test_explicit_non_actions_plan_is_allowed(self):
        result, _ = self.invoke("1901", "--plan", actions="false")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["tests"], EXPECTED_TESTS)


if __name__ == "__main__":
    unittest.main()
