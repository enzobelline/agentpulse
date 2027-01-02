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
///   4. Running, and T3 threads that just finished and may still get a label.
///   5. Other T3 threads that finished, latest first, whether or not their
///      Claude is still open. They can stay for days, so they mustn't climb.
///
/// The second component is a timestamp tiebreaker: needs-attention tiers
/// sort by `updatedAt` (oldest first — longest unanswered climbs); running
/// sessions sort by start time.
public func sessionSortKey(
    key: String,
    session s: Session,
    pinnedSessions: [String],
    championSession: String? = nil,
    isLabeled: Bool = false,
    mayGetLabel: Bool = false
) -> (Int, TimeInterval) {
    let isChampion = championSession == key
    let isPinned = pinnedSessions.contains(key)
    if !isChampion, !isPinned {
        if isLabeled { return (3, s.updatedAt) }
        if mayGetLabel { return (4, s.startedAt ?? s.updatedAt) }
        if s.t3Thread != nil || isKeptThread(key), isFinished(s.status) || s.status == outOfDateStatus {
            return (5, -s.updatedAt)
        }
    }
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
    labels: [String: ThreadLabel] = [:],
    mayGetLabel: Set<String> = []
) -> [(key: String, value: Session)] {
    func sortKey(_ pair: (key: String, value: Session)) -> (Int, TimeInterval) {
        sessionSortKey(key: pair.key, session: pair.value, pinnedSessions: pinnedSessions, championSession: championSession,
                       isLabeled: labels[pair.key] != nil, mayGetLabel: mayGetLabel.contains(pair.key))
    }
    return pairs.sorted { sortKey($0) < sortKey($1) }
}
