/// ThreadLabels.swift
///
/// Decides which T3 threads show "New" or "Failed": they finished, and the
/// user hasn't opened them since. Kept by thread, so a label survives Claude
/// stopping and AgentPulse restarting.

import Foundation

public enum ThreadLabel: String, Codable, Sendable {
    case new, failed
}

public struct ThreadLabels: Codable, Equatable, Sendable {
    struct State: Codable, Equatable, Sendable {
        var label: ThreadLabel?
        /// When the user chose "Mark as New", if that is why there is a label.
        var markedAt: TimeInterval?
        /// The last finished run dealt with, and when that run finished if known.
        var handledRun: String?
        var handledAt: TimeInterval?
        /// When the user last opened the thread from AgentPulse.
        var openedAt: TimeInterval?
        var isSettled: Bool?
        /// Since when T3's list has been without the thread.
        var missingSince: TimeInterval?
    }

    /// Threads that finished before this never get a label by themselves.
    public let since: TimeInterval
    var states: [String: State] = [:]

    public init(since: TimeInterval) { self.since = since }

    /// Keeps what can be read, so one odd entry doesn't cost the others.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        since = try fields.decode(TimeInterval.self, forKey: .since)
        states = ((try? fields.decodeIfPresent([String: Readable<State>].self, forKey: .states)) ?? [:])
            .compactMapValues(\.value)
    }

    /// T3 notes up to 10 seconds late that the user was watching a thread as
    /// it finished. Labels wait for that, or they would flash up every time.
    static let visitDelay: TimeInterval = 12

    /// How long a thread that T3's list lacks is remembered.
    static let forgetAfter: TimeInterval = 24 * 3600

    /// The label to show for a thread.
    public func label(for thread: String, now: TimeInterval) -> ThreadLabel? {
        guard let state = states[thread], let label = state.label else { return nil }
        if state.markedAt == nil, let at = state.handledAt, now < at + Self.visitDelay { return nil }
        return label
    }

    /// Whether a thread has a label that is still held back.
    func isHeldBack(_ thread: String, now: TimeInterval) -> Bool {
        states[thread]?.label != nil && label(for: thread, now: now) == nil
    }

    /// Whether a thread can have a label: helper threads can't.
    public func canMark(_ thread: String) -> Bool { states[thread] != nil }

    // MARK: - What the user does

    public mutating func open(_ thread: String, now: TimeInterval) {
        states[thread]?.openedAt = now
        states[thread]?.label = nil
        states[thread]?.markedAt = nil
    }

    public mutating func mark(_ thread: String, as label: ThreadLabel, now: TimeInterval) {
        states[thread]?.label = label
        states[thread]?.markedAt = now
    }

    /// Clears the labels the user has now seen in the list. One they chose
    /// themselves stays until they open the thread.
    public mutating func see(_ threads: Set<String>, now: TimeInterval) {
        for id in threads where label(for: id, now: now) != nil && states[id]?.markedAt == nil {
            states[id]?.label = nil
        }
    }

    // MARK: - What T3 says

    /// Takes in T3's list. `activity` is what its database says about those
    /// threads. Without it, the list's own status has to do, unless that is in
    /// `outOfDate` (project IDs), and only opening from AgentPulse is noticed.
    public mutating func update(_ threads: [T3Thread], activity: [String: T3Activity],
                                outOfDate: Set<String> = [], now: TimeInterval) {
        // An entry T3's list lacks once may be back the next time
        let listed = Set(threads.map(\.threadId))
        for id in states.keys {
            let missingSince = listed.contains(id) ? nil : states[id]?.missingSince ?? now
            states[id]?.missingSince = missingSince
        }
        states = states.filter { now - ($0.value.missingSince ?? now) < Self.forgetAfter }
        for thread in threads {
            if thread.relationshipToParent == "subagent" {
                states[thread.threadId] = nil
            } else if thread.settled || activity[thread.threadId] != nil || !outOfDate.contains(thread.projectId) {
                update(thread, activity: activity[thread.threadId], now: now)
            }
        }
    }

    private mutating func update(_ thread: T3Thread, activity: T3Activity?, now: TimeInterval) {
        let isKnown = states[thread.threadId] != nil
        var state = states[thread.threadId] ?? State()
        defer { states[thread.threadId] = state }

        if thread.settled {
            if state.isSettled != true {
                state = State(handledRun: thread.latestRunId, handledAt: now, openedAt: state.openedAt, isSettled: true)
            }
            return
        }
        state.isSettled = nil

        let run: FinishedRun?
        let isActive: Bool
        if let activity {
            run = activity.finished
            isActive = activity.isActive
        } else {
            let status = rowStatus(forT3Status: thread.status)
            isActive = thread.waitingForInput || status == "running" || status == "starting"
            // The latest run is the finished one only if the thread is at rest
            run = ["completed", "failed", "interrupted", "cancelled"].contains(thread.status)
                ? thread.latestRunId.map { FinishedRun(id: $0, status: thread.status, at: nil) } : nil
            // At rest but for a pull request it watches: that finish is old
            if !isKnown, !isActive, run == nil { state.handledRun = thread.latestRunId }
        }

        if let run {
            let isNews: Bool
            if let at = run.at {
                // By time, since undoing a run makes an older one the latest
                isNews = at > max(since, state.handledAt ?? since)
            } else {
                // No time: it is news only if it ended while being followed
                isNews = isKnown && run.id != state.handledRun
            }
            if isNews || state.handledRun == nil {
                // A mark made while the time was unknown stays
                if isNews, state.markedAt == nil || run.id != state.handledRun {
                    state.label = run.status == "completed" ? .new : run.status == "failed" ? .failed : nil
                    state.markedAt = nil
                }
                // Never keep another run's time: openings since then would count
                state.handledAt = run.at ?? (run.id == state.handledRun ? state.handledAt : nil)
                state.handledRun = run.id
            }
        }
        if isActive {
            state.label = nil
            state.markedAt = nil
            return
        }

        guard state.label != nil else { return }
        let openedAt = max(activity?.openedAt ?? 0, state.openedAt ?? 0)
        let isOpened: Bool
        if let markedAt = state.markedAt {
            // Opening doesn't move lastVisitedAt if the thread hasn't changed
            isOpened = openedAt > markedAt
        } else if let finishedAt = state.handledAt {
            // T3 itself counts equal as seen: "mark unread" goes 1 ms below
            isOpened = (activity?.lastVisitedAt ?? 0) >= finishedAt || openedAt > finishedAt
        } else {
            isOpened = false
        }
        if isOpened {
            state.label = nil
            state.markedAt = nil
        }
    }
}

/// Projects whose list mustn't stand in for T3's database, by project ID. Their
/// list is out of date, or was asked for before the database was last read, or
/// so soon after that T3 may not have updated it: it could undo newer news.
public func projectsToDistrust(_ projects: some Sequence<String>, problems: Set<String>,
                               askedAt: [String: TimeInterval], databaseReadAt: TimeInterval) -> Set<String> {
    Set(projects.filter { id in
        problems.contains(id) || (askedAt[id].map { $0 < databaseReadAt + t3ListDelay } ?? true)
    })
}

// MARK: - Rows

/// The label of each row that has one, by row key. A row that is running,
/// starting or waiting for the user has none.
public func rowLabels(_ rows: [String: Session], labels: ThreadLabels, now: TimeInterval) -> [String: ThreadLabel] {
    rows.compactMapValues { row in
        guard isFinished(row.status) || row.status == outOfDateStatus, let thread = row.t3Thread else { return nil }
        return labels.label(for: thread, now: now)
    }
}

/// The rows that just finished and may get a label in a moment, by row key.
/// They keep their place until then, so they don't drop down and jump back up.
/// For a live row its own time counts too: the hook knows of a finish before
/// T3's database does.
public func rowsAwaitingLabel(_ rows: [String: Session], labels: ThreadLabels, now: TimeInterval) -> Set<String> {
    Set(rows.filter { key, row in
        guard isFinished(row.status), let thread = row.t3Thread, labels.label(for: thread, now: now) == nil else { return false }
        return labels.isHeldBack(thread, now: now)
            || !isKeptThread(key) && now < row.updatedAt + ThreadLabels.visitDelay
    }.keys)
}

/// Threads that finished since the user last looked at the list, for the menu
/// bar. Labels they chose themselves don't count: looking doesn't clear those.
public func justFinishedThreads(_ rows: [String: Session], labels: ThreadLabels, now: TimeInterval) -> Set<String> {
    Set(rowLabels(rows, labels: labels, now: now).keys.compactMap { rows[$0]?.t3Thread })
        .filter { labels.states[$0]?.markedAt == nil }
}
