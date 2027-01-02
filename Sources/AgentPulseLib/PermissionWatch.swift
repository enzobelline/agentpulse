/// PermissionWatch.swift
///
/// Hooks report when Claude asks for permission but not when the user
/// answers, so a session would look "waiting" until the approved tool ends.
/// `claude agents --json` does report it. This is the pure logic that turns
/// those reports into status changes; ClaudeStatusPoller runs the command.

import Foundation

/// Reads `claude agents --json` into session id → "busy", "waiting" or "idle".
/// Entries without both fields are skipped. Returns nil if it isn't a list.
public func parseClaudeAgents(_ data: Data) -> [String: String]? {
    guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
    var states: [String: String] = [:]
    for entry in list {
        if let id = entry["sessionId"] as? String, let status = entry["status"] as? String {
            states[id] = status
        }
    }
    return states
}

public struct PermissionWatch {
    /// Sessions Claude itself has reported as waiting. Until it has, "busy"
    /// proves nothing: the session's host may not report prompts at all.
    private var confirmed: Set<String> = []

    public init() {}

    private static func isRelevant(_ s: Session) -> Bool {
        s.status == "waiting" || (s.status == "running" && !(s.pendingPermissions ?? []).isEmpty)
    }

    /// Sessions worth asking Claude about, with the `updatedAt` each has now.
    /// Pass the result back to `changes` with the answer.
    public func sessionsToCheck(_ sessions: [String: Session]) -> [String: TimeInterval] {
        sessions.filter { Self.isRelevant($0.value) }.mapValues(\.updatedAt)
    }

    /// New statuses for the checked sessions. A session that got a hook event
    /// while the command ran is skipped, because the answer may predate it.
    public mutating func changes(
        sessions: [String: Session],
        checked: [String: TimeInterval],
        states: [String: String]
    ) -> [String: String] {
        confirmed = confirmed.filter { key in sessions[key].map(Self.isRelevant) ?? false }

        var result: [String: String] = [:]
        for (key, updatedAt) in checked {
            guard let session = sessions[key], session.updatedAt == updatedAt,
                  Self.isRelevant(session), let state = states[key] else { continue }
            switch state {
            case "waiting":
                confirmed.insert(key)
                if session.status != "waiting" { result[key] = "waiting" }
            case "busy" where confirmed.contains(key) && session.status == "waiting":
                result[key] = "running"
            case "idle" where confirmed.contains(key):
                result[key] = session.turnFailed == true ? "failed" : "done"
            default:
                break
            }
        }
        return result
    }
}
