import AppKit
import SwiftUI

/// A concrete color the user picked for a tab.
///
/// This is stored as sRGB components rather than an `NSColor` so it round-trips through
/// window restoration and stays exactly the color that was picked when the system
/// appearance changes.
struct TerminalTabCustomColor: Codable, Equatable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    /// Creates a value from an AppKit color. Returns nil if the color has no sRGB
    /// representation, such as a pattern color.
    init?(_ color: NSColor) {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        self.red = Double(srgb.redComponent)
        self.green = Double(srgb.greenComponent)
        self.blue = Double(srgb.blueComponent)
        self.alpha = Double(srgb.alphaComponent)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    /// Relative luminance per WCAG 2.1.
    var relativeLuminance: Double {
        func channel(_ value: Double) -> Double {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }

        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// Black or white, whichever stays readable on top of this color.
    var readableForegroundColor: NSColor {
        relativeLuminance > 0.45 ? .black : .white
    }
}

/// The color assigned to one part of a tab (its background or its title text).
enum TerminalTabColorChoice: Codable, Equatable {
    /// No color assigned; the system tab appearance is used.
    case none

    /// One of the built in palette colors.
    case preset(TerminalTabColor)

    /// An arbitrary color chosen from the macOS color picker.
    case custom(TerminalTabCustomColor)

    /// The color to draw, or nil when the system appearance should be used.
    var nsColor: NSColor? {
        switch self {
        case .none:
            return nil
        case .preset(let preset):
            return preset.displayColor
        case .custom(let custom):
            return custom.nsColor
        }
    }

    /// The palette entry this choice represents, or nil for a custom color.
    ///
    /// This is what the palette in the tab context menu uses to decide which swatch is
    /// checked, so a custom color deliberately checks nothing.
    var preset: TerminalTabColor? {
        switch self {
        case .none:
            // Explicitly the palette's "no color" entry, not a nil Optional.
            return TerminalTabColor.none
        case .preset(let preset):
            return preset
        case .custom:
            return nil
        }
    }

    /// This choice resolved to concrete sRGB components, or nil when no color is assigned.
    var customColor: TerminalTabCustomColor? {
        guard let nsColor else { return nil }
        return TerminalTabCustomColor(nsColor)
    }

    /// True when no color is assigned.
    var isNone: Bool {
        if case .none = self {
            return true
        }

        return false
    }
}

// MARK: - Tab Background

/// Paints a user-chosen background color onto a native tab button.
///
/// AppKit has no API for setting the background color of a window tab, so this is
/// inserted as the bottom-most subview of the private `NSTabButton`: it covers the
/// system's own tab drawing but stays behind the title label and any tab buttons.
final class TerminalTabBackgroundView: NSView {
    private static let viewIdentifier = NSUserInterfaceItemIdentifier(
        "com.mitchellh.ghostty.tabBackgroundView")

    /// Inset from the tab button bounds so the painted area matches the system's own
    /// selected-tab shape rather than covering the full gap between tabs.
    private static let inset: CGFloat = 2

    var fillColor: NSColor = .clear {
        didSet {
            guard fillColor != oldValue else { return }
            needsDisplay = true
        }
    }

    /// The tab button owns all interaction. Clicks, drags, and right-clicks must pass
    /// straight through this view or tabs stop responding.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: Self.inset, dy: Self.inset)
        guard rect.width > 0, rect.height > 0 else { return }

        let radius = Self.cornerRadius(for: rect)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        fillColor.setFill()
        path.fill()
    }

    private static func cornerRadius(for rect: NSRect) -> CGFloat {
        // macOS 26 draws fully rounded tabs; earlier versions use a small radius.
        if #available(macOS 26.0, *) {
            return rect.height / 2
        }

        return 5
    }

    /// Applies a background color to a private tab button view, or removes a previously
    /// applied one when `color` is nil.
    static func apply(_ color: NSColor?, to tabButton: NSView) {
        let existing = tabButton.subviews.first {
            $0.identifier == viewIdentifier
        } as? TerminalTabBackgroundView

        guard let color else {
            existing?.removeFromSuperview()
            return
        }

        let view = existing ?? insert(into: tabButton)
        view.fillColor = color
    }

    private static func insert(into tabButton: NSView) -> TerminalTabBackgroundView {
        let view = TerminalTabBackgroundView(frame: tabButton.bounds)
        view.identifier = viewIdentifier
        view.autoresizingMask = [.width, .height]

        if let firstSubview = tabButton.subviews.first {
            tabButton.addSubview(view, positioned: .below, relativeTo: firstSubview)
        } else {
            tabButton.addSubview(view)
        }

        return view
    }
}

// MARK: - Color Panel

/// Drives the shared macOS color picker for tab background and text colors.
///
/// `NSColorPanel` is a single shared instance with a single target, so this owns that
/// target and routes color changes back to the tab that is being edited. That also lets
/// the tab update live while the user drags around the picker.
final class TerminalTabColorPanelController: NSObject {
    static let shared = TerminalTabColorPanelController()

    /// Which part of the tab the panel is currently editing.
    enum Slot {
        case background
        case text

        var title: String {
            switch self {
            case .background: return "Terminal Background Color"
            case .text: return "Terminal Text Color"
            }
        }

        /// The Ghostty configuration key this slot writes.
        var configKey: TerminalColorSettings.Key {
            switch self {
            case .background: return .background
            case .text: return .foreground
            }
        }
    }

    private weak var targetWindow: TerminalWindow?
    private var slot: Slot = .background

    private override init() {
        super.init()
    }

    /// Shows the color picker and applies its selection to the given window's tab.
    func begin(for window: TerminalWindow, slot: Slot) {
        targetWindow = window
        self.slot = slot

        let panel = NSColorPanel.shared
        panel.title = slot.title

        // Terminal transparency is its own `background-opacity` setting, so an alpha here
        // would silently do nothing.
        panel.showsAlpha = false

        panel.setTarget(self)
        panel.setAction(#selector(colorDidChange(_:)))
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func colorDidChange(_ sender: NSColorPanel) {
        // The picked color is the terminal's own background/text color, saved to the
        // config so every tab and every future launch uses it. See TerminalColorSettings.
        // Color panel actions are always delivered on the main thread.
        MainActor.assumeIsolated {
            TerminalColorSettings.apply(sender.color, for: slot.configKey, in: targetWindow)
        }
    }
}
