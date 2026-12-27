# Dictate menu bar symbol

Each ForIT Mac app shows a simple single-colour symbol for what it does, with the
app's name in the tooltip (item 11885). Dictate's symbol is a waveform.

| State | Engine state | Picture | Tooltip and VoiceOver |
| --- | --- | --- | --- |
| Rest | idle | System symbol `waveform`, a template image: macOS colours it for a light or dark menu bar. No logo, no edge. | ForIT Dictate: Ready |
| Starting | starting | ForIT mark above a waveform, white with a navy edge, and an open teal ring | ForIT Dictate: Starting microphone |
| Recording | recording | The same glyph in red, and a red dot | ForIT Dictate: Recording |
| Processing | transcribing, enhancing, busy | The same glyph in white, and three teal dots | ForIT Dictate: Processing dictation |

Every picture is 24x18 pt, so the items beside it do not move when a dictation starts.
The engine state is the only input. Drawing the picture starts no recording, network
request or timer. The code is `VoiceInk/App/MenuBar/DictateStatusIcon.swift`.

Two details keep this working:

- The label asks SwiftUI for template rendering at rest and original rendering in the
  other states. With original rendering, the resting waveform would be black on a dark
  menu bar. With template rendering, a recording would lose its red.
- SwiftUI's `help` does not reliably reach a menu bar item, so the text is also set on
  the item's AppKit button.

`DictateStatusIconTests` checks the pictures and texts on a Mac and writes specimens on
light, dark and selected backgrounds. They are not screenshots of a real menu bar.
`scripts/test_forit_menu_bar_symbol.py` checks the same rules in the source on every
pull request. Acceptance needs the signed installed app and a capture of its menu bar.
