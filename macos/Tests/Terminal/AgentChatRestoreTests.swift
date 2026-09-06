import Foundation
import Testing
@testable import Ghostty

struct AgentChatRestoreTests {
    private typealias RolloutState = AgentChatRestore.CodexRolloutState

    private let meta = #"{"timestamp":"2026-09-06T00:00:00.000Z","type":"session_meta","payload":{"id":"t","cwd":"/tmp"}}"#
    private let toolCall = #"{"timestamp":"2026-09-06T00:00:00.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"ls"}}"#
    private let tokenCount = #"{"timestamp":"2026-09-06T00:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":null}}"#
    private let threadID = "0f2c3d4e-1111-4222-8333-944455556666"

    private func event(_ type: String) -> String {
        #"{"timestamp":"2026-09-06T00:00:00.000Z","type":"event_msg","payload":{"type":"\#(type)","turn_id":"turn"}}"#
    }

    /// A tool-output record that occupies exactly `totalBytes` of the file,
    /// its trailing newline included, so a chunk boundary can be placed on
    /// purpose.
    private func filler(totalBytes: Int) -> String {
        let frame = #"{"timestamp":"2026-09-06T00:00:00.000Z","type":"response_item","payload":{"type":"custom_tool_call_output","output":""}}"#
        let padding = String(repeating: "x", count: totalBytes - 1 - frame.utf8.count)
        return frame.replacingOccurrences(of: #""output":"""#, with: #""output":""# + padding + "\"")
    }

    /// A rollout made of the given records, one per line.
    private func rollout(_ records: [String]) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rollout-2026-09-06T00-00-00-\(UUID().uuidString.lowercased()).jsonl")
        try (records.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    // MARK: - Rollout state

    @Test func codexThreadCutOffMidTaskIsBusy() throws {
        let path = try rollout([meta, event("task_started"), event("task_complete"), event("task_started"), toolCall])
        #expect(RolloutState.read(rolloutPath: path)?.isBusy == true)
    }

    @Test func codexThreadWhoseTaskCompletedIsIdle() throws {
        let path = try rollout([meta, event("task_started"), toolCall, event("task_complete"), tokenCount])
        #expect(RolloutState.read(rolloutPath: path)?.isBusy == false)
    }

    @Test func codexThreadInterruptedByTheUserIsIdle() throws {
        let path = try rollout([meta, event("task_started"), toolCall, event("turn_aborted")])
        #expect(RolloutState.read(rolloutPath: path)?.isBusy == false)
    }

    @Test func codexThreadThatNeverStartedATaskIsIdle() throws {
        let path = try rollout([meta])
        #expect(RolloutState.read(rolloutPath: path)?.isBusy == false)
    }

    @Test func missingRolloutIsUnreadable() {
        #expect(RolloutState.read(rolloutPath: "/nonexistent/rollout.jsonl") == nil)
    }

    @Test func boundaryBuriedUnderOutputsLargerThanAChunkIsStillFound() throws {
        let huge = filler(totalBytes: RolloutState.chunkBytes * 2 + RolloutState.chunkBytes / 3)
        let busy = try rollout([meta, event("task_started"), huge, toolCall, huge])
        #expect(RolloutState.read(rolloutPath: busy)?.isBusy == true)

        let idle = try rollout([meta, event("task_started"), huge, event("task_complete"), huge])
        #expect(RolloutState.read(rolloutPath: idle)?.isBusy == false)
    }

    @Test func chunkBoundaryFallingOnTheStartOfARecordLosesNothing() throws {
        // Everything after the boundary record is exactly one chunk, so the
        // first chunk read begins at the start of the filler record.
        let path = try rollout([meta, event("task_started"), filler(totalBytes: RolloutState.chunkBytes)])
        #expect(RolloutState.read(rolloutPath: path)?.isBusy == true)
    }

    @Test func chunkBoundaryFallingOnANewlineLosesNothing() throws {
        // One byte less: the first chunk read begins with the newline that
        // ends the boundary record.
        let path = try rollout([meta, event("task_started"), filler(totalBytes: RolloutState.chunkBytes - 1)])
        #expect(RolloutState.read(rolloutPath: path)?.isBusy == true)

        let idle = try rollout([
            meta, event("task_started"), event("task_complete"), filler(totalBytes: RolloutState.chunkBytes - 1),
        ])
        #expect(RolloutState.read(rolloutPath: idle)?.isBusy == false)
    }

    @Test func toolOutputQuotingABoundaryRecordIsNotABoundary() throws {
        let quoting = #"{"timestamp":"2026-09-06T00:00:00.000Z","type":"response_item","payload":{"type":"custom_tool_call_output","output":"{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}"}}"#
        let path = try rollout([meta, event("task_started"), event("task_complete"), quoting])
        #expect(RolloutState.read(rolloutPath: path)?.isBusy == false)
    }

    @Test func onlyTaskBoundaryEventsDecide() {
        #expect(RolloutState.boundaryType(of: Data(event("task_started").utf8)) == "task_started")
        #expect(RolloutState.boundaryType(of: Data(event("turn_aborted").utf8)) == "turn_aborted")
        #expect(RolloutState.boundaryType(of: Data(tokenCount.utf8)) == nil)
        #expect(RolloutState.boundaryType(of: Data(toolCall.utf8)) == nil)
        #expect(RolloutState.boundaryType(of: Data("not json".utf8)) == nil)
    }

    // MARK: - Dropping the model override

    @Test func modelOverridesAreDroppedSoTheThreadKeepsItsOwnModel() {
        // Every form Codex accepts for naming a model, and the config keys
        // that switch it from RestoreFromThread to OverrideFromCurrentConfig.
        #expect(AgentChatRestore.codexResumeArguments(["--model", "gpt-5.6-sol"]) == [])
        #expect(AgentChatRestore.codexResumeArguments(["--model=gpt-5.6-sol"]) == [])
        #expect(AgentChatRestore.codexResumeArguments(["-m", "gpt-5.6-sol"]) == [])
        #expect(AgentChatRestore.codexResumeArguments(["-c", "model=\"gpt-5.6-sol\""]) == [])
        #expect(AgentChatRestore.codexResumeArguments(["-c", "model_provider=\"openai\""]) == [])
        #expect(AgentChatRestore.codexResumeArguments(["-c", "model_reasoning_effort=\"max\""]) == [])
        #expect(AgentChatRestore.codexResumeArguments(["--config", "model=\"x\""]) == [])
        #expect(AgentChatRestore.codexResumeArguments(["--config=model=\"x\""]) == [])
    }

    @Test func everyOtherOptionSurvivesUnchanged() {
        // Config keys that merely begin with "model" are not model identity
        // and must be kept, or a restored chat loses its context window.
        let arguments = [
            "-c", "agents.max_threads=20",
            "--dangerously-bypass-approvals-and-sandbox",
            "--model", "gpt-5.6-sol",
            "-c", "model_reasoning_effort=\"max\"",
            "-c", "model_verbosity=\"high\"",
            "-c", "model_context_window=1000000",
            "-c", "model_auto_compact_token_limit=1000000",
            "--search", "--add-dir", "/tmp",
        ]
        #expect(AgentChatRestore.codexResumeArguments(arguments) == [
            "-c", "agents.max_threads=20",
            "--dangerously-bypass-approvals-and-sandbox",
            "-c", "model_verbosity=\"high\"",
            "-c", "model_context_window=1000000",
            "-c", "model_auto_compact_token_limit=1000000",
            "--search", "--add-dir", "/tmp",
        ])
    }

    @Test func aTrailingOptionMissingItsValueDoesNotRunOffTheEnd() {
        #expect(AgentChatRestore.codexResumeArguments(["--search", "--model"]) == ["--search"])
        #expect(AgentChatRestore.codexResumeArguments(["--search", "-c"]) == ["--search", "-c"])
    }

    // MARK: - Reading back a line we wrote

    @Test func quotedTokensRoundTrip() {
        let tokens = ["/Users/t/codex", "resume", threadID, "it's mid-turn", "-c", "k=\"v\""]
        let line = AgentChat.surfaceCommand(kind: .codex, tokens: tokens)
        #expect(AgentChatRestore.shellQuotedTokens(line) == tokens)
    }

    @Test func linesWeDidNotWriteAreNotParsed() {
        #expect(AgentChatRestore.shellQuotedTokens("") == nil)
        #expect(AgentChatRestore.shellQuotedTokens("codex resume") == nil)
        #expect(AgentChatRestore.shellQuotedTokens("'unterminated") == nil)
        #expect(AgentChatRestore.shellQuotedTokens("'a''b'") == nil)
    }

    // MARK: - Saved resume lines

    private var savedResume: String {
        "'/Users/tester/.codex/bin/codex' 'resume' '\(threadID)' '-c' 'agents.max_threads=20'"
            + " '--model' 'gpt-5.6-sol' '-c' 'model_reasoning_effort=\"max\"'"
            + " '-c' 'model_context_window=1000000'"
    }

    /// `savedResume` as it must actually be started: no model override, so
    /// Codex restores the model the chat was really using.
    private var restoringItsModel: String {
        "'/Users/tester/.codex/bin/codex' 'resume' '\(threadID)' '-c' 'agents.max_threads=20'"
            + " '-c' 'model_context_window=1000000'"
    }

    private var continuingAndRestoringItsModel: String {
        "'/Users/tester/.codex/bin/codex' 'resume' '\(threadID)' "
            + AgentChat.shellQuoted(AgentChatRestore.continuePrompt)
            + " '-c' 'agents.max_threads=20' '-c' 'model_context_window=1000000'"
    }

    @Test func savedResumeOfABusyThreadContinuesAndKeepsItsModel() throws {
        let path = try rollout([meta, event("task_started"), toolCall])
        var lookedUp: String?
        let launched = AgentChatRestore.codexResumeLaunchCommand(savedResume) { lookedUp = $0; return path }
        #expect(lookedUp == threadID)
        #expect(launched == continuingAndRestoringItsModel)
    }

    @Test func savedResumeOfAnIdleThreadKeepsItsModelWithoutAPrompt() throws {
        let path = try rollout([meta, event("task_started"), event("task_complete")])
        #expect(AgentChatRestore.codexResumeLaunchCommand(savedResume) { _ in path } == restoringItsModel)
    }

    @Test func savedResumeAlreadyContinuingIsNotToldTwice() throws {
        var consulted = false
        let launched = AgentChatRestore.codexResumeLaunchCommand(continuingAndRestoringItsModel) { _ in
            consulted = true
            return nil
        }
        #expect(!consulted)
        #expect(launched == continuingAndRestoringItsModel)
    }

    @Test func savedResumeWhoseRolloutIsGoneStillDropsTheModelOverride() {
        // The prompt needs the rollout; dropping the override never does.
        #expect(AgentChatRestore.codexResumeLaunchCommand(savedResume) { _ in nil } == restoringItsModel)
    }

    @Test func linesThatAreNotACodexResumeAreLeftAlone() {
        let lines = [
            "'/bin/zsh' '-c' ''\\''/Users/tester/local terminal/bin/claude'\\'' '\\''--resume'\\'' '\\''\(threadID)'\\'''",
            "'/Users/tester/local terminal/bin/claude' '--model' 'claude-opus-5' '--resume' '\(threadID)'",
            "'/Users/tester/.codex/bin/codex' 'fork' '--last' '--model' 'gpt-5.6-sol'",
            "'/Users/tester/.codex/bin/codex' 'resume' 'not-a-thread-id'",
            // A fresh Codex has no thread to restore a model from, so its
            // launch model is the right one and must be kept.
            "'/Users/tester/.codex/bin/codex' '--model' 'gpt-5.6-sol'",
        ]
        for line in lines {
            let launched = AgentChatRestore.codexResumeLaunchCommand(line) { _ in
                Issue.record("looked up a rollout for \(line)")
                return nil
            }
            #expect(launched == line)
        }
    }

    @Test func launchableCommandRepairsClaudeAndFreesCodexsModel() throws {
        let claude = "'/Users/adamidrees/local terminal/bin/claude' '--model' '<synthetic>' '--resume' '\(threadID)'"
        #expect(AgentChatRestore.launchableCommand(claude).hasPrefix("'/bin/zsh' '-c' "))
        #expect(!AgentChatRestore.launchableCommand(claude).contains("<synthetic>"))
        // A Claude line keeps its model: Claude has no RestoreFromThread, and
        // its real model is resolved separately from the transcript.
        #expect(AgentChatRestore.launchableCommand(claude).contains("--resume"))
        #expect(!AgentChatRestore.launchableCommand(savedResume).contains("gpt-5.6-sol"))
    }

    // MARK: - One-time restart bridge selection

    @Test func exactSavedSessionWinsWithoutConsumingTheRestartBridge() {
        var bridgeWasRead = false
        let selected = AgentChatRestore.restorationCommand(saved: savedResume) {
            bridgeWasRead = true
            return "bridged"
        }

        #expect(selected == savedResume)
        #expect(!bridgeWasRead)
    }

    @Test func exactGuardedClaudeSessionWinsWithoutConsumingTheRestartBridge() {
        let inner = AgentChat.surfaceCommand(
            kind: .claude,
            tokens: [AgentChat.claudeLauncherPath, "--resume", threadID])
        let guarded = AgentChat.guardedShellCommand(commandLine: inner)
        var bridgeWasRead = false

        let selected = AgentChatRestore.restorationCommand(saved: guarded) {
            bridgeWasRead = true
            return "bridged"
        }

        #expect(selected == guarded)
        #expect(!bridgeWasRead)
    }

    @Test func restartBridgeReplacesAGenericSavedAgentLaunch() {
        let generic = "'/Users/tester/.codex/bin/codex' '--model' 'gpt-5.6-sol'"

        let selected = AgentChatRestore.restorationCommand(saved: generic) { savedResume }

        #expect(selected == savedResume)
    }

    @Test func genericSavedLaunchSurvivesWhenTheRestartBridgeHasNothing() {
        let generic = "'/Users/tester/.codex/bin/codex' '--model' 'gpt-5.6-sol'"

        let selected = AgentChatRestore.restorationCommand(saved: generic) { nil }

        #expect(selected == generic)
    }

    // MARK: - Paused supervisor

    /// What bin/five-hour-watchdog writes for a local-claude wrapper that is
    /// waiting out a resource stop: the exact launcher line it will run again.
    private let pauseNote = """
        {"pid": 4242, "since": 1757150000.0,
         "session_id": "4c1d2e3f-1111-4222-8333-944455556666",
         "cwd": "/Users/tester/project", "config_dir": "/Users/tester/.claude",
         "launcher_arguments": ["--full-tools"],
         "argv": ["--dangerously-skip-permissions", "--model", "claude-opus-5",
                  "--resume", "4c1d2e3f-1111-4222-8333-944455556666",
                  "This chat was killed mid-turn and the terminal relaunched it automatically."],
         "reason": "stopped by the resource guard (exit 75: the machine was short on memory or disk)"}
        """

    @Test func pausedSupervisorNoteIsTheChatItWillRelaunch() throws {
        let chat = try #require(try AgentChat.paused(
            fromNote: Data(pauseNote.utf8),
            supervisorPID: 4242,
            workingDirectory: "/Users/tester/project"
        ))
        #expect(chat.kind == .claude)
        #expect(chat.isPausedSupervisor)
        #expect(chat.processID == nil)
        #expect(chat.workingDirectory == "/Users/tester/project")
        #expect(chat.configDir == "/Users/tester/.claude")
        #expect(chat.launchExecutablePath == AgentChat.claudeLauncherPath)
        // Its own arguments name the session exactly, as a resumed tab's do.
        #expect(AgentChatRestore.resumedSessionID(inArgumentsOf: chat) == "4c1d2e3f-1111-4222-8333-944455556666")
        // The relaunch keeps the launcher's mode flag first and drops the
        // prompt and the old --resume; the restore adds the session back.
        #expect(chat.launcherArguments == ["--full-tools", "--dangerously-skip-permissions", "--model", "claude-opus-5"])

        let command = try #require(AgentChatRestore.resumeCommand(for: chat))
        #expect(command.hasPrefix(AgentChat.guardedShellPrefix))
        let fullTools = try #require(command.range(of: "--full-tools"))
        let resume = try #require(command.range(of: "--resume"))
        #expect(fullTools.lowerBound < resume.lowerBound)
        #expect(command.contains("4c1d2e3f-1111-4222-8333-944455556666"))
        #expect(!command.contains("killed mid-turn"))
    }

    @Test func pauseNoteWithoutARelaunchIsNotAChat() throws {
        #expect(try AgentChat.paused(
            fromNote: Data(#"{"pid": 4242, "since": 1}"#.utf8),
            supervisorPID: 4242,
            workingDirectory: "/Users/tester/project"
        ) == nil)
    }

    @Test func unreadablePauseNoteIsAnErrorNotABareShell() {
        #expect(throws: (any Error).self) {
            try AgentChat.paused(
                fromNote: Data("not json".utf8),
                supervisorPID: 4242,
                workingDirectory: "/Users/tester/project"
            )
        }
    }

    @Test func localClaudeSupervisorIsRecognizedByItsScriptNotItsShell() {
        let supervisor = RunningProcess(
            processID: 4242,
            executablePath: "/opt/homebrew/bin/bash",
            arguments: ["bash", "/Users/tester/local terminal/bin/local-claude", "--model", "claude-opus-5"]
        )
        let loginShell = RunningProcess(processID: 4243, executablePath: "/bin/zsh", arguments: ["-zsh"])
        let hook = RunningProcess(
            processID: 4244,
            executablePath: "/bin/bash",
            arguments: ["bash", "/Users/tester/.claude/hooks/record-claude-session"]
        )
        #expect(supervisor.isLocalClaudeSupervisor)
        #expect(AgentChatKind.kind(of: supervisor) == nil)  // a wrapper, never the agent
        #expect(!loginShell.isLocalClaudeSupervisor)
        #expect(!hook.isLocalClaudeSupervisor)
    }

    @Test func pauseNoteLivesNextToTheSupervisorMarker() {
        let url = AgentChat.pauseNoteURL(supervisorPID: 4242, homeDirectory: URL(fileURLWithPath: "/Users/tester"))
        #expect(url.path == "/Users/tester/.claude-profiles/five-hour-switch/supervisor-notes/4242.paused.json")
    }
}
