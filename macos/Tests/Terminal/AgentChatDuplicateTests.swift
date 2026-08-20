import Foundation
import Testing
@testable import Ghostty

struct AgentChatDuplicateTests {
    @Test func claudeChatIsContinuedAsItsOwnCopy() {
        let chat = AgentChat(
            kind: .claude,
            executablePath: "/Users/tester/.local/bin/claude",
            arguments: ["--dangerously-skip-permissions", "--model", "claude-opus-5", "--effort", "max"],
            workingDirectory: "/Users/tester/project"
        )

        #expect(chat.duplicateCommand == [
            "'/Users/tester/.local/bin/claude'",
            "'--dangerously-skip-permissions'",
            "'--model'",
            "'claude-opus-5'",
            "'--effort'",
            "'max'",
            "'--continue'",
            "'--fork-session'",
        ].joined(separator: " "))
    }

    @Test func codexChatIsForkedBeforeItsOwnOptions() {
        let chat = AgentChat(
            kind: .codex,
            executablePath: "/Users/tester/local terminal/.build-cache/codex-target/debug/codex",
            arguments: ["--strict-config", "-c", "mcp_servers={}", "--search"],
            workingDirectory: "/Users/tester/project"
        )

        // `fork` is a subcommand, so every option it accepts has to follow it.
        #expect(chat.duplicateCommand == [
            "'/Users/tester/local terminal/.build-cache/codex-target/debug/codex'",
            "'fork'",
            "'--last'",
            "'--strict-config'",
            "'-c'",
            "'mcp_servers={}'",
            "'--search'",
        ].joined(separator: " "))
    }

    @Test func startingPromptIsNotSentToTheCopy() {
        let chat = AgentChat(
            kind: .claude,
            executablePath: "/usr/local/bin/claude",
            arguments: ["--model", "claude-opus-5", "fix the failing build"],
            workingDirectory: "/Users/tester/project"
        )

        #expect(chat.preservedArguments == ["--model", "claude-opus-5"])
    }

    @Test func anotherChatSelectionIsNotCarriedOver() {
        let claude = AgentChat(
            kind: .claude,
            executablePath: "/usr/local/bin/claude",
            arguments: ["--resume", "6f4c1b3e-0000-4000-8000-000000000000", "--print", "--effort", "max"],
            workingDirectory: "/Users/tester/project"
        )
        let codex = AgentChat(
            kind: .codex,
            executablePath: "/usr/local/bin/codex",
            arguments: ["resume", "6f4c1b3e-0000-4000-8000-000000000000", "--search"],
            workingDirectory: "/Users/tester/project"
        )

        #expect(claude.preservedArguments == ["--effort", "max"])
        #expect(codex.preservedArguments == ["--search"])
    }

    @Test func optionCarryingItsOwnValueStaysOneArgument() {
        let chat = AgentChat(
            kind: .codex,
            executablePath: "/usr/local/bin/codex",
            arguments: ["--config=model_reasoning_effort=high", "--search"],
            workingDirectory: "/Users/tester/project"
        )

        #expect(chat.preservedArguments == ["--config=model_reasoning_effort=high", "--search"])
    }

    @Test func pathsWithSpacesSurviveTheShell() {
        #expect(AgentChat.shellQuoted("/Users/tester/local terminal/bin/claude")
            == "'/Users/tester/local terminal/bin/claude'")
        #expect(AgentChat.shellQuoted("it's here") == "'it'\\''s here'")
    }

    @Test func versionNumberedAgentIsFoundByTheNameItWasRunAs() {
        let claude = RunningProcess(
            processID: 4242,
            executablePath: "/Users/tester/.local/share/claude/versions/2.1.220",
            arguments: ["claude", "--effort", "max"]
        )

        #expect(AgentChatKind.kind(of: claude) == .claude)
    }

    @Test func locallyNamedCodexBinaryIsRecognizedAsCodex() {
        let codex = RunningProcess(
            processID: 4242,
            executablePath: "/Users/tester/.codex/bin/codex-claude-statusline",
            arguments: ["codex-claude-statusline"]
        )

        #expect(AgentChatKind.kind(of: codex) == .codex)
    }

    @Test func wrapperScriptNamedAfterTheAgentIsNotTheAgent() {
        // A shell script named `claude` runs as bash with `claude` as its own
        // first argument. The real agent is one of its children.
        let wrapper = RunningProcess(
            processID: 4242,
            executablePath: "/bin/bash",
            arguments: ["/Users/tester/local terminal/bin/claude"]
        )

        #expect(AgentChatKind.kind(of: wrapper) == nil)
    }

    @Test func programRunByAnInterpreterIsStartedByItsOwnPath() {
        let interpreted = RunningProcess(
            processID: 4242,
            executablePath: "/opt/homebrew/bin/node",
            arguments: ["/bin/sh", "--flag"]
        )
        let native = RunningProcess(
            processID: 4243,
            executablePath: "/Users/tester/.local/share/claude/versions/2.1.220",
            arguments: ["claude"]
        )

        #expect(interpreted.launchPath == "/bin/sh")
        #expect(native.launchPath == "/Users/tester/.local/share/claude/versions/2.1.220")
    }

    @Test func kernelArgumentBufferIsReadAsExecutableAndArguments() throws {
        let buffer = kernelArgumentBuffer(
            executablePath: "/usr/local/bin/codex",
            arguments: ["codex", "--search"],
            padding: 3
        )

        let process = try ProcessDetails.parse(buffer, of: 4242)

        #expect(process.executablePath == "/usr/local/bin/codex")
        #expect(process.arguments == ["codex", "--search"])
        #expect(process.invokedName == "codex")
    }

    @Test func truncatedArgumentBufferFailsVisibly() {
        let buffer = kernelArgumentBuffer(
            executablePath: "/usr/local/bin/codex",
            arguments: ["codex", "--search"],
            padding: 1
        )

        do {
            _ = try ProcessDetails.parse(buffer.prefix(buffer.count - 6), of: 4242)
            Issue.record("Expected a truncated argument buffer to be rejected")
        } catch AgentChatError.processArgumentsAreDamaged(let pid) {
            #expect(pid == 4242)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func handoffCommandPassesExactClaudeSessionThroughProtectedHelper() {
        let session = AgentChatSession(
            kind: .claude,
            transcriptPath: "/Users/tester/.claude/projects/a/Claude's chat.jsonl",
            workingDirectory: "/Users/tester/local terminal"
        )

        #expect(AgentChatHandoffCommand(session: session).shellCommand == [
            "'/Users/adamidrees/local terminal/bin/chat-handoff'",
            "'--source'",
            "'claude'",
            "'--transcript'",
            "'/Users/tester/.claude/projects/a/Claude'\\''s chat.jsonl'",
            "'--cwd'",
            "'/Users/tester/local terminal'",
        ].joined(separator: " "))
    }

    @Test func handoffCommandIdentifiesCodexAsTheSource() {
        let session = AgentChatSession(
            kind: .codex,
            transcriptPath: "/Users/tester/.codex/sessions/rollout.jsonl",
            workingDirectory: "/Users/tester/project"
        )

        #expect(AgentChatHandoffCommand(session: session).shellCommand.contains(
            "'--source' 'codex'"
        ))
    }

    @Test func claudeProjectSlugMatchesJavaScriptUTF16Rules() {
        #expect(
            AgentChatSessionLocator.claudeProjectSlug("/Users/é/🚀 project")
                == "-Users------project"
        )

        let longPath = "/" + String(repeating: "a", count: 205)
        let expectedPrefix = "-" + String(repeating: "a", count: 199)
        #expect(
            AgentChatSessionLocator.claudeProjectSlug(longPath)
                == "\(expectedPrefix)-bn8w8e"
        )
    }

    @Test func claudePIDRecordSelectsItsOwnTranscript() throws {
        try withAgentChatTemporaryDirectory { temporaryHome in
            let fileManager = FileManager.default
            let processID: pid_t = 4242
            let sessionID = "6f4c1b3e-0000-4000-8000-000000000000"
            let project = temporaryHome.appendingPathComponent("Work Space")
            try fileManager.createDirectory(at: project, withIntermediateDirectories: true)

            let stateDirectory = temporaryHome
                .appendingPathComponent(".claude/sessions", isDirectory: true)
            try fileManager.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: true
            )
            try agentChatJSONData([
                "pid": processID,
                "sessionId": sessionID,
                "cwd": project.path,
            ]).write(to: stateDirectory.appendingPathComponent("\(processID).json"))

            let projectDirectory = temporaryHome
                .appendingPathComponent(".claude/projects", isDirectory: true)
                .appendingPathComponent(
                    AgentChatSessionLocator.claudeProjectSlug(project.path),
                    isDirectory: true
                )
            try fileManager.createDirectory(
                at: projectDirectory,
                withIntermediateDirectories: true
            )
            let expectedTranscript = projectDirectory
                .appendingPathComponent("\(sessionID).jsonl")
            try Data("{}\n".utf8).write(to: expectedTranscript)
            try Data("decoy\n".utf8).write(
                to: projectDirectory.appendingPathComponent("newer-decoy.jsonl")
            )

            let transcript = try AgentChatSessionLocator.claudeTranscript(
                processID: processID,
                workingDirectory: project.path,
                homeDirectory: temporaryHome
            )

            #expect(transcript == expectedTranscript)
        }
    }

    @Test func claudeStatusLineRecordSelectsItsExactTranscriptPath() throws {
        try withAgentChatTemporaryDirectory { temporaryHome in
            let fileManager = FileManager.default
            let processID: pid_t = 4242
            let sessionID = "6f4c1b3e-0000-4000-8000-000000000000"
            let project = temporaryHome.appendingPathComponent("Work Space")
            let transcriptDirectory = temporaryHome
                .appendingPathComponent(".claude/projects/future-format", isDirectory: true)
            let transcript = transcriptDirectory.appendingPathComponent("\(sessionID).jsonl")
            let stateDirectory = temporaryHome
                .appendingPathComponent(".claude/sessions", isDirectory: true)
            try fileManager.createDirectory(at: project, withIntermediateDirectories: true)
            try fileManager.createDirectory(
                at: transcriptDirectory,
                withIntermediateDirectories: true
            )
            try fileManager.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: true
            )
            try Data("{}\n".utf8).write(to: transcript)
            try agentChatJSONData([
                "pid": processID,
                "sessionId": sessionID,
                "transcriptPath": transcript.path,
                "cwd": project.path,
            ]).write(to: stateDirectory.appendingPathComponent("\(processID).json"))

            let selected = try AgentChatSessionLocator.claudeTranscript(
                processID: processID,
                workingDirectory: project.path,
                homeDirectory: temporaryHome
            )

            #expect(selected == transcript)
        }
    }

    @Test func claudeStatusLineRecordRejectsTranscriptOutsideProjectsRoot() throws {
        try withAgentChatTemporaryDirectory { temporaryHome in
            let fileManager = FileManager.default
            let processID: pid_t = 4242
            let sessionID = "6f4c1b3e-0000-4000-8000-000000000000"
            let project = temporaryHome.appendingPathComponent("Work Space")
            let transcript = temporaryHome.appendingPathComponent("\(sessionID).jsonl")
            let stateDirectory = temporaryHome
                .appendingPathComponent(".claude/sessions", isDirectory: true)
            try fileManager.createDirectory(at: project, withIntermediateDirectories: true)
            try fileManager.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: true
            )
            try Data("{}\n".utf8).write(to: transcript)
            try agentChatJSONData([
                "pid": processID,
                "sessionId": sessionID,
                "transcriptPath": transcript.path,
                "cwd": project.path,
            ]).write(to: stateDirectory.appendingPathComponent("\(processID).json"))

            do {
                _ = try AgentChatSessionLocator.claudeTranscript(
                    processID: processID,
                    workingDirectory: project.path,
                    homeDirectory: temporaryHome
                )
                Issue.record("Expected a transcript outside Claude projects to be rejected")
            } catch AgentChatError.chatSessionRecordIsUnavailable(let reason) {
                #expect(reason.contains("outside Claude's projects directory"))
            }
        }
    }

    @Test func claudePIDRecordForAnotherProjectFailsVisibly() throws {
        try withAgentChatTemporaryDirectory { temporaryHome in
            let processID: pid_t = 4242
            let stateDirectory = temporaryHome
                .appendingPathComponent(".claude/sessions", isDirectory: true)
            try FileManager.default.createDirectory(
                at: stateDirectory,
                withIntermediateDirectories: true
            )
            try agentChatJSONData([
                "pid": processID,
                "sessionId": "6f4c1b3e-0000-4000-8000-000000000000",
                "cwd": "/Users/tester/other-project",
            ]).write(to: stateDirectory.appendingPathComponent("\(processID).json"))

            do {
                _ = try AgentChatSessionLocator.claudeTranscript(
                    processID: processID,
                    workingDirectory: "/Users/tester/selected-project",
                    homeDirectory: temporaryHome
                )
                Issue.record("Expected a mismatched Claude project to be rejected")
            } catch AgentChatError.chatSessionRecordIsUnavailable(let reason) {
                #expect(reason.contains("different project"))
            }
        }
    }

    @Test func codexOpenFilesSelectOnlyTheMatchingRootRollout() throws {
        try withAgentChatTemporaryDirectory { directory in
            let sessionsDirectory = directory
                .appendingPathComponent(".codex/sessions/2026/08/10", isDirectory: true)
            try FileManager.default.createDirectory(
                at: sessionsDirectory,
                withIntermediateDirectories: true
            )
            let workingDirectory = directory.appendingPathComponent("selected-project").path
            let root = sessionsDirectory.appendingPathComponent("root.jsonl")
            let subagent = sessionsDirectory.appendingPathComponent("subagent.jsonl")
            let otherProject = sessionsDirectory.appendingPathComponent("other.jsonl")
            let noise = sessionsDirectory.appendingPathComponent("noise.jsonl")

            try writeCodexSessionMetadata(
                to: root,
                id: "019fbe00-17e5-7f10-9b30-d7c67d42a189",
                sessionID: "019fbe00-17e5-7f10-9b30-d7c67d42a189",
                cwd: workingDirectory,
                source: "cli",
                threadSource: "user"
            )
            try writeCodexSessionMetadata(
                to: subagent,
                id: "019fbe39-eda1-7b12-a0ff-c32448c5921f",
                sessionID: "019fbe00-17e5-7f10-9b30-d7c67d42a189",
                cwd: workingDirectory,
                source: ["subagent": ["depth": 1]],
                threadSource: "subagent"
            )
            try writeCodexSessionMetadata(
                to: otherProject,
                id: "019fbe22-17e5-7f10-9b30-d7c67d42a189",
                sessionID: "019fbe22-17e5-7f10-9b30-d7c67d42a189",
                cwd: "/Users/tester/another-project",
                source: "cli",
                threadSource: "user"
            )
            try Data("not-json\n".utf8).write(to: noise)

            let selected = try AgentChatSessionLocator.codexTranscript(
                openFilePaths: [noise.path, subagent.path, root.path, root.path, otherProject.path],
                workingDirectory: workingDirectory
            )

            #expect(selected == root)
        }
    }

    @Test func codexRolloutLookupRetriesUntilTheRootFileIsOpen() throws {
        try withAgentChatTemporaryDirectory { directory in
            let sessionsDirectory = directory
                .appendingPathComponent(".codex/sessions", isDirectory: true)
            try FileManager.default.createDirectory(
                at: sessionsDirectory,
                withIntermediateDirectories: true
            )
            let root = sessionsDirectory.appendingPathComponent("root.jsonl")
            let workingDirectory = directory.appendingPathComponent("project").path
            let id = "019fbe00-17e5-7f10-9b30-d7c67d42a189"
            try writeCodexSessionMetadata(
                to: root,
                id: id,
                sessionID: id,
                cwd: workingDirectory,
                source: "cli",
                threadSource: "user"
            )
            var readCount = 0
            var waitCount = 0

            let selected = try AgentChatSessionLocator.codexTranscriptWithRetry(
                workingDirectory: workingDirectory,
                maximumAttempts: 3,
                openFilePaths: {
                    readCount += 1
                    return readCount == 1 ? [] : [root.path]
                },
                waitBeforeRetry: { waitCount += 1 }
            )

            #expect(selected == root)
            #expect(readCount == 2)
            #expect(waitCount == 1)
        }
    }

    @Test func codexOpenFileScanIncludesARecognizedWrappersDescendant() throws {
        let wrapperPID: pid_t = 4242
        let agentPID: pid_t = 4243
        let expected = "/Users/tester/.codex/sessions/root.jsonl"

        let paths = try AgentChatSessionLocator.mergeOpenFilePaths(
            processIDs: [wrapperPID, agentPID],
            reader: { processID in
                switch processID {
                case wrapperPID: return []
                case agentPID: return [expected]
                default:
                    throw AgentChatError.processArgumentsAreUnavailable(
                        pid: processID,
                        code: EINVAL
                    )
                }
            }
        )

        #expect(paths == [expected])
    }

    @Test func codexOpenFileScanDoesNotHideTotalReadFailure() {
        do {
            _ = try AgentChatSessionLocator.mergeOpenFilePaths(
                processIDs: [4242, 4243],
                reader: { processID in
                    throw AgentChatError.processArgumentsAreUnavailable(
                        pid: processID,
                        code: EPERM
                    )
                }
            )
            Issue.record("Expected total Codex descriptor failure to be reported")
        } catch AgentChatError.processArgumentsAreUnavailable(let pid, let code) {
            #expect(pid == 4242)
            #expect(code == EPERM)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func codexRolloutSelectionRejectsAmbiguousRoots() throws {
        try withAgentChatTemporaryDirectory { directory in
            let sessionsDirectory = directory
                .appendingPathComponent(".codex/sessions", isDirectory: true)
            try FileManager.default.createDirectory(
                at: sessionsDirectory,
                withIntermediateDirectories: true
            )
            let first = sessionsDirectory.appendingPathComponent("first.jsonl")
            let second = sessionsDirectory.appendingPathComponent("second.jsonl")
            let workingDirectory = "/Users/tester/project"
            for (url, id) in [
                (first, "019fbe00-17e5-7f10-9b30-d7c67d42a189"),
                (second, "019fbe22-17e5-7f10-9b30-d7c67d42a189"),
            ] {
                try writeCodexSessionMetadata(
                    to: url,
                    id: id,
                    sessionID: id,
                    cwd: workingDirectory,
                    source: "cli",
                    threadSource: "user"
                )
            }

            do {
                _ = try AgentChatSessionLocator.codexTranscript(
                    openFilePaths: [first.path, second.path],
                    workingDirectory: workingDirectory
                )
                Issue.record("Expected ambiguous Codex root rollouts to be rejected")
            } catch AgentChatError.chatSessionRecordIsUnavailable(let reason) {
                #expect(reason.contains("more than one"))
            }
        }
    }

    @Test func codexOpenFilesSelectsProtectedHandoffImport() throws {
        try withAgentChatTemporaryDirectory { directory in
            let sessionsDirectory = directory
                .appendingPathComponent(".codex/sessions", isDirectory: true)
            try FileManager.default.createDirectory(
                at: sessionsDirectory,
                withIntermediateDirectories: true
            )
            let imported = sessionsDirectory.appendingPathComponent("imported.jsonl")
            let workingDirectory = "/Users/tester/project"
            let id = "019fbe00-17e5-7f10-9b30-d7c67d42a189"
            try writeCodexSessionMetadata(
                to: imported,
                id: id,
                sessionID: id,
                cwd: workingDirectory,
                source: "vscode",
                threadSource: nil,
                originator: "local-terminal-chat-handoff"
            )

            let selected = try AgentChatSessionLocator.codexTranscript(
                openFilePaths: [imported.path],
                workingDirectory: workingDirectory
            )

            #expect(selected == imported)
        }
    }

    @Test func codexOpenFilesRejectsUnrelatedEditorImport() throws {
        try withAgentChatTemporaryDirectory { directory in
            let sessionsDirectory = directory
                .appendingPathComponent(".codex/sessions", isDirectory: true)
            try FileManager.default.createDirectory(
                at: sessionsDirectory,
                withIntermediateDirectories: true
            )
            let imported = sessionsDirectory.appendingPathComponent("untrusted.jsonl")
            let workingDirectory = "/Users/tester/project"
            let id = "019fbe00-17e5-7f10-9b30-d7c67d42a189"
            try writeCodexSessionMetadata(
                to: imported,
                id: id,
                sessionID: id,
                cwd: workingDirectory,
                source: "vscode",
                threadSource: nil,
                originator: "another-importer"
            )

            do {
                _ = try AgentChatSessionLocator.codexTranscript(
                    openFilePaths: [imported.path],
                    workingDirectory: workingDirectory
                )
                Issue.record("Expected an unrelated editor import to be rejected")
            } catch AgentChatError.chatSessionRecordIsUnavailable(let reason) {
                #expect(reason.contains("no open root rollout"))
            }
        }
    }

    /// Builds the layout `KERN_PROCARGS2` returns: the argument count, the
    /// executable path, padding, and then that many arguments.
    private func kernelArgumentBuffer(
        executablePath: String,
        arguments: [String],
        padding: Int
    ) -> [UInt8] {
        var buffer: [UInt8] = []
        withUnsafeBytes(of: Int32(arguments.count)) { buffer.append(contentsOf: $0) }
        buffer.append(contentsOf: Array(executablePath.utf8) + [0])
        buffer.append(contentsOf: [UInt8](repeating: 0, count: padding))
        for argument in arguments {
            buffer.append(contentsOf: Array(argument.utf8) + [0])
        }

        return buffer
    }
}

private func agentChatJSONData(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func writeCodexSessionMetadata(
    to url: URL,
    id: String,
    sessionID: String,
    cwd: String,
    source: Any,
    threadSource: String?,
    originator: String? = nil
) throws {
    var payload: [String: Any] = [
        "id": id,
        "session_id": sessionID,
        "cwd": cwd,
        "source": source,
    ]
    if let threadSource {
        payload["thread_source"] = threadSource
    }
    if let originator {
        payload["originator"] = originator
    }
    var data = try agentChatJSONData([
        "timestamp": "2026-08-10T12:00:00.000Z",
        "type": "session_meta",
        "payload": payload,
    ])
    data.append(0x0A)
    try data.write(to: url)
}

private func withAgentChatTemporaryDirectory<T>(
    _ body: (URL) throws -> T
) throws -> T {
    let fileManager = FileManager.default
    let directory = fileManager.temporaryDirectory
        .appendingPathComponent("ghostty-agent-chat-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

    do {
        let value = try body(directory)
        try fileManager.removeItem(at: directory)
        return value
    } catch {
        let operationError = error
        try? fileManager.removeItem(at: directory)
        throw operationError
    }
}
