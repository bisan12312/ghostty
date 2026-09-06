#if os(macOS)
import Foundation

enum ProjectFileFinderError: LocalizedError {
    case noTerminalWindow
    case noFocusedTerminal
    case projectIsUnknown
    case projectIsTooBroad(URL)
    case ripgrepIsMissing(String)
    case listingFailed(status: Int32, stderr: String)
    case listingTimedOut(seconds: Int)
    case listingIsNotText
    case projectHasTooManyFiles(count: Int, limit: Int)
    case openCountStorageHasUnexpectedType
    case fileNoLongerExists(URL)
    case splitCouldNotBeCreated(URL)

    var errorDescription: String? {
        switch self {
        case .noTerminalWindow:
            return "The terminal window is not available."
        case .noFocusedTerminal:
            return "No terminal is focused, so there is nothing to open the file next to."
        case .projectIsUnknown:
            return "This tab has not reported a working directory yet, so its project is unknown."
        case .projectIsTooBroad(let url):
            return "This tab's project is \(url.path), which is too broad to search. Open the project with Command+O or cd into it first."
        case .ripgrepIsMissing(let path):
            return "ripgrep is missing at \(path); it lists the project's files. Install it with `brew install ripgrep`."
        case .listingFailed(let status, let stderr):
            return "ripgrep could not list the project's files (exit \(status)): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .listingTimedOut(let seconds):
            return "Listing the project's files took longer than \(seconds) seconds and was stopped."
        case .listingIsNotText:
            return "ripgrep's file list is not valid UTF-8 text."
        case .projectHasTooManyFiles(let count, let limit):
            return "The project has more than \(limit) files (\(count)); that is too many to search."
        case .openCountStorageHasUnexpectedType:
            return "The saved list of most-opened files is damaged and is not a count per file."
        case .fileNoLongerExists(let url):
            return "The file no longer exists: \(url.path)"
        case .splitCouldNotBeCreated(let url):
            return "Ghostty could not open a terminal for this file: \(url.path)"
        }
    }
}

/// Which folder Command+F searches.
enum ProjectRoot {
    /// Rejects roots that would index the whole disk or the whole home
    /// folder: a plain new tab starts at `~`, and listing it takes ages and
    /// matches everything.
    static func validate(
        _ url: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> URL {
        let root = url.standardizedFileURL
        if root.path == "/" || root.path == homeDirectory.standardizedFileURL.path {
            throw ProjectFileFinderError.projectIsTooBroad(root)
        }
        return root
    }
}

/// Lists every file in a project with ripgrep, which skips hidden entries
/// (`.git`, `.build-cache`) and everything a `.gitignore` excludes.
enum ProjectFileLister {
    static let ripgrepPath = "/opt/homebrew/bin/rg"
    static let timeoutSeconds = 15
    static let maximumFileCount = 200_000

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        var data: Data {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = false
        var isSet: Bool {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }
    }

    /// Paths relative to `root`, in ripgrep's own order.
    static func list(root: URL) throws -> [String] {
        guard FileManager.default.isExecutableFile(atPath: ripgrepPath) else {
            throw ProjectFileFinderError.ripgrepIsMissing(ripgrepPath)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ripgrepPath)
        // `--no-require-git`: this workspace's root is not a git checkout, but
        // the repositories inside it are, and their ignore files must still
        // count or the listing fills up with build output.
        process.arguments = ["--files", "--no-require-git", "--color", "never"]
        process.currentDirectoryURL = root
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice

        let timedOut = Flag()
        let watchdog = DispatchWorkItem {
            timedOut.isSet = true
            process.terminate()
        }
        DispatchQueue.global().asyncAfter(
            deadline: .now() + .seconds(timeoutSeconds),
            execute: watchdog)

        try process.run()

        // Drain stderr on its own thread so a chatty stderr can never fill its
        // pipe and stall ripgrep while stdout is being read here.
        let errorBox = DataBox()
        let errorGroup = DispatchGroup()
        errorGroup.enter()
        DispatchQueue.global().async {
            errorBox.data = errors.fileHandleForReading.readDataToEndOfFile()
            errorGroup.leave()
        }
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        errorGroup.wait()

        if timedOut.isSet {
            throw ProjectFileFinderError.listingTimedOut(seconds: timeoutSeconds)
        }

        let stderr = String(bytes: errorBox.data, encoding: .utf8)
            ?? "(ripgrep's stderr was not UTF-8: \(errorBox.data.count) bytes)"
        // ripgrep exits 1 when it found no files at all, and 2 when any
        // directory could not be read — a single unreadable folder must not
        // hide the rest of the project, so only an empty listing is an error.
        switch process.terminationStatus {
        case 0, 1:
            break
        case 2 where !outputData.isEmpty:
            break
        default:
            throw ProjectFileFinderError.listingFailed(
                status: process.terminationStatus,
                stderr: stderr)
        }

        guard let text = String(data: outputData, encoding: .utf8) else {
            throw ProjectFileFinderError.listingIsNotText
        }
        let paths = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if paths.count > maximumFileCount {
            throw ProjectFileFinderError.projectHasTooManyFiles(
                count: paths.count,
                limit: maximumFileCount)
        }
        return paths
    }
}

/// A project's file list, prepared once so every keystroke only compares.
struct ProjectFileIndex {
    struct File {
        let path: String
        let lowercasedPath: String
        let lowercasedName: String
        let depth: Int
        /// Seconds since 1970, or 0 when the file could not be stat'ed. This
        /// is what "recently edited" is ordered by, so it also reflects the
        /// work an agent has just done in this project.
        let modifiedAt: TimeInterval
    }

    let files: [File]

    /// Builds the index, reading each file's modification time when `root` is
    /// given.
    ///
    /// `lstat` rather than `FileManager.attributesOfItem`: this runs over
    /// every file in the project (14k in this workspace) and the FileManager
    /// call allocates a dictionary per file. Symlinks are deliberately not
    /// followed, so a broken or network link cannot stall the listing.
    init(paths: [String], root: URL? = nil) {
        let rootPath = root?.path
        files = paths.map { path in
            let name = path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? path

            var modifiedAt: TimeInterval = 0
            if let rootPath {
                var info = stat()
                if lstat("\(rootPath)/\(path)", &info) == 0 {
                    modifiedAt = TimeInterval(info.st_mtimespec.tv_sec)
                }
            }

            return File(
                path: path,
                lowercasedPath: path.lowercased(),
                lowercasedName: name.lowercased(),
                depth: path.reduce(0) { $0 + ($1 == "/" ? 1 : 0) },
                modifiedAt: modifiedAt)
        }
    }

    /// Test seam: an index with modification times supplied directly.
    init(entries: [(path: String, modifiedAt: TimeInterval)]) {
        files = entries.map { entry in
            let name = entry.path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init)
                ?? entry.path
            return File(
                path: entry.path,
                lowercasedPath: entry.path.lowercased(),
                lowercasedName: name.lowercased(),
                depth: entry.path.reduce(0) { $0 + ($1 == "/" ? 1 : 0) },
                modifiedAt: entry.modifiedAt)
        }
    }
}

struct ProjectFileMatch: Equatable {
    /// Path relative to the project root.
    let relativePath: String
    /// How many leading characters of the file name the query matched, for
    /// highlighting. Zero when the match was elsewhere in the path.
    let matchedPrefixLength: Int

    var name: String {
        relativePath.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? relativePath
    }

    /// The folder part, empty for a file at the root.
    var directory: String {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: true).dropLast()
        return parts.joined(separator: "/")
    }
}

/// Ranks a project's files against what was typed.
///
/// Every word of the query must appear somewhere in a file's path. Files
/// whose *name* starts with the typed letters come first, then names that
/// start with the first word, then names containing it, and only then files
/// matched through their folders.
///
/// Equally good matches are ordered by how deep they sit, then by how short
/// their name is. Depth outranks name length because a project's top-level
/// files are the ones reached for by name: with the two ordered the other way
/// round, "featur" opened `codex/codex-rs/cli/tests/features.rs` instead of
/// the `FEATURES.txt` sitting in the project root, for one character.
enum ProjectFileMatcher {
    static func matches(
        for query: String,
        in index: ProjectFileIndex,
        limit: Int
    ) -> [ProjectFileMatch] {
        let tokens = query.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard let firstToken = tokens.first, limit > 0 else { return [] }
        let joined = tokens.joined()

        var ranked: [(file: ProjectFileIndex.File, tier: Int, prefixLength: Int)] = []
        for file in index.files {
            guard tokens.allSatisfy({ file.lowercasedPath.contains($0) }) else { continue }

            let tier: Int
            var prefixLength = 0
            if file.lowercasedName.hasPrefix(joined) {
                tier = 0
                prefixLength = joined.count
            } else if file.lowercasedName.hasPrefix(firstToken) {
                prefixLength = firstToken.count
                tier = tokens.dropFirst().allSatisfy({ file.lowercasedName.contains($0) }) ? 1 : 2
            } else if file.lowercasedName.contains(firstToken) {
                tier = 3
            } else {
                tier = 4
            }
            ranked.append((file, tier, prefixLength))
        }

        ranked.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.file.depth != rhs.file.depth { return lhs.file.depth < rhs.file.depth }
            if lhs.file.lowercasedName.count != rhs.file.lowercasedName.count {
                return lhs.file.lowercasedName.count < rhs.file.lowercasedName.count
            }
            return lhs.file.path < rhs.file.path
        }

        return ranked.prefix(limit).map {
            ProjectFileMatch(relativePath: $0.file.path, matchedPrefixLength: $0.prefixLength)
        }
    }
}

/// One row of the overlay: a file, why it is being shown, and the section it
/// belongs to when it starts one.
struct ProjectFileListing: Equatable {
    let match: ProjectFileMatch
    /// The right-hand note: how long ago it changed, or how often it has been
    /// opened. Nil for ordinary search results.
    let detail: String?
    /// Set only on the first row of a section, e.g. "Recently edited".
    let sectionHeader: String?

    init(match: ProjectFileMatch, detail: String? = nil, sectionHeader: String? = nil) {
        self.match = match
        self.detail = detail
        self.sectionHeader = sectionHeader
    }

    var relativePath: String { match.relativePath }
}

/// How often each file in a project has been opened through Command+F.
///
/// Kept in the app's defaults so "most opened" survives restarts, and capped
/// per project so a long-lived project cannot grow the list without bound.
struct ProjectFileOpenStore {
    static let storageKey = "com.adamidrees.local-terminal.project-file-opens"
    static let maximumFilesPerProject = 200

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
    }

    /// Open counts by path relative to `project`.
    func counts(for project: URL) throws -> [String: Int] {
        guard let storedValue = userDefaults.object(forKey: Self.storageKey) else { return [:] }
        guard let projects = storedValue as? [String: [String: Int]] else {
            throw ProjectFileFinderError.openCountStorageHasUnexpectedType
        }
        return projects[project.standardizedFileURL.path] ?? [:]
    }

    /// Counts one more open of `relativePath`.
    func record(_ relativePath: String, in project: URL) throws {
        let projectPath = project.standardizedFileURL.path
        var projects: [String: [String: Int]] = [:]
        if let storedValue = userDefaults.object(forKey: Self.storageKey) {
            guard let stored = storedValue as? [String: [String: Int]] else {
                throw ProjectFileFinderError.openCountStorageHasUnexpectedType
            }
            projects = stored
        }

        var counts = projects[projectPath] ?? [:]
        counts[relativePath, default: 0] += 1

        if counts.count > Self.maximumFilesPerProject {
            // Drop the least-opened entries, keeping ties stable by path so
            // the trim cannot oscillate between two equal files.
            let kept = counts
                .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
                .prefix(Self.maximumFilesPerProject)
            counts = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }

        projects[projectPath] = counts
        userDefaults.set(projects, forKey: Self.storageKey)
    }
}

/// What the overlay shows before anything is typed: the files that changed
/// most recently — which is where an agent has just been working — and the
/// ones opened most often from here.
enum ProjectFileSuggestions {
    static let recentlyEditedHeader = "Recently edited"
    static let mostOpenedHeader = "Most opened"

    static func build(
        index: ProjectFileIndex,
        openCounts: [String: Int],
        now: Date = Date(),
        recentLimit: Int = 6,
        popularLimit: Int = 6
    ) -> [ProjectFileListing] {
        var listings: [ProjectFileListing] = []
        var isFirstRecent = true

        let recent = index.files
            .filter { $0.modifiedAt > 0 }
            .sorted { lhs, rhs in
                lhs.modifiedAt == rhs.modifiedAt
                    ? lhs.path < rhs.path
                    : lhs.modifiedAt > rhs.modifiedAt
            }
            .prefix(recentLimit)

        for file in recent {
            listings.append(ProjectFileListing(
                match: ProjectFileMatch(relativePath: file.path, matchedPrefixLength: 0),
                detail: age(of: file.modifiedAt, now: now),
                sectionHeader: isFirstRecent ? recentlyEditedHeader : nil))
            isFirstRecent = false
        }

        // A file that is both recent and often opened is listed in both
        // sections on purpose. Hiding the duplicate emptied "Most opened"
        // entirely in an active project, where the files being worked on are
        // exactly the ones being opened.
        //
        // Only files that still exist in the project: a count kept for a file
        // that has since been deleted or gitignored must not be offered.
        let known = Set(index.files.map(\.path))
        let popular = openCounts
            .filter { $0.value > 0 && known.contains($0.key) }
            .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
            .prefix(popularLimit)

        var isFirstPopular = true
        for entry in popular {
            listings.append(ProjectFileListing(
                match: ProjectFileMatch(relativePath: entry.key, matchedPrefixLength: 0),
                detail: entry.value == 1 ? "opened once" : "opened \(entry.value)×",
                sectionHeader: isFirstPopular ? mostOpenedHeader : nil))
            isFirstPopular = false
        }

        return listings
    }

    /// A compact "how long ago", e.g. `just now`, `12m ago`, `3h ago`,
    /// `2d ago`. Written out rather than taken from a date formatter so the
    /// wording is stable and testable.
    static func age(of modifiedAt: TimeInterval, now: Date) -> String {
        let seconds = now.timeIntervalSince1970 - modifiedAt
        if seconds < 90 { return "just now" }

        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)m ago" }

        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }

        let days = hours / 24
        if days < 7 { return "\(days)d ago" }

        let weeks = days / 7
        if weeks < 5 { return "\(weeks)w ago" }

        return "\(days / 30)mo ago"
    }
}

/// The program the file opens in: the system vim in Easy mode, which behaves
/// like a modeless click-and-type editor rather than Vim's command mode. It
/// remains inside the terminal split, with syntax colours, line numbers and
/// mouse scrolling. Edits save themselves; Ctrl+C copies a selection, Ctrl+V
/// pastes, Ctrl+Z undoes, and Ctrl+Q closes the editor.
enum ProjectFileViewer {
    static let vimPath = "/usr/bin/vim"

    /// How long typing must pause before an autosave, in milliseconds. Short
    /// enough that closing the pane right after typing loses nothing you
    /// would notice, long enough that file watchers (builds, agents) are not
    /// hit on every keystroke.
    static let autosaveDelayMilliseconds = 750

    /// vim refuses to start with more than ten command arguments ("Too many
    /// "+command" ... arguments"), so the pre-file and startup commands stay
    /// below that ceiling — which is why related settings and maps share
    /// commands where they can (a `|` separates map commands).
    static let maximumStartupCommands = 10

    /// Where vim keeps its swap files — outside the project, so editing never
    /// litters it with `.swp` files. `//` makes vim encode the whole path
    /// into the swap name, so same-named files in different folders cannot
    /// collide. The launch command creates it before vim starts.
    ///
    /// Swap files are the safety net autosave cannot be: a pane killed
    /// mid-edit (Command+', a Ghostty restart) takes its unsaved text with
    /// it, and on 2026-09-06 that lost real work — an evening of typing in a
    /// drone-dev spec was gone because the viewer then ran with `-n` (no
    /// swap) and nothing else held the text. With a swap, `updatetime`
    /// (0.75 s) bounds what a kill can lose.
    static let swapDirectory = "~/.local/state/ghostty-vim-swap"

    /// These commands must run before vim reads the file. A `-c` command runs
    /// too late: vim has already chosen/created the swap file and already
    /// emitted `SwapExists` by then. `--cmd` installs both pieces first.
    static let preFileCommands = [
        "set directory=\(swapDirectory)// shortmess+=A",
        "autocmd SwapExists * call system('kill -0 ' . v:swapinfo.pid) | let v:swapchoice = v:shell_error ? (v:swapinfo.dirty ? 'r' : 'd') : 'o'",
    ]

    /// The vim settings applied on start. The system vimrc skips
    /// `defaults.vim`, so nothing here can be assumed on.
    static let startupCommands = [
        "syntax enable",
        // Easy mode enables backups and wraps plain text at column 78. Turn
        // those off so autosave never creates `file~` beside source files or
        // unexpectedly reformats prose while the user types.
        "set number mouse=a nomodeline nobackup nowritebackup textwidth=0 updatetime=\(autosaveDelayMilliseconds)",

        // Autosave. `update` writes only when the buffer changed; `silent`
        // (not `silent!`) hides the "written" line but still shows a write
        // that FAILS — a file that cannot be saved must say so, not look
        // saved. Normal-mode edits and leaving insert mode save at once;
        // while still typing, a pause of `updatetime` (CursorHoldI) saves.
        "autocmd TextChanged,InsertLeave,FocusLost,CursorHoldI * silent update",

        // Mac clipboard through vim's `*` register, which this vim links to
        // the pasteboard. Ctrl+C copies the mouse/keyboard selection and does
        // nothing when there is no selection, instead of dropping the editor
        // into command mode. Ctrl+V pastes at the cursor or over a selection
        // (`c` uses the black-hole register so replaced text cannot overwrite
        // the clipboard). Easy mode also supplies ordinary Ctrl+Z undo,
        // cursor, backspace, select-all and click-and-type behaviour.
        "vnoremap <C-c> \"*y|inoremap <C-c> <Nop>",
        "nnoremap <C-v> \"*p|inoremap <C-v> <C-r><C-o>*",
        "vnoremap <C-v> \"_c<C-r><C-o>*<Esc>",

        // `q` is only a quit key if someone deliberately enters Normal mode;
        // in Easy mode it inserts the letter q. Ctrl+Q is Easy mode's normal
        // close command. `confirm` protects the split second before autosave.
        "nnoremap <C-q> <C-v>|nnoremap q :confirm quit<CR>",
    ]

    /// The surface command for `file`, quoted for the shell Ghostty runs it
    /// through.
    static func shellCommand(for file: URL) -> String {
        // On macOS libghostty launches a surface with `exec -l <command>`.
        // A bare `mkdir ... && vim ...` therefore execs mkdir and exits before
        // vim starts. Make the shell itself the executable and pass the whole
        // sequence as one argument; after setup it replaces itself with vim.
        ["/bin/sh", "-c", shellScript(for: file)]
            .map(AgentChat.shellQuoted).joined(separator: " ")
    }

    static func shellScript(for file: URL) -> String {
        // `--` ends the options so a name starting with `-` still opens.
        // `-y` is vim's built-in Easy mode: modeless, click-and-type editing.
        var arguments = [vimPath, "-y"]
        for command in preFileCommands {
            arguments += ["--cmd", command]
        }
        for command in startupCommands {
            arguments += ["-c", command]
        }
        arguments += ["--", file.path]
        let vim = arguments.map(AgentChat.shellQuoted).joined(separator: " ")

        // vim does not create its swap directory and warns on every open
        // when it is missing (E303, "recovery impossible"), so make it first.
        // `$HOME` is expanded by the shell; vim expands the `~` in its own
        // copy of the path.
        let swapDirectoryForShell = swapDirectory.replacingOccurrences(of: "~", with: "$HOME")
        return "mkdir -p \"\(swapDirectoryForShell)\" && exec " + vim
    }
}
#endif
