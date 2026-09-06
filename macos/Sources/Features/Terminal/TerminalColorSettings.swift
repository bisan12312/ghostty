#if os(macOS)
import AppKit
import GhosttyKit

enum TerminalColorSettingsError: LocalizedError {
    case colorHasNoSRGBRepresentation
    case configPathIsEmpty
    case configCouldNotBeRead(String)
    case configCouldNotBeWritten(String)

    var errorDescription: String? {
        switch self {
        case .colorHasNoSRGBRepresentation:
            return "That color cannot be written to the configuration file."
        case .configPathIsEmpty:
            return "Ghostty did not report a configuration file to write to."
        case .configCouldNotBeRead(let path):
            return "Ghostty could not read its configuration file: \(path)"
        case .configCouldNotBeWritten(let path):
            return "Ghostty could not write its configuration file: \(path)"
        }
    }
}

/// Writes the terminal's background and text colors into Ghostty's configuration file.
///
/// These colors are deliberately global rather than per tab. The tab button's own color is
/// a different thing entirely; what is wanted here is the color of the terminal surface
/// itself — every tab, every window, and every future launch. Ghostty already expresses
/// that as the `background` and `foreground` config keys, so the chosen color is written
/// to the same file `Open Configuration` edits and applied by reloading the config, which
/// updates all live surfaces at once and survives a restart.
struct TerminalColorSettings {
    /// The Ghostty configuration keys this writes.
    enum Key: String {
        /// The terminal surface background.
        case background
        /// The terminal text color.
        case foreground
    }

    /// The configuration file to write, which is the one Ghostty itself opens for editing.
    let configPath: String

    init(configPath: String) {
        self.configPath = configPath
    }

    /// Uses the configuration file Ghostty reads on startup.
    init() {
        self.init(configPath: Ghostty.AllocatedString(ghostty_config_open_path()).string)
    }

    /// Persists `color` under `key` and returns the hex string that was written.
    @discardableResult
    func write(_ color: NSColor, for key: Key) throws -> String {
        let hex = try Self.hex(for: color)
        try writeRaw(hex, for: key)
        return hex
    }

    /// Persists an already-formatted value, replacing any existing entry for the key.
    func writeRaw(_ value: String, for key: Key) throws {
        guard !configPath.isEmpty else {
            throw TerminalColorSettingsError.configPathIsEmpty
        }

        try writeContents(Self.setting(key, to: value, in: try readConfig()))
    }

    /// Saves the configuration text, creating the containing directory if needed.
    private func writeContents(_ contents: String) throws {
        let directory = (configPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true
            )
            try contents.write(toFile: configPath, atomically: true, encoding: .utf8)
        } catch {
            Ghostty.logger.error(
                "failed writing terminal color to config: \(error, privacy: .public)")
            throw TerminalColorSettingsError.configCouldNotBeWritten(configPath)
        }
    }

    /// The current configuration text. A configuration file that does not exist yet is
    /// empty rather than an error, but an existing file that cannot be read is an error.
    private func readConfig() throws -> String {
        guard FileManager.default.fileExists(atPath: configPath) else { return "" }

        do {
            return try String(contentsOfFile: configPath, encoding: .utf8)
        } catch {
            Ghostty.logger.error(
                "failed reading config for terminal color: \(error, privacy: .public)")
            throw TerminalColorSettingsError.configCouldNotBeRead(configPath)
        }
    }

    /// Persists `color` as the terminal's *default* text color, and only that.
    ///
    /// An earlier version of this also pinned all 256 ANSI palette entries to the same
    /// color, so that text a program colored itself would match too. That reads well in
    /// a shell and is ruinous in a full-screen program: pinning the palette collapses
    /// every distinction the program is drawing with color. Claude Code becomes one flat
    /// wall of a single hue — sent prompts no longer stand out from the reply — and a
    /// diff paints its added-line background and its text the same color, so the text
    /// disappears completely. The default foreground is the user's choice; the palette
    /// belongs to whatever is running inside the terminal.
    ///
    /// A palette block left behind by the old behavior is removed here, so picking a
    /// color once also repairs a configuration file that still carries one.
    func writeDefaultTextColor(_ color: NSColor) throws {
        guard !configPath.isEmpty else {
            throw TerminalColorSettingsError.configPathIsEmpty
        }

        let hex = try Self.hex(for: color)
        var contents = Self.setting(.foreground, to: hex, in: try readConfig())
        contents = Self.removingPaletteBlock(in: contents)

        try writeContents(contents)
    }

    /// Markers around the palette block the old behavior generated. They are still
    /// recognized so that block can be found and deleted.
    static let paletteBlockBegin = "# BEGIN Terminal Text Color (managed by Ghostty's Terminal Text Color… menu)"
    static let paletteBlockEnd = "# END Terminal Text Color"

    /// Removes the managed palette block, leaving everything around it untouched.
    static func removingPaletteBlock(in contents: String) -> String {
        var lines = contents.components(separatedBy: "\n")

        guard let begin = lines.firstIndex(of: paletteBlockBegin),
              let end = lines[begin...].firstIndex(of: paletteBlockEnd) else {
            return contents
        }

        lines.removeSubrange(begin...end)
        return lines.joined(separator: "\n")
    }

    /// Replaces the last assignment of `key`, or appends one when the key is absent.
    ///
    /// The last assignment wins in Ghostty's configuration, so rewriting in place keeps a
    /// hand-written file's ordering (and anything after it, such as a `theme`) intact
    /// instead of silently stacking duplicate keys on every color change.
    static func setting(_ key: Key, to value: String, in contents: String) -> String {
        let assignment = "\(key.rawValue) = \(value)"
        var lines = contents.components(separatedBy: "\n")

        if let index = lines.lastIndex(where: { assigns(key, in: $0) }) {
            lines[index] = assignment
            return lines.joined(separator: "\n")
        }

        // Keep exactly one trailing newline after the appended assignment.
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        lines.append(assignment)
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// True when `line` assigns `key`, ignoring comments and surrounding whitespace.
    private static func assigns(_ key: Key, in line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("#") else { return false }
        guard let equals = trimmed.firstIndex(of: "=") else { return false }

        return trimmed[trimmed.startIndex..<equals]
            .trimmingCharacters(in: .whitespaces) == key.rawValue
    }

    /// `color` as the `#rrggbb` form Ghostty's configuration parser accepts.
    static func hex(for color: NSColor) throws -> String {
        guard let srgb = color.usingColorSpace(.sRGB) else {
            throw TerminalColorSettingsError.colorHasNoSRGBRepresentation
        }

        func channel(_ value: CGFloat) -> Int {
            Int((min(max(value, 0), 1) * 255).rounded())
        }

        return String(
            format: "#%02x%02x%02x",
            channel(srgb.redComponent),
            channel(srgb.greenComponent),
            channel(srgb.blueComponent))
    }
}

// MARK: - Applying

extension TerminalColorSettings {
    /// Writes the color and reloads the configuration so every open terminal updates now.
    ///
    /// Errors are shown rather than swallowed: a color that silently fails to save would
    /// look like it applied until the next launch.
    @MainActor
    static func apply(_ color: NSColor, for key: Key, in window: NSWindow?) {
        do {
            let settings = TerminalColorSettings()
            switch key {
            case .foreground:
                // Sets the default only, and clears the palette block older builds wrote.
                try settings.writeDefaultTextColor(color)
            case .background:
                try settings.write(color, for: key)
            }
        } catch {
            present(error, in: window)
            return
        }

        guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
        appDelegate.ghostty.reloadConfig()
    }

    @MainActor
    private static func present(_ error: Error, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t Save Terminal Color"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")

        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}
#endif
