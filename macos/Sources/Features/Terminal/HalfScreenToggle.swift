import AppKit

// MARK: - ⌘M Half-Screen Toggle

extension BaseTerminalController {
    /// ⌘M: snap this window to half of its screen, or put it back.
    ///
    /// The first press remembers the window's frame and resizes it to the half
    /// of the screen it already sits on — full height, half width, the side
    /// picked by where the window's centre is, so a window on the right stays
    /// on the right. The next press restores exactly the remembered frame.
    ///
    /// It is a pure toggle: moving or resizing the window by hand in between
    /// does not cancel the restore, because "back to what it was before" is
    /// what the second press means. The frame is per window (each controller
    /// keeps its own), and a tabbed window moves with all of its tabs.
    func toggleHalfScreen() {
        // Only real terminal windows; the quick terminal is a slide-down
        // panel whose size macOS animates itself.
        guard let window = window as? TerminalWindow else { return }

        // Native fullscreen changes asynchronously. Ignore another toggle
        // until its did-exit notification supplies a window we can resize.
        guard !halfScreenAwaitingFullscreenExit else { return }

        if let priorFrame = halfScreenPriorFrame {
            halfScreenPriorFrame = nil
            let priorFullscreen = halfScreenPriorFullscreenMode
            halfScreenPriorFullscreenMode = nil
            window.setFrame(priorFrame, display: true)
            if let priorFullscreen {
                toggleFullscreen(mode: priorFullscreen)
            }
            return
        }

        guard let screen = window.screen else { return }
        let current = window.frame
        halfScreenPriorFrame = current
        if let style = fullscreenStyle, style.isFullscreen {
            halfScreenPriorFullscreenMode = style.fullscreenMode
            halfScreenAwaitingFullscreenExit = true
            toggleFullscreen(mode: style.fullscreenMode)
        } else {
            window.setFrame(HalfScreenGeometry.frame(for: current, in: screen.visibleFrame), display: true)
        }
    }

    /// Called by the existing fullscreen delegate, after AppKit has restored
    /// the window's normal frame. Keep that frame for a later fullscreen exit
    /// too, rather than teaching macOS to restore the temporary half-size one.
    func completeHalfScreenFullscreenExit() {
        guard halfScreenAwaitingFullscreenExit,
              fullscreenStyle?.isFullscreen == false,
              let window = window as? TerminalWindow,
              let screen = window.screen,
              let originalFrame = halfScreenPriorFrame else { return }

        halfScreenAwaitingFullscreenExit = false
        halfScreenPriorFrame = window.frame
        window.setFrame(HalfScreenGeometry.frame(for: originalFrame, in: screen.visibleFrame), display: true)
    }
}

enum HalfScreenGeometry {
    /// Use the display's actual origin and usable frame, including when an
    /// external display sits left of the primary screen or has an odd width.
    static func frame(for current: NSRect, in visible: NSRect) -> NSRect {
        var half = visible
        half.size.width = (visible.width / 2).rounded(.down)
        if current.midX > visible.midX {
            half.origin.x = visible.maxX - half.width
        }
        return half
    }
}
