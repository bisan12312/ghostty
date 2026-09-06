import Foundation
import Testing
@testable import Ghostty

struct ProjectPickerTests {
    @Test func selectingDirectoryUsesThatProject() throws {
        try withTemporaryDirectory { directory in
            let project = directory.appendingPathComponent("Phone Project")
            try FileManager.default.createDirectory(
                at: project,
                withIntermediateDirectories: false
            )

            let result = try ProjectDirectory.validate(project)

            #expect(result == project.standardizedFileURL)
        }
    }

    @Test func selectingFileFailsVisibly() throws {
        try withTemporaryDirectory { directory in
            let selectedFile = directory.appendingPathComponent("settings.json")
            try Data().write(to: selectedFile)

            do {
                _ = try ProjectDirectory.validate(selectedFile)
                Issue.record("Expected a file selection to be rejected")
            } catch ProjectPickerError.selectedItemIsNotDirectory(let rejectedURL) {
                #expect(rejectedURL == selectedFile.standardizedFileURL)
            }
        }
    }

    @Test func missingSelectionFailsVisibly() throws {
        try withTemporaryDirectory { directory in
            let missingProject = directory.appendingPathComponent("missing-project")

            do {
                _ = try ProjectDirectory.validate(missingProject)
                Issue.record("Expected a missing project to throw an error")
            } catch ProjectPickerError.selectedItemDoesNotExist(let rejectedURL) {
                #expect(rejectedURL == missingProject.standardizedFileURL)
            }
        }
    }

    @Test func recentProjectsAreRankedByMostRecentUse() throws {
        try withTemporaryDirectory { directory in
            try withTemporaryUserDefaults { userDefaults in
                let firstProject = directory.appendingPathComponent("First Project")
                let secondProject = directory.appendingPathComponent("Second Project")
                try FileManager.default.createDirectory(
                    at: firstProject,
                    withIntermediateDirectories: false
                )
                try FileManager.default.createDirectory(
                    at: secondProject,
                    withIntermediateDirectories: false
                )

                let store = RecentProjectStore(userDefaults: userDefaults)
                try store.record(firstProject)
                try store.record(secondProject)
                try store.record(firstProject)

                #expect(
                    try store.projects().map(\.path) == [
                        firstProject.standardizedFileURL.path,
                        secondProject.standardizedFileURL.path,
                    ]
                )
            }
        }
    }

    @Test func projectTabTitleUsesTheProjectFolderName() {
        #expect(
            ProjectTabTitle.name(
                for: URL(fileURLWithPath: "/Users/example/barber-sites/amir-barber-site")
            ) == "amir-barber-site"
        )
    }

    @Test func projectTabTitleKeepsSpacesInTheFolderName() {
        #expect(
            ProjectTabTitle.name(
                for: URL(fileURLWithPath: "/Users/example/local terminal")
            ) == "local terminal"
        )
    }

    @Test func projectTabTitleIgnoresATrailingSlash() {
        #expect(
            ProjectTabTitle.name(
                for: URL(fileURLWithPath: "/Users/example/flight agency/")
            ) == "flight agency"
        )
    }

    @Test func projectTabTitleNamesTheRootDirectory() {
        #expect(ProjectTabTitle.name(for: URL(fileURLWithPath: "/")) == "/")
    }

    @Test func recentProjectsPersistAcrossStoreInstances() throws {
        try withTemporaryDirectory { directory in
            try withTemporaryUserDefaults { userDefaults in
                let project = directory.appendingPathComponent("Persistent Project")
                try FileManager.default.createDirectory(
                    at: project,
                    withIntermediateDirectories: false
                )

                try RecentProjectStore(userDefaults: userDefaults).record(project)
                let reloadedStore = RecentProjectStore(userDefaults: userDefaults)

                #expect(
                    try reloadedStore.projects().map(\.path)
                        == [project.standardizedFileURL.path]
                )
            }
        }
    }

    @Test func recentProjectHistoryKeepsTwentyProjects() throws {
        try withTemporaryDirectory { directory in
            try withTemporaryUserDefaults { userDefaults in
                var projects: [URL] = []
                for index in 0...RecentProjectStore.maximumCount {
                    let project = directory.appendingPathComponent("Project \(index)")
                    try FileManager.default.createDirectory(
                        at: project,
                        withIntermediateDirectories: false
                    )
                    projects.append(project.standardizedFileURL)
                }

                let store = RecentProjectStore(userDefaults: userDefaults)
                for project in projects {
                    try store.record(project)
                }

                let rankedProjects = try store.projects()
                #expect(rankedProjects.count == RecentProjectStore.maximumCount)
                #expect(rankedProjects.first == projects.last)
                #expect(!rankedProjects.contains(projects[0]))
            }
        }
    }

    @Test func damagedRecentProjectStorageFailsVisibly() throws {
        try withTemporaryUserDefaults { userDefaults in
            userDefaults.set([1, 2, 3], forKey: RecentProjectStore.storageKey)
            let store = RecentProjectStore(userDefaults: userDefaults)

            do {
                _ = try store.projects()
                Issue.record("Expected invalid recent-project storage to throw an error")
            } catch ProjectPickerError.recentProjectStorageHasUnexpectedType {
                return
            }
        }
    }
}

private enum ProjectPickerTestError: Error {
    case unableToCreateUserDefaultsSuite
}

private func withTemporaryUserDefaults<T>(
    _ body: (UserDefaults) throws -> T
) throws -> T {
    let suiteName = "ghostty-project-picker-tests-\(UUID().uuidString)"
    guard let userDefaults = UserDefaults(suiteName: suiteName) else {
        throw ProjectPickerTestError.unableToCreateUserDefaultsSuite
    }
    userDefaults.removePersistentDomain(forName: suiteName)

    do {
        let value = try body(userDefaults)
        userDefaults.removePersistentDomain(forName: suiteName)
        return value
    } catch {
        let operationError = error
        userDefaults.removePersistentDomain(forName: suiteName)
        throw operationError
    }
}

private func withTemporaryDirectory<T>(_ body: (URL) throws -> T) throws -> T {
    let fileManager = FileManager.default
    let directory = fileManager.temporaryDirectory
        .appendingPathComponent("ghostty-project-picker-tests")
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
