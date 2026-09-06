import AppKit

extension TerminalRestorableState {
    /// Internal State we use to perform unit tests
    ///
    /// Since we can't really change the type of `TerminalRestorableState`
    /// due to `CodableBridge<TerminalRestorableState>` supporting secure coding,
    /// we use an internal type to perform migration and tests
    struct InternalState<ViewType: NSView & Codable & Identifiable>: Codable {
        // MARK: - Version 5 (1.2.3)
        let focusedSurface: String?
        let surfaceTree: SplitTree<ViewType>

        // MARK: - Version 7 (1.3.0)
        let effectiveFullscreenMode: FullscreenMode?
        let tabColor: TerminalTabColor?
        let titleOverride: String?

        // MARK: - Version 8
        /// These supersede `tabColor`, which can only express a palette entry. It is still
        /// encoded so that older versions can restore the palette part of the tab color.
        let tabBackgroundColor: TerminalTabColorChoice?
        let tabTextColor: TerminalTabColorChoice?
    }
}

extension TerminalRestorableState.InternalState where ViewType == Ghostty.SurfaceView {
    init(from controller: TerminalController) {
        let window = controller.window as? TerminalWindow
        self.init(
            focusedSurface: controller.focusedSurface?.id.uuidString,
            surfaceTree: controller.surfaceTree,
            effectiveFullscreenMode: controller.fullscreenStyle?.fullscreenMode,
            tabColor: window?.tabColor,
            titleOverride: controller.titleOverride,
            tabBackgroundColor: window?.tabBackgroundColor,
            tabTextColor: window?.tabTextColor,
        )
    }
}
