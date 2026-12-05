import Carbon.HIToolbox
import XCTest
@testable import VoiceInk

final class ShortcutInterruptionTests: XCTestCase {
    func testHeldKeyRepeatDoesNotInterruptRightOptionButFreshKeyDoes() {
        let shortcut = Shortcut.modifierOnly(keyCode: UInt16(kVK_RightOption), modifierFlags: [.option])
        let key = UInt16(kVK_Space)
        XCTAssertFalse(shortcut.isInterruptedByAdditionalKeyDown(keyCode: key, isAutoRepeat: true))
        XCTAssertTrue(shortcut.isInterruptedByAdditionalKeyDown(keyCode: key, isAutoRepeat: false))
    }
}
