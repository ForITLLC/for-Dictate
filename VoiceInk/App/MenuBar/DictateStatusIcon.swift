import AppKit
import SwiftUI

/// What the menu bar item shows and says. At rest it is a plain waveform in the menu bar's own colour.
/// While Dictate works it is the app icon's glyph with a mark for the state; red only during actual recording.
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

    /// The resting symbol takes the menu bar's own colour. The other images carry colours that must survive.
    var usesMenuBarColor: Bool { self == .idle }
}

@MainActor
enum DictateStatusIcon {
    /// Every state has the same size, so the items beside it do not move when a dictation starts.
    static let size = NSSize(width: 24, height: 18)
    /// A system symbol since macOS 11.
    static let restingSymbol = "waveform"
    private static let glyph = NSImage(data: DictateGlyphAsset.pdfData)!
    private static let neutral = color(DictateGlyphAsset.accentRGB)
    private static let recording = color(DictateGlyphAsset.recordingRGB)
    private static let outline = color(DictateGlyphAsset.inkRGB)
    private static let glyphSize = NSSize(width: 17.6, height: 16.6)
    private static let keylineGlyph = tintedGlyph(outline)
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

    private static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    /// Tint the exact shared alpha, never redraw or substitute the ForIT logo.
    private static func tintedGlyph(_ color: NSColor) -> NSImage {
        NSImage(size: glyphSize, flipped: false) { rect in
            glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    private static func makeRestingImage() -> NSImage {
        let symbol = NSImage(systemSymbolName: restingSymbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular))!
        let image = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: NSRect(x: (rect.width - symbol.size.width) / 2,
                                   y: (rect.height - symbol.size.height) / 2,
                                   width: symbol.size.width, height: symbol.size.height))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = DictateStatusAppearance.appName
        return image
    }

    private static func makeImage(_ appearance: DictateStatusAppearance) -> NSImage {
        if appearance.usesMenuBarColor { return makeRestingImage() }
        let ink = appearance == .recording ? recording : neutral
        let foreground = tintedGlyph(ink)
        let image = NSImage(size: size, flipped: false) { _ in
            let target = NSRect(origin: NSPoint(x: 0.7, y: 0.7), size: glyphSize)
            for direction in 0..<8 {
                let angle = Double(direction) * .pi / 4
                keylineGlyph.draw(in: target.offsetBy(dx: CGFloat(cos(angle)) * 0.35,
                                                      dy: CGFloat(sin(angle)) * 0.35))
            }
            foreground.draw(in: target)
            switch appearance {
            case .idle:
                break
            case .starting:
                // An open ring means preparing, rather than already recording.
                let ring = NSBezierPath(ovalIn: NSRect(x: 19, y: 11, width: 4, height: 4))
                outline.setStroke()
                ring.lineWidth = 1.5
                ring.stroke()
                NSColor.systemTeal.setStroke()
                ring.lineWidth = 0.6
                ring.stroke()
            case .recording:
                outline.setFill()
                NSBezierPath(ovalIn: NSRect(x: 18, y: 10, width: 5, height: 5)).fill()
                recording.setFill()
                NSBezierPath(ovalIn: NSRect(x: 19, y: 11, width: 3, height: 3)).fill()
            case .processing:
                for y in [6.0, 10.0, 14.0] {
                    outline.setFill()
                    NSBezierPath(ovalIn: NSRect(x: 20, y: y, width: 3, height: 3)).fill()
                    NSColor.systemTeal.setFill()
                    NSBezierPath(ovalIn: NSRect(x: 20.75, y: y + 0.75, width: 1.5, height: 1.5)).fill()
                }
            }
            return true
        }
        image.isTemplate = false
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
