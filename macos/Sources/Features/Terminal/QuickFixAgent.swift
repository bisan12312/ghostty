#if os(macOS)
import AppKit
import Foundation

enum QuickFixError: LocalizedError {
    case windowIsUnavailable
    case requestIsEmpty
    case helperIsMissing(String)
    case promptCouldNotBeSaved(String)
    case imageCouldNotBeAttached(name: String, reason: String)
    case pastedImageIsUnreadable
    case agentIsAlreadyRunning
    case agentExitedImmediately(logTail: String)
    case tmuxCouldNotStart(reason: String)
    case tmuxDidNotAnswer(seconds: Int)
    case panelReturnedUnexpectedResponse(Int)
    case nightTimeCouldNotBeComputed
    case queuedRequestIsUnreadable(name: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .windowIsUnavailable:
            return "The terminal window is not available."
        case .requestIsEmpty:
            return "Type what should be fixed or added before launching the agent."
        case .helperIsMissing(let path):
            return "The quick-fix helper script is missing or not executable: \(path)"
        case .promptCouldNotBeSaved(let reason):
            return "The request could not be written for the agent: \(reason)"
        case .imageCouldNotBeAttached(let name, let reason):
            return "The image \(name) could not be handed to the agent: \(reason)"
        case .pastedImageIsUnreadable:
            return "The clipboard image could not be read as an image."
        case .agentIsAlreadyRunning:
            return "A quick-fix agent is already running. Watch it with:  tmux -L quickfix attach"
        case .agentExitedImmediately(let logTail):
            return "The quick-fix agent died right after launching. Its log ends with:\n\n\(logTail)"
        case .tmuxCouldNotStart(let reason):
            return "The agent's tmux session could not be started: \(reason)"
        case .tmuxDidNotAnswer(let seconds):
            return "tmux did not finish starting the agent within \(seconds) seconds."
        case .panelReturnedUnexpectedResponse(let response):
            return "The quick-fix box returned an unexpected response (\(response))."
        case .nightTimeCouldNotBeComputed:
            return "Tonight's run time could not be worked out from the current calendar."
        case .queuedRequestIsUnreadable(let name, let reason):
            return "The request queued for tonight could not be read (\(name)): \(reason)"
        }
    }
}

/// One saved Command+D request: the prompt the helper reads, and the directory
/// holding the images attached to it.
struct QuickFixRequest {
    let promptURL: URL

    /// The helper looks for this next to the prompt file, so the name is
    /// derived rather than passed along.
    var imageDirectoryURL: URL {
        URL(fileURLWithPath: promptURL.path.replacingOccurrences(
            of: ".prompt.txt",
            with: ".images"))
    }
}

/// Launches one detached Claude Code agent that fixes or extends this very app.
///
/// The agent runs `claude -p` through the workspace's protected wrapper on its
/// own tmux socket. tmux daemonizes its server away from Ghostty, which is the
/// whole point: the agent's final step is restarting Ghostty, and an agent that
/// were a child of Ghostty would die mid-restart. One fixed session name means
/// two agents can never rebuild the same checkout at the same time: a second
/// launch is refused here rather than corrupting the first one's build, and
/// `QuickFixNightQueue` turns that refusal into a place in line.
struct QuickFixAgentLauncher {
    static let workspacePath = "/Users/adamidrees/local terminal"
    static let helperPath = workspacePath + "/bin/quickfix-agent"
    static let tmuxPath = "/opt/homebrew/bin/tmux"
    static let socketName = "quickfix"
    static let sessionName = "quickfix"
    static let stateDirectoryPath = workspacePath + "/.quickfix"

    /// How long tmux is given to report the detached session before the
    /// launch is declared failed. `new-session -d` normally returns instantly.
    static let launchTimeout: TimeInterval = 10

    /// Starts the agent on an already-saved request.
    ///
    /// Every caller goes through `QuickFixNightQueue`, which owns the decision
    /// of whether a request may start at all: this throws when an agent is
    /// already running, and the queue turns that into a place in line.
    func start(_ request: QuickFixRequest) throws {
        guard FileManager.default.isExecutableFile(atPath: Self.helperPath) else {
            throw QuickFixError.helperIsMissing(Self.helperPath)
        }

        let command = ["exec", Self.helperPath, request.promptURL.path]
            .map(AgentChat.shellQuoted)
            .joined(separator: " ")
        try runTmux([
            "-L", Self.socketName,
            "new-session", "-d", "-s", Self.sessionName,
            command,
        ])
    }

    /// Writes the request where the helper reads it, named so the log the
    /// helper writes next to it sorts by launch time.
    ///
    /// The helper derives the log and image paths from the prompt path, so a
    /// request saved anywhere — here, or the night queue's own directory —
    /// keeps all of its files together.
    func save(
        request: String,
        imageURLs: [URL] = [],
        in directory: URL = URL(fileURLWithPath: stateDirectoryPath, isDirectory: true)
    ) throws -> QuickFixRequest {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { throw QuickFixError.requestIsEmpty }

        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            throw QuickFixError.promptCouldNotBeSaved(error.localizedDescription)
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let uniqueName = "\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8))"
        let promptURL = directory.appendingPathComponent("\(uniqueName).prompt.txt")
        do {
            try request.write(to: promptURL, atomically: true, encoding: .utf8)
        } catch {
            throw QuickFixError.promptCouldNotBeSaved(error.localizedDescription)
        }

        let saved = QuickFixRequest(promptURL: promptURL)
        try attach(imageURLs, to: saved)
        return saved
    }

    /// Copies the attached images next to the prompt.
    ///
    /// They are copied rather than referenced because a night request runs
    /// hours later, by which time the original — often a screenshot in a temp
    /// folder — may be gone. The numbering keeps the helper's sorted walk in
    /// the order the user attached them.
    private func attach(_ imageURLs: [URL], to request: QuickFixRequest) throws {
        guard !imageURLs.isEmpty else { return }

        let directory = request.imageDirectoryURL
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            throw QuickFixError.promptCouldNotBeSaved(error.localizedDescription)
        }

        for (index, source) in imageURLs.enumerated() {
            let name = String(format: "%02d-%@", index + 1, source.lastPathComponent)
            do {
                try FileManager.default.copyItem(
                    at: source,
                    to: directory.appendingPathComponent(name)
                )
            } catch {
                throw QuickFixError.imageCouldNotBeAttached(
                    name: source.lastPathComponent,
                    reason: error.localizedDescription
                )
            }
        }
    }

    /// Whether the quickfix tmux session still exists. A launch whose session
    /// is gone seconds later died on startup and never did any work.
    static func sessionIsAlive() -> Bool {
        let tmux = Process()
        tmux.executableURL = URL(fileURLWithPath: tmuxPath)
        tmux.arguments = ["-L", socketName, "has-session", "-t", sessionName]
        tmux.standardOutput = FileHandle.nullDevice
        tmux.standardError = FileHandle.nullDevice
        tmux.standardInput = FileHandle.nullDevice
        tmux.environment = AgentGuardEnvironment.scrubbedEnvironment
        guard (try? tmux.run()) != nil else { return false }
        tmux.waitUntilExit()
        return tmux.terminationStatus == 0
    }

    /// The last lines of the log the helper writes next to the prompt file.
    static func logTail(forPrompt promptURL: URL, lines: Int = 6) -> String {
        let logPath = promptURL.path.replacingOccurrences(
            of: ".prompt.txt",
            with: ".log"
        )
        guard let contents = try? String(contentsOfFile: logPath, encoding: .utf8) else {
            return "(no log was written at \(logPath))"
        }

        return contents
            .split(separator: "\n")
            .suffix(lines)
            .joined(separator: "\n")
    }

    private func runTmux(_ arguments: [String]) throws {
        let tmux = Process()
        tmux.executableURL = URL(fileURLWithPath: Self.tmuxPath)
        tmux.arguments = arguments
        tmux.currentDirectoryURL = URL(
            fileURLWithPath: Self.workspacePath,
            isDirectory: true
        )

        // The tmux server this starts is the agent's whole world: it hands its
        // environment to the helper, and the helper to `bin/claude`. If the app
        // was itself launched from a guarded pane, that identity would reach the
        // guard as a `claude` profile inside an already-active guard and be
        // refused. `main.swift` clears it at startup; this clears it again for
        // the case where the app process is asked to launch an agent before
        // that ever ran, and is what keeps the server's copy honest.
        tmux.environment = AgentGuardEnvironment.scrubbedEnvironment

        let errorOutput = Pipe()
        tmux.standardOutput = FileHandle.nullDevice
        tmux.standardError = errorOutput
        tmux.standardInput = FileHandle.nullDevice

        do {
            try tmux.run()
        } catch {
            throw QuickFixError.tmuxCouldNotStart(reason: error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(Self.launchTimeout)
        while tmux.isRunning, Date() < deadline {
            usleep(10_000)
        }
        guard !tmux.isRunning else {
            tmux.terminate()
            throw QuickFixError.tmuxDidNotAnswer(seconds: Int(Self.launchTimeout))
        }
        guard tmux.terminationStatus != 0 else { return }

        let standardError = String(
            bytes: errorOutput.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if standardError.contains("duplicate session") {
            throw QuickFixError.agentIsAlreadyRunning
        }

        throw QuickFixError.tmuxCouldNotStart(
            reason: standardError.isEmpty
                ? "exit status \(tmux.terminationStatus)"
                : standardError
        )
    }
}

// MARK: Quick-Fix Panel

extension BaseTerminalController {
    /// Opens the ⌘D box: the request, its images, and the tonight switch.
    @IBAction func openQuickFixPanel(_ sender: Any?) {
        guard let window else {
            presentQuickFixError(QuickFixError.windowIsUnavailable)
            return
        }

        // A sheet is modal for its window; a second one would queue behind it
        // and pop up much later, aimed at a request the user no longer means.
        guard window.attachedSheet == nil else { return }

        presentQuickFixPanel(in: window)
    }

    private func presentQuickFixPanel(in window: NSWindow) {
        let accessory = QuickFixRequestView()

        let alert = NSAlert()
        alert.messageText = "Fix the Terminal"
        alert.informativeText = "A Claude agent patches the Local Terminal source, "
            + "rebuilds the app, and restarts it when the work is done. "
            + "Watch it with:  tmux -L quickfix attach"
        alert.alertStyle = .informational
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Launch Agent")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = accessory.requestField

        alert.beginSheetModal(for: window) { [self, accessory] response in
            switch response {
            case .alertFirstButtonReturn:
                do {
                    if accessory.runsTonight {
                        let due = try QuickFixNightQueue.shared.enqueue(
                            request: accessory.request,
                            imageURLs: accessory.imageURLs
                        )
                        confirmQuickFixIsQueued(for: due)
                    } else {
                        switch try QuickFixNightQueue.shared.startNowOrQueue(
                            request: accessory.request,
                            imageURLs: accessory.imageURLs
                        ) {
                        case .started(let saved):
                            scheduleQuickFixLaunchCheck(promptURL: saved.promptURL)

                        case .queued(let position):
                            confirmQuickFixWaitsForRunningAgent(position: position)
                        }
                    }
                } catch {
                    presentQuickFixError(error)
                }

            case .alertSecondButtonReturn:
                return

            default:
                presentQuickFixError(
                    QuickFixError.panelReturnedUnexpectedResponse(
                        response.rawValue
                    )
                )
            }
        }
    }

    /// Reports a launch that died before doing any work.
    ///
    /// The completion notification the helper posts is easy to miss, and a
    /// fast failure otherwise looks exactly like a running agent. If the tmux
    /// session is already gone shortly after launching and the log does not
    /// end in a clean exit, the log's last lines are shown in the window.
    private func scheduleQuickFixLaunchCheck(promptURL: URL) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            guard !QuickFixAgentLauncher.sessionIsAlive() else { return }

            let logTail = QuickFixAgentLauncher.logTail(forPrompt: promptURL)
            guard !logTail.contains("finished with exit 0") else { return }

            self.presentQuickFixError(
                QuickFixError.agentExitedImmediately(logTail: logTail)
            )
        }
    }

    /// Says that a request is waiting for the agent that is running now.
    ///
    /// This replaces what used to be an error. The request is saved and will
    /// start on its own, so the window says where it stands rather than
    /// warning about a launch that did not happen.
    private func confirmQuickFixWaitsForRunningAgent(position: Int) {
        let place = position <= 1
            ? "It starts as soon as that one finishes."
            : "It is number \(position) in line and starts when the ones before it finish."

        let alert = NSAlert()
        alert.messageText = "Queued Behind the Running Agent"
        alert.informativeText = "A quick-fix agent is still working, and two agents "
            + "cannot rebuild this app at once. \(place) "
            + "Watch the running one with:  tmux -L quickfix attach"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")

        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    /// Says when a deferred request will run, so "apply tonight" is not a
    /// button that appears to do nothing.
    private func confirmQuickFixIsQueued(for due: Date) {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .short

        let alert = NSAlert()
        alert.messageText = "Queued for Tonight"
        alert.informativeText = "The agent starts at \(formatter.string(from: due)). "
            + "The app has to be running then. "
            + "Waiting requests are in \(QuickFixNightQueue.directoryPath)"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")

        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func presentQuickFixError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t Launch Quick-Fix Agent"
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
