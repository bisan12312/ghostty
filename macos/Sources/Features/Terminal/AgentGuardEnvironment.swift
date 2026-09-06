#if os(macOS)
import Foundation

/// Removes an inherited `bin/agent-guard` session identity from this app.
///
/// `open` passes the caller's whole environment to the app it launches, and the
/// quick-fix agent's last step is relaunching Ghostty from inside its own
/// guarded tmux pane. The relaunched app therefore kept that finished agent's
/// guard identity and handed it on to everything it started afterwards: every
/// terminal surface, the `tmux -L quickfix` server, and through that the next
/// `bin/claude`. The guard saw a `claude` profile opening inside an already
/// active guard, which is not the one nested shape it permits, and refused with
///
///     guard: only one verified nested build profile is permitted inside an
///     active guard
///
/// exiting 64 a second after launch — the failure behind the Command+D box's
/// "the quick-fix agent died right after launching".
///
/// The app is never itself a guarded session, so this identity is always stale
/// by the time it gets here. It is dropped once at startup, and dropped again
/// when building the environment for a child that starts its own guard.
enum AgentGuardEnvironment {
    /// The guard's identity variables. `bin/agent-guard` reads all four
    /// together; any subset present means a guard is believed to be active.
    static let identityVariables = [
        "LOCAL_TERMINAL_GUARD_ACTIVE",
        "LOCAL_TERMINAL_GUARD_PID",
        "LOCAL_TERMINAL_GUARD_DEPTH",
        "LOCAL_TERMINAL_GUARD_SESSION_ROOT_PID",
    ]

    /// tmux's identity for the pane the app happened to be launched from. A
    /// tmux client that inherits it believes it is nested inside that server,
    /// and the guard derives its session root PID from `TMUX` when it is set,
    /// so a stale value misidentifies the session as well.
    static let staleTmuxVariables = ["TMUX", "TMUX_PANE"]

    /// A Claude session's own environment, inherited whenever the app is
    /// relaunched from inside one. `CLAUDE_CONFIG_DIR` is the worst of them:
    /// `login -p` hands it to every new pane, `bin/local-claude` then sees the
    /// profile as already pinned and skips the `claude-sub` resolver, so every
    /// new tab silently keeps the relauncher's subscription no matter what the
    /// Subscription menu selected. `CLAUDECODE`/`CLAUDE_CODE_CHILD_SESSION`
    /// make interactive claudes stop saving transcripts, and a stale
    /// `GHOSTTY_RESTART_DETACHED` makes the next in-pane restart-ghostty.sh
    /// skip its own detach and die at the SIGTERM it sends.
    ///
    /// Deliberate per-pane pins are unaffected: restore and duplicate inject
    /// `/usr/bin/env CLAUDE_CONFIG_DIR=…` into the pane's own command tokens,
    /// which apply after this app-level scrub.
    static let staleAgentSessionVariables = [
        "AI_AGENT",
        "GHOSTTY_RESTART_DETACHED",
        "MAX_MCP_OUTPUT_TOKENS",
        "MCP_TIMEOUT",
        "MCP_TOOL_TIMEOUT",
        "ENABLE_TOOL_SEARCH",
    ]

    /// Name prefixes covering the open-ended parts of the class: every
    /// `CLAUDE_*` session/cap variable plus `CLAUDECODE` itself.
    static let strippedPrefixes = ["CLAUDE"]

    static var strippedVariables: [String] {
        identityVariables + staleTmuxVariables + staleAgentSessionVariables
    }

    private static func shouldStrip(_ name: String) -> Bool {
        strippedVariables.contains(name)
            || strippedPrefixes.contains { name.hasPrefix($0) }
    }

    /// Drops the stale identity from this process so nothing started later can
    /// inherit it.
    ///
    /// Called from `main.swift` ahead of `ghostty_init`, because libghostty
    /// captures the environment it gives to new surfaces while starting up.
    ///
    /// - Returns: the `NAME=value` pairs that were removed, for the log.
    @discardableResult
    static func stripFromCurrentProcess() -> [String] {
        var cleared: [String] = []
        for (name, value) in ProcessInfo.processInfo.environment {
            guard shouldStrip(name) else { continue }
            cleared.append("\(name)=\(value)")
            unsetenv(name)
        }
        return cleared.sorted()
    }

    /// This process's environment without the stale identity, for a child that
    /// has to open a guarded session of its own.
    static var scrubbedEnvironment: [String: String] {
        ProcessInfo.processInfo.environment.filter { !shouldStrip($0.key) }
    }
}
#endif
