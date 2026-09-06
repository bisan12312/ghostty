import AppKit
import Testing
@testable import Ghostty

struct HalfScreenToggleTests {
    private func width(_ view: MockView, in tree: SplitTree<MockView>) throws -> Double {
        let root = try #require(tree.root)
        let node = try #require(root.node(view: view))
        let slot = try #require(root.spatial(within: CGSize(width: 1, height: 1))
            .slots.first { $0.node == node })
        return Double(slot.bounds.width)
    }

    @Test func middlePaneGetsHalfAndOtherPanesRemainVisible() throws {
        let (pair, left, middle) = try SplitTreeTests.makeHorizontalSplit()
        let right = MockView()
        let tree = try pair.inserting(view: right, at: middle, direction: .right).equalized()
        var toggle = HalfPaneToggle<MockView>()
        let enlarged = toggle.toggle(tree, focusing: middle)
        #expect(abs(try width(middle, in: enlarged) - 0.5) < 0.000_001)
        #expect(abs(try width(left, in: enlarged) - 0.25) < 0.000_001)
        #expect(abs(try width(right, in: enlarged) - 0.25) < 0.000_001)
        #expect(enlarged.zoomed == nil)
        #expect(enlarged.map(\.id) == tree.map(\.id))
        #expect(toggle.toggle(enlarged, focusing: middle).root == tree.root)
    }

    @Test func stackedPanesCanBecomeHalfWidthAndRestoreTheirStack() throws {
        let top = MockView()
        let bottom = MockView()
        let tree = try SplitTree(view: top).inserting(view: bottom, at: top, direction: .down)
        var toggle = HalfPaneToggle<MockView>()
        let enlarged = toggle.toggle(tree, focusing: bottom)
        #expect(try width(bottom, in: enlarged) == 0.5)
        #expect(Set(enlarged.map(\.id)) == Set(tree.map(\.id)))
        #expect(toggle.toggle(enlarged, focusing: bottom).root == tree.root)
    }

    @Test func changingFocusEnlargesTheNewPaneThenRestoresTheOriginalLayout() throws {
        let (pair, left, middle) = try SplitTreeTests.makeHorizontalSplit()
        let right = MockView()
        let tree = try pair.inserting(view: right, at: middle, direction: .right)
        var toggle = HalfPaneToggle<MockView>()
        let first = toggle.toggle(tree, focusing: middle)
        let second = toggle.toggle(first, focusing: right)
        #expect(abs(try width(right, in: second) - 0.5) < 0.000_001)
        #expect(toggle.toggle(second, focusing: right).root == tree.root)
        #expect(second.contains(.leaf(view: left)))
    }

    @Test func closingAPaneWhileEnlargedNeverResurrectsIt() throws {
        let (pair, left, middle) = try SplitTreeTests.makeHorizontalSplit()
        let right = MockView()
        let tree = try pair.inserting(view: right, at: middle, direction: .right)
        var toggle = HalfPaneToggle<MockView>()
        let enlarged = toggle.toggle(tree, focusing: middle)
        let closed = enlarged.removing(.leaf(view: left))
        let result = toggle.toggle(closed, focusing: middle)
        #expect(!result.contains(.leaf(view: left)))
        #expect(Set(result.map(\.id)) == Set(closed.map(\.id)))
    }

    @Test func singlePaneDoesNotChangeTheWindowOrCreateAnotherTerminal() {
        let view = MockView()
        let tree = SplitTree(view: view)
        var toggle = HalfPaneToggle<MockView>()
        #expect(toggle.toggle(tree, focusing: view).root == tree.root)
    }
}
