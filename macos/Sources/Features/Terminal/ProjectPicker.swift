#if os(macOS)
import AppKit
import Foundation

enum ProjectPickerError: LocalizedError {
    case pickerReturnedNoSelection
    case pickerReturnedUnexpectedResponse(Int)
    case selectedItemDoesNotExist(URL)
    case selectedItemIsNotDirectory(URL)
    case selectedDirectoryIsNotReadable(URL)
    case recentProjectStorageHasUnexpectedType
    case recentProjectPathIsNotAbsolute(String)
    case recentProjectsCouldNotBeSaved
    case noRecentProjectSelected
    case tabCouldNotBeCreated(URL)
    case windowIsUnavailable

    var errorDescription: String? {
        switch self {
        case .pickerReturnedNoSelection:
            return "The project picker finished without returning a folder."
        case .pickerReturnedUnexpectedResponse(let response):
            return "The project picker returned an unexpected response (\(response))."
        case .selectedItemDoesNotExist(let url):
            return "The selected project folder no longer exists: \(url.path)"
        case .selectedItemIsNotDirectory(let url):
            return "A project must be a folder, but this item is not a folder: \(url.path)"
        case .selectedDirectoryIsNotReadable(let url):
            return "Ghostty does not have permission to read this project folder: \(url.path)"
        case .recentProjectStorageHasUnexpectedType:
            return "The saved recent-project list is damaged and is not a list of folder paths."
        case .recentProjectPathIsNotAbsolute(let path):
            return "The saved recent-project list contains a non-absolute path: \(path)"
        case .recentProjectsCouldNotBeSaved:
            return "Ghostty could not save the updated recent-project priority list."
        case .noRecentProjectSelected:
            return "Select a recent project before opening it."
        case .tabCouldNotBeCreated(let url):
            return "Ghostty could not create a new tab for this project: \(url.path)"
        case .windowIsUnavailable:
            return "The terminal window is not available."
        }
    }
}

/// The stable name a terminal tab shows for the project it was opened for.
///
/// Programs running inside the terminal (Claude Code, tmux, vim) rewrite the
/// terminal title continuously, so a tab that started as a project ends up
/// named after whatever that program is currently doing. That makes the
/// Command+1 … Command+8 `goto_tab` shortcuts impossible to aim at a known
/// project, so a project tab keeps this name for its whole life instead.
enum ProjectTabTitle {
    static func name(for projectURL: URL) -> String {
        let projectURL = projectURL.standardizedFileURL

        // The root directory has no last path component to name it with.
        return projectURL.path == "/" ? "/" : projectURL.lastPathComponent
    }
}

enum ProjectDirectory {
    static func validate(
        _ selectedURL: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        let selectedURL = selectedURL.standardizedFileURL
        var selectedItemIsDirectory: ObjCBool = false
        guard fileManager.fileExists(
            atPath: selectedURL.path,
            isDirectory: &selectedItemIsDirectory
        ) else {
            throw ProjectPickerError.selectedItemDoesNotExist(selectedURL)
        }
        guard selectedItemIsDirectory.boolValue else {
            throw ProjectPickerError.selectedItemIsNotDirectory(selectedURL)
        }
        guard fileManager.isReadableFile(atPath: selectedURL.path) else {
            throw ProjectPickerError.selectedDirectoryIsNotReadable(selectedURL)
        }

        return selectedURL
    }
}

struct RecentProjectStore {
    static let storageKey = "com.adamidrees.local-terminal.recent-projects"
    static let maximumCount = 20

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
    }

    func projects() throws -> [URL] {
        guard let storedValue = userDefaults.object(forKey: Self.storageKey) else {
            return []
        }
        guard let paths = storedValue as? [String] else {
            throw ProjectPickerError.recentProjectStorageHasUnexpectedType
        }

        return try paths.map { path in
            guard (path as NSString).isAbsolutePath else {
                throw ProjectPickerError.recentProjectPathIsNotAbsolute(path)
            }

            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
    }

    func record(
        _ projectURL: URL,
        fileManager: FileManager = .default
    ) throws {
        let projectURL = try ProjectDirectory.validate(
            projectURL,
            fileManager: fileManager
        )
        var rankedProjects = try projects()
        rankedProjects.removeAll { $0.path == projectURL.path }
        rankedProjects.insert(projectURL, at: 0)
        if rankedProjects.count > Self.maximumCount {
            rankedProjects.removeLast(rankedProjects.count - Self.maximumCount)
        }

        let paths = rankedProjects.map(\.path)
        userDefaults.set(paths, forKey: Self.storageKey)
        guard let savedPaths = userDefaults.object(forKey: Self.storageKey) as? [String],
              savedPaths == paths else {
            throw ProjectPickerError.recentProjectsCouldNotBeSaved
        }
    }
}

/// The recent-project list shown by the project picker, and the selection it resolves to.
///
/// This is a single `NSPopUpButton` rather than an `NSTableView` on purpose. A table
/// inside an `NSAlert` accessory view puts its `NSTableRowView`s into the window's key
/// view loop, and those row views outlive the sheet: they are released into the
/// autorelease pool and deallocate on the next drain, by which point the views their
/// key view loop links point at are already gone. `-[NSView _removeFromKeyViewLoop]`
/// then messages freed memory and the app dies with `EXC_BAD_ACCESS` the moment any
/// picker button is clicked. A pop-up button has no row views and no such churn.
@MainActor
struct RecentProjectChooser {
    /// The height the pop-up button gets in the alert's accessory view.
    private static let buttonHeight: CGFloat = 26
    private static let buttonWidth: CGFloat = 560
    private static let iconSize = NSSize(width: 16, height: 16)

    let projects: [URL]

    /// Builds the control the alert shows, preselecting the most recent project.
    func makeButton() -> NSPopUpButton {
        let button = NSPopUpButton(
            frame: NSRect(
                x: 0,
                y: 0,
                width: Self.buttonWidth,
                height: Self.buttonHeight
            ),
            pullsDown: false
        )

        for (index, project) in projects.enumerated() {
            let item = NSMenuItem()
            item.title = "\(index + 1). \(ProjectTabTitle.name(for: project))  —  \(project.path)"

            let icon = NSWorkspace.shared.icon(forFile: project.path)
            icon.size = Self.iconSize
            item.image = icon

            button.menu?.addItem(item)
        }

        if !projects.isEmpty {
            button.selectItem(at: 0)
        }

        return button
    }

    /// The project the user has selected, or an error when the selection is not a project.
    func selectedProject(in button: NSPopUpButton) throws -> URL {
        let selectedIndex = button.indexOfSelectedItem
        guard projects.indices.contains(selectedIndex) else {
            throw ProjectPickerError.noRecentProjectSelected
        }

        return projects[selectedIndex]
    }
}
#endif
