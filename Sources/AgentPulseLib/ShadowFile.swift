/// ShadowFile.swift
///
/// update_status.py keeps a copy of each open session in session-shadow.json.
/// Once a session leaves the list (auto-clear, dismissal, a hook that couldn't
/// save) that copy is all that is left of it. The hook drops the copy after
/// recording the session to history; if the hook never got that far, the app
/// finds the leftover here once the process has died.

import Foundation

public struct ShadowFile: Sendable {
    private let path: String
    private let lockPath: String

    public init(path: String, lockPath: String) {
        self.path = path
        self.lockPath = lockPath
    }

    /// Sessions whose process has died. `updatedAt` is the last hook event.
    public func endedSessions() -> [String: Session] {
        (read() ?? [:]).compactMapValues { Self.isEnded($0) ? Self.session($0) : nil }
    }

    /// Session id → process id of every session still running, including ones
    /// that have left the list.
    public func runningPids() -> [String: Int] {
        (read() ?? [:]).compactMapValues { value in
            guard let entry = value as? [String: Any], let pid = entry["pid"] as? Int,
                  let seen = entry["_updated"] as? Double, isProcessAlive(pid, lastSeen: seen) else { return nil }
            return pid
        }
    }

    /// Drops the given sessions (nil means all), except ones still running.
    public func removeEnded(_ ids: Set<String>?) {
        update { entries in
            entries.filter { id, entry in !((ids?.contains(id) ?? true) && Self.isEnded(entry)) }
        }
    }

    /// Drops every session that has ended, and the hook's copies of damaged
    /// files: the user asked for old sessions to be gone.
    public func clear() {
        removeEnded(nil)
        withFileLock(lockPath) {
            for copy in copies(of: path, .damaged) { try? FileManager.default.removeItem(atPath: copy) }
        }
    }

    /// Keeps the copy's name in step with a rename in the app.
    public func rename(_ id: String, to name: String?) {
        update { entries in
            guard var entry = entries[id] as? [String: Any] else { return entries }
            entry["display_name"] = name
            var entries = entries
            entries[id] = entry
            return entries
        }
    }

    private static func isEnded(_ value: Any) -> Bool {
        guard let entry = value as? [String: Any], let pid = entry["pid"] as? Int,
              let seen = entry["_updated"] as? Double else { return false }
        return !isProcessAlive(pid, lastSeen: seen)
    }

    private static func session(_ value: Any) -> Session? {
        guard let entry = value as? [String: Any], let seen = entry["_updated"] as? Double else { return nil }
        let directory = entry["directory"] as? String
        var session = Session(
            directory: directory,
            name: entry["name"] as? String ?? directory ?? "",
            status: "done",
            updatedAt: seen,
            startedAt: entry["started_at"] as? Double,
            summary: entry["summary"] as? String,
            pid: entry["pid"] as? Int,
            symbol: entry["symbol"] as? String,
            lastMessage: entry["last_message"] as? String,
            displayName: entry["display_name"] as? String,
            keywords: entry["keywords"] as? [String]
        )
        session.promptTimeline = entry["prompt_timeline"] as? [String]
        session.t3Thread = entry["t3_thread"] as? String
        return session
    }

    /// nil if the file is missing or unreadable, in which case nothing is written.
    private func read() -> [String: Any]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONSerialization.jsonObject(with: repairedJSON(data)) as? [String: Any]
    }

    private func update(_ change: ([String: Any]) -> [String: Any]) {
        withFileLock(lockPath) {
            guard let old = read() else { return }
            let new = change(old)
            guard !NSDictionary(dictionary: old).isEqual(to: new),
                  let data = try? JSONSerialization.data(withJSONObject: new, options: .prettyPrinted) else { return }
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
