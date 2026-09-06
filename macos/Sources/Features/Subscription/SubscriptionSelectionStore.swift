#if os(macOS)
import Foundation

/// Reads and updates the Claude subscription chooser state shared with
/// `bin/claude-sub`.
///
/// The CLI owns the file and its schema; this store only ever rewrites the
/// keys the menu changes (`mode`, `confidence`, `updated_at`) via raw JSON
/// key surgery, so profile registrations, plan multipliers, and future
/// CLI-owned keys survive every UI write untouched.
enum SubscriptionSelectionStore {
    static let stateDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".claude-profiles", isDirectory: true)

    static var selectionURL: URL {
        stateDirectoryURL.appendingPathComponent("selection.json", isDirectory: false)
    }

    enum Mode: String {
        case manualA = "manual_a"
        case manualB = "manual_b"
        case confidence
        case auto
    }

    struct Confidence {
        let favorite: String
        let percent: Int
    }

    struct Profile {
        let name: String
        let dir: String
        let label: String
        let planMultiplier: Int?

        /// "Sub A", or "Sub A — user@example.com" when the account is known.
        var displayName: String {
            let base = "Sub \(name.uppercased())"
            return label.isEmpty ? base : "\(base) — \(label)"
        }
    }

    /// One profile's share of its weekly limit, as last measured.
    struct Usage {
        let percentUsed: Double
        /// When the reading was taken, for showing its age.
        let measuredAt: Date
        /// Where it came from: a live status line, or the resolver's cache.
        let source: String

        var percentRemaining: Double { max(0, 100 - percentUsed) }
    }

    struct Selection {
        let mode: Mode
        let confidence: Confidence?
        let profiles: [Profile]
        /// The return-home toggle (`five_hour_return_home`): a chat that a
        /// 5-hour limit moved to the other subscription goes back to the one
        /// it was running on as soon as that window resets.
        let returnHome: Bool

        func profile(named name: String) -> Profile? {
            profiles.first { $0.name == name }
        }
    }

    enum StoreError: LocalizedError {
        case unreadable(String)
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let why):
                return "The subscription state could not be read: \(why)"
            case .invalid(let why):
                return "The subscription state is invalid: \(why)"
            }
        }
    }

    static func load() throws -> Selection {
        let raw = try rawObject()
        guard let modeText = raw["mode"] as? String, let mode = Mode(rawValue: modeText) else {
            throw StoreError.invalid("unknown mode \(String(describing: raw["mode"]))")
        }

        var confidence: Confidence?
        if let value = raw["confidence"] as? [String: Any],
           let favorite = value["favorite"] as? String,
           let percent = (value["percent"] as? NSNumber)?.intValue {
            confidence = Confidence(favorite: favorite, percent: percent)
        }

        var profiles: [Profile] = []
        for (name, value) in raw["profiles"] as? [String: Any] ?? [:] {
            guard let entry = value as? [String: Any], let dir = entry["dir"] as? String else {
                continue
            }
            profiles.append(Profile(
                name: name,
                dir: dir,
                label: entry["label"] as? String ?? "",
                planMultiplier: (entry["plan_multiplier"] as? NSNumber)?.intValue
            ))
        }
        profiles.sort { $0.name < $1.name }

        var returnHome = false
        if let value = raw["five_hour_return_home"] {
            guard let flag = value as? Bool else {
                throw StoreError.invalid("five_hour_return_home must be true or false, not \(value)")
            }
            returnHome = flag
        }

        return Selection(mode: mode, confidence: confidence, profiles: profiles, returnHome: returnHome)
    }

    static func write(mode: Mode, confidence: Confidence? = nil) throws {
        var raw = try rawObject()
        raw["mode"] = mode.rawValue
        if let confidence {
            raw["confidence"] = ["favorite": confidence.favorite, "percent": confidence.percent]
        }
        try replace(raw)
    }

    /// Flips the return-home toggle; every other key is left as the CLI
    /// wrote it.
    static func write(returnHome: Bool) throws {
        var raw = try rawObject()
        raw["five_hour_return_home"] = returnHome
        try replace(raw)
    }

    private static func replace(_ object: [String: Any]) throws {
        var raw = object
        raw["updated_at"] = ISO8601DateFormatter().string(from: Date())

        let data = try JSONSerialization.data(
            withJSONObject: raw,
            options: [.prettyPrinted, .sortedKeys]
        )
        let temporaryURL = stateDirectoryURL
            .appendingPathComponent(".selection.ui.\(UUID().uuidString)", isDirectory: false)
        try data.write(to: temporaryURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporaryURL.path
        )
        do {
            _ = try FileManager.default.replaceItemAt(selectionURL, withItemAt: temporaryURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    // MARK: - Weekly usage

    /// The most recent weekly-usage reading for one profile, read straight
    /// from disk so opening a picker never waits on the network.
    ///
    /// Two writers publish it: the status line saves every payload it renders
    /// to `<profile>/statusline-last.json` (so an active chat keeps this
    /// current within a minute), and `bin/claude-sub` caches what it fetches
    /// from the usage API. The newer of the two wins. A reading from a weekly
    /// window that has already reset is discarded rather than shown as
    /// current — last week's number is not this week's.
    static func usage(for profile: Profile) -> Usage? {
        var candidates: [Usage] = []

        let statusLineURL = URL(fileURLWithPath: profile.dir)
            .appendingPathComponent("statusline-last.json", isDirectory: false)
        if let data = try? Data(contentsOf: statusLineURL),
           let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let limits = payload["rate_limits"] as? [String: Any],
           let week = limits["seven_day"] as? [String: Any],
           let percent = (week["used_percentage"] as? NSNumber)?.doubleValue,
           let modified = try? statusLineURL.resourceValues(forKeys: [.contentModificationDateKey])
               .contentModificationDate {
            let resets = (week["resets_at"] as? NSNumber)?.doubleValue
            if resets == nil || Date(timeIntervalSince1970: resets!) > Date() {
                candidates.append(Usage(percentUsed: percent, measuredAt: modified, source: "status line"))
            }
        }

        let cacheURL = stateDirectoryURL
            .appendingPathComponent("\(profile.name)-usage-cache.json", isDirectory: false)
        if let data = try? Data(contentsOf: cacheURL),
           let cache = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let percent = (cache["pct"] as? NSNumber)?.doubleValue,
           let at = (cache["at"] as? NSNumber)?.doubleValue {
            let resets = (cache["resets"] as? NSNumber)?.doubleValue
            if resets == nil || Date(timeIntervalSince1970: resets!) > Date() {
                candidates.append(Usage(
                    percentUsed: percent,
                    measuredAt: Date(timeIntervalSince1970: at),
                    source: "usage cache"
                ))
            }
        }

        return candidates.max { $0.measuredAt < $1.measuredAt }
    }

    /// What auto mode would do right now: each profile's chance of being
    /// picked, using the same weighting as `bin/claude-sub`
    /// (`remaining = plan × (100 − used%) / 100`, normalized).
    ///
    /// Returns nil when the split cannot be computed honestly — a profile
    /// with no declared plan size or no usage reading — so the caller can say
    /// so instead of showing an invented number.
    static func autoProbabilities(
        profiles: [Profile],
        usage: (Profile) -> Usage? = { usage(for: $0) }
    ) -> [String: Double]? {
        guard !profiles.isEmpty else { return nil }

        var remaining: [String: Double] = [:]
        for profile in profiles {
            guard let plan = profile.planMultiplier, let reading = usage(profile) else { return nil }
            let used = min(100, max(0, reading.percentUsed))
            remaining[profile.name] = Double(plan) * (100 - used) / 100
        }

        let total = remaining.values.reduce(0, +)
        guard total > 0 else {
            // Everything is spent; the resolver splits evenly in this case.
            return remaining.mapValues { _ in 1 / Double(remaining.count) }
        }
        return remaining.mapValues { $0 / total }
    }

    // MARK: - Login identity

    /// The account a profile holds right now.
    struct Account: Equatable {
        let email: String
        let uuid: String
    }

    /// The account a profile is actually logged into, read from the
    /// `.claude.json` Claude rewrites on every `/login`: `~/.claude.json` for
    /// the default profile, `<dir>/.claude.json` for any other. Nil when the
    /// file or its account block is missing (never logged in).
    static func loggedInAccount(for profile: Profile) -> Account? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultDir = home.appendingPathComponent(".claude", isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let profileDir = URL(fileURLWithPath: profile.dir)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let fileURL = profileDir == defaultDir
            ? home.appendingPathComponent(".claude.json", isDirectory: false)
            : URL(fileURLWithPath: profile.dir).appendingPathComponent(".claude.json", isDirectory: false)
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = object["oauthAccount"] as? [String: Any],
              let uuid = account["accountUuid"] as? String, !uuid.isEmpty else {
            return nil
        }
        return Account(email: account["emailAddress"] as? String ?? "", uuid: uuid)
    }

    /// A sentence naming the profiles that hold one and the same login, or
    /// nil when every profile is a distinct account. Two profiles on one
    /// account make the chooser a no-op — both "subscriptions" spend the same
    /// quota — which is what a `/login` inside a Sub B session that picked
    /// Sub A's account in the browser produces.
    static func sameAccountWarning(profiles: [Profile]) -> String? {
        var byUUID: [String: [Profile]] = [:]
        for profile in profiles {
            guard let account = loggedInAccount(for: profile) else { continue }
            byUUID[account.uuid, default: []].append(profile)
        }
        guard let shared = byUUID.values.first(where: { $0.count > 1 }) else { return nil }

        let names = shared.map { "Sub \($0.name.uppercased())" }.joined(separator: " and ")
        let email = shared.compactMap { loggedInAccount(for: $0)?.email }
            .first { !$0.isEmpty } ?? "one account"
        let wrong = shared.first { $0.name != "a" } ?? shared[shared.count - 1]
        let intended = wrong.label.isEmpty ? "the other account" : wrong.label
        return "\(names) are logged into the same account (\(email)) — switching between them changes nothing. "
            + "Open a Sub \(wrong.name.uppercased()) session, run /login, and choose \(intended) in the browser."
    }

    private static func rawObject() throws -> [String: Any] {
        let data: Data
        do {
            data = try Data(contentsOf: selectionURL)
        } catch {
            throw StoreError.unreadable(
                "\(selectionURL.path): \(error.localizedDescription) — run `claude-sub setup a` once in a terminal"
            )
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StoreError.invalid("\(selectionURL.path) is not a JSON object")
        }
        guard (object["schema"] as? NSNumber)?.intValue == 1 else {
            throw StoreError.invalid("unsupported schema version \(String(describing: object["schema"]))")
        }
        return object
    }
}
#endif
