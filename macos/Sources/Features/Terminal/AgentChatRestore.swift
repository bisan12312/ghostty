#if os(macOS)
import Foundation

/// Reopens the Claude Code or Codex chat a terminal was showing when the app
/// last saved its window state.
///
/// Window restoration already brings every terminal back in its own project
/// folder, but a chat is a program, and a restored terminal starts a fresh
/// shell. Saving each terminal's exact chat session alongside its working
/// directory lets the restored terminal start the same agent again and load
/// the same conversation.
enum AgentChatRestore {
    // MARK: - Diagnostics

    /// Appends one line to the restore diagnostic log. Restoration runs at
    /// app launch and quit where nothing is visible, so a file is the only
    /// place its decisions can be read back from.
    static func debugLog(_ message: String) {
        let path = "/tmp/ghostty-chat-restore.log"
        let line = "\(Date()) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    // MARK: - Saving

    /// The shell command that reopens the chat this terminal is running right
    /// now, or nil when the terminal is not directly hosting an agent chat.
    ///
    /// Chats running inside tmux are deliberately not captured: the tmux
    /// server outlives this app, so the original chat process is still alive
    /// after a relaunch, and resuming its session here would fork a second
    /// copy of a conversation that is still being written.
    static func resumeCommand(foregroundPID: Int?) -> String? {
        guard let foregroundPID,
              let processID = pid_t(exactly: foregroundPID) else {
            debugLog("encode: no foreground pid")
            return nil
        }

        // A nil terminal device disables the locator's tmux fallback, which is
        // exactly the exclusion described above. Most terminals run a plain
        // shell, and "no chat here" is the ordinary outcome, not a failure.
        let chat: AgentChat
        do {
            chat = try AgentChatLocator(
                processID: processID,
                terminalDeviceName: nil
            ).locate()
        } catch {
            debugLog("encode: fgpid=\(processID) no chat: \(error)")
            return nil
        }

        let resumeCommand = resumeCommand(for: chat)
        debugLog("encode: fgpid=\(processID) \(chat.kind.rawValue) -> \(resumeCommand ?? "nil")")
        return resumeCommand
    }

    /// The directory the terminal's foreground process is actually running
    /// in, straight from the kernel. Used when the pty never reported a
    /// working directory via escape codes: a surface that runs an agent
    /// directly instead of a shell has no shell integration, and without
    /// this the terminal — and the chat inside it — would save no directory
    /// at all and restore in the wrong folder under the agent's own title.
    ///
    /// Ghostty starts commands through a setuid `login` wrapper whose
    /// working directory the kernel refuses to disclose, so this walks down
    /// to the nearest descendant process that will say where it runs.
    static func workingDirectory(foregroundPID: Int?) -> String? {
        guard let foregroundPID,
              let rootProcessID = pid_t(exactly: foregroundPID) else { return nil }

        let processIDs: [pid_t]
        do {
            processIDs = try ProcessTable.snapshot()
                .processAndDescendants(of: rootProcessID)
        } catch {
            debugLog("pwd: process table unavailable: \(error)")
            return nil
        }

        for processID in processIDs {
            do {
                return try ProcessDetails.workingDirectory(of: processID)
            } catch {
                // The setuid login wrapper always lands here; its children
                // are ours and answer. Logging every wrapper would flood the
                // log on each state save, so only a total miss is logged.
                continue
            }
        }

        debugLog("pwd: no process below \(rootProcessID) disclosed a directory")
        return nil
    }

    /// What a Claude chat that was cut off mid-turn is told when it reopens,
    /// so it picks its work back up without anyone having to type.
    static let continuePrompt = "The terminal was restarted while you were working. Continue exactly "
        + "where you left off without asking for confirmation. If a command, build, or agent was "
        + "running, check its real state before assuming it finished."

    /// The command that starts `chat`'s agent again and loads its conversation.
    static func resumeCommand(for chat: AgentChat) -> String? {
        if chat.isPausedSupervisor {
            // No agent process to look up: the wrapper's pause note already
            // names the session in its arguments, and the transcript below
            // says whether the chat was mid-turn when the guard stopped it.
            debugLog("paused: claude supervisor waiting out a resource stop — restoring from its pause note")
        } else {
            do {
                let session = try AgentChatSessionLocator.locate(chat)
                if let sessionID = sessionID(ofTranscriptAt: session.transcriptPath, kind: chat.kind) {
                    return command(resuming: sessionID, of: chat, transcriptPath: session.transcriptPath)
                }
                debugLog("session: \(chat.kind.rawValue) transcript is not named after a session: \(session.transcriptPath)")
            } catch {
                // Why a running agent restores without its conversation must
                // be readable afterwards; swallowing this left "codex
                // reopened fresh" unexplained.
                let pid = chat.processID.map { String($0) } ?? "?"
                debugLog("session: \(chat.kind.rawValue) pid=\(pid) not identified: \(error)")
            }
        }

        // Claude Code registers its PID-to-session record only once the chat
        // is used, so a chat that was itself started by a resume and not yet
        // typed into has no record. It still holds its exact identity in its
        // own arguments: resuming continues the same session ID.
        if let sessionID = resumedSessionID(inArgumentsOf: chat) {
            let transcriptPath = AgentChatSessionLocator.claudeProjectsRoot(
                homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
                configDir: chat.configDir
            )
            .appendingPathComponent(AgentChatSessionLocator.claudeProjectSlug(chat.workingDirectory), isDirectory: true)
            .appendingPathComponent("\(sessionID).jsonl", isDirectory: false)
            .path
            return command(resuming: sessionID, of: chat, transcriptPath: transcriptPath)
        }

        // The agent is running but its conversation cannot be identified
        // exactly — for Claude Code that is a chat nothing has been typed
        // into yet, which has no persisted session. Reopen the same agent
        // with the same options instead of quietly restoring a bare shell;
        // an agent that should have had history makes that visible.
        return command(chat.launchExecutablePath, arguments: chat.launcherArguments, kind: chat.kind)
    }

    private static func command(
        resuming sessionID: String,
        of chat: AgentChat,
        transcriptPath: String?
    ) -> String {
        switch chat.kind {
        case .claude:
            // The launch line knows neither a `/model` switch made mid-chat
            // nor whether the chat was mid-turn; the transcript knows both.
            var arguments = chat.launcherArguments
            var trailing: [String] = []
            if let transcriptPath, let state = ClaudeTranscriptState.read(transcriptPath: transcriptPath) {
                arguments = chat.launcherArguments(
                    model: restoreModel(launched: chat.launchedModel, used: state.model)
                )
                if state.isBusy {
                    trailing = [continuePrompt]
                }
                debugLog("state: \(sessionID.prefix(8)) model=\(state.model ?? "nil") busy=\(state.isBusy)")
            } else {
                debugLog(
                    "state: \(sessionID.prefix(8)) transcript unreadable at \(transcriptPath ?? "nil") "
                        + "— reopening with launch arguments only, idle")
            }
            return command(
                chat.launchExecutablePath,
                arguments: arguments + ["--resume", sessionID] + trailing,
                kind: .claude
            )
        case .codex:
            // `resume` is a subcommand, so it must precede every option, and
            // its optional prompt is the positional right after the thread
            // id. The rollout knows whether the thread was mid-task; a thread
            // cut off there is told to carry on. Without this a resumed Codex
            // sat idle until someone typed, while a Claude chat continued.
            var trailing: [String] = []
            if let transcriptPath, let state = CodexRolloutState.read(rolloutPath: transcriptPath) {
                if state.isBusy {
                    trailing = [continuePrompt]
                }
                debugLog("state: \(sessionID.prefix(8)) codex busy=\(state.isBusy)")
            } else {
                debugLog(
                    "state: \(sessionID.prefix(8)) codex rollout unreadable at \(transcriptPath ?? "nil") "
                        + "— reopening idle")
            }
            return command(
                chat.executablePath,
                arguments: ["resume", sessionID] + trailing
                    + codexResumeArguments(chat.preservedArguments),
                kind: .codex
            )
        }
    }

    // MARK: - Codex resume arguments

    /// The `-c key=value` overrides that name which model a thread runs on.
    ///
    /// Codex resumes with `RestoreFromThread` only when the command line
    /// carries no model override at all; any `--model`, `-m`, or one of these
    /// config keys switches it to `OverrideFromCurrentConfig`, and the launch
    /// line's model silently replaces the model the chat was really using.
    /// That is how every restored chat ended up pinned to one model. Codex
    /// stores a thread's model itself, so dropping these is what makes a
    /// reopened chat keep its own. `--profile` can name a model too, but it
    /// also carries sandbox and approval settings, so it is left alone.
    static let codexModelOverrideConfigKeys: Set<String> = [
        "model", "model_provider", "model_reasoning_effort",
    ]

    /// `arguments` without the model overrides described above. Every other
    /// option is kept exactly as the running chat had it.
    static func codexResumeArguments(_ arguments: [String]) -> [String] {
        var kept: [String] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index = arguments.index(after: index)
            let name = String(argument.prefix(while: { $0 != "=" }))
            let isInline = argument.contains("=")

            if name == "--model" || name == "-m" {
                if !isInline, index < arguments.endIndex { index = arguments.index(after: index) }
                continue
            }

            guard name == "-c" || name == "--config" else {
                kept.append(argument)
                continue
            }

            let override: String?
            if isInline {
                override = String(argument.drop(while: { $0 != "=" }).dropFirst())
            } else if index < arguments.endIndex {
                override = arguments[index]
            } else {
                override = nil
            }
            let key = String((override ?? "").prefix(while: { $0 != "=" }))
                .trimmingCharacters(in: .whitespaces)
            if codexModelOverrideConfigKeys.contains(key) {
                if !isInline, index < arguments.endIndex { index = arguments.index(after: index) }
                continue
            }

            kept.append(argument)
            if !isInline, index < arguments.endIndex {
                kept.append(arguments[index])
                index = arguments.index(after: index)
            }
        }
        return kept
    }

    /// The tokens of a command line this file wrote, or nil when the line was
    /// not produced by `AgentChat.shellQuoted` — a Claude line wrapped in
    /// `/bin/zsh -c`, or state written by a build that quoted differently.
    static func shellQuotedTokens(_ line: String) -> [String]? {
        var tokens: [String] = []
        var index = line.startIndex
        while index < line.endIndex {
            guard line[index] == "'" else { return nil }
            index = line.index(after: index)

            var token = ""
            var isClosed = false
            while index < line.endIndex {
                guard line[index] == "'" else {
                    token.append(line[index])
                    index = line.index(after: index)
                    continue
                }
                // `'\''` is one literal quote inside a quoted token.
                let afterQuote = line.index(after: index)
                if line[afterQuote...].hasPrefix(#"\''"#) {
                    token.append("'")
                    index = line.index(afterQuote, offsetBy: 3)
                    continue
                }
                index = afterQuote
                isClosed = true
                break
            }
            guard isClosed else { return nil }
            tokens.append(token)

            if index == line.endIndex { break }
            guard line[index] == " " else { return nil }
            index = line.index(after: index)
        }
        return tokens.isEmpty ? nil : tokens
    }

    /// A saved resume command as this build starts it. Window state written
    /// by an earlier build may hold a bare launcher line (which dies under
    /// `login`, see `AgentChat.surfaceCommand`) or a `--model` naming
    /// Claude's `<synthetic>` placeholder; both are repaired here rather
    /// than losing the chat.
    static func launchableCommand(_ saved: String) -> String {
        var command = saved
        if let range = command.range(of: #"'--model' '<[^']*>' "#, options: .regularExpression) {
            command.removeSubrange(range)
        }
        let launcherPrefix = AgentChat.shellQuoted(AgentChat.claudeLauncherPath) + " "
        if command.hasPrefix(launcherPrefix) {
            command = AgentChat.guardedShellCommand(commandLine: command)
        }
        return codexResumeLaunchCommand(command)
    }

    /// A saved `codex resume` line as this launch should start it: without the
    /// model overrides that would replace the thread's own model, and with the
    /// continue prompt when the thread's rollout says it was mid-task.
    ///
    /// Both are decided here, at relaunch, and not only when the line was
    /// saved. The rollout on disk is exact at this moment, while the saved
    /// line reflects the last state save, which a SIGTERM restart leaves up to
    /// two minutes old; and state written by an earlier build carries a pinned
    /// `--model` that must not survive into this launch. A prompt already on
    /// the line is kept as is.
    static func codexResumeLaunchCommand(
        _ command: String,
        rolloutPath: (String) -> String? = { threadID in
            let sessionsRoot = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/sessions", isDirectory: true)
            let rollouts = AgentChatSessionLocator.codexRolloutFiles(in: sessionsRoot, matching: threadID)
            return rollouts.count == 1 ? rollouts[0].path : nil
        }
    ) -> String {
        // `<executable> resume <thread id> [prompt] [options…]`, exactly as
        // `command(resuming:of:transcriptPath:)` writes a Codex line.
        guard let tokens = shellQuotedTokens(command),
              tokens.count >= 3,
              tokens[1] == "resume",
              UUID(uuidString: tokens[2]) != nil else { return command }

        let threadID = tokens[2]
        var rest = Array(tokens[3...])
        var prompt: [String] = []
        if let first = rest.first, !first.hasPrefix("-") {
            prompt = [first]
            rest.removeFirst()
        }
        rest = codexResumeArguments(rest)

        if prompt.isEmpty {
            if let rollout = rolloutPath(threadID),
               let state = CodexRolloutState.read(rolloutPath: rollout) {
                if state.isBusy { prompt = [continuePrompt] }
                debugLog("launch: codex \(threadID.prefix(8)) busy=\(state.isBusy)")
            } else {
                debugLog("launch: codex \(threadID.prefix(8)) rollout not readable — reopening idle")
            }
        }

        return AgentChat.surfaceCommand(kind: .codex, tokens: Array(tokens[0...2]) + prompt + rest)
    }

    /// The `--model` a reopened chat gets: the model it was actually using,
    /// spelled the way it was launched when that is the same model (so a
    /// `claude-opus-5[1m]` launch keeps its 1M-context suffix), and the used
    /// model's own id otherwise — a `/model` switch mid-chat must survive.
    static func restoreModel(launched: String?, used: String?) -> String? {
        guard let used, !used.isEmpty else { return launched }
        guard let launched, !launched.isEmpty else { return used }
        let launchedBase = launched.hasSuffix("[1m]") ? String(launched.dropLast(4)) : launched
        return launchedBase == used ? launched : used
    }

    // MARK: - Transcript state

    /// What the transcript says about a Claude chat at the moment its resume
    /// command is written: the model it was really using and whether it was
    /// in the middle of a turn. `scripts/claude-transcript-state.py` carries
    /// the same rule for the script-driven restart; keep the two in step.
    struct ClaudeTranscriptState {
        /// API id of the model that produced the last assistant message,
        /// e.g. `claude-fable-5-1`. Nil in a chat nothing was answered in.
        let model: String?
        /// The chat was mid-turn: a tool result or a typed prompt was waiting
        /// for the assistant, or the assistant had stopped for a tool call.
        let isBusy: Bool

        /// How much of the transcript's end is examined. The last turn of
        /// even a very long chat fits comfortably; the whole file can be
        /// hundreds of megabytes and is never needed.
        static let tailBytes = 512 * 1024

        static func read(transcriptPath: String) -> ClaudeTranscriptState? {
            guard let handle = FileHandle(forReadingAtPath: transcriptPath),
                  let size = try? handle.seekToEnd() else { return nil }
            defer { try? handle.close() }
            let offset = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.readToEnd() else { return nil }

            var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
            if offset > 0, !lines.isEmpty {
                lines.removeFirst()  // a line cut by the seek is not parseable
            }

            var model: String?
            var lastMessage: (type: String, message: [String: Any])?
            for line in lines {
                guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let type = record["type"] as? String,
                      type == "assistant" || type == "user",
                      (record["isSidechain"] as? Bool) != true,
                      let message = record["message"] as? [String: Any] else { continue }
                // `<synthetic>` marks a message Claude produced locally (an
                // interruption notice, an error); it is not a model.
                if type == "assistant", let used = message["model"] as? String,
                   !used.isEmpty, !used.hasPrefix("<") {
                    model = used
                }
                if type == "user", isLocalCommandRecord(record, message: message) {
                    continue  // a slash command's own log lines, not a prompt
                }
                lastMessage = (type, message)
            }

            guard let lastMessage else { return ClaudeTranscriptState(model: model, isBusy: false) }
            return ClaudeTranscriptState(
                model: model,
                isBusy: isPending(lastMessage.type, lastMessage.message)
            )
        }

        /// The records a local slash command (`/model`, `/resume`, …) writes:
        /// the caveat, the command echo, and its output.
        private static func isLocalCommandRecord(_ record: [String: Any], message: [String: Any]) -> Bool {
            if (record["isMeta"] as? Bool) == true { return true }
            guard let text = message["content"] as? String else { return false }
            return text.hasPrefix("<local-command-") || text.hasPrefix("<command-name>")
        }

        /// Whether the last message leaves the assistant with something to do.
        private static func isPending(_ type: String, _ message: [String: Any]) -> Bool {
            if type == "assistant" {
                // A completed answer ends the turn; a tool call, a cut-off
                // stream (no stop reason) or a length stop does not.
                return (message["stop_reason"] as? String) != "end_turn"
            }
            if let text = message["content"] as? String {
                // A typed prompt with no answer yet — unless the user
                // interrupted the previous answer, which is a deliberate stop.
                return !text.hasPrefix("[Request interrupted")
            }
            if let blocks = message["content"] as? [[String: Any]] {
                if blocks.contains(where: { ($0["type"] as? String) == "tool_result" }) {
                    return true
                }
                let texts = blocks.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
                return !texts.contains { $0.hasPrefix("[Request interrupted") }
            }
            return false
        }
    }

    /// What the rollout says about a Codex thread at the moment its resume
    /// command is written or started: whether it was in the middle of a task.
    /// `scripts/codex-rollout-state.py` carries the same rule for the
    /// script-driven restart; keep the two in step.
    struct CodexRolloutState {
        /// The thread was mid-task: its last task boundary is a start that no
        /// completion or abort has followed.
        let isBusy: Bool

        /// How much of the rollout is read per step, from the end backwards.
        /// One tool output can be far larger than a whole Claude turn, and a
        /// busy thread's last boundary may sit hundreds of records back, so
        /// a fixed tail is not enough: the read walks toward the start of
        /// the file until it meets a boundary.
        static let chunkBytes = 512 * 1024

        /// The `event_msg` payload types that open or close a task. Codex
        /// writes `task_started` when a turn begins, `task_complete` when the
        /// assistant finishes, and `turn_aborted` when the user interrupts
        /// it. An interrupted turn is a deliberate stop, not pending work,
        /// exactly as Claude's "[Request interrupted" is treated.
        static let boundaryTypes: Set<String> = ["task_started", "task_complete", "turn_aborted"]

        private static let eventMarker = Data("\"event_msg\"".utf8)

        static func read(rolloutPath: String) -> CodexRolloutState? {
            guard let handle = FileHandle(forReadingAtPath: rolloutPath),
                  let size = try? handle.seekToEnd() else { return nil }
            defer { try? handle.close() }

            var end = size
            // The start of the line a chunk boundary cut through: it belongs
            // to a line whose beginning lies in the chunk read next.
            var pending = Data()
            while end > 0 {
                let start = end > UInt64(chunkBytes) ? end - UInt64(chunkBytes) : 0
                guard (try? handle.seek(toOffset: start)) != nil,
                      let chunk = try? handle.read(upToCount: Int(end - start)) else { return nil }
                var data = chunk
                data.append(pending)

                let lines: Data
                if start == 0 {
                    lines = data
                    pending = Data()
                } else if let newline = data.firstIndex(of: 0x0A) {
                    pending = Data(data[data.startIndex..<newline])
                    lines = Data(data[data.index(after: newline)...])
                } else {
                    // One record longer than a chunk: keep growing it.
                    pending = data
                    end = start
                    continue
                }

                for line in lines.split(separator: 0x0A, omittingEmptySubsequences: true).reversed() {
                    if let type = boundaryType(of: line) {
                        return CodexRolloutState(isBusy: type == "task_started")
                    }
                }
                end = start
            }

            // A thread that never started a task has nothing to continue.
            return CodexRolloutState(isBusy: false)
        }

        /// The task boundary a rollout record marks, or nil for every other
        /// record. The byte scan skips the bulk of the file before any JSON
        /// is parsed; the parse then keeps a tool output that merely quotes a
        /// boundary record from counting as one.
        static func boundaryType(of line: Data) -> String? {
            guard line.range(of: eventMarker) != nil,
                  let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  record["type"] as? String == "event_msg",
                  let payload = record["payload"] as? [String: Any],
                  let type = payload["type"] as? String,
                  boundaryTypes.contains(type) else { return nil }
            return type
        }
    }

    /// The session a running Claude Code was told to resume, when that names
    /// this chat exactly. `--fork-session` gives the running chat a fresh ID
    /// that is not the one in its arguments, so a forked resume names nothing.
    static func resumedSessionID(inArgumentsOf chat: AgentChat) -> String? {
        guard chat.kind == .claude,
              !chat.arguments.contains("--fork-session") else { return nil }

        var arguments = chat.arguments.makeIterator()
        while let argument = arguments.next() {
            let sessionID: String?
            if argument == "--resume" || argument == "-r" {
                sessionID = arguments.next()
            } else if argument.hasPrefix("--resume=") {
                sessionID = String(argument.dropFirst("--resume=".count))
            } else {
                continue
            }

            guard let sessionID, UUID(uuidString: sessionID) != nil else { return nil }
            return sessionID
        }

        return nil
    }

    /// The session identifier a resume command accepts, read off the
    /// transcript's file name: Claude Code names transcripts `<uuid>.jsonl`,
    /// Codex `rollout-<timestamp>-<uuid>.jsonl`.
    static func sessionID(ofTranscriptAt path: String, kind: AgentChatKind) -> String? {
        let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        switch kind {
        case .claude:
            guard UUID(uuidString: stem) != nil else { return nil }
            return stem
        case .codex:
            guard stem.count >= 36 else { return nil }
            let uuid = String(stem.suffix(36))
            guard UUID(uuidString: uuid) != nil else { return nil }
            return uuid
        }
    }

    /// A restored Claude chat is deliberately NOT pinned to the subscription
    /// profile it ran under: every profile shares one chat store, and the
    /// launcher it starts through asks the subscription chooser, so the chat
    /// reopens under whatever the Subscription menu selects at relaunch.
    private static func command(_ executablePath: String, arguments: [String], kind: AgentChatKind) -> String {
        AgentChat.surfaceCommand(kind: kind, tokens: [executablePath] + arguments)
    }

    // MARK: - One-time handoff bridge

    /// Chats captured moments before a relaunch by whoever performed it.
    ///
    /// A restart performed while the previous app version was the one saving
    /// window state leaves no resume command in the saved state, because that
    /// version did not know how to write one. The restart procedure records
    /// the running chats in this file instead; each entry reopens one chat in
    /// the first restored terminal that has its working directory.
    static let bridgeURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ghostty/pending-chat-resume.json")

    /// How old the bridge file may grow before it is ignored. It describes
    /// chats captured for one imminent relaunch, not a lasting configuration,
    /// and reopening a stale chat days later would be wrong.
    static let bridgeLifetime: TimeInterval = 15 * 60

    /// Selects the command a restored surface should launch.
    ///
    /// A continuously saved window can contain a generic agent launch when a
    /// running Codex has several root rollouts open after an in-app `/resume`;
    /// the process descriptor no longer proves which one is on screen. A
    /// restart coordinator can bridge the exact current thread around that
    /// ambiguity. The bridge is consulted only when the saved command itself
    /// does not already name a UUID, so a valid per-surface identity always
    /// wins and an unrelated bridge entry is never consumed.
    static func restorationCommand(saved: String?, bridge: () -> String?) -> String? {
        if let saved, commandNamesExactSession(saved) {
            return saved
        }
        return bridge() ?? saved
    }

    /// True when an `AgentChat.shellQuoted` launch line names one exact Claude
    /// or Codex session. Guarded Claude launches contain another quoted command
    /// inside `/bin/zsh -c`, so both the outer tokens and nested command text
    /// are checked.
    static func commandNamesExactSession(_ command: String) -> Bool {
        guard let tokens = shellQuotedTokens(command) else { return false }

        for (argument, value) in zip(tokens, tokens.dropFirst())
        where ["resume", "--resume", "-r"].contains(argument) {
            if UUID(uuidString: value) != nil { return true }
        }

        let uuid = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        let nestedResume = #"'(?:resume|--resume|-r)' '"# + uuid + #"'"#
        return tokens.contains {
            $0.range(of: nestedResume, options: .regularExpression) != nil
        }
    }

    /// The bridged resume command for a terminal restored in
    /// `workingDirectory`, removed from the bridge so no other terminal
    /// reopens the same chat. Nil when the bridge has nothing for it.
    static func consumeResumeCommandFromBridge(workingDirectory: String?) -> String? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: bridgeURL.path) else { return nil }

        guard let attributes = try? fileManager.attributesOfItem(atPath: bridgeURL.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < bridgeLifetime else {
            AppDelegate.logger.warning("chat-restore bridge is stale; removing it unused")
            try? fileManager.removeItem(at: bridgeURL)
            return nil
        }

        guard let workingDirectory,
              let data = try? Data(contentsOf: bridgeURL),
              var entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: String]]
        else { return nil }

        let restoredDirectory = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        guard let index = entries.firstIndex(where: { entry in
            guard let directory = entry["workingDirectory"] else { return false }
            return URL(fileURLWithPath: directory).standardizedFileURL.path == restoredDirectory
        }), let resumeCommand = entries[index]["command"] else { return nil }

        entries.remove(at: index)
        if entries.isEmpty {
            try? fileManager.removeItem(at: bridgeURL)
        } else if let remaining = try? JSONSerialization.data(withJSONObject: entries) {
            try? remaining.write(to: bridgeURL)
        }

        AppDelegate.logger.info(
            "chat-restore bridge reopened a chat in \(restoredDirectory, privacy: .public)"
        )
        return resumeCommand
    }
}
#endif
