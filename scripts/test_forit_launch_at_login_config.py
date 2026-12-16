"""The open-at-login default reads the release identity from the build configuration.

VoiceInk/Info.plist carries the key LaunchAtLoginDefault reads, set from a build
setting that only the app's Release configuration defines, as its own
PRODUCT_BUNDLE_IDENTIFIER. Debug leaves it undefined and `make local` empties it.
Design: docs/launch-at-login.md. Reads files only.
"""

import plistlib
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]
SWIFT = ROOT / "VoiceInk/Infrastructure/SystemIntegration/LaunchAtLoginDefault.swift"
INFO_PLIST = ROOT / "VoiceInk/Info.plist"
PROJECT = ROOT / "VoiceInk.xcodeproj/project.pbxproj"
LOCAL_XCCONFIG = ROOT / "LocalBuild.xcconfig"
RELEASE_SCRIPT = ROOT / "scripts/forit-release.sh"
SETTING = "FORIT_RELEASE_BUNDLE_IDENTIFIER"


def info_key():
    match = re.search(r'static let releaseIdentifierInfoKey = "([^"]+)"', SWIFT.read_text())
    if match is None:
        raise AssertionError("LaunchAtLoginDefault declares no releaseIdentifierInfoKey")
    return match.group(1)


def app_configurations():
    """The app target's build settings by configuration name, found by its Info.plist."""
    blocks = re.findall(
        r"isa = XCBuildConfiguration;\s*buildSettings = \{(.*?)\n\t\t\t\};\s*name = (\w+);",
        PROJECT.read_text(), re.S)
    return {name: settings for settings, name in blocks if "INFOPLIST_FILE = VoiceInk/Info.plist;" in settings}


def setting(settings, name):
    match = re.search(rf"^\s*{name} = (.*);$", settings, re.M)
    return None if match is None else match.group(1).strip('"')


class ReleaseIdentityConfigTests(unittest.TestCase):
    def test_info_plist_carries_the_key_the_code_reads_from_the_build_setting(self):
        info = plistlib.loads(INFO_PLIST.read_bytes())
        self.assertEqual(info.get(info_key()), f"$({SETTING})")

    def test_only_the_app_release_configuration_declares_its_own_bundle_id(self):
        configurations = app_configurations()
        self.assertEqual(set(configurations), {"Debug", "Release"})
        self.assertEqual(setting(configurations["Release"], SETTING), "$(PRODUCT_BUNDLE_IDENTIFIER)")
        self.assertIsNone(setting(configurations["Debug"], SETTING))
        self.assertNotEqual(setting(configurations["Debug"], "PRODUCT_BUNDLE_IDENTIFIER"),
                            setting(configurations["Release"], "PRODUCT_BUNDLE_IDENTIFIER"))
        self.assertEqual(PROJECT.read_text().count(f"{SETTING} ="), 1)

    def test_a_local_build_declares_no_release(self):
        self.assertRegex(LOCAL_XCCONFIG.read_text(), rf"(?m)^{SETTING} =\s*$")

    def test_the_release_script_checks_the_built_app_declares_itself(self):
        script = RELEASE_SCRIPT.read_text()
        self.assertRegex(script, rf'\[\[ \$\(plist {info_key()}\) == "\$BUNDLE_ID" \]\]')


if __name__ == "__main__":
    unittest.main()
