import Foundation

/// Decides whether a session should be recorded to history.
///
/// Checks (in order):
/// 1. Summary must be non-nil and not a placeholder
/// 2. PID must not be alive (alive = `/clear`, not a real exit)
/// 3. Session ID must not already be in history (dedup)
public func shouldRecordToHistory(
    session: Session,
    sessionId: String,
    existingIds: Set<String>,
    pidAlive: Bool
) -> Bool {
    guard let summary = session.summary else { return false }
    guard !placeholderSummaries.contains(summary) else { return false }
    guard !pidAlive else { return false }
    guard !existingIds.contains(sessionId) else { return false }
    return true
}

/// Pure array operation: prepend a history entry with dedup and max-entries cap.
///
/// An existing entry for the same session is replaced and moved to the front.
/// Its cost, model and turn count carry over if the new entry has none, since
/// only update_status.py computes those. So does a custom name.
public func applyHistoryEntry(
    _ entry: HistoryEntry,
    to entries: [HistoryEntry],
    maxEntries: Int = 50
) -> [HistoryEntry] {
    var entry = entry
    if let old = entries.first(where: { $0.sessionId == entry.sessionId }) {
        entry.displayName = entry.displayName ?? old.displayName
        entry.finalContextPct = entry.finalContextPct ?? old.finalContextPct
        entry.finalCost = entry.finalCost ?? old.finalCost
        entry.model = entry.model ?? old.model
        entry.turnCount = entry.turnCount ?? old.turnCount
        entry.t3Thread = entry.t3Thread ?? old.t3Thread
    }
    var result = [entry] + entries.filter { $0.sessionId != entry.sessionId }
    if result.count > maxEntries {
        result = Array(result.prefix(maxEntries))
    }
    return result
}
