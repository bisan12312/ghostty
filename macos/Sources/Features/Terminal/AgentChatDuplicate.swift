#if os(macOS)
import Darwin
import Foundation

enum AgentChatError: LocalizedError {
    case terminalHasNoRunningProcess
    case processTableIsUnavailable(code: Int32)
    case processArgumentsAreUnavailable(pid: pid_t, code: Int32)
    case processArgumentsAreDamaged(pid: pid_t)
    case workingDirectoryIsUnavailable(pid: pid_t, code: Int32)
    case noChatIsRunning
    case chatSessionRecordIsUnavailable(reason: String)
    case tmuxDidNotAnswer(seconds: Int)
    case tmuxCouldNotBeAsked(reason: String)
    case tmuxReportedNoPane(output: String)
    case splitCouldNotBeCreated

    var errorDescription: String? {
        switch self {
        case .terminalHasNoRunningProcess:
            return "This terminal is not running a program with an agent chat."
        case .processTableIsUnavailable(let code):
            return "The list of running processes could not be read (error \(code))."
        case .processArgumentsAreUnavailable(let pid, let code):
            return "The command line of process \(pid) could not be read (error \(code))."
        case .processArgumentsAreDamaged(let pid):
            return "The kernel returned an unreadable command line for process \(pid)."
        case .workingDirectoryIsUnavailable(let pid, let code):
            return "The project folder of process \(pid) could not be read (error \(code))."
        case .noChatIsRunning:
            return "This terminal is not running a Claude Code or Codex chat."
        case .chatSessionRecordIsUnavailable(let reason):
            return "The running chat could not be identified exactly: \(reason)"
        case .tmuxDidNotAnswer(let seconds):
            return "tmux did not say which pane this terminal shows within \(seconds) seconds."
        case .tmuxCouldNotBeAsked(let reason):
            return "tmux could not be asked which pane this terminal shows: \(reason)"
        case .tmuxReportedNoPane(let output):
            return "tmux did not report a pane for this terminal: \(output)"
        case .splitCouldNotBeCreated:
            return "The new chat could not be placed in a terminal on the right."
        }
    }
}

/// A coding agent whose chat this terminal knows how to duplicate.
enum AgentChatKind: String, CaseIterable {
    case claude
    case codex

    /// The arguments that make a freshly started agent load the chat that is
    /// already running in the same project folder.
    ///
    /// Both agents copy the chat instead of joining it. A chat is a file the
    /// agent appends to as it runs, so two live processes sharing one chat
    /// would corrupt the conversation this is meant to duplicate. Claude Code
    /// continues the most recent chat for the folder under a new session ID,
    /// and Codex forks the most recent chat for the folder; each side then
    /// carries the whole conversation and continues it independently.
    var duplicateArguments: [String] {
        switch self {
        case .claude: return ["--continue", "--fork-session"]
        case .codex: return ["fork", "--last"]
        }
    }

    /// Whether `duplicateArguments` has to precede the arguments the running
    /// agent was started with. `codex fork` is a subcommand, so every option it
    /// accepts must follow it; Claude Code's flags are order independent.
    var duplicateArgumentsComeFirst: Bool {
        switch self {
        case .claude: return false
        case .codex: return true
        }
    }

    /// The options carried over from the running agent, and how many values
    /// each one takes.
    ///
    /// This list is deliberately short. It holds the options that shape the
    /// session itself (model, effort, permissions, tool policy) and that the
    /// duplicating command still accepts. Everything else is dropped, because
    /// an option this doesn't understand can carry a value it also doesn't
    /// understand, and a starting prompt, a different chat to resume, or
    /// `--print` would each produce something other than a copy of this chat.
    var preservedOptions: [String: Int] {
        switch self {
        case .claude:
            return [
                "--model": 1,
                "--effort": 1,
                "--agent": 1,
                "--permission-mode": 1,
                "--settings": 1,
                "--mcp-config": 1,
                "--strict-mcp-config": 0,
                "--dangerously-skip-permissions": 0,
                "--allow-dangerously-skip-permissions": 0,
                "--chrome": 0,
                "--no-chrome": 0,
                "--add-dir": 1,
            ]
        case .codex:
            return [
                "-c": 1,
                "--config": 1,
                "--enable": 1,
                "--disable": 1,
                "--strict-config": 0,
                "-m": 1,
                "--model": 1,
                "--oss": 0,
                "--local-provider": 1,
                "-p": 1,
                "--profile": 1,
                "-s": 1,
                "--sandbox": 1,
                "--dangerously-bypass-approvals-and-sandbox": 0,
                "-a": 1,
                "--ask-for-approval": 1,
                "--search": 0,
                "--add-dir": 1,
            ]
        }
    }

    /// The kind of agent a running program is, or nil when it is not one.
    ///
    /// The name the program was invoked as is checked before the executable it
    /// actually runs, because Claude Code's native install executes a
    /// version-numbered binary that is only recognizable as `claude` through
    /// its own argument list.
    static func kind(of process: RunningProcess) -> AgentChatKind? {
        guard !RunningProcess.wrapperExecutableNames.contains(process.executableName) else {
            return nil
        }

        if let kind = AgentChatKind(rawValue: process.invokedName)
            ?? AgentChatKind(rawValue: process.executableName) {
            return kind
        }

        // This machine's subscription-authenticated Codex build includes a
        // native status-line patch and is intentionally installed under this
        // name. It is still the Codex executable, not a wrapper process.
        if process.invokedName == "codex-claude-statusline"
            || process.executableName == "codex-claude-statusline" {
            return .codex
        }

        // Claude Code's native install runs a version-numbered binary out of
        // its own versions directory. A chat launched by that path directly —
        // which is how a restored or duplicated chat is started — is named
        // after its version (`2.1.220`), so the path is what says "claude".
        if process.executablePath.contains("/.local/share/claude/versions/") {
            return .claude
        }

        return nil
    }
}

/// A chat found running in a terminal, and everything needed to start a copy of it.
struct AgentChat: Sendable {
    let kind: AgentChatKind
    let executablePath: String
    let arguments: [String]
    let workingDirectory: String
    let processID: pid_t?

    init(
        kind: AgentChatKind,
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        processID: pid_t? = nil
    ) {
        self.kind = kind
        self.executablePath = executablePath
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.processID = processID
    }

    /// The command line that starts a second copy of this chat.
    var duplicateCommand: String {
        let preserved = preservedArguments
        let arguments = kind.duplicateArgumentsComeFirst
            ? kind.duplicateArguments + preserved
            : preserved + kind.duplicateArguments

        return ([executablePath] + arguments)
            .map(Self.shellQuoted)
            .joined(separator: " ")
    }

    /// The running agent's own options that the duplicate is started with.
    var preservedArguments: [String] {
        let options = kind.preservedOptions
        var preserved: [String] = []
        var index = arguments.startIndex

        while index < arguments.endIndex {
            let argument = arguments[index]
            index = arguments.index(after: index)

            // An option can carry its value in the same token (`--model=x`).
            let name = String(argument.prefix(while: { $0 != "=" }))
            guard let valueCount = options[name] else { continue }
            preserved.append(argument)
            guard !argument.contains("=") else { continue }

            for _ in 0..<valueCount {
                guard index < arguments.endIndex else { break }
                preserved.append(arguments[index])
                index = arguments.index(after: index)
            }
        }

        return preserved
    }

    /// Quote one argument so a shell passes it through unchanged. Ghostty runs
    /// a surface's command through a shell, and this workspace has spaces in
    /// its paths.
    static func shellQuoted(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// One process as the kernel currently describes it.
struct RunningProcess: Sendable {
    /// Programs that only ever wrap an agent and never are one.
    ///
    /// A shell script named `claude` runs as one of these with `claude` as its
    /// own first argument, and the real agent is one of its children. Matching
    /// the wrapper instead would name a program that cannot take the agent's
    /// arguments.
    static let wrapperExecutableNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "fish", "csh", "tcsh",
        "env", "login", "guard", "agent-guard", "sudo", "time", "timeout",
    ]

    let processID: pid_t
    let executablePath: String
    let arguments: [String]

    /// The file name of the program the kernel is running.
    var executableName: String { (executablePath as NSString).lastPathComponent }

    /// The name this program was invoked as, which is what a user typed.
    ///
    /// A login shell convention prepends `-` to the invoked name; a program
    /// run through `exec -l` carries it too, and it is not part of the name.
    var invokedName: String {
        guard let first = arguments.first else { return "" }
        let name = (first as NSString).lastPathComponent
        return name.hasPrefix("-") ? String(name.dropFirst()) : name
    }

    /// The path that starts this program again.
    ///
    /// A program run through a `#!` script or a wrapper is executed by its
    /// interpreter, so the interpreter is what the kernel reports. The name the
    /// program was invoked under is the thing to run again whenever it is an
    /// absolute path to an executable file.
    var launchPath: String {
        if let first = arguments.first,
           first.hasPrefix("/"),
           FileManager.default.isExecutableFile(atPath: first) {
            return first
        }

        return executablePath
    }

    var isTmuxClient: Bool { executableName == "tmux" }
}

/// The parent/child relationships of every process running right now.
struct ProcessTable: Sendable {
    private let childrenByParent: [pid_t: [pid_t]]

    init(childrenByParent: [pid_t: [pid_t]]) {
        self.childrenByParent = childrenByParent
    }

    static func snapshot() throws -> ProcessTable {
        var request: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var byteCount = 0
        guard sysctl(&request, 4, nil, &byteCount, nil, 0) == 0 else {
            throw AgentChatError.processTableIsUnavailable(code: errno)
        }

        // Processes can start between measuring the table and reading it, so
        // ask for room beyond the measured size.
        let stride = MemoryLayout<kinfo_proc>.stride
        var entries = [kinfo_proc](repeating: kinfo_proc(), count: byteCount / stride + 32)
        byteCount = entries.count * stride
        guard sysctl(&request, 4, &entries, &byteCount, nil, 0) == 0 else {
            throw AgentChatError.processTableIsUnavailable(code: errno)
        }

        var childrenByParent: [pid_t: [pid_t]] = [:]
        for entry in entries.prefix(byteCount / stride) {
            let processID = entry.kp_proc.p_pid
            guard processID > 0 else { continue }
            childrenByParent[entry.kp_eproc.e_ppid, default: []].append(processID)
        }

        return ProcessTable(childrenByParent: childrenByParent)
    }

    /// A process and everything running underneath it, nearest first.
    func processAndDescendants(of root: pid_t) -> [pid_t] {
        var found: [pid_t] = []
        var seen: Set<pid_t> = [root]
        var queue: [pid_t] = [root]

        while let processID = queue.first {
            queue.removeFirst()
            found.append(processID)

            for child in childrenByParent[processID] ?? [] where seen.insert(child).inserted {
                queue.append(child)
            }
        }

        return found
    }
}

/// Reads what the kernel knows about a single process.
enum ProcessDetails {
    /// The executable and full argument list of a process.
    ///
    /// Throws when the process is gone or belongs to another user, which is how
    /// `KERN_PROCARGS2` reports both.
    static func describe(_ processID: pid_t) throws -> RunningProcess {
        var maximumRequest: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var maximumSize = 0
        var maximumByteCount: Int32 = 0
        var maximumByteCountSize = MemoryLayout<Int32>.size
        guard sysctl(&maximumRequest, 2, &maximumByteCount, &maximumByteCountSize, nil, 0) == 0,
              maximumByteCount > 0 else {
            throw AgentChatError.processArgumentsAreUnavailable(pid: processID, code: errno)
        }
        maximumSize = Int(maximumByteCount)

        var request: [Int32] = [CTL_KERN, KERN_PROCARGS2, processID]
        var buffer = [UInt8](repeating: 0, count: maximumSize)
        var byteCount = maximumSize
        guard sysctl(&request, 3, &buffer, &byteCount, nil, 0) == 0 else {
            throw AgentChatError.processArgumentsAreUnavailable(pid: processID, code: errno)
        }

        return try parse(buffer.prefix(byteCount), of: processID)
    }

    /// The folder a process is running in.
    static func workingDirectory(of processID: pid_t) throws -> String {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let readCount = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(processID, PROC_PIDVNODEPATHINFO, 0, $0, size)
        }
        guard readCount == size else {
            throw AgentChatError.workingDirectoryIsUnavailable(pid: processID, code: errno)
        }

        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
        guard !path.isEmpty else {
            throw AgentChatError.workingDirectoryIsUnavailable(pid: processID, code: 0)
        }

        return path
    }

    /// Every vnode-backed file the process currently has open.
    ///
    /// Codex keeps the exact active rollout open for the life of its TUI. The
    /// open descriptor is authoritative even when several sessions in the same
    /// project have nearly identical modification times.
    static func openFilePaths(of processID: pid_t) throws -> [String] {
        let requestedBytes = proc_pidinfo(processID, PROC_PIDLISTFDS, 0, nil, 0)
        guard requestedBytes > 0 else {
            throw AgentChatError.processArgumentsAreUnavailable(pid: processID, code: errno)
        }

        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](
            repeating: proc_fdinfo(),
            count: Int(requestedBytes) / stride + 16
        )
        let availableBytes = Int32(descriptors.count * stride)
        let readBytes = descriptors.withUnsafeMutableBytes { storage in
            proc_pidinfo(
                processID,
                PROC_PIDLISTFDS,
                0,
                storage.baseAddress,
                availableBytes
            )
        }
        guard readBytes > 0 else {
            throw AgentChatError.processArgumentsAreUnavailable(pid: processID, code: errno)
        }

        var paths: [String] = []
        for descriptor in descriptors.prefix(Int(readBytes) / stride)
        where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfowithpath()
            let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            let pathBytes = withUnsafeMutablePointer(to: &info) {
                proc_pidfdinfo(
                    processID,
                    descriptor.proc_fd,
                    PROC_PIDFDVNODEPATHINFO,
                    $0,
                    infoSize
                )
            }
            guard pathBytes == infoSize else { continue }

            let path = withUnsafeBytes(of: info.pvip.vip_path) { raw in
                String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if !path.isEmpty {
                paths.append(path)
            }
        }

        return paths
    }

    /// `KERN_PROCARGS2` returns the argument count, then the executable path,
    /// then padding, then that many arguments, then the environment.
    static func parse<Bytes: Collection>(
        _ bytes: Bytes,
        of processID: pid_t
    ) throws -> RunningProcess where Bytes.Element == UInt8 {
        let bytes = Array(bytes)
        let countSize = MemoryLayout<Int32>.size
        guard bytes.count > countSize else {
            throw AgentChatError.processArgumentsAreDamaged(pid: processID)
        }

        var argumentCount: Int32 = 0
        withUnsafeMutableBytes(of: &argumentCount) { destination in
            destination.copyBytes(from: bytes[0..<countSize])
        }
        guard argumentCount > 0 else {
            throw AgentChatError.processArgumentsAreDamaged(pid: processID)
        }

        var index = countSize
        func readString() throws -> String {
            guard index < bytes.count else {
                throw AgentChatError.processArgumentsAreDamaged(pid: processID)
            }
            let start = index
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            guard index < bytes.count else {
                throw AgentChatError.processArgumentsAreDamaged(pid: processID)
            }
            guard let string = String(bytes: bytes[start..<index], encoding: .utf8) else {
                throw AgentChatError.processArgumentsAreDamaged(pid: processID)
            }
            index += 1
            return string
        }

        let executablePath = try readString()
        while index < bytes.count, bytes[index] == 0 { index += 1 }

        var arguments: [String] = []
        for _ in 0..<argumentCount {
            arguments.append(try readString())
        }

        return RunningProcess(
            processID: processID,
            executablePath: executablePath,
            arguments: arguments
        )
    }
}

/// Finds the agent chat a terminal is showing.
struct AgentChatLocator: Sendable {
    /// The process this terminal has in the foreground.
    let processID: pid_t

    /// The terminal device this surface owns, used to ask tmux which pane it
    /// is showing. Nil when the terminal has no device.
    let terminalDeviceName: String?

    func locate() throws -> AgentChat {
        let table = try ProcessTable.snapshot()
        if let chat = try chat(under: processID, in: table) {
            return chat
        }

        // tmux runs every pane under its own server, so an agent started inside
        // tmux is not underneath this terminal at all. Ask tmux which pane this
        // terminal is showing and look underneath that instead.
        if let client = try tmuxClient(under: processID, in: table),
           let paneProcessID = try TmuxPane(client: client, clientDeviceName: terminalDeviceName)?
               .currentProcessID(),
           let chat = try chat(under: paneProcessID, in: try ProcessTable.snapshot()) {
            return chat
        }

        throw AgentChatError.noChatIsRunning
    }

    /// The nearest agent running under `root`.
    private func chat(under root: pid_t, in table: ProcessTable) throws -> AgentChat? {
        for process in try describeAll(table.processAndDescendants(of: root)) {
            guard let kind = AgentChatKind.kind(of: process) else { continue }

            return AgentChat(
                kind: kind,
                executablePath: process.launchPath,
                arguments: Array(process.arguments.dropFirst()),
                workingDirectory: try ProcessDetails.workingDirectory(of: process.processID),
                processID: process.processID
            )
        }

        return nil
    }

    private func tmuxClient(under root: pid_t, in table: ProcessTable) throws -> RunningProcess? {
        try describeAll(table.processAndDescendants(of: root)).first(where: \.isTmuxClient)
    }

    /// Describes every process that can still be described.
    ///
    /// A process can exit while the tree is walked, and one belonging to
    /// another user is not readable at all; neither can be the agent this
    /// terminal is running, so both are skipped. A scan in which nothing at all
    /// could be read is reported instead of being mistaken for "no chat here".
    private func describeAll(_ processIDs: [pid_t]) throws -> [RunningProcess] {
        var described: [RunningProcess] = []
        var firstFailure: Error?

        for processID in processIDs {
            do {
                described.append(try ProcessDetails.describe(processID))
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }

        if described.isEmpty, let firstFailure {
            throw firstFailure
        }

        return described
    }
}

/// The exact persisted conversation currently owned by a running agent.
struct AgentChatSession: Sendable {
    let kind: AgentChatKind
    let transcriptPath: String
    let workingDirectory: String
}

/// Resolves a running chat to its own session file without guessing by date.
enum AgentChatSessionLocator {
    private static let home = FileManager.default.homeDirectoryForCurrentUser

    static func locate(_ chat: AgentChat) throws -> AgentChatSession {
        guard let processID = chat.processID else {
            throw AgentChatError.chatSessionRecordIsUnavailable(
                reason: "the agent process identity is missing"
            )
        }

        let transcriptURL: URL
        switch chat.kind {
        case .claude:
            transcriptURL = try claudeTranscript(
                processID: processID,
                workingDirectory: chat.workingDirectory,
                homeDirectory: home
            )
        case .codex:
            transcriptURL = try codexTranscript(
                processID: processID,
                workingDirectory: chat.workingDirectory
            )
        }

        return AgentChatSession(
            kind: chat.kind,
            transcriptPath: transcriptURL.path,
            workingDirectory: chat.workingDirectory
        )
    }

    /// Claude publishes an exact PID-to-session map while every interactive
    /// process is alive. Use that identity instead of selecting a recent file.
    static func claudeTranscript(
        processID: pid_t,
        workingDirectory: String,
        homeDirectory: URL
    ) throws -> URL {
        let stateURL = homeDirectory
            .appendingPathComponent(".claude/sessions", isDirectory: true)
            .appendingPathComponent("\(processID).json", isDirectory: false)
        let state: [String: Any]
        do {
            let data = try Data(contentsOf: stateURL)
            guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AgentChatError.chatSessionRecordIsUnavailable(
                    reason: "Claude's process-session record is not a JSON object"
                )
            }
            state = decoded
        } catch let error as AgentChatError {
            throw error
        } catch {
            throw AgentChatError.chatSessionRecordIsUnavailable(
                reason: "Claude's process-session record could not be read: \(error.localizedDescription)"
            )
        }

        guard let recordedPID = state["pid"] as? NSNumber,
              recordedPID.int32Value == processID else {
            throw AgentChatError.chatSessionRecordIsUnavailable(
                reason: "Claude's process-session record belongs to a different process"
            )
        }
        guard let recordedDirectory = state["cwd"] as? String,
              URL(fileURLWithPath: recordedDirectory).standardizedFileURL.path
                == URL(fileURLWithPath: workingDirectory).standardizedFileURL.path else {
            throw AgentChatError.chatSessionRecordIsUnavailable(
                reason: "Claude's process-session record belongs to a different project"
            )
        }
        guard let sessionID = state["sessionId"] as? String,
              UUID(uuidString: sessionID) != nil else {
            throw AgentChatError.chatSessionRecordIsUnavailable(
                reason: "Claude's process-session record has no valid session ID"
            )
        }

        let projectsURL = homeDirectory
            .appendingPathComponent(".claude/projects", isDirectory: true)
            .standardizedFileURL
        let transcriptURL: URL
        if let recordedTranscript = state["transcriptPath"] as? String {
            guard recordedTranscript.hasPrefix("/") else {
                throw AgentChatError.chatSessionRecordIsUnavailable(
                    reason: "Claude's process-session record has a relative transcript path"
                )
            }

            let exactURL = URL(fileURLWithPath: recordedTranscript).standardizedFileURL
            let resolvedProjectsPath = projectsURL.resolvingSymlinksInPath().path
            let resolvedTranscriptPath = exactURL.resolvingSymlinksInPath().path
            let projectsPrefix = resolvedProjectsPath.hasSuffix("/")
                ? resolvedProjectsPath
                : resolvedProjectsPath + "/"
            guard resolvedTranscriptPath.hasPrefix(projectsPrefix) else {
                throw AgentChatError.chatSessionRecordIsUnavailable(
                    reason: "Claude's transcript is outside Claude's projects directory"
                )
            }
            guard exactURL.lastPathComponent == "\(sessionID).jsonl" else {
                throw AgentChatError.chatSessionRecordIsUnavailable(
                    reason: "Claude's transcript filename does not match its session ID"
                )
            }
            transcriptURL = exactURL
        } else {
            // Backward compatibility for Claude versions that publish only a
            // PID/session record. Current versions provide transcriptPath via
            // the update-safe status-line recorder and never need to recreate
            // Claude's private project-slug algorithm.
            transcriptURL = projectsURL
                .appendingPathComponent(claudeProjectSlug(recordedDirectory), isDirectory: true)
                .appendingPathComponent("\(sessionID).jsonl")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: transcriptURL.path,
            isDirectory: &isDirectory
        ), !isDirectory.boolValue else {
            throw AgentChatError.chatSessionRecordIsUnavailable(
                reason: "Claude has not saved any conversation text for this chat yet"
            )
        }

        return transcriptURL
    }

    /// Match Claude Code 2.1.220's project directory naming, including its
    /// bounded long-path suffix. JavaScript's hash operates on UTF-16 units.
    static func claudeProjectSlug(_ path: String) -> String {
        // Claude uses `/[^a-zA-Z0-9]/g` without JavaScript's Unicode flag.
        // Applying it to UTF-16 means an astral character becomes two dashes,
        // one for each surrogate. Work on code units to preserve that detail.
        let sanitizedUnits: [UInt16] = path.utf16.map { unit in
            switch unit {
            case 48...57, 65...90, 97...122: return unit
            default: return 45
            }
        }
        guard sanitizedUnits.count > 200 else {
            return String(decoding: sanitizedUnits, as: UTF16.self)
        }

        let prefix = String(decoding: sanitizedUnits.prefix(200), as: UTF16.self)
        var hash: Int32 = 0
        for unit in path.utf16 {
            hash = hash &* 31 &+ Int32(unit)
        }
        let magnitude = UInt32(hash < 0 ? -Int64(hash) : Int64(hash))
        return "\(prefix)-\(String(magnitude, radix: 36))"
    }

    /// Codex holds the active rollout file open. A root TUI rollout identifies
    /// itself in its first record with matching thread/session IDs. Ordinary
    /// TUI roots use `cli/user`; roots created by this handoff use the exact
    /// app-server source and originator written by the protected importer.
    /// Child-agent and unrelated editor rollouts do not satisfy either identity.
    private static func codexTranscript(
        processID: pid_t,
        workingDirectory: String
    ) throws -> URL {
        try codexTranscriptWithRetry(
            workingDirectory: workingDirectory,
            maximumAttempts: 6,
            openFilePaths: {
                let processIDs = try ProcessTable.snapshot()
                    .processAndDescendants(of: processID)
                return try mergeOpenFilePaths(
                    processIDs: processIDs,
                    reader: ProcessDetails.openFilePaths(of:)
                )
            },
            waitBeforeRetry: { usleep(50_000) }
        )
    }

    /// Read every process below a detected agent because a future launcher can
    /// legitimately put the recognizable Codex argv on a small native wrapper
    /// while the child TUI owns the rollout descriptor. Individual processes
    /// can exit during the snapshot; a total read failure is still reported.
    static func mergeOpenFilePaths(
        processIDs: [pid_t],
        reader: (pid_t) throws -> [String]
    ) throws -> [String] {
        guard !processIDs.isEmpty else {
            throw AgentChatError.chatSessionRecordIsUnavailable(
                reason: "Codex's process tree is empty"
            )
        }

        var paths: [String] = []
        var successfulReads = 0
        var firstFailure: Error?
        for processID in processIDs {
            do {
                paths.append(contentsOf: try reader(processID))
                successfulReads += 1
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }

        if successfulReads == 0, let firstFailure {
            throw firstFailure
        }
        return paths
    }

    /// Codex creates and opens its rollout while the TUI is starting. Retry
    /// only the exact not-open-yet state; ambiguous roots and I/O failures are
    /// real errors and must remain immediately visible.
    static func codexTranscriptWithRetry(
        workingDirectory: String,
        maximumAttempts: Int,
        openFilePaths: () throws -> [String],
        waitBeforeRetry: () -> Void
    ) throws -> URL {
        guard maximumAttempts > 0 else {
            throw AgentChatError.chatSessionRecordIsUnavailable(
                reason: "Codex rollout lookup has no attempts configured"
            )
        }

        let missingRootReason = "Codex has no open root rollout for this project"
        var lastMissingRootError: AgentChatError?
        for attempt in 0..<maximumAttempts {
            do {
                return try codexTranscript(
                    openFilePaths: openFilePaths(),
                    workingDirectory: workingDirectory
                )
            } catch let error as AgentChatError {
                guard case .chatSessionRecordIsUnavailable(let reason) = error,
                      reason == missingRootReason else {
                    throw error
                }
                lastMissingRootError = error
                if attempt + 1 < maximumAttempts {
                    waitBeforeRetry()
                }
            }
        }

        if let lastMissingRootError {
            throw lastMissingRootError
        }
        throw AgentChatError.chatSessionRecordIsUnavailable(reason: missingRootReason)
    }

    static func codexTranscript(
        openFilePaths: [String],
        workingDirectory: String
    ) throws -> URL {
        // One vnode can appear more than once when a process has duplicated a
        // descriptor. Session identity is the canonical path, not FD count.
        let candidates = Set(openFilePaths)
            .filter { $0.hasSuffix(".jsonl") && $0.contains("/.codex/sessions/") }
            .compactMap { path -> URL? in
                let url = URL(fileURLWithPath: path)
                return codexRootMetadataMatches(url, workingDirectory: workingDirectory)
                    ? url
                    : nil
            }

        guard candidates.count == 1, let transcriptURL = candidates.first else {
            let reason = candidates.isEmpty
                ? "Codex has no open root rollout for this project"
                : "Codex has more than one open root rollout for this project"
            throw AgentChatError.chatSessionRecordIsUnavailable(reason: reason)
        }
        return transcriptURL
    }

    static func codexRootMetadataMatches(_ url: URL, workingDirectory: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 256 * 1024),
              !data.isEmpty else {
            return false
        }
        let firstLine = data.prefix(upTo: data.firstIndex(of: 0x0A) ?? data.endIndex)
        guard let record = try? JSONSerialization.jsonObject(with: Data(firstLine)) as? [String: Any],
              record["type"] as? String == "session_meta",
              let payload = record["payload"] as? [String: Any],
              let threadID = payload["id"] as? String,
              let sessionID = payload["session_id"] as? String,
              threadID == sessionID,
              let cwd = payload["cwd"] as? String else {
            return false
        }

        let isOrdinaryRoot = payload["source"] as? String == "cli"
            && payload["thread_source"] as? String == "user"
        let isHandoffRoot = payload["source"] as? String == "vscode"
            && payload["thread_source"] == nil
            && payload["originator"] as? String == "local-terminal-chat-handoff"
        guard isOrdinaryRoot || isHandoffRoot else { return false }

        return URL(fileURLWithPath: cwd).standardizedFileURL.path
            == URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
    }
}

/// Starts the update-safe native handoff helper in a new terminal.
struct AgentChatHandoffCommand: Sendable {
    static let executablePath = "/Users/adamidrees/local terminal/bin/chat-handoff"

    let session: AgentChatSession

    var shellCommand: String {
        [
            Self.executablePath,
            "--source", session.kind.rawValue,
            "--transcript", session.transcriptPath,
            "--cwd", session.workingDirectory,
        ]
        .map(AgentChat.shellQuoted)
        .joined(separator: " ")
    }
}

/// The tmux pane a terminal is currently showing.
struct TmuxPane: Sendable {
    /// How long tmux is given to answer before the terminal gives up on it.
    static let timeout: TimeInterval = 5

    let tmuxPath: String
    let socketArguments: [String]
    let clientDeviceName: String

    /// Reads the socket the client is attached to out of its own command line,
    /// so this asks the same tmux server the terminal is talking to.
    init?(client: RunningProcess, clientDeviceName: String?) {
        guard let clientDeviceName else { return nil }
        self.tmuxPath = client.launchPath
        self.clientDeviceName = clientDeviceName

        var socketArguments: [String] = []
        var arguments = client.arguments.dropFirst().makeIterator()
        while let argument = arguments.next() {
            guard argument == "-L" || argument == "-S", let value = arguments.next() else { continue }
            socketArguments = [argument, value]
            break
        }
        self.socketArguments = socketArguments
    }

    /// The process running in the pane this client currently shows.
    func currentProcessID() throws -> pid_t {
        let output = try run(socketArguments + [
            "display-message", "-p", "-c", clientDeviceName, "#{pane_pid}",
        ])
        guard let paneProcessID = pid_t(output.trimmingCharacters(in: .whitespacesAndNewlines)),
              paneProcessID > 0 else {
            throw AgentChatError.tmuxReportedNoPane(output: output)
        }

        return paneProcessID
    }

    private func run(_ arguments: [String]) throws -> String {
        let tmux = Process()
        tmux.executableURL = URL(fileURLWithPath: tmuxPath)
        tmux.arguments = arguments

        let output = Pipe()
        let errorOutput = Pipe()
        tmux.standardOutput = output
        tmux.standardError = errorOutput
        tmux.standardInput = FileHandle.nullDevice

        do {
            try tmux.run()
        } catch {
            throw AgentChatError.tmuxCouldNotBeAsked(reason: error.localizedDescription)
        }

        // tmux answers a running server immediately. A server that has stopped
        // answering must not hold the terminal, so it is given a deadline and
        // then stopped.
        let deadline = Date().addingTimeInterval(Self.timeout)
        while tmux.isRunning, Date() < deadline {
            usleep(10_000)
        }
        guard !tmux.isRunning else {
            tmux.terminate()
            throw AgentChatError.tmuxDidNotAnswer(seconds: Int(Self.timeout))
        }

        let standardOutput = output.fileHandleForReading.readDataToEndOfFile()
        guard tmux.terminationStatus == 0 else {
            let standardError = String(
                bytes: errorOutput.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines)
            let exitStatus = "exit status \(tmux.terminationStatus)"
            guard let standardError, !standardError.isEmpty else {
                throw AgentChatError.tmuxCouldNotBeAsked(reason: exitStatus)
            }

            throw AgentChatError.tmuxCouldNotBeAsked(reason: standardError)
        }
        guard let answer = String(bytes: standardOutput, encoding: .utf8) else {
            throw AgentChatError.tmuxCouldNotBeAsked(
                reason: "tmux answered with bytes that are not text."
            )
        }

        return answer
    }
}
#endif
