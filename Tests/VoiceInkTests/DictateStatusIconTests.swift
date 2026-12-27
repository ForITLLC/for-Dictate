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
        XCTAssertEqual(DictateStatusIcon.restingSymbol, "waveform")
        XCTAssertNotNil(NSImage(systemSymbolName: DictateStatusIcon.restingSymbol, accessibilityDescription: nil),
                        "The oldest supported macOS must have the symbol.")
        let image = DictateStatusIcon.image(for: .idle)
        XCTAssertTrue(image.isTemplate, "The menu bar colours a template image for light and dark.")
        XCTAssertEqual(DictateStatusIcon.renderingMode(for: .idle), .template,
                       "SwiftUI would otherwise draw the template black on a dark menu bar.")
        XCTAssertEqual(image.size, DictateStatusIcon.size)
        XCTAssertEqual(image.accessibilityDescription, "ForIT Dictate")
        for scale in [1, 2] {
            let pixels = try rasterize(image, scale: scale)
            var inked = 0
            for y in 0..<pixels.pixelsHigh {
                for x in 0..<pixels.pixelsWide {
                    guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.5 else { continue }
                    inked += 1
                    XCTAssertLessThan(max(color.redComponent, color.greenComponent, color.blueComponent), 0.1,
                                      "One colour only: no logo colours and no edge.")
                    XCTAssertTrue((1..<pixels.pixelsWide - 1).contains(x) && (1..<pixels.pixelsHigh - 1).contains(y),
                                  "The waveform must not be cut off.")
                }
            }
            XCTAssertGreaterThan(inked, 8, "A valid image container must not hide a blank symbol.")
        }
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

    func testEveryWorkingStateIsColoredSizedAndAccessible() throws {
        for appearance in DictateStatusAppearance.allCases where appearance != .idle {
            let image = DictateStatusIcon.image(for: appearance)
            XCTAssertFalse(image.isTemplate, "Template tint would erase the recording colour.")
            XCTAssertEqual(DictateStatusIcon.renderingMode(for: appearance), .original)
            XCTAssertEqual(image.size, NSSize(width: 24, height: 18))
            XCTAssertEqual(image.accessibilityDescription, "ForIT Dictate")
            for scale in [1, 2] {
                let pixels = try rasterize(image, scale: scale)
                var visiblePixels = 0
                var redPixels = 0
                var neutralPixels = 0
                var palette: [String: Int] = [:]
                for y in 0..<pixels.pixelsHigh {
                    for x in 0..<pixels.pixelsWide {
                        if (pixels.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0 {
                            visiblePixels += 1
                        }
                        if let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                           color.alphaComponent > 0.9 {
                            let rgb = String(format: "%02X%02X%02X", Int((color.redComponent * 255).rounded()),
                                             Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded()))
                            palette[rgb, default: 0] += 1
                            // Measure red chroma after coverage/keyline blending,
                            // excluding the separate recording-state dot.
                            if x < 18 * scale, color.redComponent > 0.45,
                               color.greenComponent < color.redComponent * 0.7,
                               color.blueComponent < color.redComponent * 0.7 {
                                redPixels += 1
                            }
                            // Thin neutral strokes blend with the navy keyline at
                            // 1x. Check a bright achromatic result, not opaque pure
                            // white that a subpixel-sized stroke cannot guarantee.
                            let components = [color.redComponent, color.greenComponent, color.blueComponent]
                            if components.min()! > 0.5, components.max()! - components.min()! < 0.1 {
                                neutralPixels += 1
                            }
                        }
                    }
                }
                XCTAssertGreaterThan(visiblePixels, 0, "A valid image container must not hide a blank glyph.")
                if (appearance != .recording && neutralPixels <= 8)
                    || (appearance == .recording && redPixels <= 8) {
                    let common = palette.sorted { $0.value > $1.value }.prefix(8)
                    print("FORIT_ICON_NEUTRAL_DIAGNOSTIC \(appearance.rawValue)@\(scale)x: \(common)")
                    let png = try XCTUnwrap(pixels.representation(using: .png, properties: [:]))
                    print("FORIT_ICON_FAILED_PNG \(appearance.rawValue)@\(scale)x: \(png.base64EncodedString())")
                }
                if appearance == .recording {
                    XCTAssertGreaterThan(redPixels, 8, "Recording must turn the main glyph red, excluding its separate dot.")
                } else {
                    XCTAssertEqual(redPixels, 0, "Preparing and processing must not claim live recording.")
                    XCTAssertGreaterThan(neutralPixels, 8, "The ForIT mark and waveform stay neutral.")
                }
            }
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
            image.draw(in: rect)
            ink.setFill()
            rect.fill(using: .sourceAtop)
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
                        let image = asMenuBarDraws(DictateStatusIcon.image(for: appearance), ink: ink)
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
