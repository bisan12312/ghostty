import Foundation
import Testing
@testable import Ghostty

struct ProjectFileFinderTests {
    private let index = ProjectFileIndex(paths: [
        "macos/Sources/Features/Terminal/BaseTerminalController.swift",
        "macos/Sources/Features/Terminal/TerminalController.swift",
        "macos/Sources/Features/Terminal/TerminalView.swift",
        "src/terminal/Terminal.zig",
        "README.md",
        "scripts/build-all.sh",
        "docs/terminal-notes.md",
    ])

    private func paths(for query: String, limit: Int = 8) -> [String] {
        ProjectFileMatcher.matches(for: query, in: index, limit: limit).map(\.relativePath)
    }

    // MARK: - Matching

    @Test func namesStartingWithTheLettersComeFirstShallowestFirst() {
        #expect(paths(for: "term") == [
            "docs/terminal-notes.md",
            "src/terminal/Terminal.zig",
            "macos/Sources/Features/Terminal/TerminalView.swift",
            "macos/Sources/Features/Terminal/TerminalController.swift",
            "macos/Sources/Features/Terminal/BaseTerminalController.swift",
        ])
    }

    /// The real miss this ordering fixes: a deep `features.rs` used to beat
    /// the project's own `FEATURES.txt` because its name is one character
    /// shorter.
    @Test func aTopLevelFileBeatsADeeperOneWithASlightlyShorterName() {
        let index = ProjectFileIndex(paths: [
            "codex/codex-rs/cli/tests/features.rs",
            "FEATURES.txt",
        ])

        #expect(ProjectFileMatcher.matches(for: "featur", in: index, limit: 8)
            .map(\.relativePath) == ["FEATURES.txt", "codex/codex-rs/cli/tests/features.rs"])
    }

    @Test func nameContainingTheLettersRanksBelowNamesStartingWithThem() {
        let matches = ProjectFileMatcher.matches(for: "term", in: index, limit: 8)
        #expect(matches.last?.relativePath == "macos/Sources/Features/Terminal/BaseTerminalController.swift")
        #expect(matches.last?.matchedPrefixLength == 0)
        #expect(matches.first?.matchedPrefixLength == 4)
    }

    @Test func wordsRunTogetherMatchTheStartOfAName() {
        let matches = ProjectFileMatcher.matches(for: "base terminal", in: index, limit: 8)
        #expect(matches.map(\.relativePath) == ["macos/Sources/Features/Terminal/BaseTerminalController.swift"])
        #expect(matches.first?.matchedPrefixLength == "baseterminal".count)
    }

    @Test func everyWordMustAppearSomewhereInThePath() {
        #expect(paths(for: "terminal zig") == ["src/terminal/Terminal.zig"])
        #expect(paths(for: "terminal nowhere").isEmpty)
    }

    @Test func folderOnlyMatchesRankLastAndHighlightNothing() {
        let matches = ProjectFileMatcher.matches(for: "features", in: index, limit: 8)
        #expect(matches.map(\.relativePath) == [
            "macos/Sources/Features/Terminal/TerminalView.swift",
            "macos/Sources/Features/Terminal/TerminalController.swift",
            "macos/Sources/Features/Terminal/BaseTerminalController.swift",
        ])
        #expect(matches.allSatisfy { $0.matchedPrefixLength == 0 })
    }

    @Test func matchingIgnoresCase() {
        #expect(paths(for: "TERMINAL") == paths(for: "terminal"))
    }

    @Test func limitCapsTheResults() {
        #expect(paths(for: "term", limit: 2) == [
            "docs/terminal-notes.md",
            "src/terminal/Terminal.zig",
        ])
    }

    @Test func blankQueryMatchesNothing() {
        #expect(paths(for: "").isEmpty)
        #expect(paths(for: "   ").isEmpty)
    }

    @Test func matchSplitsNameAndFolder() {
        let match = ProjectFileMatch(relativePath: "src/terminal/Terminal.zig", matchedPrefixLength: 0)
        #expect(match.name == "Terminal.zig")
        #expect(match.directory == "src/terminal")

        let rootFile = ProjectFileMatch(relativePath: "README.md", matchedPrefixLength: 0)
        #expect(rootFile.name == "README.md")
        #expect(rootFile.directory == "")
    }

    // MARK: - Suggestions shown before anything is typed

    private func suggestionIndex() -> ProjectFileIndex {
        ProjectFileIndex(entries: [
            (path: "src/edited-now.swift", modifiedAt: 1_000_000),
            (path: "src/edited-earlier.swift", modifiedAt: 900_000),
            (path: "docs/old.md", modifiedAt: 10),
            (path: "src/favourite.swift", modifiedAt: 100),
            (path: "src/second-favourite.swift", modifiedAt: 100),
        ])
    }

    @Test func suggestionsLeadWithTheMostRecentlyEditedFiles() {
        let listings = ProjectFileSuggestions.build(
            index: suggestionIndex(),
            openCounts: [:],
            now: Date(timeIntervalSince1970: 1_000_000),
            recentLimit: 2,
            popularLimit: 0)

        #expect(listings.map(\.relativePath) == ["src/edited-now.swift", "src/edited-earlier.swift"])
        #expect(listings.first?.sectionHeader == ProjectFileSuggestions.recentlyEditedHeader)
        #expect(listings.first?.detail == "just now")
        #expect(listings.last?.sectionHeader == nil)
    }

    @Test func mostOpenedFollowsAndCountsTheOpens() {
        let listings = ProjectFileSuggestions.build(
            index: suggestionIndex(),
            openCounts: ["src/favourite.swift": 9, "src/second-favourite.swift": 1],
            now: Date(timeIntervalSince1970: 1_000_000),
            recentLimit: 1,
            popularLimit: 5)

        #expect(listings.map(\.relativePath) == [
            "src/edited-now.swift",
            "src/favourite.swift",
            "src/second-favourite.swift",
        ])
        #expect(listings[1].sectionHeader == ProjectFileSuggestions.mostOpenedHeader)
        #expect(listings[1].detail == "opened 9×")
        #expect(listings[2].detail == "opened once")
    }

    /// Both sections stand on their own: in a project being worked on, the
    /// files being edited are the same ones being opened, and skipping the
    /// duplicate left "Most opened" empty.
    @Test func aFileThatIsBothRecentAndPopularAppearsInBothSections() {
        let listings = ProjectFileSuggestions.build(
            index: suggestionIndex(),
            openCounts: ["src/edited-now.swift": 12],
            now: Date(timeIntervalSince1970: 1_000_000),
            recentLimit: 2,
            popularLimit: 5)

        #expect(listings.map(\.relativePath) == [
            "src/edited-now.swift",
            "src/edited-earlier.swift",
            "src/edited-now.swift",
        ])
        #expect(listings.last?.sectionHeader == ProjectFileSuggestions.mostOpenedHeader)
        #expect(listings.last?.detail == "opened 12×")
    }

    @Test func openCountsForFilesThatAreGoneAreNotOffered() {
        let listings = ProjectFileSuggestions.build(
            index: suggestionIndex(),
            openCounts: ["src/deleted.swift": 40],
            now: Date(timeIntervalSince1970: 1_000_000),
            recentLimit: 0,
            popularLimit: 5)

        #expect(listings.isEmpty)
    }

    @Test func fileTimesAreShownAsACompactAge() {
        let now = Date(timeIntervalSince1970: 10_000_000)
        let age = { (secondsAgo: TimeInterval) in
            ProjectFileSuggestions.age(of: now.timeIntervalSince1970 - secondsAgo, now: now)
        }

        #expect(age(5) == "just now")
        #expect(age(60 * 12) == "12m ago")
        #expect(age(60 * 60 * 3) == "3h ago")
        #expect(age(60 * 60 * 24 * 2) == "2d ago")
        #expect(age(60 * 60 * 24 * 15) == "2w ago")
        #expect(age(60 * 60 * 24 * 90) == "3mo ago")
    }

    @Test func filesWithNoReadableTimeAreLeftOutOfRecentlyEdited() {
        let index = ProjectFileIndex(paths: ["a.swift", "b.swift"])

        let listings = ProjectFileSuggestions.build(
            index: index,
            openCounts: [:],
            now: Date(timeIntervalSince1970: 1_000_000))

        #expect(listings.isEmpty)
    }

    // MARK: - Open counts

    @Test func openCountsAddUpPerProjectAndSurviveInDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "ghostty-open-counts-\(UUID().uuidString)"))
        defer { defaults.removeSuite(named: defaults.description) }
        let store = ProjectFileOpenStore(userDefaults: defaults)
        let project = URL(fileURLWithPath: "/tmp/project-a", isDirectory: true)
        let other = URL(fileURLWithPath: "/tmp/project-b", isDirectory: true)

        #expect(try store.counts(for: project).isEmpty)

        try store.record("src/main.swift", in: project)
        try store.record("src/main.swift", in: project)
        try store.record("README.md", in: project)
        try store.record("src/main.swift", in: other)

        #expect(try store.counts(for: project) == ["src/main.swift": 2, "README.md": 1])
        #expect(try store.counts(for: other) == ["src/main.swift": 1])
    }

    @Test func damagedOpenCountStorageFailsVisibly() throws {
        let defaults = try #require(UserDefaults(suiteName: "ghostty-open-counts-\(UUID().uuidString)"))
        defer { defaults.removeSuite(named: defaults.description) }
        defaults.set(["not": "counts"], forKey: ProjectFileOpenStore.storageKey)
        let store = ProjectFileOpenStore(userDefaults: defaults)

        do {
            _ = try store.counts(for: URL(fileURLWithPath: "/tmp/p", isDirectory: true))
            Issue.record("Expected damaged storage to throw")
        } catch ProjectFileFinderError.openCountStorageHasUnexpectedType {
            // expected
        }
    }

    @Test func openCountsAreCappedPerProject() throws {
        let defaults = try #require(UserDefaults(suiteName: "ghostty-open-counts-\(UUID().uuidString)"))
        defer { defaults.removeSuite(named: defaults.description) }
        let store = ProjectFileOpenStore(userDefaults: defaults)
        let project = URL(fileURLWithPath: "/tmp/project-cap", isDirectory: true)

        // One file opened twice, then more single opens than the cap allows.
        try store.record("kept.swift", in: project)
        try store.record("kept.swift", in: project)
        for index in 0...ProjectFileOpenStore.maximumFilesPerProject {
            try store.record("file-\(index).swift", in: project)
        }

        let counts = try store.counts(for: project)
        #expect(counts.count == ProjectFileOpenStore.maximumFilesPerProject)
        #expect(counts["kept.swift"] == 2)
    }

    // MARK: - Viewer command

    @Test func viewerCommandIsAnEditableVimWithTheFileShellQuoted() {
        let file = URL(fileURLWithPath: "/tmp/my project/it's.swift")
        let command = ProjectFileViewer.shellScript(for: file)

        #expect(command.hasPrefix(
            "mkdir -p \"$HOME/.local/state/ghostty-vim-swap\" && exec '/usr/bin/vim' '-y'"))
        #expect(command.hasSuffix("'--' '/tmp/my project/it'\\''s.swift'"))
        #expect(command.contains(
            "'-c' 'set number mouse=a nomodeline nobackup nowritebackup textwidth=0 updatetime=750'"))
    }

    /// The file must open writable: `-R` would make every `:w` fail.
    @Test func viewerCommandDoesNotOpenTheFileReadOnly() {
        let command = ProjectFileViewer.shellScript(for: URL(fileURLWithPath: "/tmp/a.swift"))

        #expect(!command.contains("'-R'"))
        #expect(command.contains("nnoremap q :confirm quit<CR>'"))
    }

    /// Opening a file must feel like a normal text editor: typing inserts text
    /// immediately, without first pressing `i` or learning Vim's Normal mode.
    @Test func viewerStartsInModelessClickAndTypeMode() {
        let command = ProjectFileViewer.shellScript(for: URL(fileURLWithPath: "/tmp/a.swift"))

        #expect(command.contains("'/usr/bin/vim' '-y'"))
        #expect(command.contains("nobackup nowritebackup textwidth=0"))
    }

    @Test func viewerSavesByItselfWithoutHidingAFailedWrite() {
        let command = ProjectFileViewer.shellScript(for: URL(fileURLWithPath: "/tmp/a.swift"))

        #expect(command.contains("updatetime=750"))
        #expect(command.contains("'autocmd TextChanged,InsertLeave,FocusLost,CursorHoldI * silent update'"))
        // `silent!` would swallow the error of a write that failed.
        #expect(!command.contains("silent! update"))
    }

    /// A killed pane must leave a swap file behind (no `-n`), kept outside
    /// the project, and an existing swap is handled without a prompt:
    /// read-only when its owner is alive, recovered when it is dead and
    /// dirty, deleted when it is dead and clean.
    @Test func viewerKeepsASwapFileOutsideTheProjectAndResolvesItSilently() {
        let command = ProjectFileViewer.shellScript(for: URL(fileURLWithPath: "/tmp/a.swift"))

        #expect(!command.contains("'-n'"))
        #expect(command.contains(
            "'--cmd' 'set directory=~/.local/state/ghostty-vim-swap// shortmess+=A'"))
        #expect(command.contains("shortmess+=A"))
        #expect(ProjectFileViewer.preFileCommands.contains(
            "autocmd SwapExists * call system('kill -0 ' . v:swapinfo.pid) | let v:swapchoice = v:shell_error ? (v:swapinfo.dirty ? 'r' : 'd') : 'o'"))
        #expect(command.contains("v:swapchoice"))
    }

    @Test func viewerWiresControlCAndControlVToTheMacClipboard() {
        let command = ProjectFileViewer.shellScript(for: URL(fileURLWithPath: "/tmp/a.swift"))

        #expect(command.contains("'vnoremap <C-c> \"*y|inoremap <C-c> <Nop>'"))
        #expect(command.contains("'nnoremap <C-v> \"*p|inoremap <C-v> <C-r><C-o>*'"))
        #expect(command.contains("'vnoremap <C-v> \"_c<C-r><C-o>*<Esc>'"))
        #expect(command.contains("'nnoremap <C-q> <C-v>|nnoremap q :confirm quit<CR>'"))
    }

    /// vim exits with "Too many "+command" ... arguments" past ten `-c`
    /// options, and an editor that never opens looks exactly like a broken
    /// Command+F. Twelve commands did that once.
    @Test func viewerStaysWithinVimsStartupCommandLimit() {
        #expect(
            ProjectFileViewer.preFileCommands.count + ProjectFileViewer.startupCommands.count
                <= ProjectFileViewer.maximumStartupCommands)

        let command = ProjectFileViewer.shellScript(for: URL(fileURLWithPath: "/tmp/a.swift"))
        let dashCCount = command.components(separatedBy: " '-c' ").count - 1
        let preCommandCount = command.components(separatedBy: " '--cmd' ").count - 1
        #expect(dashCCount == ProjectFileViewer.startupCommands.count)
        #expect(preCommandCount == ProjectFileViewer.preFileCommands.count)
    }

    // MARK: - Project root

    @Test func rootFolderAndHomeFolderAreTooBroad() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

        for broad in ["/", "/Users/someone", "/Users/someone/"] {
            do {
                _ = try ProjectRoot.validate(URL(fileURLWithPath: broad, isDirectory: true), homeDirectory: home)
                Issue.record("Expected \(broad) to be rejected")
            } catch ProjectFileFinderError.projectIsTooBroad {
                // expected
            } catch {
                Issue.record("Unexpected error for \(broad): \(error)")
            }
        }
    }

    @Test func projectInsideHomeIsAccepted() throws {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        let project = URL(fileURLWithPath: "/Users/someone/code/../code/app/", isDirectory: true)

        let root = try ProjectRoot.validate(project, homeDirectory: home)

        #expect(root.path == "/Users/someone/code/app")
    }

    // MARK: - Listing (runs the real ripgrep)

    @Test func listingSkipsHiddenAndIgnoredFilesWithoutAGitCheckout() throws {
        try withTemporaryDirectory { directory in
            let fileManager = FileManager.default
            for folder in ["src", ".hidden", "ignored"] {
                try fileManager.createDirectory(
                    at: directory.appendingPathComponent(folder),
                    withIntermediateDirectories: false)
            }
            try "let x = 1\n".write(
                to: directory.appendingPathComponent("src/main.swift"),
                atomically: true, encoding: .utf8)
            try "secret\n".write(
                to: directory.appendingPathComponent(".hidden/secret.txt"),
                atomically: true, encoding: .utf8)
            try "ignored/\n".write(
                to: directory.appendingPathComponent(".gitignore"),
                atomically: true, encoding: .utf8)
            try "x\n".write(
                to: directory.appendingPathComponent("ignored/x.txt"),
                atomically: true, encoding: .utf8)

            let paths = try ProjectFileLister.list(root: directory)

            #expect(paths == ["src/main.swift"])
        }
    }

    @Test func listingAnEmptyProjectIsEmptyNotAnError() throws {
        try withTemporaryDirectory { directory in
            let paths = try ProjectFileLister.list(root: directory)
            #expect(paths.isEmpty)
        }
    }
}

private func withTemporaryDirectory<T>(_ body: (URL) throws -> T) throws -> T {
    let fileManager = FileManager.default
    let directory = fileManager.temporaryDirectory
        .appendingPathComponent("ghostty-project-file-finder-tests")
        .appendingPathComponent(UUID().uuidString)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

    do {
        let value = try body(directory)
        try fileManager.removeItem(at: directory)
        return value
    } catch {
        let operationError = error
        do {
            try fileManager.removeItem(at: directory)
        } catch {
            throw error
        }
        throw operationError
    }
}
