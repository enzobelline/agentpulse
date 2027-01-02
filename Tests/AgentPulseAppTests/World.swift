/// A temporary home folder with everything AgentPulse reads, all made up: a
/// stand-in for the `t3` command, a database like T3's, and the real hook
/// script. Nothing here touches the user's own files, T3 or Claude.

import Foundation
import SQLite3
import Testing
@testable import AgentPulse
@testable import AgentPulseLib

@MainActor
final class World {
    /// The app looks up its paths once, so all tests share one home.
    private static let home: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpulse-home-\(UUID().uuidString)").resolvingSymlinksInPath()
        setenv("CFFIXED_USER_HOME", url.path, 1)
        // Never go on with the real home folder
        precondition(Constants.claudeDir == url.path + "/.claude")
        precondition(Constants.t3DatabaseFile.hasPrefix(url.path))
        precondition(NSString(string: "~").expandingTildeInPath == url.path)
        return url
    }()

    /// A thread in T3: what its list and its database say about it.
    struct Thread {
        var title: String
        var status = "completed"
        var run = 1
        var startedAt: TimeInterval?
        var finishedAt: TimeInterval?
        var visitedAt: TimeInterval?
        var openedAt: TimeInterval?
        var waitingForInput = false
        var settled = false
        var snoozedUntil: TimeInterval?
        var relationship: String?
    }

    private(set) var store: SessionStore
    /// Titles and texts of the alerts the app would have shown.
    private(set) var alerts: [String] = []
    private(set) var threads: [String: Thread] = [:]
    private var database: OpaquePointer?
    let project: String
    private let files = FileManager.default
    let start = Date().timeIntervalSince1970

    init() throws {
        let home = Self.home
        try? files.removeItem(at: home)
        for folder in [".claude/projects", ".t3/bin", ".t3/userdata", ".local/bin", "work/sample/.git"] {
            try files.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        project = home.appendingPathComponent("work/sample").path
        // Labels have been in use for a while, so a finish just now counts
        try Data(#"{"since":\#(start - 3600),"states":{}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude/agentpulse-t3-labels.json"))
        try Self.script(home.appendingPathComponent(".local/bin/claude"), "echo '[]'")
        try Self.script(home.appendingPathComponent(".t3/bin/t3"), """
            echo "$*" >> '\(home.path)/t3-calls'
            [ -f '\(home.path)/t3-closed' ] && { echo 'No running T3 Code server uses /x.' >&2; exit 1; }
            cat '\(home.path)/t3-list.json'
            """)
        store = SessionStore()
        sqlite3_open(Constants.t3DatabaseFile, &database)
        run("PRAGMA journal_mode = WAL")
        run("CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, payload_json TEXT)")
        run("""
            CREATE TABLE orchestration_v2_projection_runs
            (run_id TEXT, thread_id TEXT, ordinal INTEGER, status TEXT, completed_at TEXT, payload_json TEXT)
            """)
        try writeList()
        recordAlerts()
    }

    private func recordAlerts() {
        store.showBanner = { [weak self] alert, _, _, _ in self?.alerts.append("\(alert.title) | \(alert.body)") }
    }

    func forgetAlerts() { alerts = [] }

    /// Lets questions to T3 end before removing the folder.
    func close() async throws {
        try await Task.sleep(for: .milliseconds(300))
        sqlite3_close(database)
        try? files.removeItem(at: Self.home)
    }

    private static func script(_ url: URL, _ body: String) throws {
        try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    // MARK: - T3

    func setThread(_ id: String, _ thread: Thread) throws {
        threads[id] = thread
        run("DELETE FROM orchestration_v2_projection_threads WHERE thread_id = '\(id)'")
        var payload: [String: Any] = [:]
        if let at = thread.visitedAt { payload["lastVisitedAt"] = Self.time(at) }
        if let at = thread.openedAt { payload["opens"] = ["openedAt": Int(at * 1000)] }
        run("INSERT INTO orchestration_v2_projection_threads VALUES ('\(id)', '\(try Self.json(payload))')")
        run("DELETE FROM orchestration_v2_projection_runs WHERE run_id = '\(id)-\(thread.run)'")
        let started = try Self.json(["startedAt": thread.startedAt.map(Self.time) ?? NSNull()])
        let finished = thread.finishedAt.map { "'\(Self.time($0))'" } ?? "NULL"
        run("""
            INSERT INTO orchestration_v2_projection_runs
            VALUES ('\(id)-\(thread.run)', '\(id)', \(thread.run), '\(thread.status)', \(finished), '\(started)')
            """)
        try writeList()
    }

    func changeThread(_ id: String, _ change: (inout Thread) -> Void) throws {
        var thread = try #require(threads[id])
        change(&thread)
        try setThread(id, thread)
    }

    private func writeList() throws {
        let list = threads.map { id, thread -> [String: Any] in
            var entry: [String: Any] = [
                "threadId": id, "projectId": "sample-project", "title": thread.title, "status": thread.status,
                "waitingForInput": thread.waitingForInput, "settled": thread.settled,
                "updatedAt": Self.time(thread.finishedAt ?? thread.startedAt ?? start),
                "latestRunId": "\(id)-\(thread.run)", "snoozed": thread.snoozedUntil != nil,
                "aFieldFromTheFuture": ["x": 1],
            ]
            entry["snoozedUntil"] = thread.snoozedUntil.map(Self.time)
            entry["relationshipToParent"] = thread.relationship
            return entry
        }
        try JSONSerialization.data(withJSONObject: list)
            .write(to: Self.home.appendingPathComponent("t3-list.json"), options: .atomic)
    }

    func setT3(closed: Bool) {
        let path = Self.home.appendingPathComponent("t3-closed").path
        if closed { files.createFile(atPath: path, contents: nil) } else { try? files.removeItem(atPath: path) }
    }

    /// Every command AgentPulse gave T3.
    var callsToT3: [String] {
        let text = (try? String(contentsOf: Self.home.appendingPathComponent("t3-calls"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    /// Everything in T3's database.
    func databaseContents() -> String {
        var rows = ""
        for table in ["threads", "runs"] {
            sqlite3_exec(database, "SELECT * FROM orchestration_v2_projection_\(table) ORDER BY 1", { rows, count, values, _ in
                let line = (0..<Int(count)).map { values?[$0].map { String(cString: $0) } ?? "NULL" }.joined(separator: "|")
                rows?.assumingMemoryBound(to: String.self).pointee += line + "\n"
                return 0
            }, &rows, nil)
        }
        return rows
    }

    private func run(_ sql: String) {
        let result = sqlite3_exec(database, sql, nil, nil, nil)
        #expect([SQLITE_OK, SQLITE_ROW].contains(result), "\(String(cString: sqlite3_errmsg(database)))")
    }

    // MARK: - Claude

    /// Starts Claude in a thread, or in Terminal. The test stands in for the
    /// Claude process, so the session counts as alive.
    func startClaude(_ session: String, thread: String? = nil, settings: [String: Any] = [:]) throws {
        var file = try statusFile()
        var sessions = file["sessions"] as? [String: Any] ?? [:]
        var entry: [String: Any] = ["name": "sample", "directory": project, "status": "done", "summary": "A prompt",
                                    "updated_at": start - 60, "pid": Int(ProcessInfo.processInfo.processIdentifier)]
        entry["t3_thread"] = thread
        sessions[session] = entry
        file["sessions"] = sessions
        file["settings"] = (file["settings"] as? [String: Any] ?? [:]).merging(settings) { $1 }
        try JSONSerialization.data(withJSONObject: file).write(to: URL(fileURLWithPath: Constants.statusFile), options: .atomic)
    }

    /// Runs the real hook script, as Claude would.
    func hook(_ event: String, _ status: String, session: String, thread: String? = nil, _ extra: [String: Any] = [:]) throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("update_status.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, status]
        process.environment = ["HOME": Self.home.path, "T3CODE_THREAD_ID": thread ?? "", "PYTHONDONTWRITEBYTECODE": "1"]
        let input = Pipe()
        process.standardInput = input
        try process.run()
        let payload = ["session_id": session, "cwd": project, "hook_event_name": event].merging(extra) { $1 }
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    /// T3 stops an idle thread's Claude.
    func stopClaude(_ session: String) throws { try hook("SessionEnd", "closed", session: session) }

    // MARK: - The app

    func statusFile() throws -> [String: Any] {
        guard let data = files.contents(atPath: Constants.statusFile) else { return [:] }
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func sessionKeysInStatusFile() throws -> Set<String> {
        Set((try statusFile()["sessions"] as? [String: Any] ?? [:]).keys)
    }

    /// Quits and starts the app. Everything it knows now comes from its files.
    func restartApp() {
        store.saveBackup()
        store = SessionStore()
        recordAlerts()
    }

    /// Does what the app's timer does, until `condition` holds.
    func wait(_ what: Comment, seconds: TimeInterval = 30, line: SourceLocation = #_sourceLocation,
              until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            store.everySecond()
            if condition() { return }
            guard Date() < deadline else {
                Issue.record("Timed out: \(what). Rows: \(summary)", sourceLocation: line)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Waits until the app has asked T3 for its list and read its database
    /// again, and taken in both answers.
    func waitForNews() async throws {
        let now = Date().timeIntervalSince1970, calls = callsToT3.count
        store.t3Threads.checkNow(sessions: store.sessions)
        try await wait("news from T3", seconds: 30) { callsToT3.count > calls && store.t3Threads.databaseReadAt > now }
        try await pass(seconds: 0.5)
    }

    /// Keeps going for a while, to see that nothing changes.
    func pass(seconds: TimeInterval) async throws {
        let end = Date().addingTimeInterval(seconds)
        try await wait("time passes", seconds: seconds + 5) { Date() >= end }
    }

    /// The row of a thread, whether or not its Claude runs.
    func row(_ thread: String) -> Session? { store.rows.first { $0.value.t3Thread == thread }?.value }
    func key(_ thread: String) -> String? { store.rows.first { $0.value.t3Thread == thread }?.key }
    func label(_ thread: String) -> ThreadLabel? {
        let rows = store.rows
        return store.t3Threads.labels(of: rows).first { rows[$0.key]?.t3Thread == thread }?.value
    }
    var newCount: String? {
        let rows = store.rows
        return newCountText(rows, labels: store.t3Threads.labels(of: rows))
    }
    /// The rows' threads, or keys for Terminal sessions, in the list's order.
    var order: [String] {
        let rows = store.rows
        return sortedByPriority(
            rows.map { $0 }, pinnedSessions: store.pinnedKeys(in: rows), championSession: store.focusedKey(in: rows),
            labels: store.t3Threads.labels(of: rows), mayGetLabel: store.t3Threads.rowsAwaitingLabel(rows)
        ).map { $0.value.t3Thread ?? $0.key }
    }
    func isPinned(_ thread: String) -> Bool { key(thread).map(store.pinnedKeys(in: store.rows).contains) == true }
    var summary: String { store.rows.map { "\($0.key)=\($0.value.status)" }.sorted().joined(separator: ", ") }

    // MARK: - Values

    nonisolated static func time(_ at: TimeInterval) -> String {
        Date(timeIntervalSince1970: at).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }
}
