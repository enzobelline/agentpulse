import Foundation

/// Row priority for the popover list.
///
/// "Done" below includes turns that failed or were stopped.
///
/// Tiers, high → low:
///   0. Champion — single user-focused session beats everything.
///   1. Pinned (unless it's the champion, already in tier 0).
///   2. Needs-attention: `status == "waiting" || "done"`.
///   3. T3 threads labeled "New" or "Failed".
///   4. Running.
///   5. T3 threads whose Claude has stopped, latest first, unless they need
///      the user. They can stay for days, so they mustn't climb.
///
/// The second component is a timestamp tiebreaker: needs-attention tiers
/// sort by `updatedAt` (oldest first — longest unanswered climbs); running
/// sessions sort by start time.
public func sessionSortKey(
    key: String,
    session s: Session,
    pinnedSessions: [String],
    championSession: String? = nil,
    isLabeled: Bool = false
) -> (Int, TimeInterval) {
    let isChampion = championSession == key
    let isPinned = pinnedSessions.contains(key)
    if isLabeled, !isChampion, !isPinned { return (3, s.updatedAt) }
    if isKeptThread(key), isFinished(s.status) || s.status == outOfDateStatus, !isLabeled { return (5, -s.updatedAt) }
    let needsAttention = s.status == "waiting" || isFinished(s.status)
    let tier: Int
    if isChampion {
        tier = 0
    } else if isPinned {
        tier = 1
    } else if needsAttention {
        tier = 2
    } else {
        tier = 4
    }
    let t = needsAttention ? s.updatedAt : (s.startedAt ?? s.updatedAt)
    return (tier, t)
}

/// Sort session pairs by priority: champion, pinned, needs-attention, running.
public func sortedByPriority(
    _ pairs: [(key: String, value: Session)],
    pinnedSessions: [String],
    championSession: String? = nil,
    labels: [String: ThreadLabel] = [:]
) -> [(key: String, value: Session)] {
    pairs.sorted {
        sessionSortKey(key: $0.key, session: $0.value, pinnedSessions: pinnedSessions, championSession: championSession, isLabeled: labels[$0.key] != nil) <
        sessionSortKey(key: $1.key, session: $1.value, pinnedSessions: pinnedSessions, championSession: championSession, isLabeled: labels[$1.key] != nil)
    }
}
