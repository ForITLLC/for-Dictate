import AppKit
import SwiftUI

/// What the menu bar item shows and says. Every state is a plain waveform, without the ForIT logo. While
/// Dictate works, a mark beside it tells the state; only an actual recording is red.
enum DictateStatusAppearance: String, CaseIterable {
    case idle, starting, recording, processing

    static let appName = "ForIT Dictate"

    init(recordingState: RecordingState) {
        switch recordingState {
        case .idle: self = .idle
        case .starting: self = .starting
        case .recording: self = .recording
        case .transcribing, .enhancing, .busy: self = .processing
        }
    }

    var stateText: String {
        switch self {
        case .idle: return String(localized: "Ready")
        case .starting: return String(localized: "Starting microphone")
        case .recording: return String(localized: "Recording")
        case .processing: return String(localized: "Processing dictation")
        }
    }

    /// The tooltip and the VoiceOver text: the app's name first, then what it is doing.
    var statusText: String { "\(Self.appName): \(stateText)" }

    /// Everything but a recording takes the menu bar's own colour, light or dark. The red must survive.
    var usesMenuBarColor: Bool { self != .recording }
}

@MainActor
enum DictateStatusIcon {
    /// Every state has the same size, so the items beside it do not move when a dictation starts.
    static let size = NSSize(width: 24, height: 18)
    /// A system symbol since macOS 11.
    static let symbolName = "waveform"
    static let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
    /// The waveform's place while a mark stands to the right of it. At rest it is in the middle.
    static let workingArea = NSRect(x: 0.5, y: 0, width: 17.5, height: 18)
    /// Contrast of at least 3:1 on a light and on a dark menu bar, without an edge around it.
    private static let recordingRGB: UInt32 = 0xE8352B
    private static let images: [DictateStatusAppearance: NSImage] =
        Dictionary(uniqueKeysWithValues: DictateStatusAppearance.allCases.map { ($0, makeImage($0)) })

    static func image(for appearance: DictateStatusAppearance) -> NSImage {
        // Every enum case is populated once; no file or audio work.
        images[appearance]!
    }

    /// SwiftUI draws a template image in the menu bar's colour only when the label asks for it as well.
    static func renderingMode(for appearance: DictateStatusAppearance) -> Image.TemplateRenderingMode {
        appearance.usesMenuBarColor ? .template : .original
    }

    /// SwiftUI's `help` does not reliably reach a menu bar item, so its AppKit button gets the text too.
    static func name(_ text: String, in views: [NSView]) {
        for view in views {
            if let button = view as? NSStatusBarButton {
                if button.toolTip != text { button.toolTip = text }
                button.setAccessibilityLabel(text)
            } else {
                name(text, in: view.subviews)
            }
        }
    }

    /// The middle of the area; smaller only when the symbol would not fit.
    static func place(_ symbol: NSSize, in area: NSRect) -> NSRect {
        let scale = min(1, area.width / symbol.width, area.height / symbol.height)
        let fitted = NSSize(width: symbol.width * scale, height: symbol.height * scale)
        return NSRect(x: area.midX - fitted.width / 2, y: area.midY - fitted.height / 2,
                      width: fitted.width, height: fitted.height)
    }

    private static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    private static func makeImage(_ appearance: DictateStatusAppearance) -> NSImage {
        // The menu bar replaces the black of a template image with its own colour.
        let ink = appearance.usesMenuBarColor ? NSColor.black : color(recordingRGB)
        let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)!
            .withSymbolConfiguration(symbolConfiguration.applying(.init(paletteColors: [ink])))!
        let image = NSImage(size: size, flipped: false) { canvas in
            symbol.draw(in: place(symbol.size, in: appearance == .idle ? canvas : workingArea))
            ink.set()
            switch appearance {
            case .idle:
                break
            case .starting:
                // An open ring means preparing, rather than already recording.
                let ring = NSBezierPath(ovalIn: NSRect(x: 19, y: 11, width: 4, height: 4))
                ring.lineWidth = 1.2
                ring.stroke()
            case .recording:
                NSBezierPath(ovalIn: NSRect(x: 19, y: 11, width: 4, height: 4)).fill()
            case .processing:
                for y in [6.3, 10.3, 14.3] {
                    NSBezierPath(ovalIn: NSRect(x: 19.8, y: y, width: 2.4, height: 2.4)).fill()
                }
            }
            return true
        }
        image.isTemplate = appearance.usesMenuBarColor
        image.accessibilityDescription = DictateStatusAppearance.appName
        return image
    }
}

struct DictateStatusLabel: View {
    let appearance: DictateStatusAppearance

    var body: some View {
        let text = appearance.statusText
        Image(nsImage: DictateStatusIcon.image(for: appearance))
            .renderingMode(DictateStatusIcon.renderingMode(for: appearance))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
            .accessibilityIdentifier("dictate.statusItem")
            .help(text)
            .task(id: text) {
                // The item can reach the menu bar shortly after its label appears.
                for wait in [0, 300, 1000] {
                    try? await Task.sleep(for: .milliseconds(wait))
                    if Task.isCancelled { return }
                    DictateStatusIcon.name(text, in: NSApplication.shared.windows.compactMap(\.contentView))
                }
            }
    }
}
