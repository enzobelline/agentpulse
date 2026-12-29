import Foundation
import AgentPulseLib

@MainActor
final class SessionHistory {
    static let shared = SessionHistory()
    private let file = HistoryFile(
        path: "\(Constants.claudeDir)/session-history.json",
        lockPath: Constants.lockFile
    )

    private let shadow = ShadowFile(
        path: "\(Constants.claudeDir)/session-shadow.json",
        lockPath: Constants.lockFile
    )

    private init() {}

    /// If saving fails, the shadow copy stays and `recordLeftovers` retries.
    func addEntry(from session: Session, key: String) {
        let entry = HistoryEntry(
            symbol: session.symbol ?? "?",
            directory: session.directory ?? session.name,
            summary: session.summary ?? session.name,
            sessionId: key,
            startedAt: session.startedAt ?? session.updatedAt,
            endedAt: session.updatedAt,
            lastMessage: session.lastMessage,
            displayName: session.displayName,
            keywords: session.keywords,
            promptTimeline: session.promptTimeline,
            t3Thread: session.t3Thread
        )
        if file.add(entry) { shadow.removeEnded([key]) }
    }

    /// Every session still running, with its process id, from the hook's copies.
    func runningPids() -> [String: Int] { shadow.runningPids() }

    /// Records sessions that ended after leaving the list without the hook
    /// saving them. `listed` ones are left to the reaper.
    func recordLeftovers(listed: Set<String>) {
        let ended = shadow.endedSessions().filter { !listed.contains($0.key) }
        guard !ended.isEmpty else { return }
        let recordedAt = Dictionary(load().map { ($0.sessionId, $0.endedAt) }, uniquingKeysWith: max)
        for (key, session) in ended {
            // An older entry is from before the session was resumed
            let isRecorded = (recordedAt[key] ?? 0) >= session.updatedAt
            if !isRecorded, shouldRecordToHistory(session: session, sessionId: key, existingIds: [], pidAlive: false) {
                addEntry(from: session, key: key)
            } else {
                shadow.removeEnded([key])
            }
        }
    }

    func rename(_ sessionId: String, to name: String?) { shadow.rename(sessionId, to: name) }

    func load() -> [HistoryEntry] { file.load() }

    func removeEntry(sessionId: String) { file.remove(sessionId: sessionId) }

    func clearAll() {
        file.clear()
        shadow.removeEnded(nil)
    }
}
