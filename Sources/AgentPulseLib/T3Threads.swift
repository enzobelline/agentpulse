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

    public init(threadId: String, projectId: String, title: String, status: String,
                waitingForInput: Bool = false, settled: Bool = false, updatedAt: String = "") {
        self.threadId = threadId
        self.projectId = projectId
        self.title = title
        self.status = status
        self.waitingForInput = waitingForInput
        self.settled = settled
        self.updatedAt = updatedAt
    }
}

/// How T3 answered a request for one project's threads.
public enum T3Answer: Equatable, Sendable {
    case threads([T3Thread])
    case noSuchProject
    case notRunning
    case failed
}

/// Reads the result of `t3 thread list --json`. Anything unexpected counts as
/// failed, because a wrong answer would remove rows.
public func parseT3Answer(exitStatus: Int32, output: Data, errors: String) -> T3Answer {
    if exitStatus == 0 {
        return (try? JSONDecoder().decode([T3Thread].self, from: output)).map { .threads($0) } ?? .failed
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
/// Status of a kept row that may be out of date.
public let outOfDateStatus = "unknown"

/// Whether a row stands for a T3 thread without a running Claude.
public func isKeptThread(_ key: String) -> Bool { key.hasPrefix(keptRowPrefix) }

/// The thread a kept row stands for, even once the row itself is gone.
public func keptThreadId(_ key: String) -> String? {
    isKeptThread(key) ? String(key.dropFirst(keptRowPrefix.count)) : nil
}

/// The sessions plus one row for each unsettled thread that has none.
///
/// A settled thread's session goes too, unless Claude is busy: T3 may keep an
/// idle Claude open for a while after its thread is settled.
/// Threads of projects in `outOfDate` show no status, since it may be wrong.
public func rowsWithT3Threads(
    sessions: [String: Session], list: T3ThreadList, outOfDate: Set<String> = []
) -> [String: Session] {
    let settled = Set(list.threads.filter(\.settled).map(\.threadId))
    var rows = sessions.filter { _, session in
        guard session.status == "done", let thread = session.t3Thread else { return true }
        return !settled.contains(thread)
    }
    let live = Set(sessions.values.compactMap(\.t3Thread))
    for thread in list.threads where !thread.settled && !live.contains(thread.threadId) {
        let folder = list.projects[thread.projectId]
        let status = outOfDate.contains(thread.projectId) ? outOfDateStatus
            : thread.waitingForInput ? "waiting"
            : thread.status == "running" ? "running" : "done"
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
