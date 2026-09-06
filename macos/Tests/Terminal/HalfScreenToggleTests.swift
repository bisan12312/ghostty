import AppKit
import Testing
@testable import Ghostty

struct HalfScreenToggleTests {
    @Test func leftHalfUsesTheUsableScreenFrame() {
        let usable = NSRect(x: 0, y: 40, width: 1710, height: 1033)
        let current = NSRect(x: 10, y: 100, width: 700, height: 700)
        #expect(HalfScreenGeometry.frame(for: current, in: usable)
            == NSRect(x: 0, y: 40, width: 855, height: 1033))
    }

    @Test func rightHalfRespectsAnExternalScreensOriginAndOddWidth() {
        let usable = NSRect(x: -1921, y: 50, width: 1921, height: 1000)
        let current = NSRect(x: -800, y: 100, width: 700, height: 800)
        #expect(HalfScreenGeometry.frame(for: current, in: usable)
            == NSRect(x: -960, y: 50, width: 960, height: 1000))
    }

    @Test func aWindowCoveringTheDisplayChoosesTheLeftHalf() {
        let usable = NSRect(x: 0, y: 0, width: 1710, height: 1033)
        #expect(HalfScreenGeometry.frame(for: usable, in: usable)
            == NSRect(x: 0, y: 0, width: 855, height: 1033))
    }
}
