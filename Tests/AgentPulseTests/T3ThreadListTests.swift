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
        "", "{}", "No threads", #"[{"threadId":"a","projectId":"P","title":"T","status":"running"}]"#,
    ])
    func parseUnexpected(output: String) {
        #expect(parseT3Answer(exitStatus: 0, output: Data(output.utf8), errors: "") == .failed)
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
        #expect(status(thread("a", status: "running")) == "running")
        #expect(status(thread("a", waiting: true), outOfDate: ["P"]) == outOfDateStatus)
        #expect(status(thread("a", waiting: true), outOfDate: ["Q"]) == "waiting")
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
