import AppKit

extension BaseTerminalController {
    /// Give the focused terminal half the tab's width, then restore its split
    /// layout on the next press. Window size and macOS fullscreen never change.
    func toggleHalfScreen() {
        guard let focusedSurface else { return }
        surfaceTree = halfPaneToggle.toggle(surfaceTree, focusing: focusedSurface)
        Ghostty.moveFocus(to: focusedSurface)
    }
}

/// Remembers the immutable layout, not terminal contents or processes. A pane
/// added/closed while enlarged invalidates the old layout so restoring cannot
/// discard a new pane or resurrect a closed one.
struct HalfPaneToggle<ViewType: NSView & Codable & Identifiable> {
    private var original: SplitTree<ViewType>?
    private var focusedID: ViewType.ID?

    mutating func toggle(_ tree: SplitTree<ViewType>, focusing view: ViewType) -> SplitTree<ViewType> {
        let samePanes = original.map { Set($0.map(\.id)) == Set(tree.map(\.id)) } == true
        if let original, samePanes, focusedID == view.id {
            self.original = nil
            focusedID = nil
            return original
        }

        let base = samePanes ? original! : tree
        guard base.isSplit, let root = base.root, let target = root.node(view: view),
              let slot = root.spatial(within: CGSize(width: 1, height: 1))
                .slots.first(where: { $0.node == target }) else {
            original = nil
            focusedID = nil
            return tree
        }

        original = base
        focusedID = view.id
        let width = Double(slot.bounds.width)
        if width >= 1 {
            // A top/bottom-only layout has no horizontal divider to move.
            // Put the chosen pane beside the remaining tree, preserving all
            // its views and their relative layout until the toggle is undone.
            guard let remaining = root.remove(target) else { return tree }
            return .init(root: .split(.init(
                direction: .horizontal, ratio: 0.5,
                left: target, right: remaining)), zoomed: nil)
        }

        let siblingScale = 0.5 / (1 - width)
        func resize(_ node: SplitTree<ViewType>.Node, oldWidth: Double, newWidth: Double)
            -> SplitTree<ViewType>.Node {
            guard case .split(let split) = node else { return node }
            let inLeft = split.left.path(to: target) != nil
            let focusedChild = inLeft ? split.left : split.right
            let horizontal = split.direction == .horizontal
            let oldChildWidth = horizontal ? oldWidth * (inLeft ? split.ratio : 1 - split.ratio) : oldWidth
            let newChildWidth = horizontal ? 0.5 + (oldChildWidth - width) * siblingScale : newWidth
            let ratio = horizontal ? (inLeft ? newChildWidth / newWidth : 1 - newChildWidth / newWidth) : split.ratio
            let resizedChild = resize(focusedChild, oldWidth: oldChildWidth, newWidth: newChildWidth)
            return .split(.init(
                direction: split.direction, ratio: ratio,
                left: inLeft ? resizedChild : split.left,
                right: inLeft ? split.right : resizedChild))
        }

        return .init(root: resize(root, oldWidth: 1, newWidth: 1), zoomed: nil)
    }
}
