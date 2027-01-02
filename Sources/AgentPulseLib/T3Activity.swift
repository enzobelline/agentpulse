/// T3Activity.swift
///
/// Reads from T3's own database when its threads last finished and when the
/// user last opened them. `t3 thread list` doesn't say. The format is private
/// to T3 and can change, so everything here may come back empty.

import Foundation
import SQLite3

/// A run that has ended. `at` is nil if only T3's list could be asked.
public struct FinishedRun: Equatable, Sendable {
    public var id: String
    public var status: String
    public var at: TimeInterval?

    public init(id: String, status: String, at: TimeInterval?) {
        self.id = id
        self.status = status
        self.at = at
    }
}

public struct T3Activity: Equatable, Sendable {
    /// The latest run that ended. Not the thread's `latestRunId`: that can
    /// already be a queued message.
    public var finished: FinishedRun?
    /// Whether another run is under way. Queued ones don't count yet.
    public var isActive: Bool
    /// What the user has seen: when the thread had last changed as of their
    /// last look, not the time of that look.
    public var lastVisitedAt: TimeInterval?
    /// When the user last switched to the thread.
    public var openedAt: TimeInterval?
    /// When the newest run started, whether or not it is over.
    public var startedAt: TimeInterval?

    public init(finished: FinishedRun? = nil, isActive: Bool = false,
                lastVisitedAt: TimeInterval? = nil, openedAt: TimeInterval? = nil, startedAt: TimeInterval? = nil) {
        self.finished = finished
        self.isActive = isActive
        self.lastVisitedAt = lastVisitedAt
        self.openedAt = openedAt
        self.startedAt = startedAt
    }
}

/// Reads T3's database at `path`, strictly read-only. Nil if it can't be read.
/// Threads it doesn't have, or whose data is odd, are left out. Can wait up to
/// a quarter of a second for a lock, so don't call it on the main thread.
public func readT3Activity(path: String, threads: [String]) -> [String: T3Activity]? {
    guard canReadWithoutWriting(path) else { return nil }
    var connection: OpaquePointer?
    defer { sqlite3_close(connection) }
    guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
    sqlite3_busy_timeout(connection, 250)

    // One statement per thread, so each answer is from a single moment.
    // T3 cancels a queued message without ever starting it: that isn't a run
    // that finished.
    let sql = """
        SELECT run.run_id, run.status, run.completed_at,
            EXISTS (SELECT 1 FROM orchestration_v2_projection_runs WHERE thread_id = thread.thread_id
                    AND status IN ('preparing', 'starting', 'running', 'waiting')),
            json_extract(thread.payload_json, '$.lastVisitedAt'),
            json_extract(thread.payload_json, '$.opens.openedAt'),
            (SELECT MAX(CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.startedAt') END)
             FROM orchestration_v2_projection_runs WHERE thread_id = thread.thread_id)
        FROM orchestration_v2_projection_threads AS thread
        LEFT JOIN orchestration_v2_projection_runs AS run ON run.run_id = (
            SELECT run_id FROM orchestration_v2_projection_runs
            WHERE thread_id = thread.thread_id AND completed_at IS NOT NULL
                AND (status IN ('completed', 'failed', 'interrupted')
                     OR status = 'cancelled' AND json_extract(payload_json, '$.startedAt') IS NOT NULL)
            ORDER BY completed_at DESC, ordinal DESC LIMIT 1)
        WHERE thread.thread_id = ?
        """
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else { return nil }

    func text(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
    let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    var found: [String: T3Activity] = [:]
    for thread in threads {
        sqlite3_reset(statement)
        sqlite3_bind_text(statement, 1, thread, -1, copied)
        switch sqlite3_step(statement) {
        case SQLITE_ROW: break
        case SQLITE_BUSY, SQLITE_LOCKED: return nil
        default: continue
        }
        var activity = T3Activity(isActive: sqlite3_column_int(statement, 3) != 0,
                                  lastVisitedAt: text(4).flatMap(t3Time), startedAt: text(6).flatMap(t3Time))
        if let id = text(0), let status = text(1) {
            guard let at = text(2).flatMap(t3Time) else { continue }
            activity.finished = FinishedRun(id: id, status: status, at: at)
        }
        if sqlite3_column_type(statement, 5) == SQLITE_INTEGER {
            activity.openedAt = Double(sqlite3_column_int64(statement, 5)) / 1000
        }
        found[thread] = activity
    }
    return found
}

/// A database in write-ahead mode needs two files next to it, and even a
/// read-only connection creates them if they are missing, which they are while
/// T3 is closed. Byte 18 of the file says which mode it is in.
private func canReadWithoutWriting(_ path: String) -> Bool {
    guard let file = FileHandle(forReadingAtPath: path) else { return false }
    defer { try? file.close() }
    guard let header = try? file.read(upToCount: 20), header.count == 20 else { return false }
    return header[18] != 2 || ["-wal", "-shm"].allSatisfy { FileManager.default.fileExists(atPath: path + $0) }
}
