# Dictate menu bar symbol

Each ForIT Mac app shows a simple single-colour symbol for what it does, with the
app's name in the tooltip (item 11885). Dictate's symbol is a waveform. Ben does not
want the ForIT logo there in any state.

| State | Engine state | Picture | Tooltip and VoiceOver |
| --- | --- | --- | --- |
| Rest | idle | The waveform alone | ForIT Dictate: Ready |
| Starting | starting | The waveform and an open ring | ForIT Dictate: Starting microphone |
| Recording | recording | The waveform and a filled dot, all in red | ForIT Dictate: Recording |
| Processing | transcribing, enhancing, busy | The waveform and three dots | ForIT Dictate: Processing dictation |

The waveform is the system symbol `waveform`. Rest, starting and processing are template
images: macOS colours them for a light or dark menu bar. The recording red is `#E8352B`,
which has a contrast of at least 3:1 on light (`#E0E0E0` and lighter) and dark (`#2A2A2A`
and darker) menu bars without an edge. The marks differ in shape, so the states can be
told apart without seeing colour. Nothing moves in any state, so "reduce motion" needs
no separate picture.

Every picture is 24x18 pt, so the items beside it do not move when a dictation starts.
The engine state is the only input. Drawing the picture starts no recording, network
request or timer. The code is `VoiceInk/App/MenuBar/DictateStatusIcon.swift`.

Two details keep this working:

- The label asks SwiftUI for original rendering while recording and for template
  rendering in the other states. With original rendering, those would be black on a dark
  menu bar. With template rendering, a recording would lose its red.
- SwiftUI's `help` does not reliably reach a menu bar item, so the text is also set on
  the item's AppKit button.

`DictateStatusIconTests` checks the pictures and texts on a Mac and writes specimens on
light, dark and selected backgrounds. They are not screenshots of a real menu bar.
`scripts/test_forit_menu_bar_symbol.py` checks the same rules in the source on every
pull request. Acceptance needs the signed installed app and a capture of its menu bar.
