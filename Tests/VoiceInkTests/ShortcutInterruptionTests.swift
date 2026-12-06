import AppKit
import Carbon.HIToolbox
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
        let leftOptionHeld = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.option.rawValue | UInt(NX_DEVICELALTKEYMASK)
        )

        XCTAssertFalse(shortcut.shouldReleaseModifierEvent(keyCode: UInt16(kVK_Control), modifierFlags: [.control]))
        XCTAssertFalse(shortcut.shouldReleaseModifierEvent(keyCode: UInt16(kVK_Option), modifierFlags: leftOptionHeld))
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
}
