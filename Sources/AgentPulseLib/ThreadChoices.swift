/// ThreadChoices.swift
///
/// What the user chose for a T3 thread: pin, focus, name and dismissal. Kept by
/// thread and not by session, because T3 stops and restarts Claude as it likes.

import Foundation

public struct ThreadChoices: Codable, Equatable, Sendable {
    struct Dismissal: Codable, Equatable, Sendable {
        var at: TimeInterval
        /// The thread's newest run back then, as far as T3's list knew.
        var run: String?
        /// Whether that run has been seen to be about to start.
        var isPending: Bool?
        /// Whether the thread needed the user back then, and still does.
        var neededUser: Bool?
    }

    struct Choice: Codable, Equatable, Sendable {
        var isPinned: Bool?
        /// "" if the user removed the name. Nil if they never chose one here.
        var name: String?
        var dismissed: Dismissal?

        init() {}

        /// One odd field doesn't cost the others.
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            isPinned = (try? fields.decodeIfPresent(Bool.self, forKey: .isPinned)) ?? nil
            name = (try? fields.decodeIfPresent(String.self, forKey: .name)) ?? nil
            dismissed = (try? fields.decodeIfPresent(Dismissal.self, forKey: .dismissed)) ?? nil
        }
    }

    var threads: [String: Choice] = [:]
    /// The focused thread. Only one row can have the focus: if a Terminal
    /// session has it too, that is the newer choice, and this couldn't be saved.
    public internal(set) var focused: String?

    public init() {}

    /// Keeps what can be read, so one odd entry doesn't cost the others.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        threads = ((try? fields.decodeIfPresent([String: Readable<Choice>].self, forKey: .threads)) ?? [:])
            .compactMapValues(\.value)
        focused = (try? fields.decodeIfPresent(String.self, forKey: .focused)) ?? nil
    }

    public func isPinned(_ thread: String) -> Bool { threads[thread]?.isPinned == true }
    public func isDismissed(_ thread: String) -> Bool { threads[thread]?.dismissed != nil }

    // MARK: - What the user does

    public mutating func togglePin(_ thread: String) {
        threads[thread, default: Choice()].isPinned = isPinned(thread) ? nil : true
    }

    public mutating func focus(_ thread: String?) { focused = thread }

    public mutating func rename(_ thread: String, to name: String?) {
        threads[thread, default: Choice()].name = name ?? ""
    }

    /// Hides a thread until its next run, or until it needs the user again. It
    /// keeps its pin and name.
    public mutating func dismiss(_ thread: T3Thread, needsUser: Bool, now: TimeInterval) {
        threads[thread.threadId, default: Choice()].dismissed = Dismissal(
            at: now, run: thread.latestRunId, isPending: thread.isAboutToRun ? true : nil,
            neededUser: needsUser ? true : nil)
        if focused == thread.threadId { focused = nil }
    }

    // MARK: - What T3 says

    /// Ends dismissals of threads that have started another run, and the focus
    /// on a settled one. `activity` is what T3's database says. Without it, the
    /// list has to do, except for projects in `outOfDate`.
    public mutating func update(_ list: [T3Thread], activity: [String: T3Activity], outOfDate: Set<String> = []) {
        for thread in list {
            if thread.settled, focused == thread.threadId { focused = nil }
            guard let dismissed = threads[thread.threadId]?.dismissed else { continue }
            let activity = activity[thread.threadId]
            if let startedAt = activity?.startedAt {
                if startedAt > dismissed.at { threads[thread.threadId]?.dismissed = nil }
            } else if activity != nil || !outOfDate.contains(thread.projectId), let run = thread.latestRunId {
                // The newest run can be a queued message, which is the next
                // run, but only once it starts
                if thread.isAboutToRun {
                    threads[thread.threadId]?.dismissed?.isPending = true
                } else if run != dismissed.run || dismissed.isPending == true {
                    threads[thread.threadId]?.dismissed = nil
                }
            }
        }
    }

    /// Ends dismissals of threads that have come to need the user since. One that
    /// already did stays hidden for that question, not for the next.
    public mutating func update(needingUser: Set<String>) {
        for (id, choice) in threads {
            guard let dismissed = choice.dismissed else { continue }
            if !needingUser.contains(id) {
                threads[id]?.dismissed?.neededUser = nil
            } else if dismissed.neededUser != true {
                threads[id]?.dismissed = nil
            }
        }
    }

    // MARK: - Sessions

    /// Brings the status file in line. Pins and the focus of T3 sessions move
    /// here, as earlier versions kept them by session. A name goes both ways,
    /// so a thread's next session, and with it the history, has it too.
    /// Returns true if `file` changed.
    public mutating func sync(with file: inout StatusFile) -> Bool {
        var changed = false
        for (key, session) in file.sessions {
            guard let thread = session.t3Thread else { continue }
            if file.settings.pinnedSessions.contains(key) {
                threads[thread, default: Choice()].isPinned = true
                file.settings.pinnedSessions.removeAll { $0 == key }
                changed = true
            }
            if file.settings.championSession == key {
                focused = thread
                file.settings.championSession = nil
                changed = true
            }
            let sessionName = session.displayName ?? ""
            if let name = threads[thread]?.name {
                if name != sessionName {
                    file.sessions[key]?.displayName = name.isEmpty ? nil : name
                    changed = true
                }
            } else if !sessionName.isEmpty {
                threads[thread, default: Choice()].name = sessionName
            }
        }
        if file.settings.championSession != nil { focused = nil }
        return changed
    }
}

// MARK: - Rows

/// Threads that need the user, by what the hook or T3 says: either can be the
/// first to know. T3's list doesn't count for projects in `outOfDate`.
public func threadsNeedingUser(sessions: [String: Session], list: T3ThreadList, outOfDate: Set<String>) -> Set<String> {
    Set(sessions.values.filter { $0.status == "waiting" }.compactMap(\.t3Thread))
        .union(list.threads.filter { $0.waitingForInput && !outOfDate.contains($0.projectId) }.map(\.threadId))
}

/// Whether the user doesn't want to see or hear about a thread for now: it is
/// dismissed, or it is snoozed and doesn't need them. `status` is its row's.
public func isHidden(_ thread: String, status: String, list: T3ThreadList, choices: ThreadChoices,
                     now: TimeInterval) -> Bool {
    choices.isDismissed(thread)
        || status != "waiting" && list.threads.contains { $0.threadId == thread && $0.isSnoozed(now: now) }
}

/// The rows the user wants to see, with their names.
public func rowsAsChosen(_ rows: [String: Session], list: T3ThreadList, choices: ThreadChoices,
                         now: TimeInterval) -> [String: Session] {
    rows.compactMapValues { row in
        guard let thread = row.t3Thread else { return row }
        if isHidden(thread, status: row.status, list: list, choices: choices, now: now) { return nil }
        var row = row
        if let name = choices.threads[thread]?.name { row.displayName = name.isEmpty ? nil : name }
        return row
    }
}

/// Keys of the pinned rows: Terminal sessions by key, T3 threads by thread.
public func pinnedRowKeys(_ rows: [String: Session], settings: Settings, choices: ThreadChoices) -> [String] {
    settings.pinnedSessions + rows.filter { $0.value.t3Thread.map(choices.isPinned) == true }.map(\.key).sorted()
}

/// Key of the focused row, if it is in the list.
public func focusedRowKey(_ rows: [String: Session], settings: Settings, choices: ThreadChoices) -> String? {
    if let session = settings.championSession { return session }
    guard let thread = choices.focused else { return nil }
    return rows.filter { $0.value.t3Thread == thread }.keys.min()
}

// MARK: - File

/// Keeps `ThreadChoices` in a file of its own. Only the app uses it, so it
/// needs no lock.
public struct ThreadChoicesFile: Sendable {
    let path: String

    public init(path: String) { self.path = path }

    /// Nil if there is a file that can't be opened or set aside for now: what
    /// it holds mustn't be replaced. It is set aside if any of it can't be kept,
    /// because the next save leaves that out.
    public func load() -> ThreadChoices? {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch CocoaError.fileReadNoSuchFile {
            return ThreadChoices()
        } catch {
            return nil
        }
        let choices = (try? JSONDecoder().decode(ThreadChoices.self, from: data)) ?? ThreadChoices()
        func contents(_ data: Data?) -> NSDictionary? {
            data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? NSDictionary
        }
        let isWhole = contents(data).map { $0 == contents(try? JSONEncoder().encode(choices)) } ?? false
        return data.isEmpty || isWhole || setAside(path, .damaged, now: Date()) ? choices : nil
    }

    public func save(_ choices: ThreadChoices) -> Bool {
        guard let data = try? JSONEncoder().encode(choices) else { return false }
        return replacePrivately(path, with: data)
    }
}
