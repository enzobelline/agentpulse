/// T3Threads.swift
///
/// T3 stops Claude while a thread is idle, so its session ends though the
/// thread doesn't. This keeps a row for every thread not yet settled in T3,
/// going by T3's own list. The rows never enter the status file: the hook and
/// the reaper don't see them, so they can't add history entries or alerts.

import Foundation

/// One entry of `t3 thread list --json`.
public struct T3Thread: Codable, Equatable, Sendable {
    public var threadId: String
    public var projectId: String
    public var title: String
    public var status: String
    /// T3 is waiting for the user. `status` can't tell: it stays "running"
    /// during an approval prompt, and is "waiting" while T3 watches a PR.
    public var waitingForInput: Bool
    public var settled: Bool
    public var updatedAt: String
    /// The newest run, which may still be queued.
    public var latestRunId: String?
    /// "subagent" for a helper thread.
    public var relationshipToParent: String?
    public var snoozed: Bool
    public var snoozedUntil: String?

    public init(threadId: String, projectId: String, title: String, status: String,
                waitingForInput: Bool = false, settled: Bool = false, updatedAt: String = "",
                latestRunId: String? = nil, relationshipToParent: String? = nil,
                snoozed: Bool = false, snoozedUntil: String? = nil) {
        self.threadId = threadId
        self.projectId = projectId
        self.title = title
        self.status = status
        self.waitingForInput = waitingForInput
        self.settled = settled
        self.updatedAt = updatedAt
        self.latestRunId = latestRunId
        self.relationshipToParent = relationshipToParent
        self.snoozed = snoozed
        self.snoozedUntil = snoozedUntil
    }

    /// T3 can add, drop or change fields, so only the IDs are required.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, or standard: T) -> T {
            (try? fields.decodeIfPresent(T.self, forKey: key)) ?? standard
        }
        threadId = try fields.decode(String.self, forKey: .threadId)
        projectId = try fields.decode(String.self, forKey: .projectId)
        title = read(.title, or: "")
        status = read(.status, or: "")
        waitingForInput = read(.waitingForInput, or: false)
        settled = read(.settled, or: false)
        updatedAt = read(.updatedAt, or: "")
        latestRunId = read(.latestRunId, or: nil)
        relationshipToParent = read(.relationshipToParent, or: nil)
        snoozed = read(.snoozed, or: false)
        snoozedUntil = read(.snoozedUntil, or: nil)
    }

    /// Whether the newest run hasn't really begun yet.
    var isAboutToRun: Bool { rowStatus(forT3Status: status) == "starting" }

    /// Goes by the time too, so a thread returns on time if T3 isn't asked.
    func isSnoozed(now: TimeInterval) -> Bool {
        snoozed && snoozedUntil.flatMap(t3Time).map { now < $0 } ?? true
    }
}

/// Whether an entry says if its thread is settled.
private struct SettledField: Decodable {
    let settled: Bool
}

/// A value that is nil if it can't be read, so that it doesn't make the whole
/// list around it unreadable.
struct Readable<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// How T3 answered a request for one project's threads.
public enum T3Answer: Equatable, Sendable {
    case threads([T3Thread])
    case noSuchProject
    case notRunning
    case failed
}

/// Reads the result of `t3 thread list --json`, skipping entries that can't be
/// read. If that leaves none, or the answer isn't a list, it counts as failed,
/// because a wrong answer would remove rows. So does a list in which no entry
/// says whether it is settled, or every old settled thread would come back.
public func parseT3Answer(exitStatus: Int32, output: Data, errors: String) -> T3Answer {
    if exitStatus == 0 {
        guard let entries = try? JSONDecoder().decode([Readable<T3Thread>].self, from: repairedJSON(output)) else {
            return .failed
        }
        if entries.isEmpty { return .threads([]) }
        let settled = try? JSONDecoder().decode([Readable<SettledField>].self, from: repairedJSON(output))
        let threads = entries.compactMap(\.value)
        guard !threads.isEmpty, settled?.contains(where: { $0.value != nil }) == true else { return .failed }
        return .threads(threads)
    }
    if errors.contains("No T3 Code project matches") { return .noSuchProject }
    if errors.contains("No running T3 Code server") { return .notRunning }
    return .failed
}

/// What T3 last said about its threads. Saved, so rows survive a restart.
public struct T3ThreadList: Codable, Equatable, Sendable {
    /// Project id → its folder. T3 can't list projects, so these are the ones
    /// AgentPulse has seen a session in.
    public private(set) var projects: [String: String] = [:]
    /// Every thread of those projects, settled ones too.
    public private(set) var threads: [T3Thread] = []

    public init() {}

    /// Keeps what can be read, so a file from another version still loads.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        projects = ((try? fields.decodeIfPresent([String: Readable<String>].self, forKey: .projects)) ?? [:])
            .compactMapValues(\.value)
        threads = ((try? fields.decodeIfPresent([Readable<T3Thread>].self, forKey: .threads)) ?? [])
            .compactMap(\.value)
    }

    /// T3's title for a thread, or nil if it has none or isn't listed.
    public func title(ofThread id: String) -> String? {
        threads.first { $0.threadId == id }.flatMap { $0.title.isEmpty ? nil : $0.title }
    }

    /// Updates a known project. Returns false if T3 gave no usable answer, so
    /// what is known about the project may be out of date.
    public mutating func update(project id: String, with answer: T3Answer) -> Bool {
        switch answer {
        case .threads(let new):
            // T3 also accepts paths, so an id it no longer knows can match
            // some other project.
            guard new.allSatisfy({ $0.projectId == id }) else { return false }
            threads.removeAll { $0.projectId == id }
            threads += new
            return true
        case .noSuchProject:
            projects[id] = nil
            threads.removeAll { $0.projectId == id }
            return true
        case .notRunning, .failed:
            return false
        }
    }

    /// Adds the project that a session's folder turned out to belong to.
    public mutating func addProject(folder: String, threads new: [T3Thread]) {
        guard let id = new.first?.projectId, new.allSatisfy({ $0.projectId == id }) else { return }
        if projects[id] == nil { projects[id] = folder }
        threads.removeAll { $0.projectId == id }
        threads += new
    }

    /// Folders of T3 sessions whose thread isn't in the list yet.
    public func unknownFolders(in sessions: [String: Session]) -> Set<String> {
        let known = Set(threads.map(\.threadId))
        return Set(sessions.values.compactMap { session in
            guard let thread = session.t3Thread, !known.contains(thread) else { return nil }
            return session.directory
        })
    }

    /// Projects whose rows could change: ones with an unsettled thread or a
    /// running session. A new thread elsewhere shows up as an unknown folder.
    public func activeProjects(in sessions: [String: Session]) -> Set<String> {
        let live = Set(sessions.values.compactMap(\.t3Thread))
        return Set(threads.filter { !$0.settled || live.contains($0.threadId) }.map(\.projectId))
    }
}

// MARK: - Rows

private let keptRowPrefix = "t3:"
/// Status of a kept row that may be out of date, or that T3 describes with a
/// word AgentPulse doesn't know.
public let outOfDateStatus = "unknown"

/// The row status for one of T3's own statuses. T3's "waiting" can mean that it
/// is only watching a pull request, so it isn't "waiting" here.
func rowStatus(forT3Status status: String) -> String {
    switch status {
    case "running": return "running"
    case "preparing", "queued", "starting": return "starting"
    case "failed": return "failed"
    case "cancelled", "interrupted": return "stopped"
    case "completed", "waiting", "idle", "rolled_back": return "done"
    default: return outOfDateStatus
    }
}

/// Whether a row's turn is over, however it ended.
public func isFinished(_ status: String) -> Bool {
    ["done", "failed", "stopped"].contains(status)
}

/// T3 updates its own list a moment after Claude's hook runs.
public let t3ListDelay: TimeInterval = 2

/// When to ask T3 about a project again, having asked at `now`. `caughtUpAt` is
/// when T3's list caught up with the last change to one of its sessions: an
/// answer from before that can't be relied on, so ask again right then.
public func nextT3Check(after now: Date, caughtUpAt: Date?, interval: TimeInterval) -> Date {
    let regular = now.addingTimeInterval(interval)
    guard let caughtUpAt, caughtUpAt > now else { return regular }
    return min(caughtUpAt, regular)
}

/// What a live row should show. Hooks don't report that a turn was stopped, or
/// every way it can fail, and T3 knows when the next one is queued. Everything
/// else is left to the hook, which is faster.
///
/// `askedAt` is when T3 was asked for `thread`. An answer from before the last
/// hook event, or from just after it, may describe the previous turn.
func liveStatus(of session: Session, thread: T3Thread, askedAt: TimeInterval?) -> String {
    guard session.status == "running" || isFinished(session.status), !thread.waitingForInput,
          let askedAt, askedAt >= session.updatedAt + t3ListDelay else { return session.status }
    switch thread.status {
    case "failed", "cancelled", "interrupted", "completed":
        // Claude itself said that the turn failed
        return session.status == "failed" ? "failed" : rowStatus(forT3Status: thread.status)
    case "preparing", "queued", "starting":
        // While Claude works, this is only the next message in line
        return session.status == "running" ? "running" : "starting"
    default:
        return session.status
    }
}

/// Whether a row stands for a T3 thread without a running Claude.
public func isKeptThread(_ key: String) -> Bool { key.hasPrefix(keptRowPrefix) }

/// The thread a kept row stands for, even once the row itself is gone.
public func keptThreadId(_ key: String) -> String? {
    isKeptThread(key) ? String(key.dropFirst(keptRowPrefix.count)) : nil
}

/// The sessions plus one row for each unsettled thread that has none. T3
/// sessions get their thread's title, and its status where T3 knows better.
/// These changes are only for show: never save a row as a session.
///
/// A settled thread's session goes too, unless Claude is busy: T3 may keep an
/// idle Claude open for a while after its thread is settled.
/// Kept rows of projects in `outOfDate` show no status, since it may be wrong.
/// `askedAt` is when T3 was asked for the list, by project.
public func rowsWithT3Threads(
    sessions: [String: Session], list: T3ThreadList, outOfDate: Set<String> = [],
    askedAt: [String: TimeInterval] = [:]
) -> [String: Session] {
    let threads = Dictionary(list.threads.map { ($0.threadId, $0) }, uniquingKeysWith: { first, _ in first })
    var rows = sessions.compactMapValues { session -> Session? in
        guard let thread = session.t3Thread.flatMap({ threads[$0] }) else { return session }
        var row = session
        row.status = liveStatus(of: session, thread: thread, askedAt: askedAt[thread.projectId])
        // Starting is brief, so without news from T3 it is soon wrong
        if row.status == "starting", outOfDate.contains(thread.projectId) { row.status = session.status }
        if !thread.title.isEmpty { row.summary = thread.title }
        return thread.settled && isFinished(row.status) ? nil : row
    }
    let live = Set(sessions.values.compactMap(\.t3Thread))
    for thread in list.threads where !thread.settled && !live.contains(thread.threadId) {
        let folder = list.projects[thread.projectId]
        let status = outOfDate.contains(thread.projectId) ? outOfDateStatus
            : thread.waitingForInput ? "waiting" : rowStatus(forT3Status: thread.status)
        var row = Session(
            directory: folder,
            name: folder.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "T3",
            status: status,
            updatedAt: t3Time(thread.updatedAt) ?? 0,
            summary: thread.title,
            symbol: "T3")
        row.t3Thread = thread.threadId
        rows[keptRowPrefix + thread.threadId] = row
    }
    return rows
}

/// The rows "Clear Done" removes. Kept rows stay until they are settled in T3,
/// and a session stays if it is starting, or if its hook says it is busy.
public func clearableRows(_ rows: [String: Session], sessions: [String: Session]) -> [String] {
    rows.filter { isFinished($0.value.status) && isFinished(sessions[$0.key]?.status ?? "") }.map(\.key)
}

/// The rows worth space in the menu bar: every session, and kept threads only
/// while they need the user.
public func menuBarRows(_ rows: [String: Session]) -> [String: Session] {
    rows.filter { !isKeptThread($0.key) || $0.value.status == "waiting" }
}

func t3Time(_ text: String) -> TimeInterval? {
    let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    return ((try? style.parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text)))?.timeIntervalSince1970
}

// MARK: - Folders

/// The same folder in the main checkout if `folder` is in a linked git
/// worktree, otherwise `folder` itself. T3 gives threads their own worktrees,
/// and a project's threads should share one group.
public func mainCheckout(of folder: String) -> String {
    var url = URL(fileURLWithPath: folder).standardizedFileURL
    var subfolders: [String] = []
    while url.path != "/" {
        let git = url.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: git.path, isDirectory: &isDirectory) {
            // A worktree's .git file says "gitdir: <main>/.git/worktrees/<name>"
            guard !isDirectory.boolValue,
                  let text = try? String(contentsOf: git, encoding: .utf8), text.hasPrefix("gitdir: "),
                  let end = text.range(of: "/.git/worktrees/", options: .backwards) else { return folder }
            let main = String(text[text.index(text.startIndex, offsetBy: 8)..<end.lowerBound])
            return ([main] + subfolders).joined(separator: "/")
        }
        subfolders.insert(url.lastPathComponent, at: 0)
        url.deleteLastPathComponent()
    }
    return folder
}
