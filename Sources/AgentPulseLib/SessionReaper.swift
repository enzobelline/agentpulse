import Foundation

// MARK: - Session Attach

/// The action the app should take when a user clicks a session row.
public enum AttachAction: Equatable {
    /// Found the session's TTY — activate Terminal via Cocoa API for reliable cross-Space switching.
    case activateWindow(tty: String)
    /// No TTY available — open a new Terminal window cd'd to the session's directory.
    case openTerminal(directory: String)
    /// Runs inside T3 — open its thread there.
    case openT3Thread(id: String)
}

/// Determines how to attach to a clicked session.
///
/// Edge cases handled:
/// - Session belongs to a T3 thread → open the thread, never Terminal
/// - Session not found (reaped/expired) → open terminal at fallback directory
/// - Session exists but TTY is nil or empty → open terminal at session directory
/// - Session exists with valid TTY → activate the Terminal window matching that TTY
/// - TTY is a known-bad value from hook failures ("??", "/dev/??") → treated as missing
public func resolveAttachAction(session: Session?, sessionKey: String) -> AttachAction {
    if let thread = session?.t3Thread { return .openT3Thread(id: thread) }
    let dir = session?.directory ?? sessionKey

    guard let tty = session?.tty?.trimmingCharacters(in: .whitespaces),
          isValidTTY(tty) else {
        return .openTerminal(directory: dir)
    }

    return .activateWindow(tty: tty)
}

/// Checks whether a TTY path looks valid for Terminal.app matching.
///
/// Valid: "/dev/ttys003", "/dev/ttys042"
/// Invalid: nil, "", "??", "/dev/??", "not a tty", paths missing /dev/ prefix,
///          bare device names without /dev/ prefix ("ttys003")
public func isValidTTY(_ tty: String) -> Bool {
    let trimmed = tty.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return false }
    guard trimmed.hasPrefix("/dev/ttys") else { return false }
    guard trimmed.count > "/dev/ttys".count else { return false }
    // The suffix after /dev/ttys should be all digits
    let suffix = trimmed.dropFirst("/dev/ttys".count)
    return suffix.allSatisfy(\.isNumber)
}

// MARK: - Status Transition Detection

/// Determines which sessions changed status between two snapshots.
/// Returns (key, oldStatus, newStatus) for each transition.
/// This is the core logic that drives notification firing and UI updates.
///
/// Pass nil for `old` when the app has just started: every session then looks
/// new, but none of it is news, so only "closed" is returned (it still has to
/// be recorded to history).
public func detectStatusTransitions(
    old: [String: Session]?,
    new: [String: Session]
) -> [(key: String, oldStatus: String?, newStatus: String)] {
    var transitions: [(key: String, oldStatus: String?, newStatus: String)] = []
    for (key, newSession) in new {
        let oldStatus = old?[key]?.status
        if oldStatus != newSession.status, old != nil || newSession.status == "closed" {
            transitions.append((key: key, oldStatus: oldStatus, newStatus: newSession.status))
        }
    }
    return transitions
}

/// Simulates the mtime-based change detection used by SessionStore.
/// Returns true if the file would be re-read (mtime changed).
///
/// This models the core polling logic: the app stores the last-seen mtime
/// and only reloads when it differs. Two rapid writes with the same
/// filesystem timestamp will cause the second write to be missed until
/// the next timer tick.
public func wouldDetectChange(lastSeenMtime: TimeInterval, currentMtime: TimeInterval) -> Bool {
    return currentMtime != lastSeenMtime
}

// MARK: - TTL Expiry

/// Returns keys of finished sessions whose updatedAt is older than the TTL.
/// Sessions the user marked (pinned, focused or renamed) never expire:
/// clearing one would discard that choice while Claude is still open. They
/// still go away when their process exits (see `reapStaleSessions`), which
/// can't be noticed without a process ID, so those without one do expire.
/// Pure function — no side effects, caller handles removal.
public func expiredSessionKeys(
    _ sessions: [String: Session],
    ttlMinutes: Int,
    now: TimeInterval,
    pinnedSessions: [String] = [],
    championSession: String? = nil
) -> [String] {
    guard ttlMinutes > 0 else { return [] }
    let ttlSeconds = TimeInterval(ttlMinutes * 60)
    return sessions.compactMap { (key, session) -> String? in
        guard isFinished(session.status) else { return nil }
        guard now - session.updatedAt >= ttlSeconds else { return nil }
        let isMarked = key == championSession || pinnedSessions.contains(key)
            || !(session.displayName ?? "").isEmpty
        return isMarked && session.pid != nil ? nil : key
    }
}

/// Whether `pid` is still the process that was running at `lastSeen`. macOS
/// reuses process IDs, so one that started later is a different process.
public func isProcessAlive(_ pid: Int, lastSeen: TimeInterval) -> Bool {
    guard let pid = pid_t(exactly: pid), pid > 0, kill(pid, 0) == 0 else { return false }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&query, 4, &info, &size, nil, 0) == 0, size > 0 else { return true }
    let slack: TimeInterval = 60  // in case the clock was adjusted
    return TimeInterval(info.kp_proc.p_starttime.tv_sec) <= lastSeen + slack
}

/// Check if sessions with stored PIDs are still alive.
/// - Running/waiting sessions with dead PIDs are marked as done.
/// - Finished sessions with dead PIDs are removed entirely.
/// The caller is responsible for persisting any changes.
public func reapStaleSessions(_ sessions: [String: Session]) -> [String: Session] {
    var result = sessions
    for (key, session) in sessions {
        guard let pid = session.pid else { continue }
        if !isProcessAlive(pid, lastSeen: session.updatedAt) {
            if isFinished(session.status) {
                result.removeValue(forKey: key)
            } else if session.status == "running" || session.status == "waiting" {
                result[key]?.status = "done"
                // Preserve the real summary for history recording.
                // Only fall back to "Process ended" if there's no meaningful summary.
                if let existing = session.summary, !existing.isEmpty, !placeholderSummaries.contains(existing) {
                    // Keep the existing summary
                } else {
                    result[key]?.summary = "Process ended"
                }
                result[key]?.updatedAt = Date().timeIntervalSince1970
            }
        }
    }
    return result
}
