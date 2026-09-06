#if os(macOS)
import Foundation

/// Moves the Claude chat a terminal is running to the other subscription right
/// now, in place — the Cmd+S action.
///
/// The switch is the five-hour watchdog's own mechanism, requested by hand:
/// `bin/five-hour-watchdog request` writes a switch request for the chat's
/// `bin/local-claude` supervisor and stops the chat, and the supervisor resumes
/// the same session id in this same terminal on the other account. Nothing
/// here touches the chat directly, so the app and the watchdog can never
/// disagree about how a chat moves.
enum AgentChatSubscriptionSwitch {
    static let watchdogPath = "/Users/adamidrees/local terminal/bin/five-hour-watchdog"

    /// `request` asks `claude-sub` for every profile's five-hour state, which
    /// may fetch live usage (seconds); a watchdog that takes longer than this
    /// is stuck, not slow.
    static let timeout: TimeInterval = 30

    enum SwitchError: LocalizedError {
        case notAClaudeChat(AgentChatKind)
        case chatProcessIsUnknown
        case watchdogIsMissing(String)
        case watchdogCouldNotStart(String)
        case watchdogTimedOut(seconds: Int)
        case watchdogRefused(status: Int32, output: String)

        var errorDescription: String? {
            switch self {
            case .notAClaudeChat(let kind):
                return "This terminal is running a \(kind.rawValue) chat; only Claude Code chats have a subscription to switch."
            case .chatProcessIsUnknown:
                return "The chat's process could not be identified."
            case .watchdogIsMissing(let path):
                return "The five-hour watchdog is missing: \(path)"
            case .watchdogCouldNotStart(let reason):
                return "The five-hour watchdog could not be started: \(reason)"
            case .watchdogTimedOut(let seconds):
                return "The five-hour watchdog did not answer within \(seconds) seconds."
            case .watchdogRefused(let status, let output):
                return output.isEmpty
                    ? "The five-hour watchdog refused the switch (exit \(status))."
                    : output
            }
        }
    }

    /// Requests the switch and returns the watchdog's own report of it.
    ///
    /// `--force` is deliberate: the user asked for now, so the chat is cut
    /// wherever it is (a cut turn is continued by the relaunch prompt), and
    /// the destination does not have to be the account with more headroom.
    static func request(chat: AgentChat) async throws -> String {
        guard chat.kind == .claude else { throw SwitchError.notAClaudeChat(chat.kind) }
        guard let processID = chat.processID else { throw SwitchError.chatProcessIsUnknown }
        guard FileManager.default.isExecutableFile(atPath: watchdogPath) else {
            throw SwitchError.watchdogIsMissing(watchdogPath)
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try run(processID: processID) })
            }
        }
    }

    private static func run(processID: pid_t) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [watchdogPath, "request", "--pid", String(processID), "--force"]
        process.standardInput = FileHandle.nullDevice

        // One pipe for both streams: the watchdog logs on stderr and refuses
        // on stderr, and the alert shows whatever it said. Drained as it is
        // written so a chatty watchdog can never fill the pipe and stall.
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let collected = CollectedOutput()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            collected.append(chunk)
        }

        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw SwitchError.watchdogCouldNotStart(error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            process.terminate()
            output.fileHandleForReading.readabilityHandler = nil
            throw SwitchError.watchdogTimedOut(seconds: Int(timeout))
        }
        output.fileHandleForReading.readabilityHandler = nil
        collected.append(output.fileHandleForReading.readDataToEndOfFile())

        let text = collected.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw SwitchError.watchdogRefused(status: process.terminationStatus, output: text)
        }
        return text
    }

    /// Bytes gathered from the readability handler's queue and the final
    /// drain, which run on different threads.
    private final class CollectedOutput: @unchecked Sendable {
        private var data = Data()
        private let lock = NSLock()

        func append(_ chunk: Data) {
            lock.lock()
            data.append(chunk)
            lock.unlock()
        }

        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(bytes: data, encoding: .utf8) ?? "<the watchdog's output was not UTF-8 text>"
        }
    }
}
#endif
