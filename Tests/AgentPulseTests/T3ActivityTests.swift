/// Tests for reading T3's database, using a temporary one with made-up data.

import Foundation
import SQLite3
import Testing
@testable import AgentPulseLib

struct T3ActivityTests {
    /// A database like T3's, in write-ahead mode. It stays open, as in T3.
    private final class Database {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var path: String { folder.appendingPathComponent("t3.sqlite").path }
        private var connection: OpaquePointer?

        init(_ statements: String...) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            sqlite3_open(path, &connection)
            run("PRAGMA journal_mode = WAL")
            for statement in statements { run(statement) }
        }

        func run(_ sql: String) {
            #expect(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(connection)))")
        }

        func close() {
            sqlite3_close(connection)
            connection = nil
        }

        deinit {
            close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static let tables = """
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, payload_json TEXT);
        CREATE TABLE orchestration_v2_projection_runs
            (run_id TEXT, thread_id TEXT, ordinal INTEGER, status TEXT, completed_at TEXT, payload_json TEXT);
        """

    private static func thread(_ payload: String = "{}", id: String = "a") -> String {
        "INSERT INTO orchestration_v2_projection_threads VALUES ('\(id)', '\(payload)');"
    }

    private static func run(_ id: String, _ status: String, second: Int? = nil, started: Bool = true, ordinal: Int = 1) -> String {
        let completed = second.map { "'1970-01-01T00:00:\($0).500Z'" } ?? "NULL"
        let payload = started ? #"{"startedAt":"1970-01-01T00:00:01.000Z"}"# : #"{"startedAt":null}"#
        return "INSERT INTO orchestration_v2_projection_runs VALUES ('\(id)', 'a', \(ordinal), '\(status)', \(completed), '\(payload)');"
    }

    private func read(_ database: Database) -> T3Activity? {
        readT3Activity(path: database.path, threads: ["a"])?["a"]
    }

    @Test("Reads the latest finish, visit and opening")
    func reads() throws {
        let database = try Database(Self.tables,
            Self.thread(#"{"lastVisitedAt":"1970-01-01T00:00:20.500Z","opens":{"openedAt":30250}}"#),
            Self.run("r1", "completed", second: 10), Self.run("r2", "failed", second: 20, ordinal: 2))
        #expect(read(database) == T3Activity(finished: FinishedRun(id: "r2", status: "failed", at: 20.5),
                                             lastVisitedAt: 20.5, openedAt: 30.25, startedAt: 1))
        #expect(readT3Activity(path: database.path, threads: ["other"]) == [:])
    }

    @Test("Queued, undone and never started runs aren't the one that finished")
    func latestFinished() throws {
        let database = try Database(Self.tables, Self.thread(), Self.run("r1", "completed", second: 10),
            Self.run("r2", "rolled_back", second: 20, ordinal: 2),
            Self.run("r3", "cancelled", second: 30, started: false, ordinal: 3), Self.run("r4", "queued", ordinal: 4))
        #expect(read(database)?.finished?.id == "r1")
        #expect(read(database)?.isActive == false)
        database.run(Self.run("r5", "cancelled", second: 40, ordinal: 5))
        #expect(read(database)?.finished?.id == "r5")
    }

    @Test("Knows when another run is under way", arguments: ["preparing", "starting", "running", "waiting"])
    func active(status: String) throws {
        let database = try Database(Self.tables, Self.thread(), Self.run("r1", status))
        #expect(read(database) == T3Activity(isActive: true, startedAt: 1))
    }

    @Test("Missing and changed fields are only left out")
    func oddFields() throws {
        let database = try Database(Self.tables, Self.thread(#"{"lastVisitedAt":5,"opens":"x"}"#),
                                    Self.thread("not json", id: "b"), Self.run("r1", "completed", second: 10))
        let found = readT3Activity(path: database.path, threads: ["b", "a"])
        #expect(found == ["a": T3Activity(finished: FinishedRun(id: "r1", status: "completed", at: 10.5), startedAt: 1)])
    }

    @Test("A database that is missing, damaged, changed or locked gives nothing")
    func unreadable() throws {
        #expect(readT3Activity(path: "/nonexistent/t3.sqlite", threads: ["a"]) == nil)
        let empty = try Database("CREATE TABLE other (x)")
        #expect(readT3Activity(path: empty.path, threads: ["a"]) == nil)
        let column = try Database("CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT)",
                                  "CREATE TABLE orchestration_v2_projection_runs (run_id TEXT)")
        #expect(readT3Activity(path: column.path, threads: ["a"]) == nil)
        let damaged = empty.folder.appendingPathComponent("damaged.sqlite")
        try Data(repeating: 7, count: 4096).write(to: damaged)
        #expect(readT3Activity(path: damaged.path, threads: ["a"]) == nil)
        let locked = try Database("PRAGMA journal_mode = DELETE", Self.tables, Self.thread(), "BEGIN EXCLUSIVE")
        #expect(readT3Activity(path: locked.path, threads: ["a"]) == nil)
    }

    @Test("Reading never creates or changes a file")
    func readOnly() throws {
        let database = try Database(Self.tables, Self.thread(), Self.run("r1", "completed", second: 10))
        let before = try Data(contentsOf: URL(fileURLWithPath: database.path))
        #expect(read(database) != nil)
        #expect(try Data(contentsOf: URL(fileURLWithPath: database.path)) == before)
        // T3 removes the two extra files when it closes (macOS's SQLite keeps
        // them). Reading mustn't bring them back.
        database.close()
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: database.path + suffix) }
        #expect(readT3Activity(path: database.path, threads: ["a"]) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: database.folder.path) == ["t3.sqlite"])
    }
}
