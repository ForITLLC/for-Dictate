import AppKit
import SwiftUI
import XCTest
@testable import VoiceInk

@MainActor
final class DictateStatusIconTests: XCTestCase {
    func testEngineStatesMapToTruthfulStatus() {
        XCTAssertEqual(DictateStatusAppearance(recordingState: .idle), .idle)
        XCTAssertEqual(DictateStatusAppearance(recordingState: .starting), .starting)
        XCTAssertEqual(DictateStatusAppearance(recordingState: .recording), .recording)
        for state in [RecordingState.transcribing, .enhancing, .busy] {
            XCTAssertEqual(DictateStatusAppearance(recordingState: state), .processing)
        }
    }

    func testTheRestingSymbolIsASingleColourTemplateWaveform() throws {
        XCTAssertEqual(DictateStatusIcon.symbolName, "waveform")
        XCTAssertNotNil(NSImage(systemSymbolName: DictateStatusIcon.symbolName, accessibilityDescription: nil),
                        "The oldest supported macOS must have the symbol.")
        try assertMenuBarColoursIt(.idle)
    }

    func testStartingAndProcessingAlsoTakeTheMenuBarColour() throws {
        try assertMenuBarColoursIt(.starting)
        try assertMenuBarColoursIt(.processing)
    }

    func testRecordingIsRedAllOver() throws {
        let image = DictateStatusIcon.image(for: .recording)
        XCTAssertFalse(image.isTemplate, "Template tint would erase the recording colour.")
        XCTAssertEqual(DictateStatusIcon.renderingMode(for: .recording), .original)
        try assertEveryInkedPixel(of: image, "Red only: no white logo and no dark edge.") {
            $0.redComponent > 0.7 && $0.greenComponent < 0.4 && $0.blueComponent < 0.4
        }
    }

    /// Fails when a logo, or anything else beside the waveform, is drawn in any state.
    func testEveryStateIsTheWaveformAndNothingElseBesideItsMark() throws {
        let symbol = try XCTUnwrap(NSImage(systemSymbolName: DictateStatusIcon.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(DictateStatusIcon.symbolConfiguration))
        var marks: [DictateStatusAppearance: [Bool]] = [:]
        for appearance in DictateStatusAppearance.allCases {
            let area = appearance == .idle ? NSRect(origin: .zero, size: DictateStatusIcon.size) : DictateStatusIcon.workingArea
            let waveform = NSImage(size: DictateStatusIcon.size, flipped: false) { _ in
                symbol.draw(in: DictateStatusIcon.place(symbol.size, in: area))
                return true
            }
            let expected = try rasterize(waveform, scale: 2)
            let drawn = try rasterize(DictateStatusIcon.image(for: appearance), scale: 2)
            var different = 0
            var mark: [Bool] = []
            for y in 0..<drawn.pixelsHigh {
                for x in 0..<drawn.pixelsWide {
                    let alpha = drawn.colorAt(x: x, y: y)?.alphaComponent ?? 0
                    if x < Int(area.maxX * 2) {
                        if abs(alpha - (expected.colorAt(x: x, y: y)?.alphaComponent ?? 0)) > 0.1 { different += 1 }
                    } else {
                        mark.append(alpha > 0.5)
                    }
                }
            }
            XCTAssertEqual(different, 0, "\(appearance.rawValue) draws something besides the waveform.")
            marks[appearance] = mark
            if appearance != .idle { XCTAssertTrue(mark.contains(true), "\(appearance.rawValue) has no mark.") }
        }
        // By shape, so the states can be told apart without seeing colour.
        XCTAssertEqual(Set(marks.values).count, 4)
    }

    func testTooltipAndVoiceOverStartWithTheAppName() {
        XCTAssertEqual(DictateStatusAppearance.idle.statusText, "ForIT Dictate: Ready")
        XCTAssertEqual(DictateStatusAppearance.starting.statusText, "ForIT Dictate: Starting microphone")
        XCTAssertEqual(DictateStatusAppearance.recording.statusText, "ForIT Dictate: Recording")
        XCTAssertEqual(DictateStatusAppearance.processing.statusText, "ForIT Dictate: Processing dictation")
    }

    func testTheMenuBarButtonGetsTheTooltipAndTheSpokenName() {
        // A button in a plain view: no status item, window or running app.
        let content = NSView()
        let holder = NSView()
        let button = NSStatusBarButton()
        let other = NSButton()
        holder.addSubview(button)
        content.addSubview(holder)
        content.addSubview(other)
        for appearance in DictateStatusAppearance.allCases {
            DictateStatusIcon.name(appearance.statusText, in: [content])
            XCTAssertEqual(button.toolTip, appearance.statusText)
            XCTAssertEqual(button.accessibilityLabel(), appearance.statusText)
        }
        XCTAssertNil(other.toolTip, "Only the menu bar item is named.")
    }

    private func assertMenuBarColoursIt(_ appearance: DictateStatusAppearance) throws {
        let image = DictateStatusIcon.image(for: appearance)
        XCTAssertTrue(image.isTemplate, "The menu bar colours a template image for light and dark.")
        XCTAssertEqual(DictateStatusIcon.renderingMode(for: appearance), .template,
                       "SwiftUI would otherwise draw the template black on a dark menu bar.")
        try assertEveryInkedPixel(of: image, "One colour only: no logo colours and no edge.") {
            max($0.redComponent, $0.greenComponent, $0.blueComponent) < 0.1
        }
    }

    private func assertEveryInkedPixel(of image: NSImage, _ message: String, _ matches: (NSColor) -> Bool) throws {
        XCTAssertEqual(image.size, NSSize(width: 24, height: 18))
        XCTAssertEqual(image.accessibilityDescription, "ForIT Dictate")
        for scale in [1, 2] {
            let pixels = try rasterize(image, scale: scale)
            var inked = 0
            for y in 0..<pixels.pixelsHigh {
                for x in 0..<pixels.pixelsWide {
                    guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.5 else { continue }
                    inked += 1
                    XCTAssertTrue(matches(color), message)
                }
            }
            XCTAssertGreaterThan(inked, 8, "A valid image container must not hide a blank symbol.")
        }
    }

    private func rasterize(_ image: NSImage, scale: Int) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * scale,
            pixelsHigh: Int(image.size.height) * scale, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = image.size
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: image.size).fill(using: .copy)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        return bitmap
    }

    func testRecordingAndProgressHaveDistinctImageShapes() throws {
        let data = try DictateStatusAppearance.allCases.map {
            try XCTUnwrap(DictateStatusIcon.image(for: $0).tiffRepresentation)
        }
        XCTAssertEqual(Set(data).count, 4, "Recording, preparing and processing must not look idle.")
    }

    /// The menu bar draws a template image in its own colour; the coloured images stay as they are.
    private func asMenuBarDraws(_ image: NSImage, ink: NSColor) -> NSImage {
        guard image.isTemplate else { return image }
        return NSImage(size: image.size, flipped: false) { rect in
            // A layer of its own, so that the ink colours the symbol and not the background.
            let context = NSGraphicsContext.current?.cgContext
            context?.beginTransparencyLayer(auxiliaryInfo: nil)
            image.draw(in: rect)
            ink.setFill()
            rect.fill(using: .sourceAtop)
            context?.endTransparencyLayer()
            return true
        }
    }

    func testRenderNativeLightAndDarkSpecimens() throws {
        // Real AppKit rendering of the same production images. No app/window,
        // audio, clipboard or device capture. This is explicitly a specimen.
        let environment = ProcessInfo.processInfo.environment
        guard let output = environment["FORIT_STATUS_ICON_EVIDENCE"],
              let iconPath = environment["FORIT_STATUS_ICON_APPICON"] else {
            throw XCTSkip("Specimen export uses the maintained native harness; state/template checks run in ordinary Xcode tests.")
        }
        let dock = try XCTUnwrap(NSImage(contentsOfFile: iconPath))
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for variant in ["light", "dark", "selected"] {
            let dark = variant == "dark"
            let nativeAppearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
            let sheet = NSImage(size: NSSize(width: 680, height: 220), flipped: false) { rect in
                nativeAppearance.performAsCurrentDrawingAppearance {
                    (variant == "selected" ? NSColor.selectedContentBackgroundColor : dark ? .black : .white).setFill()
                    rect.fill()
                    let ink = dark || variant == "selected" ? NSColor.white : .black
                    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: ink]
                    ("ForIT Dictate - native colour specimens (not Ben's desktop)" as NSString)
                        .draw(at: NSPoint(x: 20, y: 192), withAttributes: attributes)
                    for (index, appearance) in DictateStatusAppearance.allCases.enumerated() {
                        let x = CGFloat(20 + index * 125)
                        let target = NSRect(x: x, y: 145, width: 24, height: 18)
                        let image = self.asMenuBarDraws(DictateStatusIcon.image(for: appearance), ink: ink)
                        image.draw(in: target)
                        (appearance.rawValue as NSString).draw(at: NSPoint(x: x, y: 120), withAttributes: attributes)
                        // 2x pixels supplement the actual 24x18 point image.
                        image.draw(in: NSRect(x: x, y: 48, width: 48, height: 36))
                    }
                    dock.draw(in: NSRect(x: 550, y: 90, width: 80, height: 80))
                    ("Shared app icon" as NSString).draw(at: NSPoint(x: 535, y: 67), withAttributes: attributes)
                    ("Top: 24x18 pt at 1x. Bottom: 2x pixels. Engine-state fixtures; no recording started." as NSString)
                        .draw(at: NSPoint(x: 20, y: 15), withAttributes: attributes)
                }
                return true
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(sheet.tiffRepresentation)))
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("status-\(variant).png"), options: .atomic)
        }
        print("FORIT_STATUS_ICON_SPECIMENS: status-light.png,status-dark.png,status-selected.png; colour24x18pt; synthetic states; no live desktop capture")
    }
}
