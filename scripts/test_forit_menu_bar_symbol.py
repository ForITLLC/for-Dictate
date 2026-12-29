"""The menu bar item: a single-colour waveform without the ForIT logo in every state, the app's name first.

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
    def test_every_state_draws_the_waveform_and_no_logo(self):
        self.assertIn('static let symbolName = "waveform"', SOURCE)
        # One place makes images, and the system symbol is the only picture it draws.
        self.assertEqual(re.findall(r"NSImage\((\w+):", SOURCE), ["systemSymbolName", "size"])
        self.assertIn("NSImage(systemSymbolName: symbolName", body("func makeImage("))
        self.assertEqual(re.findall(r"(\w+)\.draw\(", SOURCE), ["symbol"])
        self.assertEqual(re.findall(r"\bImage\((\w+): ([\w.]+)", SOURCE), [("nsImage", "DictateStatusIcon.image")])
        self.assertNotRegex(SOURCE, r"(?i)glyph|pdfData|base64|outline|keyline|\.white")
        self.assertFalse((ROOT / "VoiceInk/App/MenuBar/DictateGlyphAsset.swift").exists(),
                         "The logo glyph of the menu bar is gone from the app.")

    def test_every_working_state_has_its_own_mark_and_nothing_moves(self):
        marks = dict(re.findall(r"case \.(\w+):\n(.*?)(?=\n {12}(?:case|\}))", body("func makeImage("), re.S))
        self.assertEqual(set(marks), {"idle", "starting", "recording", "processing"})
        self.assertEqual(marks["idle"].strip(), "break")
        self.assertIn("ring.stroke()", marks["starting"])
        self.assertEqual(marks["recording"].count(".fill()"), 1)
        self.assertIn("for y in [6.3, 10.3, 14.3]", marks["processing"])
        self.assertNotRegex(SOURCE, r"symbolEffect|[aA]nimation|TimelineView|Timer")

    def test_only_a_recording_keeps_its_own_colour(self):
        self.assertEqual(body("var usesMenuBarColor: Bool"), "self != .recording")
        self.assertEqual(body("func renderingMode(for appearance"),
                         "appearance.usesMenuBarColor ? .template : .original")
        drawing = body("func makeImage(")
        self.assertEqual(re.findall(r"isTemplate = (.+)", drawing), ["appearance.usesMenuBarColor"])
        self.assertIn("let ink = appearance.usesMenuBarColor ? NSColor.black : color(recordingRGB)", drawing)

    def test_the_recording_red_is_readable_on_light_and_dark(self):
        def luminance(rgb):
            parts = [int(rgb[i:i + 2], 16) / 255 for i in (0, 2, 4)]
            red, green, blue = [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in parts]
            return 0.2126 * red + 0.7152 * green + 0.0722 * blue

        red = re.search(r"recordingRGB: UInt32 = 0x([0-9A-F]{6})", SOURCE).group(1)
        self.assertGreater(int(red[:2], 16), 3 * max(int(red[2:4], 16), int(red[4:], 16)))
        for bar in ("FFFFFF", "ECECEC", "E0E0E0", "2A2A2A", "1E1E1E", "000000"):
            with self.subTest(menu_bar=bar):
                low, high = sorted((luminance(red), luminance(bar)))
                self.assertGreaterEqual((high + 0.05) / (low + 0.05), 3)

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
