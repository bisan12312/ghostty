import AppKit

/// A continuously updated on-disk record of every terminal window, tab, and
/// split, written by the running app and read back at launch when macOS window
/// restoration produces nothing.
///
/// macOS keeps its own window-restoration archive, but that archive does not
/// reliably survive an in-place app update: relaunching a freshly rebuilt
/// binary has restored zero windows, losing every open tab. This snapshot is
/// ours — it lives in Application Support, encodes the exact same Codable
/// state the system restoration path uses (working directories, split trees,
/// tab colors, agent chat resume commands), and is consulted only when AppKit
/// hands the launch nothing to restore, so it can never duplicate windows the
/// system already brought back.
enum SessionSnapshot {
    /// One terminal window, which in a tab group is one tab.
    struct Tab: Codable {
        let state: TerminalRestorableState
        let frame: CGRect
        let isSelected: Bool
        let isKey: Bool
    }

    /// One on-screen window frame: a lone window or a whole tab group, tabs
    /// in their visual order.
    struct Group: Codable {
        let tabs: [Tab]
    }

    struct Session: Codable {
        let groups: [Group]
    }

    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.mitchellh.ghostty/session-snapshot.json")

    /// Where the snapshot is moved before it is restored. A restore that
    /// crashes the app must not be retried forever at every launch, so the
    /// live file is moved aside first; only a restore that completes deletes
    /// this, and a fresh snapshot of the rebuilt session replaces the original.
    static let restoringURL = url.deletingLastPathComponent()
        .appendingPathComponent("session-snapshot.restoring.json")

    /// How old the snapshot may grow before a launch ignores it. The file is
    /// rewritten continuously while the app runs, so its age is the time since
    /// the previous instance was last alive — reopening a session this long
    /// after the fact is more likely to surprise than to help.
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60

    // MARK: - Saving

    private static var pendingWrite: DispatchWorkItem?
    private static var periodicTimer: Timer?

    /// Rewrite the snapshot shortly after things settle. Called from the same
    /// places that already mark AppKit restorable state dirty; the delay
    /// coalesces the burst of per-window encodes AppKit produces into one write.
    static func scheduleWrite() {
        pendingWrite?.cancel()
        let work = DispatchWorkItem { writeNow() }
        pendingWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2), execute: work)
    }

    /// A slow heartbeat behind the event-driven writes. A chat started inside
    /// a long-lived tab changes what the snapshot must resume without touching
    /// any window, which AppKit's dirty-state events never notice.
    static func beginPeriodicSaves() {
        guard periodicTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in
            scheduleWrite()
        }
        timer.tolerance = 15
        periodicTimer = timer
    }

    /// Capture and write the whole session right now. An empty capture is
    /// never written: it happens mid-teardown when windows are already gone,
    /// and overwriting the last good snapshot then would defeat the point.
    static func writeNow() {
        pendingWrite?.cancel()
        pendingWrite = nil

        guard let appDelegate = NSApp.delegate as? AppDelegate,
              appDelegate.ghostty.config.windowSaveState != "never" else { return }

        let session = capture()
        guard !session.groups.isEmpty else { return }

        do {
            let data = try JSONEncoder().encode(session)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            let tabCount = session.groups.reduce(0) { $0 + $1.tabs.count }
            AgentChatRestore.debugLog(
                "snapshot: saved \(session.groups.count) window(s), \(tabCount) tab(s)")
        } catch {
            AgentChatRestore.debugLog("snapshot: save FAILED: \(error)")
            AppDelegate.logger.error("session snapshot save failed: \(error)")
        }
    }

    private static func capture() -> Session {
        var captured = Set<ObjectIdentifier>()
        var groups: [Group] = []

        for controller in TerminalController.all {
            guard let window = controller.window,
                  !captured.contains(ObjectIdentifier(window)) else { continue }

            let tabWindows = window.tabGroup?.windows ?? [window]
            var tabs: [Tab] = []
            for tabWindow in tabWindows {
                captured.insert(ObjectIdentifier(tabWindow))
                guard let tabController = tabWindow.windowController as? TerminalController
                else { continue }

                tabs.append(Tab(
                    state: TerminalRestorableState(from: tabController),
                    frame: tabWindow.frame,
                    isSelected: tabWindow.tabGroup?.selectedWindow === tabWindow,
                    isKey: tabWindow.isKeyWindow))
            }

            if !tabs.isEmpty { groups.append(Group(tabs: tabs)) }
        }

        return Session(groups: groups)
    }

    // MARK: - Restoring

    /// Rebuild the previous session when this launch restored no terminal at
    /// all. Returns how many windows (tabs included) were reopened; zero means
    /// the caller should open its usual initial window.
    static func restoreIfNeeded(_ ghostty: Ghostty.App) -> Int {
        guard TerminalController.all.isEmpty else { return 0 }
        guard let appDelegate = NSApp.delegate as? AppDelegate,
              appDelegate.ghostty.config.windowSaveState != "never" else { return 0 }

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            AgentChatRestore.debugLog("snapshot: nothing restored by macOS and no snapshot file")
            return 0
        }

        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < maxAge else {
            AgentChatRestore.debugLog("snapshot: file is older than \(Int(maxAge))s; ignoring it")
            try? fileManager.removeItem(at: url)
            return 0
        }

        // Move the file aside before decoding: decoding creates live terminal
        // surfaces, and if that ever crashes, the next launch must find no
        // snapshot instead of crashing the same way forever.
        let session: Session
        do {
            try? fileManager.removeItem(at: restoringURL)
            try fileManager.moveItem(at: url, to: restoringURL)
            session = try JSONDecoder().decode(
                Session.self,
                from: Data(contentsOf: restoringURL))
        } catch {
            AgentChatRestore.debugLog("snapshot: restore FAILED to decode: \(error)")
            AppDelegate.logger.error("session snapshot decode failed: \(error)")
            return 0
        }

        var restoredWindows = 0
        var keyWindow: NSWindow?

        for group in session.groups {
            var previousTabWindow: NSWindow?
            var selectedWindow: NSWindow?

            for tab in group.tabs {
                let controller = TerminalController(ghostty, withSurfaceTree: tab.state.surfaceTree)
                guard let window = controller.window else {
                    AgentChatRestore.debugLog("snapshot: restore skipped a tab whose window did not load")
                    continue
                }

                apply(tab.state, to: controller, window: window)

                if let previousTabWindow {
                    previousTabWindow.addTabbedWindowSafely(window, ordered: .above)
                } else {
                    window.setFrame(tab.frame, display: false)
                    window.constrainToScreen()
                    controller.showWindow(nil)
                }

                if tab.isSelected { selectedWindow = window }
                if tab.isKey { keyWindow = window }
                previousTabWindow = window
                restoredWindows += 1
            }

            selectedWindow?.makeKeyAndOrderFront(nil)
        }

        keyWindow?.makeKeyAndOrderFront(nil)
        try? fileManager.removeItem(at: restoringURL)
        AgentChatRestore.debugLog(
            "snapshot: rebuilt \(restoredWindows) window(s) in \(session.groups.count) group(s)")

        // Record the rebuilt session promptly so an update that restarts the
        // app again soon after launch already has something to restore from.
        if restoredWindows > 0 { scheduleWrite() }
        return restoredWindows
    }

    /// The same state application the system restoration path performs in
    /// `TerminalWindowRestoration.restoreWindow`.
    private static func apply(
        _ state: TerminalRestorableState,
        to controller: TerminalController,
        window: NSWindow
    ) {
        if let terminalWindow = window as? TerminalWindow {
            if let tabColor = state.tabColor {
                terminalWindow.tabColor = tabColor
            }
            if let tabBackgroundColor = state.tabBackgroundColor {
                terminalWindow.tabBackgroundColor = tabBackgroundColor
            }
            if let tabTextColor = state.tabTextColor {
                terminalWindow.tabTextColor = tabTextColor
            }
        }

        controller.titleOverride = state.titleOverride

        if let focusedStr = state.focusedSurface {
            for view in controller.surfaceTree where view.id.uuidString == focusedStr {
                controller.focusedSurface = view
                TerminalWindowRestoration.restoreFocus(to: view, inWindow: window)
                break
            }
        }

        // Native fullscreen is left to AppKit on the system path; here there
        // is no AppKit state, so such a window reopens as a normal window at
        // its saved frame rather than silently taking over a screen.
        if let mode = state.effectiveFullscreenMode, mode != .native {
            controller.toggleFullscreen(mode: mode)
        }
    }
}
