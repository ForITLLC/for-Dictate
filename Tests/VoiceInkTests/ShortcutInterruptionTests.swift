import AppKit
import Carbon.HIToolbox
import CoreGraphics
import IOKit.hidsystem
import XCTest
@testable import VoiceInk

final class ShortcutInterruptionTests: XCTestCase {
    func testHeldKeyRepeatDoesNotInterruptRightOptionButFreshKeyDoes() {
        let shortcut = Shortcut.modifierOnly(keyCode: UInt16(kVK_RightOption), modifierFlags: [.option])
        let key = UInt16(kVK_Space)
        XCTAssertFalse(shortcut.isInterruptedByAdditionalKeyDown(keyCode: key, isAutoRepeat: true))
        XCTAssertTrue(shortcut.isInterruptedByAdditionalKeyDown(keyCode: key, isAutoRepeat: false))
    }

    func testRightOptionHoldWaitsForItsOwnReleaseEvent() {
        let rightOption = UInt16(kVK_RightOption)
        let shortcut = Shortcut.modifierOnly(keyCode: rightOption, modifierFlags: [.option])
        let rightOptionHeld = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.option.rawValue | UInt(NX_DEVICERALTKEYMASK)
        )
        let leftOptionHeld = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.option.rawValue | UInt(NX_DEVICELALTKEYMASK)
        )

        XCTAssertFalse(shortcut.shouldReleaseModifierEvent(keyCode: UInt16(kVK_Command), modifierFlags: [.command]))
        XCTAssertFalse(shortcut.shouldReleaseModifierEvent(keyCode: UInt16(kVK_Option), modifierFlags: leftOptionHeld))
        XCTAssertFalse(shortcut.shouldReleaseModifierEvent(keyCode: rightOption, modifierFlags: rightOptionHeld))
        XCTAssertTrue(shortcut.shouldReleaseModifierEvent(keyCode: rightOption, modifierFlags: leftOptionHeld))
        XCTAssertTrue(shortcut.shouldReleaseModifierEvent(keyCode: rightOption, modifierFlags: []))
    }

    func testGenericModifierChordReleasesWhenARequiredModifierIsLifted() {
        let shortcut = Shortcut.modifierOnly(keyCode: nil, modifierFlags: [.option, .control])

        XCTAssertFalse(shortcut.shouldReleaseModifierEvent(
            keyCode: UInt16(kVK_Shift), modifierFlags: [.option, .control, .shift]
        ))
        XCTAssertTrue(shortcut.shouldReleaseModifierEvent(keyCode: UInt16(kVK_Control), modifierFlags: [.option]))
    }

    func testPasteEventMarkDoesNotMatchAnUntaggedKeyDown() throws {
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        let keyCode = UInt16(kVK_ANSI_V)
        let pasteEvent = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true))
        let untaggedEvent = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true))
        DictatePasteKeyEvent.mark(pasteEvent)

        XCTAssertTrue(DictatePasteKeyEvent.isMarked(pasteEvent))
        XCTAssertFalse(DictatePasteKeyEvent.isMarked(untaggedEvent))
    }
}
