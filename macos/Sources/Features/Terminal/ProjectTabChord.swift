#if os(macOS)
import AppKit
import Carbon
import CoreGraphics
import OSLog

/// Tab-held project switching: hold Tab and press a letter to jump to the
/// project tab whose name starts with that letter — from anywhere.
///
/// The Tab key becomes a chord modifier the same way tools like Karabiner
/// treat it: a Tab that is pressed and released alone still types a Tab (it
/// is delivered on release), but a letter pressed while Tab is held switches
/// to the matching project tab and both keys are swallowed. Holding Tab and
/// pressing several letters in a row jumps once per letter, and pressing the
/// same letter again cycles through tabs that share a first letter.
///
/// Two capture paths feed one state machine:
///
/// - A session-wide `CGEventTap`, which sees keystrokes no matter which app
///   is frontmost, so the chord works even while another app has focus. The
///   tap needs the Accessibility permission; without it creation fails, the
///   system permission prompt is raised once, and creation is retried on a
///   timer because a grant takes effect immediately (same strategy as
///   `GlobalEventTap`).
/// - A local `NSEvent` monitor used only while the tap is unavailable, so the
///   chord works inside Ghostty itself from the moment the app launches even
///   before the permission is granted. The monitor is removed as soon as the
///   tap comes up so no event is ever processed twice.
///
/// Only a completely unmodified Tab participates. Command+Tab (app switcher),
/// Shift+Tab (backtab), Control+Tab, and Option+Tab all pass through
/// untouched.
final class ProjectTabChord {
    static let shared = ProjectTabChord()

    fileprivate static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: String(describing: ProjectTabChord.self)
    )

    /// Marks keyboard events this class synthesizes (the replayed Tab), so
    /// the tap and monitor pass them through instead of re-intercepting them.
    private static let syntheticEventMarker: Int64 = 0x47_48_4F_53 // "GHOS"

    /// How often a live chord re-checks that Tab is still physically held.
    private static let pendingWatchdogInterval: TimeInterval = 0.1

    /// Consecutive watchdog ticks that must agree Tab is up before the chord is
    /// dropped. The hardware key state goes up a fraction of a millisecond
    /// before the matching key-up reaches the tap, so acting on a single tick
    /// would occasionally cancel a chord whose key-up is merely in flight — and
    /// for an un-fired chord that means a swallowed Tab is never replayed, i.e.
    /// a Tab the user typed just vanishes. Two ticks is far longer than that
    /// race and still recovers in a fifth of a second.
    private static let pendingReleaseGraceTicks = 2

    /// A chord may never outlive this, counted from the Tab press and never
    /// extended by the letters typed into it. Holding Tab this long is not a
    /// real chord, and an un-cancellable chord is what makes the keyboard feel
    /// dead, so the cap is the last line of defence rather than a nicety.
    private static let maxChordLifetime: TimeInterval = 6

    private enum State {
        case idle
        /// Tab is held. `chordFired` is true once a letter has been consumed,
        /// which means the Tab must never be replayed on release.
        case pending(chordFired: Bool)
    }

    private var state: State = .idle

    /// Key codes of letter key-downs we swallowed while Tab was held, so
    /// their orphan key-ups are swallowed too.
    private var swallowedKeyCodes: Set<Int64> = []

    /// The original Tab key-down, kept only by the local-monitor path so a
    /// tapped Tab can be replayed into the app on release.
    private var pendingLocalTabEvent: NSEvent?

    /// True while a replayed event is being re-dispatched through the app.
    private var isReplaying = false

    private var pendingWatchdog: Timer?

    /// Monotonic time the current chord's Tab went down (see `maxChordLifetime`).
    private var pendingStartedAt: TimeInterval = 0

    /// Consecutive watchdog ticks that have seen Tab physically up.
    private var tabReleasedTicks = 0

    private var eventTap: CFMachPort?
    private var tapRetryTimer: Timer?
    private var didPromptForAccessibility = false

    private var localMonitor: Any?

    private init() {}

    // MARK: Lifecycle

    /// Installs the local monitor immediately and starts trying to bring up
    /// the session-wide tap. Safe to call more than once.
    func enable() {
        // Ask for the hardware key state once here, on the main thread and well
        // away from the event path. The first such call in a process brings up
        // the window-server event-source connection, and that setup blocks on a
        // SkyLight mutex (`SLEventSourceKeyState` -> `CGSEventSourceForID`) that
        // can stay locked indefinitely. Blocking inside the tap callback would
        // stall the session's whole key stream — the keyboard would simply stop
        // responding — so the connection is warmed up front, where waiting is
        // harmless and every later call is a warm, sub-microsecond read.
        _ = Self.isTabPhysicallyDown()

        installLocalMonitorIfNeeded()

        if eventTap != nil { return }
        if tryEnableTap() { return }

        // Creation failed, which practically always means the Accessibility
        // permission is missing. Raise the system prompt once and retry on a
        // timer; a grant takes effect immediately, no relaunch needed.
        if !didPromptForAccessibility {
            didPromptForAccessibility = true
            let options = [
                kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true,
            ] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            Self.logger.warning(
                "project tab chord: no Accessibility permission, chord only works inside Ghostty until it is granted")
        }

        tapRetryTimer?.invalidate()
        tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            _ = self?.tryEnableTap()
        }
    }

    private func tryEnableTap() -> Bool {
        let eventMask = [
            CGEventType.keyDown,
            CGEventType.keyUp,
        ].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }

        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: projectTabChordEventHandler(proxy:type:cgEvent:userInfo:),
            userInfo: nil
        ) else { return false }

        self.eventTap = eventTap
        tapRetryTimer?.invalidate()
        tapRetryTimer = nil

        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            CFMachPortCreateRunLoopSource(nil, eventTap, 0),
            .commonModes
        )

        // The tap sees every event the local monitor would, including ones
        // destined for Ghostty itself. Both running at once would treat one
        // keystroke as two.
        removeLocalMonitor()

        Self.logger.info("project tab chord: session-wide event tap enabled")
        return true
    }

    fileprivate func reenableTapAfterSystemDisable() {
        guard let eventTap else { return }
        Self.logger.warning("project tab chord: event tap disabled by the system, re-enabling")
        // Keystrokes were delivered untapped while the tap was off, so a Tab
        // key-up in that window was never seen. Resuming from a half-finished
        // chord would swallow the next letters and switch tabs unasked.
        resetToIdle()
        CGEvent.tapEnable(tap: eventTap, enable: true)
    }

    private func installLocalMonitorIfNeeded() {
        guard localMonitor == nil, eventTap == nil else { return }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handleLocal(event)
        }
    }

    private func removeLocalMonitor() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        pendingLocalTabEvent = nil
    }

    // MARK: State machine

    private var isPending: Bool {
        if case .pending = state { return true }
        return false
    }

    private func beginPending() {
        state = .pending(chordFired: false)
        swallowedKeyCodes = []
        pendingStartedAt = ProcessInfo.processInfo.systemUptime
        startPendingWatchdog()
    }

    private func resetToIdle() {
        state = .idle
        swallowedKeyCodes = []
        pendingLocalTabEvent = nil
        stopPendingWatchdog()
    }

    /// Is the user's finger on Tab right now?
    ///
    /// `.hidSystemState` is the hardware itself. `.combinedSessionState` would
    /// fold in synthesized events, including the very Tab key-downs this class
    /// posts to replay a tapped Tab — which are posted without a matching
    /// key-up, so asking the combined state whether Tab is held risks being
    /// told "yes" because of our own replay.
    private static func isTabPhysicallyDown() -> Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Tab))
    }

    /// Runs only while a chord is live, and is the reason a lost key-up can no
    /// longer strand one: it drops the chord within ~200ms of the Tab actually
    /// being released, instead of waiting for the user to press another key.
    private func startPendingWatchdog() {
        tabReleasedTicks = 0
        guard pendingWatchdog == nil else { return }

        let timer = Timer(
            timeInterval: Self.pendingWatchdogInterval,
            repeats: true
        ) { [weak self] _ in
            self?.pendingWatchdogTick()
        }
        // Common modes: menus, window drags and sheets must not pause the one
        // timer that can end a chord.
        RunLoop.main.add(timer, forMode: .common)
        pendingWatchdog = timer
    }

    private func stopPendingWatchdog() {
        pendingWatchdog?.invalidate()
        pendingWatchdog = nil
        tabReleasedTicks = 0
    }

    private func pendingWatchdogTick() {
        guard isPending else {
            stopPendingWatchdog()
            return
        }

        if ProcessInfo.processInfo.systemUptime - pendingStartedAt >= Self.maxChordLifetime {
            Self.logger.warning(
                "project tab chord: chord held past its lifetime cap; dropping it")
            resetToIdle()
            return
        }

        if Self.isTabPhysicallyDown() {
            tabReleasedTicks = 0
            return
        }

        tabReleasedTicks += 1
        guard tabReleasedTicks >= Self.pendingReleaseGraceTicks else { return }

        Self.logger.warning(
            "project tab chord: Tab key-up was never seen; dropping the stale pending chord")
        resetToIdle()
    }

    /// The single chord letter carried by a key event, or nil when the event
    /// is not a plain letter/digit press.
    private func chordCharacter(of event: NSEvent) -> Character? {
        guard let characters = event.charactersIgnoringModifiers,
              characters.count == 1,
              let character = characters.first,
              character.isLetter || character.isNumber
        else { return nil }

        return character
    }

    private func hasChordBreakingModifiers(_ flags: NSEvent.ModifierFlags) -> Bool {
        !flags.isDisjoint(with: [.command, .control, .option, .shift])
    }

    /// Drops a `.pending` chord whose Tab is no longer physically held.
    ///
    /// The state machine leaves `.pending` when it *sees* the Tab key-up, but
    /// that key-up can genuinely never arrive: the system disables a tap whose
    /// callback ran long (switching tabs activates a window, which is exactly
    /// that kind of work) and events flow untapped until it is re-enabled, and
    /// the local monitor only sees events while Ghostty is active. A chord left
    /// stuck `.pending` swallows every following letter key-down and fires a
    /// project switch for it, so the keyboard goes dead and windows change on
    /// their own.
    ///
    /// The hardware key state is the authoritative answer and needs no
    /// permission, so consult it instead of trusting that no event was lost.
    /// This runs before every key-down as a first line of defence; the pending
    /// watchdog catches the same staleness without needing a keystroke at all.
    private func clearPendingIfTabReleased() {
        guard isPending, !Self.isTabPhysicallyDown() else { return }

        Self.logger.warning(
            "project tab chord: Tab key-up was never seen; dropping the stale pending chord")
        resetToIdle()
    }

    // MARK: Session-wide tap path

    /// Handles one tapped event. Returning nil swallows the event.
    fileprivate func handleTapped(
        _ cgEvent: CGEvent,
        type: CGEventType,
        proxy: CGEventTapProxy
    ) -> Unmanaged<CGEvent>? {
        let passthrough = Unmanaged.passUnretained(cgEvent)

        // Never touch our own replayed events.
        if cgEvent.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventMarker {
            return passthrough
        }

        let keyCode = cgEvent.getIntegerValueField(.keyboardEventKeycode)
        let tabKeyCode = Int64(kVK_Tab)

        // Key-ups are resolved from the key code alone, before anything that can
        // fail: the Tab key-up is what ends a chord, and letting a failed
        // `NSEvent` conversion skip it would leave the chord live with no Tab
        // held — the exact state that eats every following keystroke.
        if type == .keyUp {
            if keyCode == tabKeyCode {
                switch state {
                case .pending(chordFired: false):
                    // A plain Tab tap: replay the press in full and swallow the
                    // real release, which the replay has already accounted for.
                    postSyntheticTab(via: proxy)
                    resetToIdle()
                    return nil
                case .pending(chordFired: true):
                    resetToIdle()
                    return nil
                case .idle:
                    return passthrough
                }
            }

            if swallowedKeyCodes.remove(keyCode) != nil {
                return nil
            }
            return passthrough
        }

        // A chord can only be live while Tab is actually held down. Checked
        // before the conversion below so a key-down we cannot inspect still
        // cannot leave a dead chord armed.
        clearPendingIfTabReleased()

        guard let event = NSEvent(cgEvent: cgEvent) else { return passthrough }

        switch type {
        case .keyDown:
            if keyCode == tabKeyCode {
                if hasChordBreakingModifiers(event.modifierFlags) {
                    // Command+Tab and friends: abort any chord and stay out
                    // of the way entirely.
                    if isPending {
                        postSyntheticTab(via: proxy)
                        resetToIdle()
                    }
                    return passthrough
                }
                if event.isARepeat {
                    return isPending ? nil : passthrough
                }
                beginPending()
                return nil
            }

            guard isPending else { return passthrough }

            if !hasChordBreakingModifiers(event.modifierFlags),
               let character = chordCharacter(of: event) {
                if event.isARepeat {
                    return nil
                }
                state = .pending(chordFired: true)
                swallowedKeyCodes.insert(keyCode)
                DispatchQueue.main.async {
                    ProjectTabChord.switchToProjectTab(startingWith: character)
                }
                return nil
            }

            // Any other key while Tab is held: this was not a chord. Deliver
            // the held Tab first so the target app sees the true order.
            postSyntheticTab(via: proxy)
            resetToIdle()
            return passthrough

        default:
            return passthrough
        }
    }

    /// Replays the swallowed Tab as a *complete* press: a key-down immediately
    /// followed by its matching key-up.
    ///
    /// Posting only the key-down — as this did until it wedged the keyboard —
    /// leaves a Tab that nothing ever releases unless a real Tab key-up happens
    /// to follow. Only one of the three call sites guarantees that. The other
    /// two pass a real key event through straight after the replay, so the
    /// single real key-up that eventually arrives balances the *real* press and
    /// the synthesized one stays down forever.
    ///
    /// A Tab stuck down in the session's combined key state is not cosmetic: it
    /// is the condition this whole class treats as "a chord is being typed", so
    /// every following letter is swallowed and routed to a project switch. The
    /// keyboard simply stops working, and no watchdog here can see it because
    /// `isTabPhysicallyDown` deliberately reads the *hardware* state, which
    /// correctly says the key is up. Emitting both edges keeps the replay
    /// self-contained and impossible to leave half-finished.
    private func postSyntheticTab(via proxy: CGEventTapProxy) {
        for isKeyDown in [true, false] {
            guard let synthetic = CGEvent(
                keyboardEventSource: nil,
                virtualKey: CGKeyCode(kVK_Tab),
                keyDown: isKeyDown
            ) else {
                Self.logger.error(
                    "project tab chord: could not synthesize Tab \(isKeyDown ? "key-down" : "key-up") for replay")
                return
            }
            synthetic.flags = []
            synthetic.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
            synthetic.tapPostEvent(proxy)
        }
    }

    // MARK: Local-monitor fallback path (inside Ghostty only)

    private func handleLocal(_ event: NSEvent) -> NSEvent? {
        if isReplaying { return event }

        switch event.type {
        case .keyDown:
            // A chord can only be live while Tab is actually held down.
            clearPendingIfTabReleased()

            if event.keyCode == UInt16(kVK_Tab) {
                if hasChordBreakingModifiers(event.modifierFlags) {
                    if isPending {
                        replayLocalTabDown()
                        resetToIdle()
                    }
                    return event
                }
                if event.isARepeat {
                    return isPending ? nil : event
                }
                beginPending()
                pendingLocalTabEvent = event
                return nil
            }

            guard isPending else { return event }

            if !hasChordBreakingModifiers(event.modifierFlags),
               let character = chordCharacter(of: event) {
                if event.isARepeat {
                    return nil
                }
                state = .pending(chordFired: true)
                pendingLocalTabEvent = nil
                swallowedKeyCodes.insert(Int64(event.keyCode))
                DispatchQueue.main.async {
                    ProjectTabChord.switchToProjectTab(startingWith: character)
                }
                return nil
            }

            replayLocalTabDown()
            resetToIdle()
            return event

        case .keyUp:
            if event.keyCode == UInt16(kVK_Tab) {
                switch state {
                case .pending(chordFired: false):
                    replayLocalTabDown()
                    resetToIdle()
                    return event
                case .pending(chordFired: true):
                    resetToIdle()
                    return nil
                case .idle:
                    return event
                }
            }

            if swallowedKeyCodes.remove(Int64(event.keyCode)) != nil {
                return nil
            }
            return event

        default:
            return event
        }
    }

    /// Re-dispatches the swallowed Tab key-down directly through the app so
    /// the focused terminal still receives a normal Tab press.
    private func replayLocalTabDown() {
        guard let pendingLocalTabEvent else { return }
        self.pendingLocalTabEvent = nil

        isReplaying = true
        defer { isReplaying = false }
        NSApp.sendEvent(pendingLocalTabEvent)
    }

    // MARK: Switching

    /// Jumps to the project tab whose pinned name starts with `letter`,
    /// activating Ghostty first when another app is frontmost. When several
    /// tabs match, repeated presses cycle through them in tab order.
    static func switchToProjectTab(startingWith letter: Character) {
        let orderedWindows = orderedTerminalWindows()
        let target = String(letter).folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: nil)

        let matches = orderedWindows.filter { window in
            guard let firstCharacter = tabName(of: window)?
                .trimmingCharacters(in: .whitespaces).first
            else { return false }
            return String(firstCharacter).folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: nil) == target
        }

        guard !matches.isEmpty else {
            logger.notice(
                "project tab chord: no project tab starts with '\(String(letter), privacy: .public)'")
            NSSound.beep()
            return
        }

        // Cycle when the frontmost tab already matches; otherwise take the
        // first match.
        let targetWindow: NSWindow
        if let keyWindow = NSApp.keyWindow,
           let currentIndex = matches.firstIndex(of: keyWindow) {
            targetWindow = matches[(currentIndex + 1) % matches.count]
        } else {
            targetWindow = matches[0]
        }

        if targetWindow.isMiniaturized {
            targetWindow.deminiaturize(nil)
        }
        targetWindow.makeKeyAndOrderFront(nil)
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Every terminal tab window, in tab-bar order, across all windows.
    private static func orderedTerminalWindows() -> [NSWindow] {
        var seenGroups: Set<ObjectIdentifier> = []
        var ordered: [NSWindow] = []

        for controller in TerminalController.all {
            guard let window = controller.window else { continue }
            if let tabGroup = window.tabGroup {
                let groupID = ObjectIdentifier(tabGroup)
                guard !seenGroups.contains(groupID) else { continue }
                seenGroups.insert(groupID)
                ordered.append(contentsOf: tabGroup.windows.filter {
                    $0.windowController is TerminalController
                })
            } else {
                ordered.append(window)
            }
        }

        return ordered
    }

    /// The name a tab is aimed at by: the user's typed title override first,
    /// then the pinned project name, then whatever the window currently shows.
    private static func tabName(of window: NSWindow) -> String? {
        guard let controller = window.windowController as? TerminalController else {
            return window.title
        }
        return controller.titleOverride ?? controller.projectTitle ?? window.title
    }
}

private func projectTabChordEventHandler(
    proxy: CGEventTapProxy,
    type: CGEventType,
    cgEvent: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // macOS disables a tap whose callback is too slow (or on other internal
    // conditions) and announces it with these event types; re-enable or the
    // tap stays dead forever.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        ProjectTabChord.shared.reenableTapAfterSystemDisable()
        return Unmanaged.passUnretained(cgEvent)
    }

    return ProjectTabChord.shared.handleTapped(cgEvent, type: type, proxy: proxy)
}
#endif
