#if os(macOS)
import AppKit

/// The subscription row shown by the project picker: which Claude
/// subscription new sessions use, and how much of each one's week is gone.
///
/// The choice made here is the same persistent setting the Subscription menu
/// writes, so picking one while opening a project also changes every session
/// started afterwards. That is deliberate — it is the toggle, shown at the
/// moment a project is opened rather than hidden in a menu.
///
/// Like `RecentProjectChooser`, the control is a pop-up button: a table view
/// inside an alert accessory crashes when the sheet closes.
@MainActor
final class SubscriptionChooser: NSObject {
    private static let rowHeight: CGFloat = 26
    private static let captionWidth: CGFloat = 92
    private static let toggleHeight: CGFloat = 20
    private static let usageLabelHeight: CGFloat = 110
    private static let refreshTimeout: TimeInterval = 8

    /// A menu entry: the mode it selects, and whether it can be selected.
    private struct Entry {
        let mode: SubscriptionSelectionStore.Mode
        let title: String
        let isEnabled: Bool
        let toolTip: String?
    }

    private let selection: SubscriptionSelectionStore.Selection?
    private let loadError: Error?
    private var entries: [Entry] = []
    private let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    /// The return-home toggle: a chat that a 5-hour limit moved to the other
    /// subscription goes back to the one it was running on once that window
    /// resets. Saved the moment it is clicked, like the pop-up.
    private let returnHomeToggle = NSButton(
        checkboxWithTitle: "Return chats to the subscription they were on once its 5-hour limit resets",
        target: nil,
        action: nil
    )
    private let usageLabel = NSTextField(labelWithString: "")

    /// The mode currently written to disk, kept in step as choices are saved.
    private var appliedMode: SubscriptionSelectionStore.Mode?
    /// The last save failure, shown inline so a choice never fails silently.
    private var saveError: Error?
    /// What the last successful save selected, echoed back as confirmation.
    private var savedTitle: String?
    /// The last saved state of the return-home toggle, echoed back the same way.
    private var savedReturnHome: Bool?

    override init() {
        var loaded: SubscriptionSelectionStore.Selection?
        var failure: Error?
        do {
            loaded = try SubscriptionSelectionStore.load()
        } catch {
            failure = error
        }
        selection = loaded
        loadError = failure
        appliedMode = loaded?.mode
        super.init()
        buildEntries()
        buildControls()
    }

    /// The row to place in a picker's accessory view.
    func makeView(width: CGFloat) -> NSView {
        let height = Self.rowHeight + 4 + Self.toggleHeight + 6 + Self.usageLabelHeight
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        let caption = NSTextField(labelWithString: "Subscription:")
        caption.alignment = .right
        caption.frame = NSRect(
            x: 0,
            y: height - Self.rowHeight + 4,
            width: Self.captionWidth,
            height: 18
        )

        popup.frame = NSRect(
            x: Self.captionWidth + 8,
            y: height - Self.rowHeight,
            width: max(120, width - Self.captionWidth - 8),
            height: Self.rowHeight
        )

        returnHomeToggle.frame = NSRect(
            x: Self.captionWidth + 8,
            y: Self.usageLabelHeight + 6,
            width: max(120, width - Self.captionWidth - 8),
            height: Self.toggleHeight
        )

        usageLabel.frame = NSRect(x: 0, y: 0, width: width, height: Self.usageLabelHeight)

        container.addSubview(caption)
        container.addSubview(popup)
        container.addSubview(returnHomeToggle)
        container.addSubview(usageLabel)
        return container
    }

    /// Saves the chosen mode when it differs from what is on disk. Throws so
    /// the caller can report it: a silently ignored choice would send the next
    /// session to the wrong subscription.
    ///
    /// Normally there is nothing left to do here, because the choice is saved
    /// the moment it is made. This remains as the safety net for the button
    /// paths.
    func applySelection() throws {
        try writeSelectedMode()
    }

    /// Picking a subscription IS the action — it takes effect immediately,
    /// whether or not a project is opened afterwards and even if the panel is
    /// then cancelled. Waiting for a button meant choosing a subscription and
    /// pressing Cancel silently kept the old one.
    @objc private func subscriptionPopupChanged(_ sender: Any?) {
        do {
            try writeSelectedMode()
            saveError = nil
        } catch {
            saveError = error
            // Show what is really on disk rather than the choice that failed.
            if let applied = appliedMode,
               let index = entries.firstIndex(where: { $0.mode == applied }) {
                popup.selectItem(at: index)
            }
        }
        usageLabel.attributedStringValue = makeUsageText()
    }

    private func writeSelectedMode() throws {
        guard let selection else { return }
        let index = popup.indexOfSelectedItem
        guard entries.indices.contains(index) else { return }

        let entry = entries[index]
        guard entry.mode != appliedMode else { return }
        try SubscriptionSelectionStore.write(
            mode: entry.mode,
            confidence: entry.mode == .confidence ? selection.confidence : nil
        )
        appliedMode = entry.mode
        savedTitle = entry.title
    }

    /// Like the pop-up, the checkbox IS the action: the toggle is saved the
    /// moment it is clicked, and a failed save puts the box back to what is
    /// really on disk.
    @objc private func returnHomeToggled(_ sender: Any?) {
        let wanted = returnHomeToggle.state == .on
        do {
            try SubscriptionSelectionStore.write(returnHome: wanted)
            saveError = nil
            savedReturnHome = wanted
        } catch {
            saveError = error
            returnHomeToggle.state = wanted ? .off : .on
        }
        usageLabel.attributedStringValue = makeUsageText()
    }

    /// Replaces the cached numbers with freshly fetched ones, without holding
    /// up the picker: the panel opens on what is already on disk, and the line
    /// updates in place if the fetch answers while the sheet is still open.
    func refreshUsageInBackground() {
        guard selection != nil else { return }
        Task { @MainActor [weak self] in
            guard await Self.fetchUsageIntoCache() else { return }
            guard let self else { return }
            // Re-read from disk so the same code path formats both the cached
            // and the refreshed numbers.
            self.usageLabel.attributedStringValue = self.makeUsageText()
        }
    }

    // MARK: - Building

    private func buildEntries() {
        guard let selection else { return }

        let profileA = selection.profile(named: "a")
        let profileB = selection.profile(named: "b")

        entries.append(Entry(
            mode: .auto,
            title: autoTitle(),
            isEnabled: true,
            toolTip: "Sends each new session to whichever subscription has more of its week left."
        ))
        entries.append(Entry(
            mode: .manualA,
            title: "Always \(profileA?.displayName ?? "Sub A")",
            isEnabled: profileA != nil,
            toolTip: nil
        ))
        entries.append(Entry(
            mode: .manualB,
            title: profileB == nil
                ? "Always Sub B — not set up yet"
                : "Always \(profileB!.displayName)",
            isEnabled: profileB != nil,
            toolTip: profileB == nil
                ? "Run `claude-sub setup b --plan 5` in a terminal, then log in with /login"
                : nil
        ))
        if let confidence = selection.confidence, profileB != nil {
            entries.append(Entry(
                mode: .confidence,
                title: "Confidence — Sub \(confidence.favorite.uppercased()) \(confidence.percent)% of the time",
                isEnabled: true,
                toolTip: "Change the percentage in the Subscription menu."
            ))
        }
    }

    private func autoTitle() -> String {
        guard let selection,
              let probabilities = SubscriptionSelectionStore.autoProbabilities(
                  profiles: selection.profiles
              ),
              probabilities.count > 1 else {
            return "Auto — balance by remaining weekly capacity"
        }

        let split = probabilities.sorted { $0.key < $1.key }
            .map { "\($0.key.uppercased()) \(Int(($0.value * 100).rounded()))%" }
            .joined(separator: " · ")
        return "Auto — balance by remaining capacity (\(split))"
    }

    private func buildControls() {
        popup.autoenablesItems = false
        for entry in entries {
            let item = NSMenuItem()
            item.title = entry.title
            item.isEnabled = entry.isEnabled
            item.toolTip = entry.toolTip
            popup.menu?.addItem(item)
        }

        if let selection,
           let index = entries.firstIndex(where: { $0.mode == selection.mode }) {
            popup.selectItem(at: index)
        }
        popup.isEnabled = selection != nil
        popup.target = self
        popup.action = #selector(subscriptionPopupChanged(_:))

        returnHomeToggle.controlSize = .small
        returnHomeToggle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        returnHomeToggle.state = selection?.returnHome == true ? .on : .off
        returnHomeToggle.isEnabled = selection?.profile(named: "b") != nil
        returnHomeToggle.toolTip = selection?.profile(named: "b") == nil
            ? "Needs a second subscription — run `claude-sub setup b --plan 5` in a terminal, then log in"
            : "When a 5-hour limit moves a running chat to the other subscription, bring it back to the one "
                + "it was on as soon as that window resets — at the chat's next idle moment, same tab, "
                + "same conversation. Off: chats stay where the switch put them."
        returnHomeToggle.target = self
        returnHomeToggle.action = #selector(returnHomeToggled(_:))

        usageLabel.attributedStringValue = makeUsageText()
        usageLabel.maximumNumberOfLines = 7
        usageLabel.lineBreakMode = .byWordWrapping
    }

    /// The weekly-usage lines under the pop-up.
    private func makeUsageText() -> NSAttributedString {
        let text = NSMutableAttributedString()
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

        func append(_ string: String, color: NSColor = .secondaryLabelColor) {
            text.append(NSAttributedString(
                string: string,
                attributes: [.font: small, .foregroundColor: color]
            ))
        }

        guard let selection else {
            append(
                loadError?.localizedDescription ?? "Subscription state is unavailable.",
                color: .systemOrange
            )
            return text
        }

        if let saveError {
            append(
                "Could not save that choice: \(saveError.localizedDescription)\n",
                color: .systemOrange
            )
        } else if let savedTitle {
            append("Saved — new sessions use “\(savedTitle)”.\n", color: .systemGreen)
        }
        if saveError == nil, let savedReturnHome {
            append(
                savedReturnHome
                    ? "Saved — chats go back to the subscription they were on once its 5-hour limit resets.\n"
                    : "Saved — chats stay on whichever subscription a 5-hour switch put them.\n",
                color: .systemGreen
            )
        }

        append("This week: ")
        var isFirst = true
        for profile in selection.profiles {
            if !isFirst { append("   ·   ") }
            isFirst = false

            guard let reading = SubscriptionSelectionStore.usage(for: profile) else {
                append("\(profile.name.uppercased()) usage unknown", color: .systemOrange)
                continue
            }
            let plan = profile.planMultiplier.map { " of \($0)x" } ?? ""
            append(String(
                format: "%@ %.0f%% used%@ (%.0f%% left, %@)",
                profile.name.uppercased(),
                reading.percentUsed,
                plan,
                reading.percentRemaining,
                Self.age(of: reading.measuredAt)
            ))
        }

        // The login each profile really holds. The labels above are what the
        // profiles are MEANT to be; a /login that picked the wrong account in
        // the browser silently turns two subscriptions into one.
        let logins = selection.profiles.map { profile -> String in
            guard let account = SubscriptionSelectionStore.loggedInAccount(for: profile) else {
                return "\(profile.name.uppercased()) not logged in"
            }
            return "\(profile.name.uppercased()) \(account.email.isEmpty ? "logged in" : account.email)"
        }
        append("\nLogged in: " + logins.joined(separator: "   ·   "))
        if let warning = SubscriptionSelectionStore.sameAccountWarning(profiles: selection.profiles) {
            append("\n⚠︎ " + warning, color: .systemOrange)
        }

        if selection.profile(named: "b") == nil {
            append("\nSecond subscription not set up — run: claude-sub setup b --plan 5")
        } else if selection.profiles.contains(where: { $0.planMultiplier == nil }) {
            append("\nPlan size missing — run: claude-sub setup <a|b> --plan 5 (or 1 / 20) so Auto can weight correctly")
        }

        return text
    }

    private static func age(of date: Date) -> String {
        let seconds = max(0, Date().timeIntervalSince(date))
        if seconds < 90 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86_400))d ago"
    }

    /// Runs `claude-sub status`, whose own fetch refreshes the per-profile
    /// usage caches this control reads. Returns whether it succeeded.
    private nonisolated static func fetchUsageIntoCache() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let resolver = "/Users/adamidrees/local terminal/bin/claude-sub"
                guard FileManager.default.isExecutableFile(atPath: resolver) else {
                    continuation.resume(returning: false)
                    return
                }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: resolver)
                process.arguments = ["status", "--json"]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: false)
                    return
                }

                let deadline = Date().addingTimeInterval(refreshTimeout)
                while process.isRunning, Date() < deadline {
                    usleep(100_000)
                }
                if process.isRunning {
                    process.terminate()
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: process.terminationStatus == 0)
            }
        }
    }
}
#endif
