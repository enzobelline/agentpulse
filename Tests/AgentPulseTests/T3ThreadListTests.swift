/// Tests for the T3 threads kept in the list after T3 stops their Claude.

import Foundation
import Testing
@testable import AgentPulseLib

struct T3ThreadListTests {
    private func thread(_ id: String, status: String = "completed", waiting: Bool = false,
                        settled: Bool = false, project: String = "P") -> T3Thread {
        T3Thread(threadId: id, projectId: project, title: "Title \(id)", status: status,
                 waitingForInput: waiting, settled: settled, updatedAt: "2026-12-29T06:07:16.414Z")
    }

    private func list(_ threads: T3Thread...) -> T3ThreadList {
        var list = T3ThreadList()
        list.addProject(folder: "/repo", threads: threads)
        return list
    }

    private func session(_ status: String, thread: String? = nil) -> Session {
        var session = Session(directory: "/repo", name: "repo", status: status, updatedAt: 1)
        session.t3Thread = thread
        return session
    }

    // MARK: - Reading T3's answer

    @Test("Reads the list, ignoring fields it doesn't use")
    func parse() {
        let json = #"[{"threadId":"a","projectId":"P","title":"T","status":"running","waitingForInput":true,"settled":false,"updatedAt":"x","link":"y","model":null}]"#
        let expected = T3Thread(threadId: "a", projectId: "P", title: "T", status: "running", waitingForInput: true, updatedAt: "x")
        #expect(parseT3Answer(exitStatus: 0, output: Data(json.utf8), errors: "") == .threads([expected]))
        #expect(parseT3Answer(exitStatus: 0, output: Data("[]".utf8), errors: "") == .threads([]))
    }

    @Test("Anything unexpected is a failure, not an empty list", arguments: [
        "", "{}", "No threads", #"[{"title":"T","status":"running"}]"#, #"[null]"#, #"[{"threadId":"a"},7]"#,
        // No entry says whether it is settled
        #"[{"threadId":"a","projectId":"P"},{"threadId":"b","projectId":"P","settled":"no"}]"#,
    ])
    func parseUnexpected(output: String) {
        #expect(parseT3Answer(exitStatus: 0, output: Data(output.utf8), errors: "") == .failed)
    }

    @Test("Missing, changed or broken fields cost only themselves")
    func parseIncomplete() {
        let json = #"[{"threadId":"a","projectId":"P"},{"threadId":"b","projectId":"P","title":null,"status":5,"settled":"no","waitingForInput":true},{"title":"no id"},{"threadId":"c","projectId":"P","title":"Cut \ud83d","status":"failed","settled":false}]"#
        #expect(parseT3Answer(exitStatus: 0, output: Data(json.utf8), errors: "") == .threads([
            T3Thread(threadId: "a", projectId: "P", title: "", status: ""),
            T3Thread(threadId: "b", projectId: "P", title: "", status: "", waitingForInput: true),
            T3Thread(threadId: "c", projectId: "P", title: "Cut \u{FFFD}", status: "failed"),
        ]))
    }

    @Test("Tells T3's errors apart")
    func parseErrors() {
        func answer(_ errors: String) -> T3Answer { parseT3Answer(exitStatus: 1, output: Data(), errors: errors) }
        #expect(answer("No running T3 Code server uses /x. Start T3 Code, then retry.") == .notRunning)
        #expect(answer("No T3 Code project matches '/x'. Pass a project id.") == .noSuchProject)
        #expect(answer("Something else") == .failed)
    }

    // MARK: - Keeping the list

    @Test("A deleted thread goes; a failure changes nothing")
    func update() {
        var list = list(thread("a"), thread("b"))
        let before = list
        for answer in [T3Answer.notRunning, .failed, .threads([thread("x", project: "other")])] {
            let isCurrent = list.update(project: "P", with: answer)
            #expect(!isCurrent)
            #expect(list == before)
        }
        let isCurrent = list.update(project: "P", with: .threads([thread("b")]))
        #expect(isCurrent)
        #expect(list.threads.map(\.threadId) == ["b"])
    }

    @Test("A project removed from T3 goes, others stay")
    func removedProject() {
        var list = list(thread("a"))
        list.addProject(folder: "/two", threads: [thread("z", project: "Q")])
        let isCurrent = list.update(project: "P", with: .noSuchProject)
        #expect(isCurrent)
        #expect(list.projects == ["Q": "/two"])
        #expect(list.threads.map(\.threadId) == ["z"])
    }

    @Test("Only folders of threads not listed yet are looked up")
    func unknownFolders() {
        let sessions = ["1": session("done", thread: "a"), "2": session("done")]
        #expect(list(thread("a", settled: true)).unknownFolders(in: sessions).isEmpty)
        #expect(list(thread("b")).unknownFolders(in: sessions) == ["/repo"])
    }

    @Test("Only projects whose rows can change are asked about often")
    func activeProjects() {
        var list = list(thread("a", settled: true))
        list.addProject(folder: "/two", threads: [thread("z", project: "Q")])
        #expect(list.activeProjects(in: [:]) == ["Q"])
        #expect(list.activeProjects(in: ["s": session("running", thread: "a")]) == ["P", "Q"])
    }

    @Test("The list survives saving")
    func saved() throws {
        let list = list(thread("a", waiting: true), thread("b", settled: true))
        #expect(try JSONDecoder().decode(T3ThreadList.self, from: JSONEncoder().encode(list)) == list)
    }

    @Test("A saved list from another version keeps what can be read")
    func savedByOtherVersion() throws {
        func load(_ json: String) throws -> T3ThreadList {
            try JSONDecoder().decode(T3ThreadList.self, from: Data(json.utf8))
        }
        let old = try load(#"{"projects":{"P":"/repo"},"threads":[{"threadId":"a","projectId":"P","title":"Title a","status":"completed","waitingForInput":false,"settled":false,"updatedAt":"2026-12-29T06:07:16.414Z"}]}"#)
        #expect(old == list(thread("a")))
        let odd = try load(#"{"projects":{"P":"/repo","Q":3},"threads":[{"threadId":"a","projectId":"P"},{}],"new":1}"#)
        #expect(odd.projects == ["P": "/repo"])
        #expect(odd.threads.map(\.threadId) == ["a"])
        #expect(try load("{}") == T3ThreadList())
    }

    // MARK: - Rows

    @Test("A thread has one row before, during and after Claude runs")
    func oneRow() throws {
        let list = list(thread("a"))
        #expect(Array(rowsWithT3Threads(sessions: ["s": session("running", thread: "a")], list: list).keys) == ["s"])
        let kept = rowsWithT3Threads(sessions: ["terminal": session("done")], list: list)
        #expect(Set(kept.keys) == ["terminal", "t3:a"])
        let row = try #require(kept["t3:a"])
        #expect(row.summary == "Title a")
        #expect(row.directory == "/repo")
        #expect(row.updatedAt == 1_798_524_436.414)
        #expect(resolveAttachAction(session: row, sessionKey: "t3:a") == .openT3Thread(id: "a"))
    }

    @Test("Settling removes the row, but not while Claude is busy")
    func settled() {
        let list = list(thread("a", settled: true))
        #expect(rowsWithT3Threads(sessions: [:], list: list).isEmpty)
        #expect(rowsWithT3Threads(sessions: ["s": session("done", thread: "a")], list: list).isEmpty)
        for status in ["running", "waiting"] {
            #expect(rowsWithT3Threads(sessions: ["s": session(status, thread: "a")], list: list).count == 1)
        }
    }

    @Test("Only waitingForInput means the thread needs the user")
    func status() {
        func status(_ thread: T3Thread, outOfDate: Set<String> = []) -> String? {
            rowsWithT3Threads(sessions: [:], list: list(thread), outOfDate: outOfDate)["t3:a"]?.status
        }
        #expect(status(thread("a", status: "running", waiting: true)) == "waiting")
        #expect(status(thread("a", status: "waiting")) == "done")
        #expect(status(thread("a", status: "failed", waiting: true)) == "waiting")
        #expect(status(thread("a", waiting: true), outOfDate: ["P"]) == outOfDateStatus)
        #expect(status(thread("a", waiting: true), outOfDate: ["Q"]) == "waiting")
    }

    @Test("A kept row says how its thread ended or that it is starting", arguments: [
        ("running", "running"), ("completed", "done"), ("idle", "done"), ("rolled_back", "done"),
        ("failed", "failed"), ("cancelled", "stopped"), ("interrupted", "stopped"),
        ("preparing", "starting"), ("queued", "starting"), ("starting", "starting"),
        ("something new", outOfDateStatus), ("", outOfDateStatus),
    ])
    func keptStatus(t3: String, row: String) {
        #expect(rowsWithT3Threads(sessions: [:], list: list(thread("a", status: t3)))["t3:a"]?.status == row)
    }

    // MARK: - Live rows

    /// The row of a session last heard from at 1, when T3 was asked at `askedAt`.
    private func liveRow(_ hook: String, _ thread: T3Thread, askedAt: TimeInterval? = 3) -> Session? {
        rowsWithT3Threads(sessions: ["s": session(hook, thread: "a")], list: list(thread),
                          askedAt: askedAt.map { ["P": $0] } ?? [:])["s"]
    }

    @Test("T3 corrects a live row only where it knows better than the hook", arguments: [
        ("failed", "failed", "failed"), ("cancelled", "stopped", "stopped"),
        ("interrupted", "stopped", "stopped"), ("completed", "done", "done"),
        // A queued message doesn't hide that Claude is still working
        ("preparing", "running", "starting"), ("queued", "running", "starting"),
        ("starting", "running", "starting"),
        ("running", "running", "done"), ("waiting", "running", "done"), ("idle", "running", "done"),
        ("something new", "running", "done"),
    ])
    func liveStatus(t3: String, whileRunning: String, whileDone: String) {
        #expect(liveRow("running", thread("a", status: t3))?.status == whileRunning)
        #expect(liveRow("done", thread("a", status: t3))?.status == whileDone)
        #expect(liveRow("waiting", thread("a", status: t3))?.status == "waiting")
        // Claude said so itself, so only the next message replaces it
        #expect(liveRow("failed", thread("a", status: t3))?.status == (whileDone == "starting" ? "starting" : "failed"))
    }

    @Test("An answer T3 was asked for too early doesn't change a live row")
    func earlyAnswer() {
        for askedAt in [nil, 0, 1, 2.9] as [TimeInterval?] {
            #expect(liveRow("running", thread("a", status: "failed"), askedAt: askedAt)?.status == "running")
        }
        #expect(liveRow("running", thread("a", status: "failed"), askedAt: 3)?.status == "failed")
    }

    @Test("A check made too soon after a change is repeated once T3 has caught up")
    func checkAgain() {
        let change = Date(timeIntervalSince1970: 100), caughtUp = change.addingTimeInterval(t3ListDelay)
        func next(_ asked: TimeInterval, _ caughtUpAt: Date?) -> TimeInterval {
            nextT3Check(after: change.addingTimeInterval(asked), caughtUpAt: caughtUpAt, interval: 30)
                .timeIntervalSince(change)
        }
        #expect(next(0, caughtUp) == 2)
        #expect(next(1.5, caughtUp) == 2)
        #expect(next(2, caughtUp) == 32)
        #expect(next(50, caughtUp) == 80)
        #expect(next(1, nil) == 31)
    }

    @Test("Without news from T3, a live row isn't left starting, but stays failed")
    func liveOutOfDate() {
        func status(_ t3: String) -> String? {
            rowsWithT3Threads(sessions: ["s": session("done", thread: "a")], list: list(thread("a", status: t3)),
                              outOfDate: ["P"], askedAt: ["P": 3])["s"]?.status
        }
        #expect(status("queued") == "done")
        #expect(status("failed") == "failed")
    }

    @Test("Clear Done takes finished sessions, not kept, starting or busy ones")
    func clearable() {
        let list = list(thread("a", status: "failed"), thread("b", status: "queued"),
                        thread("c", status: "failed"), thread("kept"))
        let sessions = ["failed": session("done", thread: "a"), "starting": session("done", thread: "b"),
                        "busy": session("running", thread: "c"), "terminal": session("done"),
                        "waiting": session("waiting"), "terminal failed": session("failed")]
        let rows = rowsWithT3Threads(sessions: sessions, list: list, askedAt: ["P": 3])
        #expect(rows["busy"]?.status == "failed")
        #expect(rows["t3:kept"] != nil)
        #expect(Set(clearableRows(rows, sessions: sessions)) == ["failed", "terminal", "terminal failed"])
    }

    @Test("A live thread that needs the user isn't shown as finished")
    func liveNeedsUser() {
        #expect(liveRow("running", thread("a", status: "completed", waiting: true))?.status == "running")
    }

    @Test("Live rows show T3's title, or their own summary without one")
    func liveTitle() {
        var live = session("running", thread: "a"), untitled = thread("a")
        live.summary = "My prompt"
        live.displayName = "My name"
        untitled.title = ""
        func row(_ list: T3ThreadList) -> Session? { rowsWithT3Threads(sessions: ["s": live], list: list)["s"] }
        #expect(row(list(thread("a")))?.summary == "Title a")
        #expect(row(list(thread("a")))?.displayName == "My name")
        #expect(row(list(untitled))?.summary == "My prompt")
        #expect(row(list(thread("b")))?.summary == "My prompt")
    }

    @Test("Settling removes a live row that T3 knows has ended")
    func settledAfterStop() {
        let stopped = thread("a", status: "interrupted", settled: true)
        #expect(liveRow("running", stopped) == nil)
        #expect(liveRow("running", stopped, askedAt: 1) != nil)
    }

    @Test("Alerts use the user's name, then T3's title, then the prompt")
    func alerts() {
        var live = session("done", thread: "a")
        live.summary = "My prompt"
        #expect(list(thread("a")).title(ofThread: "a") == "Title a")
        #expect(list(thread("a")).title(ofThread: "b") == nil)
        #expect(alertBody(for: live, t3Title: "Title a") == "Title a")
        #expect(alertBody(for: live, t3Title: nil) == "My prompt")
        live.displayName = "My name"
        #expect(alertBody(for: live, t3Title: "Title a") == "My name")
        live.t3Thread = nil
        #expect(alertBody(for: live, t3Title: nil) == "My prompt")
    }

    @Test("Failed and stopped rows sort like done ones, and only unclear statuses get a word")
    func endedRows() {
        for status in ["failed", "stopped"] {
            #expect(sessionSortKey(key: "s", session: session(status), pinnedSessions: []) == (2, 1))
            #expect(sessionSortKey(key: "t3:a", session: session(status), pinnedSessions: []) == (5, -1))
            #expect(statusWord(status) == status)
        }
        #expect(sessionSortKey(key: "s", session: session("starting"), pinnedSessions: []) == (4, 1))
        #expect(statusWord("starting") == "starting")
        #expect(statusWord("done") == nil)
    }

    @Test("The footer counts every status that has rows, in order")
    func footer() {
        var rows = ["u": session(outOfDateStatus), "d1": session("done"), "d2": session("done")]
        #expect(statusCounts(rows).map { "\($0.count) \($0.status)" } == ["2 done"])
        for status in ["stopped", "failed", "waiting", "running", "starting"] { rows[status] = session(status) }
        #expect(statusCounts(rows).map(\.status) == ["starting", "running", "waiting", "failed", "stopped", "done"])
    }

    @Test("The menu bar shows a kept thread only when it needs the user")
    func menuBar() {
        let rows = rowsWithT3Threads(
            sessions: ["s": session("done")],
            list: list(thread("a"), thread("b", waiting: true), thread("c", status: "running")))
        #expect(rows.count == 4)
        #expect(Set(menuBarRows(rows).keys) == ["s", "t3:b"])
    }

    @Test("Finished kept threads come last, newest first; one that needs the user doesn't")
    func order() {
        var old = thread("old"), needy = thread("needy", waiting: true)
        old.updatedAt = "2026-12-20T00:00:00Z"
        needy.updatedAt = "2026-12-29T07:00:00Z"
        let rows = rowsWithT3Threads(sessions: ["s": session("running")], list: list(old, thread("new"), needy))
        #expect(sortedByPriority(rows.map { $0 }, pinnedSessions: []).map(\.key) == ["t3:needy", "s", "t3:new", "t3:old"])
    }

    // MARK: - Folders

    @Test("A kept row's key still names its thread once the row is gone")
    func keptKey() {
        #expect(keptThreadId("t3:mcp:launch:b9") == "mcp:launch:b9")
        #expect(keptThreadId("5993b570-eae0") == nil)
    }

    @Test("Only worktrees map to the main checkout, keeping the subfolder")
    func worktrees() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).standardizedFileURL
        defer { try? files.removeItem(at: root) }
        let main = root.appendingPathComponent("main"), tree = root.appendingPathComponent("tree/x")
        for folder in [main.appendingPathComponent(".git"), main.appendingPathComponent("sub"), tree] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "gitdir: \(main.path)/.git/worktrees/x\n"
            .write(to: tree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try files.createDirectory(at: tree.appendingPathComponent("sub"), withIntermediateDirectories: true)
        for folder in [main.path, main.path + "/sub", "/nonexistent/folder"] {
            #expect(mainCheckout(of: folder) == folder)
        }
        #expect(mainCheckout(of: tree.path) == main.path)
        #expect(mainCheckout(of: tree.path + "/sub") == main.path + "/sub")
    }
}
