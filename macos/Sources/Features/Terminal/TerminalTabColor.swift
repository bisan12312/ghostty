import AppKit
import SwiftUI

enum TerminalTabColor: Int, CaseIterable, Codable {
    case none
    case blue
    case purple
    case pink
    case red
    case orange
    case yellow
    case green
    case teal
    case graphite
    case white
    case black

    var localizedName: String {
        switch self {
        case .none:
            return "None"
        case .blue:
            return "Blue"
        case .purple:
            return "Purple"
        case .pink:
            return "Pink"
        case .red:
            return "Red"
        case .orange:
            return "Orange"
        case .yellow:
            return "Yellow"
        case .green:
            return "Green"
        case .teal:
            return "Teal"
        case .graphite:
            return "Graphite"
        case .white:
            return "White"
        case .black:
            return "Black"
        }
    }

    var displayColor: NSColor? {
        switch self {
        case .none:
            return nil
        case .blue:
            return .systemBlue
        case .purple:
            return .systemPurple
        case .pink:
            return .systemPink
        case .red:
            return .systemRed
        case .orange:
            return .systemOrange
        case .yellow:
            return .systemYellow
        case .green:
            return .systemGreen
        case .teal:
            if #available(macOS 13.0, *) {
                return .systemMint
            } else {
                return .systemTeal
            }
        case .graphite:
            return .systemGray
        case .white:
            return .white
        case .black:
            return .black
        }
    }

    /// A checkmark color that stays legible on top of this swatch.
    var checkmarkColor: Color {
        guard let displayColor,
              let custom = TerminalTabCustomColor(displayColor) else {
            return .secondary
        }

        return Color(nsColor: custom.readableForegroundColor)
    }

    func swatchImage(selected: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        return NSImage(size: size, flipped: false) { rect in
            let circleRect = rect.insetBy(dx: 1, dy: 1)
            let circlePath = NSBezierPath(ovalIn: circleRect)

            if let fillColor = self.displayColor {
                fillColor.setFill()
                circlePath.fill()
            } else {
                NSColor.clear.setFill()
                circlePath.fill()
                NSColor.quaternaryLabelColor.setStroke()
                circlePath.lineWidth = 1
                circlePath.stroke()
            }

            if self == .none {
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: circleRect.minX + 2, y: circleRect.minY + 2))
                slash.line(to: NSPoint(x: circleRect.maxX - 2, y: circleRect.maxY - 2))
                slash.lineWidth = 1.5
                NSColor.secondaryLabelColor.setStroke()
                slash.stroke()
            }

            if selected {
                let highlight = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
                highlight.lineWidth = 2
                NSColor.controlAccentColor.setStroke()
                highlight.stroke()
            }

            return true
        }
    }
}

// MARK: - Menu View

/// A SwiftUI view displaying the background and text color palettes for a tab.
/// Used as a custom view inside an NSMenuItem in the tab context menu.
struct TabColorMenuView: View {
    @State private var backgroundSelection: TerminalTabColor?
    @State private var textSelection: TerminalTabColor?
    let onSelectBackground: (TerminalTabColor) -> Void
    let onSelectText: (TerminalTabColor) -> Void

    /// A nil selection means a custom color is in use, so no swatch is checked.
    init(
        backgroundSelection: TerminalTabColor?,
        textSelection: TerminalTabColor?,
        onSelectBackground: @escaping (TerminalTabColor) -> Void,
        onSelectText: @escaping (TerminalTabColor) -> Void
    ) {
        self._backgroundSelection = State(initialValue: backgroundSelection)
        self._textSelection = State(initialValue: textSelection)
        self.onSelectBackground = onSelectBackground
        self.onSelectText = onSelectText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            palette("Terminal Background", selection: backgroundSelection) { color in
                backgroundSelection = color
                onSelectBackground(color)
            }

            palette("Terminal Text", selection: textSelection) { color in
                textSelection = color
                onSelectText(color)
            }
        }
        .padding(.leading, Self.leadingPadding)
        .padding(.trailing, 12)
        .padding(.top, 4)
        .padding(.bottom, 4)
    }

    private func palette(
        _ title: String,
        selection: TerminalTabColor?,
        onSelect: @escaping (TerminalTabColor) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .padding(.bottom, 2)

            ForEach(Self.paletteRows, id: \.self) { row in
                HStack(spacing: 2) {
                    ForEach(row, id: \.self) { color in
                        TabColorSwatch(
                            color: color,
                            isSelected: color == selection
                        ) {
                            onSelect(color)
                        }
                    }
                }
            }
        }
    }

    static let paletteRows: [[TerminalTabColor]] = [
        [.none, .blue, .purple, .pink, .red, .orange],
        [.yellow, .green, .teal, .graphite, .white, .black],
    ]

    /// Leading padding to align with the menu's icon gutter.
    /// macOS 26 introduced icons in menus, requiring additional padding.
    private static var leadingPadding: CGFloat {
        if #available(macOS 26.0, *) {
            return 40
        } else {
            return 12
        }
    }
}

/// A single color swatch button in the tab color palette.
private struct TabColorSwatch: View {
    let color: TerminalTabColor
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if let displayColor = color.displayColor {
                    Circle()
                        .fill(Color(nsColor: displayColor))
                    // White and black swatches need an outline to stay visible against
                    // a light or dark menu background.
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5)
                } else {
                    Circle()
                        .strokeBorder(Color.secondary, lineWidth: 1)
                    Image(systemName: "line.diagonal")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(color.checkmarkColor)
                }
            }
            .frame(width: 16, height: 16)
            .padding(2)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(color.localizedName)
    }
}
