"""The menu bar item: a single-colour waveform at rest, colours only while working, the app's name first.

DictateStatusIconTests checks the drawn pictures on a Mac. This reads the source, so a
pull request that breaks one of the rules fails without a Mac. Design: docs/menu-bar-symbol.md.
"""

from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "VoiceInk/App/MenuBar/DictateStatusIcon.swift").read_text()
APP = (ROOT / "VoiceInk/App/VoiceInk.swift").read_text()
ENGINE_STATES = (ROOT / "VoiceInk/Core/Recording/RecordingState.swift").read_text()


def body(declaration):
    """The text between the braces of the one declaration that starts with these words."""
    if SOURCE.count(declaration) != 1:
        raise AssertionError(f"expected one declaration: {declaration}")
    start = SOURCE.index("{", SOURCE.index(declaration))
    depth = 0
    for position in range(start, len(SOURCE)):
        depth += {"{": 1, "}": -1}.get(SOURCE[position], 0)
        if depth == 0:
            return SOURCE[start + 1:position].strip()
    raise AssertionError(f"unclosed declaration: {declaration}")


class MenuBarSymbolTests(unittest.TestCase):
    def test_the_resting_symbol_is_a_template_waveform_without_logo_or_edge(self):
        self.assertIn('static let restingSymbol = "waveform"', SOURCE)
        resting = body("func makeRestingImage()")
        self.assertIn("NSImage(systemSymbolName: restingSymbol", resting)
        self.assertEqual(re.findall(r"isTemplate = (\w+)", resting), ["true"])
        self.assertNotRegex(resting, r"[gG]lyph|outline|neutral|setFill|setStroke")

    def test_only_rest_takes_the_menu_bar_colour(self):
        self.assertEqual(body("var usesMenuBarColor: Bool"), "self == .idle")
        self.assertEqual(body("func renderingMode(for appearance"),
                         "appearance.usesMenuBarColor ? .template : .original")
        working = body("func makeImage(")
        self.assertTrue(working.startswith("if appearance.usesMenuBarColor { return makeRestingImage() }"))
        self.assertEqual(re.findall(r"isTemplate = (\w+)", working), ["false"])
        self.assertIn("let ink = appearance == .recording ? recording : neutral", working)

    def test_every_engine_state_has_its_picture_and_text(self):
        states = set(re.findall(r"^\s*case (\w+)$", ENGINE_STATES, re.M))
        shown = {state: appearance
                 for names, appearance in re.findall(r"case ([.\w, ]+): self = \.(\w+)", body("init(recordingState:"))
                 for state in re.findall(r"\.(\w+)", names)}
        self.assertEqual(shown, {"idle": "idle", "starting": "starting", "recording": "recording",
                                 "transcribing": "processing", "enhancing": "processing", "busy": "processing"})
        self.assertEqual(set(shown), states)
        texts = dict(re.findall(r'case \.(\w+): return String\(localized: "([^"]+)"\)', body("var stateText: String")))
        self.assertEqual(texts, {"idle": "Ready", "starting": "Starting microphone",
                                 "recording": "Recording", "processing": "Processing dictation"})

    def test_tooltip_and_voiceover_start_with_the_app_name(self):
        self.assertIn('static let appName = "ForIT Dictate"', SOURCE)
        self.assertEqual(body("var statusText: String"), r'"\(Self.appName): \(stateText)"')
        label = body("struct DictateStatusLabel: View")
        self.assertIn("let text = appearance.statusText", label)
        self.assertIn(".renderingMode(DictateStatusIcon.renderingMode(for: appearance))", label)
        self.assertIn(".accessibilityLabel(text)", label)
        self.assertIn(".help(text)", label)
        self.assertIn("DictateStatusIcon.name(text, in:", label)
        self.assertNotIn(".accessibilityValue(", label)
        self.assertIn("DictateStatusLabel(appearance: DictateStatusAppearance(recordingState: engine.recordingState))", APP)


if __name__ == "__main__":
    unittest.main()
