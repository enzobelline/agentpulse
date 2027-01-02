import Foundation

/// Row priority for the popover list.
///
/// "Done" below includes turns that failed or were stopped.
///
/// Tiers, high → low:
///   0. Champion — single user-focused session beats everything.
///   1. Pinned (unless it's the champion, already in tier 0).
///   2. Needs-attention: `status == "waiting" || "done"`.
///   3. Running.
///   4. T3 threads whose Claude has stopped, latest first, unless they need
///      the user. They can stay for days, so they mustn't climb.
///
/// The second component is a timestamp tiebreaker: needs-attention tiers
/// sort by `updatedAt` (oldest first — longest unanswered climbs); running
/// sessions sort by start time.
public func sessionSortKey(
    key: String,
    session s: Session,
    pinnedSessions: [String],
    championSession: String? = nil
) -> (Int, TimeInterval) {
    if isKeptThread(key), isFinished(s.status) || s.status == outOfDateStatus { return (4, -s.updatedAt) }
    let isChampion = championSession == key
    let isPinned = pinnedSessions.contains(key)
    let needsAttention = s.status == "waiting" || isFinished(s.status)
    let tier: Int
    if isChampion {
        tier = 0
    } else if isPinned {
        tier = 1
    } else if needsAttention {
        tier = 2
    } else {
        tier = 3
    }
    let t = needsAttention ? s.updatedAt : (s.startedAt ?? s.updatedAt)
    return (tier, t)
}

/// Sort session pairs by priority: champion, pinned, needs-attention, running.
public func sortedByPriority(
    _ pairs: [(key: String, value: Session)],
    pinnedSessions: [String],
    championSession: String? = nil
) -> [(key: String, value: Session)] {
    pairs.sorted {
        sessionSortKey(key: $0.key, session: $0.value, pinnedSessions: pinnedSessions, championSession: championSession) <
        sessionSortKey(key: $1.key, session: $1.value, pinnedSessions: pinnedSessions, championSession: championSession)
    }
}
