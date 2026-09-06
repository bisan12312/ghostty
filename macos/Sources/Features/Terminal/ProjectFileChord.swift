#if os(macOS)
import AppKit
import Carbon
import OSLog
import SwiftUI

/// Command+F project file search: hold Command, press F, keep typing the
/// file's name, and let go of Command — the best match opens in a terminal
/// to the right of the focused one (the same split Command+\ makes), showing
/// the file in a read-only vim with syntax colours and line numbers.
///
/// Two phases share one overlay:
///
/// - `held`: Command is still down since the Command+F. Letters typed now
///   are the query (each one is swallowed here, so Command+O, Command+D and
///   Command+1…8 cannot fire mid-search) and releasing Command opens the
///   first match. A tap of Command+F with nothing typed just leaves the
///   overlay open.
/// - `typing`: Command was released without a match to open, or the search
///   was started from the File menu. Keys type normally — spaces included,
///   which Command+Space never delivers because Spotlight owns it — the
///   arrows move the selection, Return opens it and Escape cancels.
///   Pressing Command+F again re-arms the hold-to-open behaviour.
///
/// This is in-app only, so a local `NSEvent` monitor is enough: it runs
/// before menu key equivalents and before the terminal sees the key. A
/// watchdog polls the hardware modifier state while the chord is held, so a
/// Command release that never arrives as an event (Spotlight took the focus,
/// the app was deactivated) cannot leave the overlay eating keystrokes.
final class ProjectFileChord {
    static let shared = ProjectFileChord()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: String(describing: ProjectFileChord.self)
    )

    /// How many matches the overlay lists.
    static let resultLimit = 8

    /// The overlay's window. The visible card is narrower; the margin holds
    /// its shadow and is transparent.
    /// Tall enough for both suggestion sections (six rows each plus their
    /// headers) without clipping; the visible card sizes itself inside it.
    private static let panelSize = NSSize(width: 680, height: 640)
    private static let panelTopInset: CGFloat = 8

    private static let heldWatchdogInterval: TimeInterval = 0.1
    private static let heldReleaseGraceTicks = 2
    /// A held chord may never outlive this; a Command key down for that long
    /// is stuck hardware, not a search.
    private static let maxHeldLifetime: TimeInterval = 30

    private static let queryPunctuation: Set<Character> = [
        " ", ".", "-", "_", "/", "+", "@", "~", "(", ")", "[", "]", ",", "'", "#", "&", "=",
    ]

    private enum Phase {
        case idle
        case held
        case typing
        /// The search ended while Command was still physically down. Every
        /// key is swallowed until Command comes back up.
        ///
        /// Without this the letters still being typed are delivered as
        /// Command shortcuts — Command+D opens the Fix the Terminal sheet,
        /// Command+O the project picker, Command+W closes the tab. Typing
        /// "zzdzzoww" into a search that had just been cancelled did exactly
        /// that, and the modal sheet then swallowed everything after it.
        case draining
    }

    private var phase: Phase = .idle

    private let model = ProjectFileSearchModel()
    private var panel: ProjectFilePanel?
    private var hostingView: NSHostingView<ProjectFileSearchView>?

    private weak var controller: BaseTerminalController?
    private weak var anchorWindow: NSWindow?
    private var projectRoot: URL?

    private var index: ProjectFileIndex?
    private var indexGeneration = 0

    /// How often each file of the current project has been opened from here,
    /// read once when the search starts.
    private var openCounts: [String: Int] = [:]
    /// Command was released before the file list arrived; open the first
    /// match as soon as it does.
    private var openOnIndex = false
    /// The last listing per project, shown instantly while a fresh listing
    /// runs in the background.
    private var indexCache: [URL: ProjectFileIndex] = [:]

    /// Key codes whose key-down was swallowed, so the matching key-up never
    /// reaches the terminal alone.
    private var swallowedKeyCodes: Set<UInt16> = []

    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    private var heldWatchdog: Timer?
    private var heldStartedAt: TimeInterval = 0
    private var commandUpTicks = 0

    private init() {}

    // MARK: Lifecycle

    /// Installs the event monitor. Safe to call more than once.
    func enable() {
        guard monitor == nil else { return }

        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }

        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.cancel(reason: "the app was deactivated")
            },
            center.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self, let window = notification.object as? NSWindow,
                      window === self.anchorWindow else { return }
                // A chord whose Command is still down keeps going: key focus
                // moves on its own when a split closes or a panel orders in,
                // and ending here mid-word is what turned the rest of the
                // user's typing into shortcuts.
                guard self.phase != .held else { return }
                self.cancel(reason: "its terminal window lost focus")
            },
            center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self, let window = notification.object as? NSWindow,
                      window === self.anchorWindow else { return }
                self.cancel(reason: "its terminal window closed")
            },
        ]

        Self.logger.info("project file chord: enabled")
    }

    // MARK: Starting and stopping

    /// Opens the search for `controller`'s tab. `commandHeld` is true when
    /// Command+F started it and Command is still down.
    ///
    /// A project that cannot be resolved is reported *inside* the overlay,
    /// never as an alert sheet. The keys of a held chord are only swallowed
    /// while the chord is live, so bailing out here would deliver the letters
    /// still being typed as Command shortcuts — which is how a test typing
    /// "buildnu" pressed Command+D and left a Fix the Terminal sheet across
    /// the window. A sheet is also modal, so it would eat every following
    /// keystroke rather than just one.
    func begin(in controller: BaseTerminalController, commandHeld: Bool) {
        if phase != .idle {
            end()
        }

        guard let window = controller.window else {
            present(ProjectFileFinderError.noTerminalWindow, in: nil)
            return
        }

        var root: URL?
        var failure: String?
        do {
            root = try controller.projectFileSearchRoot()
        } catch {
            failure = error.localizedDescription
        }

        self.controller = controller
        anchorWindow = window
        projectRoot = root
        phase = commandHeld ? .held : .typing
        openOnIndex = false
        model.reset(projectName: root.map { ProjectTabTitle.name(for: $0) } ?? "")

        openCounts = [:]
        if let root {
            index = indexCache[root]
            if index == nil {
                model.status = "Listing the files in \(model.projectName)…"
            }
            do {
                openCounts = try ProjectFileOpenStore(userDefaults: .ghostty).counts(for: root)
            } catch {
                // A damaged count list must not stop the search; it only
                // costs the "most opened" section.
                Self.logger.error(
                    "project file chord: \(error.localizedDescription, privacy: .public)")
            }
            refreshResults()
        } else {
            model.status = failure
        }

        showPanel(over: window, backgroundColor: controller.ghostty.config.backgroundColor)
        if commandHeld {
            startHeldWatchdog()
        }
        if let root {
            loadIndex(root: root)
        }

        if let root {
            Self.logger.info(
                "project file chord: searching \(root.path, privacy: .public) (\(commandHeld ? "command held" : "typing", privacy: .public))")
        } else {
            Self.logger.warning(
                "project file chord: no project to search: \(failure ?? "unknown", privacy: .public)")
        }
    }

    private func cancel(reason: String) {
        guard phase != .idle, phase != .draining else { return }
        Self.logger.info("project file chord: cancelled, \(reason, privacy: .public)")
        end()
    }

    /// Clears the search.
    ///
    /// The one invariant every exit obeys: **never go idle while Command is
    /// still physically down.** Whatever ends the search — a file opening, a
    /// cancel, the lifetime cap, a watchdog that briefly misread the modifier
    /// state — the user may still be holding Command and typing, and an idle
    /// chord hands those letters to the app as shortcuts (Command+D opened
    /// the Fix the Terminal sheet twice while testing this). Draining instead
    /// swallows them until Command actually comes up.
    private func end() {
        let commandStillHeld = NSEvent.modifierFlags.contains(.command)
        phase = commandStillHeld ? .draining : .idle

        hidePanel()
        controller = nil
        anchorWindow = nil
        projectRoot = nil
        index = nil
        openCounts = [:]
        openOnIndex = false
        model.reset(projectName: "")

        if commandStillHeld {
            startHeldWatchdog()
        } else {
            stopHeldWatchdog()
        }
    }

    // MARK: File list

    private func loadIndex(root: URL) {
        indexGeneration += 1
        let generation = indexGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            // Both the listing and the index build (which stats every file for
            // the "recently edited" list) happen here, off the main thread.
            let result = Result {
                ProjectFileIndex(paths: try ProjectFileLister.list(root: root), root: root)
            }
            DispatchQueue.main.async { [weak self] in
                self?.indexDidLoad(result, root: root, generation: generation)
            }
        }
    }

    private func indexDidLoad(_ result: Result<ProjectFileIndex, Error>, root: URL, generation: Int) {
        switch result {
        case .failure(let error):
            guard generation == indexGeneration, phase != .idle else { return }
            let window = anchorWindow
            end()
            present(error, in: window)

        case .success(let loaded):
            indexCache[root] = loaded
            guard generation == indexGeneration, phase != .idle else { return }
            Self.logger.info(
                "project file chord: \(loaded.files.count, privacy: .public) files in \(root.path, privacy: .public)")
            index = loaded
            model.status = nil
            refreshResults()
            if openOnIndex {
                openOnIndex = false
                if let first = model.results.first {
                    open(first.match)
                } else {
                    NSSound.beep()
                }
            }
        }
    }

    private func refreshResults() {
        // Nothing to search: the overlay is showing why, and that message
        // must survive every keystroke.
        guard projectRoot != nil else { return }

        model.selectedIndex = 0

        let query = model.query.trimmingCharacters(in: .whitespaces)
        guard let index else {
            model.results = []
            return
        }

        // Nothing typed yet: offer where the work has been happening.
        guard !query.isEmpty else {
            model.results = ProjectFileSuggestions.build(index: index, openCounts: openCounts)
            model.status = nil
            return
        }

        model.results = ProjectFileMatcher
            .matches(for: query, in: index, limit: Self.resultLimit)
            .map { ProjectFileListing(match: $0) }
        model.status = model.results.isEmpty
            ? "No file in \(model.projectName) matches “\(query)”"
            : nil
    }

    // MARK: Opening

    private func openSelection() {
        guard model.results.indices.contains(model.selectedIndex) else {
            NSSound.beep()
            return
        }
        open(model.results[model.selectedIndex].match)
    }

    private func open(_ match: ProjectFileMatch) {
        guard let controller, let projectRoot else {
            end()
            return
        }

        let fileURL = projectRoot.appendingPathComponent(match.relativePath)
        let window = anchorWindow
        do {
            try ProjectFileOpenStore(userDefaults: .ghostty)
                .record(match.relativePath, in: projectRoot)
        } catch {
            // Counting is a convenience; failing to count must not stop the
            // file from opening.
            Self.logger.error(
                "project file chord: could not count this open: \(error.localizedDescription, privacy: .public)")
        }
        end()

        Self.logger.info("project file chord: opening \(fileURL.path, privacy: .public)")
        do {
            try controller.openProjectFileInSplitRight(fileURL, projectRoot: projectRoot)
        } catch {
            present(error, in: window)
        }
    }

    private func present(_ error: Error, in window: NSWindow?) {
        Self.logger.error("project file chord: \(error.localizedDescription, privacy: .public)")

        let alert = NSAlert()
        alert.messageText = "Couldn’t Open a Project File"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")

        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    // MARK: Events

    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyDown:
            return handleKeyDown(event)
        case .keyUp:
            if swallowedKeyCodes.remove(event.keyCode) != nil {
                return nil
            }
            return event
        case .flagsChanged:
            if !event.modifierFlags.contains(.command) {
                switch phase {
                case .held:
                    commandDidRelease()
                case .draining:
                    end()
                case .idle, .typing:
                    break
                }
            }
            return event
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            cancel(reason: "the mouse was clicked")
            return event
        default:
            return event
        }
    }

    private static func isTrigger(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        return modifiers == [.command]
            && !event.isARepeat
            && event.charactersIgnoringModifiers?.lowercased() == "f"
    }

    /// The character a key adds to the query, or nil when the key is not
    /// part of a file name (or carries modifiers that make it a shortcut).
    private static func queryCharacter(of event: NSEvent, phase: Phase) -> Character? {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let allowed: NSEvent.ModifierFlags = phase == .held ? [.command, .shift] : [.shift]
        guard modifiers.isSubset(of: allowed),
              let characters = event.charactersIgnoringModifiers,
              characters.count == 1,
              let character = characters.first,
              character.isLetter || character.isNumber || queryPunctuation.contains(character)
        else { return nil }

        return character
    }

    private func swallow(_ event: NSEvent) {
        swallowedKeyCodes.insert(event.keyCode)
    }

    /// The terminal Command+F searches from.
    ///
    /// `NSApp.keyWindow` alone is not enough: it is briefly nil while a split
    /// closes or the app is regaining focus, and a trigger that gives up
    /// there passes the keystroke on — leaving the user holding Command over
    /// a keyboard that is firing shortcuts instead of typing a file name.
    /// A window showing a modal sheet is skipped, and a key sheet stops the
    /// search from starting at all: the sheet owns the keyboard, and taking
    /// Command+F from it would swallow what the user types into its fields.
    private static func resolveController() -> BaseTerminalController? {
        if NSApp.keyWindow?.isSheet == true { return nil }

        for window in [NSApp.keyWindow, NSApp.mainWindow] {
            guard let window, window.attachedSheet == nil,
                  let controller = window.windowController as? BaseTerminalController
            else { continue }
            return controller
        }

        return NSApp.orderedWindows
            .lazy
            .filter { $0.isVisible && $0.attachedSheet == nil }
            .compactMap { $0.windowController as? BaseTerminalController }
            .first
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        if phase == .draining {
            swallow(event)
            return nil
        }

        if phase == .idle {
            guard Self.isTrigger(event),
                  let controller = Self.resolveController()
            else { return event }
            swallow(event)
            begin(in: controller, commandHeld: true)
            return nil
        }

        // Command+F while the overlay is already up: start a fresh search and
        // hold Command again, so letting go opens the first match. The query
        // is cleared because Command+F means "search for something", and
        // keeping it silently appended the next word to the last one.
        if phase == .typing, Self.isTrigger(event) {
            swallow(event)
            if let controller {
                begin(in: controller, commandHeld: true)
            } else {
                cancel(reason: "its terminal is gone")
            }
            return nil
        }

        switch Int(event.keyCode) {
        case kVK_Escape:
            swallow(event)
            cancel(reason: "Escape")
            return nil
        case kVK_Return, kVK_ANSI_KeypadEnter:
            swallow(event)
            openSelection()
            return nil
        case kVK_UpArrow:
            swallow(event)
            model.moveSelection(by: -1)
            return nil
        case kVK_DownArrow:
            swallow(event)
            model.moveSelection(by: 1)
            return nil
        case kVK_Delete:
            swallow(event)
            if !model.query.isEmpty {
                model.query.removeLast()
                refreshResults()
            }
            return nil
        default:
            break
        }

        if let character = Self.queryCharacter(of: event, phase: phase) {
            swallow(event)
            model.query.append(character)
            refreshResults()
            return nil
        }

        switch phase {
        case .held:
            // Anything else while Command is held is not a shortcut the user
            // meant; swallowing it keeps a stray Command+\ from splitting the
            // terminal mid-search.
            swallow(event)
            return nil
        case .typing:
            // A real shortcut ends the search and is delivered normally.
            let modifiers = event.modifierFlags.intersection([.command, .control])
            if !modifiers.isEmpty {
                cancel(reason: "a shortcut was pressed")
                return event
            }
            swallow(event)
            return nil
        case .idle, .draining:
            return event
        }
    }

    private func commandDidRelease() {
        stopHeldWatchdog()
        guard phase == .held else { return }

        guard projectRoot != nil else {
            // There is no project to open anything from; the overlay has
            // already said so.
            end()
            return
        }

        if model.query.trimmingCharacters(in: .whitespaces).isEmpty {
            // A plain Command+F tap: stay open and take typed input.
            phase = .typing
            return
        }

        if index == nil {
            // The file list is still being read; open the first match once
            // it lands so the release still opens something.
            openOnIndex = true
            phase = .typing
            return
        }

        if let first = model.results.first {
            open(first.match)
        } else {
            NSSound.beep()
            phase = .typing
        }
    }

    // MARK: Held watchdog

    /// Runs only while Command is held: drops the chord within ~200ms of the
    /// key actually coming up even when the release event never arrives.
    private func startHeldWatchdog() {
        heldStartedAt = ProcessInfo.processInfo.systemUptime
        commandUpTicks = 0
        guard heldWatchdog == nil else { return }

        let timer = Timer(
            timeInterval: Self.heldWatchdogInterval,
            repeats: true
        ) { [weak self] _ in
            self?.heldWatchdogTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        heldWatchdog = timer
    }

    private func stopHeldWatchdog() {
        heldWatchdog?.invalidate()
        heldWatchdog = nil
        commandUpTicks = 0
    }

    private func heldWatchdogTick() {
        guard phase == .held || phase == .draining else {
            stopHeldWatchdog()
            return
        }

        if ProcessInfo.processInfo.systemUptime - heldStartedAt >= Self.maxHeldLifetime {
            Self.logger.warning("project file chord: Command held past the lifetime cap; dropping the search")
            end()
            return
        }

        if NSEvent.modifierFlags.contains(.command) {
            commandUpTicks = 0
            return
        }

        commandUpTicks += 1
        guard commandUpTicks >= Self.heldReleaseGraceTicks else { return }

        Self.logger.warning("project file chord: Command release was never seen; treating it as released")
        if phase == .draining {
            end()
        } else {
            commandDidRelease()
        }
    }

    // MARK: Overlay

    private func showPanel(over window: NSWindow, backgroundColor: Color) {
        let panel: ProjectFilePanel
        let hostingView: NSHostingView<ProjectFileSearchView>
        if let existingPanel = self.panel, let existingHostingView = self.hostingView {
            panel = existingPanel
            hostingView = existingHostingView
        } else {
            panel = ProjectFilePanel(
                contentRect: NSRect(origin: .zero, size: Self.panelSize),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none

            hostingView = NSHostingView(
                rootView: ProjectFileSearchView(model: model, backgroundColor: backgroundColor))
            hostingView.frame = NSRect(origin: .zero, size: Self.panelSize)
            hostingView.autoresizingMask = [.width, .height]
            panel.contentView = hostingView

            self.panel = panel
            self.hostingView = hostingView
        }

        hostingView.rootView = ProjectFileSearchView(model: model, backgroundColor: backgroundColor)

        if let contentView = window.contentView {
            let contentFrame = window.convertToScreen(contentView.frame)
            panel.setFrameOrigin(NSPoint(
                x: contentFrame.midX - Self.panelSize.width / 2,
                y: contentFrame.maxY - Self.panelSize.height - Self.panelTopInset))
        }

        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
    }

    private func hidePanel() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }
}

/// The overlay never takes key focus: the terminal keeps it and the chord's
/// monitor sees the keys first.
private final class ProjectFilePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class ProjectFileSearchModel: ObservableObject {
    @Published var query = ""
    @Published var projectName = ""
    @Published var results: [ProjectFileListing] = []
    @Published var selectedIndex = 0
    @Published var status: String?

    func reset(projectName: String) {
        query = ""
        results = []
        selectedIndex = 0
        status = nil
        self.projectName = projectName
    }

    func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + results.count) % results.count
    }
}

struct ProjectFileSearchView: View {
    @ObservedObject var model: ProjectFileSearchModel
    var backgroundColor: Color

    private static let cardWidth: CGFloat = 600

    var body: some View {
        let scheme: ColorScheme = OSColor(backgroundColor).isLightColor ? .light : .dark

        VStack {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 18, weight: .light))
                        .foregroundStyle(.secondary)
                    if model.query.isEmpty {
                        Text("Type a file name…")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(model.query)
                            .font(.system(size: 20, weight: .light))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 2, height: 22)
                    Spacer(minLength: 12)
                    Text(model.projectName)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .frame(height: 48)

                Divider()

                if let status = model.status {
                    Text(status)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }

                if !model.results.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.results.enumerated()), id: \.offset) { index, listing in
                            if let header = listing.sectionHeader {
                                Text(header.uppercased())
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.top, index == 0 ? 2 : 8)
                                    .padding(.bottom, 2)
                            }
                            ProjectFileRow(listing: listing, isSelected: index == model.selectedIndex)
                        }
                    }
                    .padding(8)
                }

                Divider()

                Text("↩ open   ·   release ⌘ opens the first match   ·   ↑↓ choose   ·   esc cancel")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
            .frame(width: Self.cardWidth)
            .background(
                ZStack {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                    Rectangle()
                        .fill(backgroundColor)
                        .blendMode(.color)
                }
                    .compositingGroup()
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(nsColor: .tertiaryLabelColor).opacity(0.75))
            )
            .shadow(radius: 32, x: 0, y: 12)
            .padding(.horizontal, 40)
            .padding(.top, 16)
            .padding(.bottom, 40)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, scheme)
    }
}

private struct ProjectFileRow: View {
    let listing: ProjectFileListing
    let isSelected: Bool

    private var match: ProjectFileMatch { listing.match }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .foregroundStyle(.secondary)
            nameText
                .font(.system(size: 14, design: .monospaced))
                .lineLimit(1)
            if !match.directory.isEmpty {
                Text(match.directory)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let detail = listing.detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.25) : Color.clear)
        )
    }

    /// The file name with the matched prefix emphasised.
    private var nameText: Text {
        let name = match.name
        let prefixEnd = name.index(
            name.startIndex,
            offsetBy: min(match.matchedPrefixLength, name.count))
        let prefix = String(name[name.startIndex..<prefixEnd])
        let rest = String(name[prefixEnd...])
        return Text(prefix).bold().foregroundColor(.accentColor) + Text(rest)
    }
}
#endif
