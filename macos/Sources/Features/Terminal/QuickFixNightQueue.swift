#if os(macOS)
import Foundation

/// Holds the Command+D requests that cannot start yet, and starts each one as
/// soon as the agent is free.
///
/// Two kinds of request wait here. The box offers to defer work to 2 AM,
/// because the agent rebuilds this app and restarts it, which is disruptive in
/// the middle of work. And a request typed while an agent is already running
/// waits its turn instead of being refused: one fixed tmux session name means
/// two agents would otherwise rebuild the same checkout at once, so the second
/// request is held and started when the first one's session disappears.
///
/// The waiting requests live in the workspace, next to the ones that ran
/// instantly, and the queue is drained from inside the app rather than by a
/// launchd job: a rebuild-and-restart only means anything while the app is
/// running, and keeping it here keeps every file this feature owns inside
/// `/Users/adamidrees/local terminal`.
///
/// Requests are queued as ordinary saved requests plus a `.due` sidecar holding
/// the epoch second they may start at — tonight's 2 AM, or right now for one
/// that is only waiting for the agent. Nothing is kept in memory, so a request
/// still runs after the app is restarted before its turn comes.
final class QuickFixNightQueue {
    static let shared = QuickFixNightQueue()

    static let directoryPath = QuickFixAgentLauncher.stateDirectoryPath + "/queue"

    /// The hour the deferred work starts. Late enough that the restart it ends
    /// with cannot interrupt anyone.
    static let hour = 2
    static let minute = 0

    /// How often the queue is checked. The due time is a "not before", not an
    /// appointment — a few seconds of slack at 2 AM costs nothing, and a slower
    /// timer would delay a request queued for a due time that has already
    /// passed (queued at 3 AM for the 2 AM that is now tomorrow).
    ///
    /// This is also the gap between one agent finishing and the next request
    /// starting, which is why it is seconds rather than the minute that the
    /// 2 AM run alone would need. Each check is a single `tmux has-session`.
    private static let pollInterval: TimeInterval = 15

    private var timer: Timer?
    private let launcher = QuickFixAgentLauncher()

    private var directory: URL {
        URL(fileURLWithPath: Self.directoryPath, isDirectory: true)
    }

    /// Where a waiting request can be found. The queue's own directory holds
    /// everything queued deliberately; the instant directory holds only a
    /// request that was saved to run now and then lost the agent to someone
    /// else. The queue directory is inside the instant one, and the directory
    /// listing is not recursive, so nothing is counted twice.
    private var searchDirectories: [URL] {
        [
            directory,
            URL(fileURLWithPath: QuickFixAgentLauncher.stateDirectoryPath, isDirectory: true),
        ]
    }

    private init() {}

    // MARK: Queueing

    /// What happened to a request the user asked to run now.
    enum Outcome {
        /// The agent was free and is working on it.
        case started(QuickFixRequest)
        /// An agent was busy, so it waits. `position` is 1 when it is next.
        case queued(position: Int)
    }

    /// Starts a request immediately, or puts it in line behind the agent that
    /// is already running.
    ///
    /// Refusing the request instead — which is what a busy agent used to do —
    /// threw away something the user had just typed, for a reason that
    /// resolves itself in a few minutes.
    func startNowOrQueue(request: String, imageURLs: [URL]) throws -> Outcome {
        if QuickFixAgentLauncher.sessionIsAlive() {
            let saved = try launcher.save(request: request, imageURLs: imageURLs, in: directory)
            return .queued(position: try markReadyNow(saved))
        }

        let saved = try launcher.save(request: request, imageURLs: imageURLs)
        do {
            try launcher.start(saved)
            return .started(saved)
        } catch QuickFixError.agentIsAlreadyRunning {
            // An agent claimed the socket between the check above and this
            // start — this queue's own drain timer is the likely one. The
            // request is already saved outside the queue directory, so it is
            // marked where it lies rather than moved; `dueRequests` looks in
            // both places for exactly this case.
            return .queued(position: try markReadyNow(saved))
        }
    }

    /// Marks an already-saved request as ready to start as soon as the agent
    /// is free, and returns how many requests are then waiting ahead of it
    /// plus itself — its position in the line.
    private func markReadyNow(_ saved: QuickFixRequest) throws -> Int {
        try writeDueTime(Date(), for: saved)
        return dueRequests().count
    }

    /// Saves a request to run tonight and returns when it will start.
    @discardableResult
    func enqueue(request: String, imageURLs: [URL]) throws -> Date {
        let due = try Self.nextRunTime(after: Date())
        let saved = try launcher.save(request: request, imageURLs: imageURLs, in: directory)
        try writeDueTime(due, for: saved)
        return due
    }

    /// Writes the sidecar that makes a saved request a waiting one.
    private func writeDueTime(_ due: Date, for saved: QuickFixRequest) throws {
        do {
            try String(Int(due.timeIntervalSince1970))
                .write(to: Self.dueURL(for: saved), atomically: true, encoding: .utf8)
        } catch {
            throw QuickFixError.promptCouldNotBeSaved(error.localizedDescription)
        }
    }

    /// The next 2 AM after a given moment.
    ///
    /// `Calendar` is asked rather than adding seconds by hand because the hour
    /// has to survive the clock changing: on the night the clocks go forward,
    /// 2 AM does not exist, and `.nextTime` takes the following moment instead
    /// of silently skipping a day.
    static func nextRunTime(after now: Date) throws -> Date {
        var components = DateComponents()
        components.hour = hour
        components.minute = minute
        components.second = 0

        guard let next = Calendar.current.nextDate(
            after: now,
            matching: components,
            matchingPolicy: .nextTime
        ) else {
            throw QuickFixError.nightTimeCouldNotBeComputed
        }

        return next
    }

    // MARK: Draining

    /// Starts watching the queue. Called once, as the app finishes launching.
    func startWatching() {
        guard timer == nil else { return }

        // `Timer(timeInterval:)` plus an explicit `.common` mode, not
        // `scheduledTimer`: the latter runs in the default mode only, so it
        // would stop firing for as long as a menu or a window resize is
        // holding the run loop in tracking mode.
        let timer = Timer(
            timeInterval: Self.pollInterval,
            repeats: true
        ) { [weak self] _ in
            self?.startDueRequest()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        // The app is often launched well after a due time passed — including
        // by the agent's own restart. Check once now instead of waiting out a
        // full interval.
        startDueRequest()
    }

    /// Starts the oldest request that is due, if the agent is free.
    ///
    /// Only one request starts per check: the agent rebuilds this checkout and
    /// restarts the app, so a second one running beside it would be building
    /// the same source at the same time. The rest keep their due time and go
    /// on the next poll after the running agent finishes.
    private func startDueRequest() {
        guard let due = dueRequests().first else { return }
        guard !QuickFixAgentLauncher.sessionIsAlive() else { return }

        // Marked as started before starting, not after: a start that throws
        // renames this to `.failed` below, while leaving it in place would
        // re-run the same request every minute if the app quit in between.
        let startedURL = Self.startedURL(for: due.request)
        do {
            try FileManager.default.moveItem(at: Self.dueURL(for: due.request), to: startedURL)
        } catch {
            Ghostty.logger.error(
                "quick-fix night queue could not claim \(due.request.promptURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }

        do {
            try launcher.start(due.request)
            Ghostty.logger.info(
                "quick-fix queue started \(due.request.promptURL.lastPathComponent, privacy: .public)")
        } catch QuickFixError.agentIsAlreadyRunning {
            // An agent started between the check above and this start. That is
            // not a failed request, it is a request whose turn has not come:
            // put its due marker back so the next poll tries again. Marking it
            // failed instead would drop work the user is waiting on.
            do {
                try FileManager.default.moveItem(at: startedURL, to: Self.dueURL(for: due.request))
            } catch {
                Ghostty.logger.error(
                    "quick-fix queue could not return \(due.request.promptURL.lastPathComponent, privacy: .public) to the line: \(error.localizedDescription, privacy: .public)")
            }
        } catch {
            // The failure is recorded beside the request rather than only
            // logged: unified logging is not where anyone looks for this, and
            // a silently dropped night request looks like the toggle never
            // worked at all.
            let failureURL = Self.failedURL(for: due.request)
            let reason = "\(Date()): \(error.localizedDescription)\n"
            try? reason.write(to: failureURL, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: startedURL)

            Ghostty.logger.error(
                "quick-fix night queue could not start \(due.request.promptURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Every queued request whose due time has arrived, oldest first.
    ///
    /// Two directories are searched: the queue's own, and the one instant
    /// requests are saved in — a request that lost the race for a free agent
    /// is marked where it already lies instead of being moved. Only a `.due`
    /// sidecar makes a request a waiting one, so the finished runs that fill
    /// the instant directory are ignored.
    private func dueRequests() -> [(request: QuickFixRequest, due: Date)] {
        var contents: [URL] = []
        for searched in searchDirectories {
            do {
                contents += try FileManager.default.contentsOfDirectory(
                    at: searched,
                    includingPropertiesForKeys: nil
                )
            } catch CocoaError.fileReadNoSuchFile {
                // Nothing has ever been queued there. Not worth reporting.
                continue
            } catch {
                Ghostty.logger.error(
                    "quick-fix queue could not read \(searched.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
        }

        let now = Date()
        return contents
            .filter { $0.pathExtension == "due" }
            .compactMap { dueURL -> (request: QuickFixRequest, due: Date)? in
                guard let due = readDueTime(dueURL) else { return nil }
                guard due <= now else { return nil }

                let promptPath = dueURL.path.replacingOccurrences(
                    of: ".due",
                    with: ".prompt.txt"
                )
                guard FileManager.default.isReadableFile(atPath: promptPath) else {
                    Ghostty.logger.error(
                        "quick-fix night queue has a due marker with no request: \(dueURL.lastPathComponent, privacy: .public)")
                    return nil
                }

                return (QuickFixRequest(promptURL: URL(fileURLWithPath: promptPath)), due)
            }
            .sorted { $0.due < $1.due }
    }

    private func readDueTime(_ url: URL) -> Date? {
        let contents: String
        do {
            contents = try String(contentsOf: url, encoding: .utf8)
        } catch {
            Ghostty.logger.error(
                "quick-fix night queue could not read \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }

        guard let seconds = TimeInterval(contents.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            Ghostty.logger.error(
                "quick-fix night queue found an unreadable due time in \(url.lastPathComponent, privacy: .public): \(contents, privacy: .public)")
            return nil
        }

        return Date(timeIntervalSince1970: seconds)
    }

    // MARK: Sidecar paths

    private static func sidecarURL(for request: QuickFixRequest, extension ext: String) -> URL {
        URL(fileURLWithPath: request.promptURL.path.replacingOccurrences(
            of: ".prompt.txt",
            with: ".\(ext)"))
    }

    private static func dueURL(for request: QuickFixRequest) -> URL {
        sidecarURL(for: request, extension: "due")
    }

    private static func startedURL(for request: QuickFixRequest) -> URL {
        sidecarURL(for: request, extension: "started")
    }

    private static func failedURL(for request: QuickFixRequest) -> URL {
        sidecarURL(for: request, extension: "failed")
    }
}
#endif
