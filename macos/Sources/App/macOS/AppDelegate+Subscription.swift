import AppKit

/// The Subscription menu: chooses which Claude subscription new sessions use.
///
/// The menu writes `~/.claude-profiles/selection.json`; `bin/claude-sub`
/// (called by `bin/local-claude` on every launch) reads it. The two stay in
/// sync because the menu re-reads the file every time it opens.
extension AppDelegate: NSMenuDelegate {
    @IBAction func selectSubscriptionA(_ sender: Any?) {
        setSubscriptionMode(.manualA)
    }

    @IBAction func selectSubscriptionB(_ sender: Any?) {
        setSubscriptionMode(.manualB)
    }

    @IBAction func selectSubscriptionAuto(_ sender: Any?) {
        setSubscriptionMode(.auto)
    }

    /// The return-home toggle: a chat that a 5-hour limit moved to the other
    /// subscription goes back to the one it was running on once that window
    /// resets. Same setting as the checkbox in the Cmd+O picker.
    @IBAction func toggleSubscriptionReturnHome(_ sender: Any?) {
        do {
            let selection = try SubscriptionSelectionStore.load()
            try SubscriptionSelectionStore.write(returnHome: !selection.returnHome)
        } catch {
            presentSubscriptionError(error)
        }
    }

    @IBAction func openSubscriptionConfidencePanel(_ sender: Any?) {
        let selection: SubscriptionSelectionStore.Selection
        do {
            selection = try SubscriptionSelectionStore.load()
        } catch {
            presentSubscriptionError(error)
            return
        }

        let panel = SubscriptionConfidencePanel(selection: selection)
        guard let confidence = panel.run() else { return }
        do {
            try SubscriptionSelectionStore.write(mode: .confidence, confidence: confidence)
        } catch {
            presentSubscriptionError(error)
        }
    }

    private func setSubscriptionMode(_ mode: SubscriptionSelectionStore.Mode) {
        do {
            if mode == .manualB {
                let selection = try SubscriptionSelectionStore.load()
                guard selection.profile(named: "b") != nil else {
                    throw SubscriptionSelectionStore.StoreError.invalid(
                        "subscription b is not set up yet — run `claude-sub setup b --plan 5` (or 1/20) in a terminal, then log in"
                    )
                }
            }
            try SubscriptionSelectionStore.write(mode: mode)
        } catch {
            presentSubscriptionError(error)
        }
    }

    private func presentSubscriptionError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Subscription Setting Wasn’t Changed"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - NSMenuDelegate (Subscription submenu only)

    /// Reflects the current selection state every time the menu opens, so
    /// changes made through the CLI show up without a relaunch.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Subscription" else { return }
        menu.autoenablesItems = false

        // The return-home item is added here rather than in the xib so the
        // menu and the Cmd+O checkbox share one action and one title.
        let returnHomeAction = #selector(toggleSubscriptionReturnHome(_:))
        if !menu.items.contains(where: { $0.action == returnHomeAction }) {
            menu.addItem(.separator())
            let item = NSMenuItem(
                title: "Return Chats to Their Original Subscription When Its Limit Resets",
                action: returnHomeAction,
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        }

        let selection: SubscriptionSelectionStore.Selection
        do {
            selection = try SubscriptionSelectionStore.load()
        } catch {
            for item in menu.items where !item.isSeparatorItem {
                item.state = .off
                item.isEnabled = false
                item.toolTip = error.localizedDescription
            }
            return
        }

        for item in menu.items {
            guard let action = item.action else { continue }
            item.isEnabled = true
            item.toolTip = nil

            switch action {
            case #selector(selectSubscriptionA(_:)):
                item.state = selection.mode == .manualA ? .on : .off
                item.title = menuTitle(base: "Always Sub A", profile: selection.profile(named: "a"))
            case #selector(selectSubscriptionB(_:)):
                item.state = selection.mode == .manualB ? .on : .off
                item.title = menuTitle(base: "Always Sub B", profile: selection.profile(named: "b"))
                if selection.profile(named: "b") == nil {
                    item.isEnabled = false
                    item.toolTip = "Run `claude-sub setup b --plan 5` in a terminal, then log in with /login"
                }
            case #selector(selectSubscriptionAuto(_:)):
                item.state = selection.mode == .auto ? .on : .off
            case #selector(openSubscriptionConfidencePanel(_:)):
                item.state = selection.mode == .confidence ? .on : .off
                if selection.mode == .confidence, let confidence = selection.confidence {
                    item.title = "Confidence… (Sub \(confidence.favorite.uppercased()) \(confidence.percent)%)"
                } else {
                    item.title = "Confidence…"
                }
                if selection.profile(named: "b") == nil {
                    item.isEnabled = false
                    item.toolTip = "Needs a second subscription — run `claude-sub setup b` first"
                }
            case #selector(toggleSubscriptionReturnHome(_:)):
                item.state = selection.returnHome ? .on : .off
                item.toolTip = "When a 5-hour limit moves a running chat to the other subscription, "
                    + "bring it back to the one it was on as soon as that window resets "
                    + "(at the chat's next idle moment — same tab, same conversation)."
                if selection.profile(named: "b") == nil {
                    item.isEnabled = false
                    item.toolTip = "Needs a second subscription — run `claude-sub setup b` first"
                }
            default:
                break
            }
        }
    }

    private func menuTitle(base: String, profile: SubscriptionSelectionStore.Profile?) -> String {
        guard let profile else { return base }
        var title = profile.label.isEmpty ? base : "\(base) — \(profile.label)"
        // The label is the account this profile is meant to be; say so loudly
        // when its actual login is a different one (a /login in the wrong
        // session), because then this menu item switches to nothing.
        if let account = SubscriptionSelectionStore.loggedInAccount(for: profile),
           !account.email.isEmpty,
           account.email.lowercased() != profile.label.lowercased() {
            title += "  ⚠︎ logged in as \(account.email)"
        }
        return title
    }
}

/// The favorite-and-percent picker behind “Confidence…”: an alert whose
/// accessory holds a favorite pop-up and a 50–100% slider with a live label.
/// (Pop-up-in-alert is the established safe pattern here; see
/// `RecentProjectChooser` for why a table view is not used.)
private final class SubscriptionConfidencePanel: NSObject {
    private let popup: NSPopUpButton
    private let slider: NSSlider
    private let valueLabel: NSTextField

    init(selection: SubscriptionSelectionStore.Selection) {
        popup = NSPopUpButton(frame: NSRect(x: 72, y: 56, width: 252, height: 26), pullsDown: false)
        slider = NSSlider(frame: NSRect(x: 72, y: 26, width: 200, height: 24))
        valueLabel = NSTextField(labelWithString: "")
        super.init()

        for profile in selection.profiles {
            let title = profile.label.isEmpty
                ? "Sub \(profile.name.uppercased())"
                : "Sub \(profile.name.uppercased()) — \(profile.label)"
            popup.addItem(withTitle: title)
            popup.lastItem?.representedObject = profile.name
        }
        let favorite = selection.confidence?.favorite ?? "b"
        if let index = selection.profiles.firstIndex(where: { $0.name == favorite }) {
            popup.selectItem(at: index)
        }

        slider.minValue = 50
        slider.maxValue = 100
        slider.integerValue = selection.confidence?.percent ?? 80
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged(_:))

        valueLabel.frame = NSRect(x: 278, y: 28, width: 46, height: 18)
        updateValueLabel()
    }

    func run() -> SubscriptionSelectionStore.Confidence? {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 336, height: 90))

        let favoriteCaption = NSTextField(labelWithString: "Favorite:")
        favoriteCaption.frame = NSRect(x: 0, y: 60, width: 68, height: 18)
        favoriteCaption.alignment = .right

        let confidenceCaption = NSTextField(labelWithString: "Confidence:")
        confidenceCaption.frame = NSRect(x: 0, y: 28, width: 68, height: 18)
        confidenceCaption.alignment = .right

        let explanation = NSTextField(
            labelWithString: "The favorite is chosen that often; the other subscription gets the rest.")
        explanation.frame = NSRect(x: 0, y: 0, width: 336, height: 16)
        explanation.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        explanation.textColor = .secondaryLabelColor

        container.addSubview(favoriteCaption)
        container.addSubview(confidenceCaption)
        container.addSubview(popup)
        container.addSubview(slider)
        container.addSubview(valueLabel)
        container.addSubview(explanation)

        let alert = NSAlert()
        alert.messageText = "Confidence Mode"
        alert.informativeText = "New Claude sessions pick a subscription at random, weighted toward your favorite."
        alert.accessoryView = container
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn,
              let favorite = popup.selectedItem?.representedObject as? String else {
            return nil
        }
        return SubscriptionSelectionStore.Confidence(
            favorite: favorite,
            percent: slider.integerValue
        )
    }

    @objc private func sliderChanged(_ sender: Any?) {
        updateValueLabel()
    }

    private func updateValueLabel() {
        valueLabel.stringValue = "\(slider.integerValue)%"
    }
}
