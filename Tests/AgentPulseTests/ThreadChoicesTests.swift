/// Tests for pins, focus, names and dismissals kept by T3 thread.

import Foundation
import Testing
@testable import AgentPulseLib

struct ThreadChoicesTests {
    private func thread(_ id: String = "a", status: String = "completed", run: String? = "r1", settled: Bool = false,
                        waiting: Bool = false, snoozed: Bool = false, until: String? = nil) -> T3Thread {
        T3Thread(threadId: id, projectId: "P", title: "Title \(id)", status: status, waitingForInput: waiting,
                 settled: settled, latestRunId: run, snoozed: snoozed, snoozedUntil: until)
    }

    private func list(_ threads: T3Thread...) -> T3ThreadList {
        var list = T3ThreadList()
        list.addProject(folder: "/repo", threads: threads)
        return list
    }

    private func session(_ status: String = "done", thread: String? = "a", name: String? = nil) -> Session {
        var session = Session(name: "repo", status: status, updatedAt: 1, displayName: name)
        session.t3Thread = thread
        return session
    }

    private func rows(_ sessions: [String: Session] = [:], _ list: T3ThreadList, _ choices: ThreadChoices = ThreadChoices(),
                      now: TimeInterval = 1000) -> [String: Session] {
        rowsAsChosen(rowsWithT3Threads(sessions: sessions, list: list), list: list, choices: choices, now: now)
    }

    // MARK: - Pin, focus and name

    @Test("They stay while Claude stops, restarts as another session, and stops again")
    func survive() {
        var choices = ThreadChoices()
        choices.togglePin("a")
        choices.focus("a")
        choices.rename("a", to: "My name")
        let settings = Settings(pinnedSessions: ["terminal"])
        for (key, sessions) in [("s1", ["s1": session()]), ("t3:a", [:]), ("s2", ["s2": session()])] {
            let rows = rows(sessions, list(thread()), choices)
            #expect(pinnedRowKeys(rows, settings: settings, choices: choices) == ["terminal", key])
            #expect(focusedRowKey(rows, settings: settings, choices: choices) == key)
            #expect(rows[key]?.displayName == "My name")
        }
        choices.togglePin("a")
        #expect(!choices.isPinned("a"))
    }

    @Test("A removed name stays removed, and other rows are left alone")
    func names() {
        var choices = ThreadChoices()
        let sessions = ["s": session(name: "Old"), "terminal": session(thread: nil, name: "Mine")]
        #expect(rows(sessions, list(thread()), choices)["s"]?.displayName == "Old")
        choices.rename("a", to: nil)
        let shown = rows(sessions, list(thread()), choices)
        #expect(shown["s"]?.displayName == nil)
        #expect(shown["terminal"]?.displayName == "Mine")
    }

    @Test("A pinned or focused kept row sorts as such")
    func sorting() {
        var choices = ThreadChoices()
        choices.togglePin("a")
        choices.focus("b")
        let rows = rows(["run": session("running", thread: nil), "wait": session("waiting", thread: nil)],
                        list(thread("a"), thread("b"), thread("c")), choices)
        let keys = sortedByPriority(rows.map { $0 }, pinnedSessions: pinnedRowKeys(rows, settings: Settings(), choices: choices),
                                    championSession: focusedRowKey(rows, settings: Settings(), choices: choices)).map(\.key)
        #expect(keys == ["t3:b", "t3:a", "wait", "run", "t3:c"])
    }

    @Test("A Terminal session has the focus if no thread does; settling a thread ends its focus, not its pin")
    func focus() {
        var choices = ThreadChoices()
        let settings = Settings(championSession: "terminal")
        #expect(focusedRowKey([:], settings: settings, choices: choices) == "terminal")
        choices.focus("a")
        choices.togglePin("a")
        // Left over because it couldn't be cleared: the Terminal session is newer
        #expect(focusedRowKey(rows([:], list(thread())), settings: settings, choices: choices) == "terminal")
        #expect(focusedRowKey(rows([:], list(thread())), settings: Settings(), choices: choices) == "t3:a")
        #expect(focusedRowKey([:], settings: Settings(), choices: choices) == nil)
        choices.update([thread()], activity: [:])
        #expect(choices.focused == "a")
        choices.update([thread(settled: true)], activity: [:])
        #expect(choices.focused == nil)
        #expect(choices.isPinned("a"))
    }

    // MARK: - Status file

    @Test("Pins, focus and names set by earlier versions move over, Terminal ones don't")
    func movesOver() {
        var choices = ThreadChoices(), file = StatusFile()
        file.sessions = ["s": session(name: "My name"), "terminal": session(thread: nil, name: "Mine")]
        file.settings.pinnedSessions = ["terminal", "s"]
        file.settings.championSession = "s"
        let changed1 = choices.sync(with: &file)
        #expect(changed1)
        #expect(file.settings.pinnedSessions == ["terminal"])
        #expect(file.settings.championSession == nil)
        #expect(file.sessions["s"]?.displayName == "My name")
        #expect(choices.isPinned("a"))
        #expect(choices.focused == "a")
        #expect(choices.threads["a"]?.name == "My name")
        #expect(choices.threads.count == 1)
        let before = choices
        let changed2 = choices.sync(with: &file)
        #expect(!changed2)
        #expect(choices == before)
        file.settings.championSession = "terminal"
        let changed3 = choices.sync(with: &file)
        #expect(!changed3)
        #expect(choices.focused == nil)
    }

    @Test("A thread's next session gets its name, and loses one that was removed")
    func nameToSession() {
        var choices = ThreadChoices(), file = StatusFile()
        choices.rename("a", to: "My name")
        file.sessions = ["s": session()]
        let changed4 = choices.sync(with: &file)
        #expect(changed4)
        #expect(file.sessions["s"]?.displayName == "My name")
        choices.rename("a", to: nil)
        let changed5 = choices.sync(with: &file)
        #expect(changed5)
        #expect(file.sessions["s"]?.displayName == nil)
        let changed6 = choices.sync(with: &file)
        #expect(!changed6)
    }

    @Test("Kept rows never enter the status file")
    func keptRowsStayOut() {
        var choices = ThreadChoices(), file = StatusFile()
        choices.togglePin("a")
        choices.rename("a", to: "My name")
        choices.focus("a")
        let changed7 = choices.sync(with: &file)
        #expect(!changed7)
        #expect(file.sessions.isEmpty)
        #expect(file.settings == Settings())
    }

    // MARK: - Dismissing

    @Test("A dismissed thread is hidden, live or not, and keeps its pin and name but not the focus")
    func dismiss() {
        var choices = ThreadChoices()
        choices.togglePin("a")
        choices.rename("a", to: "My name")
        choices.focus("a")
        choices.dismiss(thread(), needsUser: false, now: 500)
        let list = list(thread(), thread("b"))
        #expect(Set(rows([:], list, choices).keys) == ["t3:b"])
        #expect(Set(rows(["s": session("running"), "terminal": session(thread: nil)], list, choices).keys) == ["terminal", "t3:b"])
        #expect(choices.focused == nil)
        #expect(choices.isPinned("a"))
        #expect(choices.threads["a"]?.name == "My name")
    }

    @Test("A dismissed thread comes back when it needs the user, but not for a question it already had")
    func dismissedNeedsUser() {
        var choices = ThreadChoices()
        choices.dismiss(thread(status: "running"), needsUser: false, now: 500)
        choices.update(needingUser: ["b"])
        #expect(choices.isDismissed("a"))
        choices.update(needingUser: ["a"])
        #expect(!choices.isDismissed("a"))

        choices.dismiss(thread(status: "running", waiting: true), needsUser: true, now: 600)
        choices.update(needingUser: ["a"])
        #expect(choices.isDismissed("a"))
        choices.update(needingUser: [])  // answered
        #expect(choices.isDismissed("a"))
        choices.update(needingUser: ["a"])  // the next question
        #expect(!choices.isDismissed("a"))
    }

    @Test("A thread needs the user if the hook or a current answer from T3 says so")
    func needingUser() {
        let list = list(thread("a", status: "running"), thread("b", status: "running", waiting: true), thread("c"))
        let sessions = ["s1": session("waiting", thread: "a"), "s2": session("running", thread: "b"),
                        "s3": session("done", thread: "c"), "terminal": session("waiting", thread: nil)]
        #expect(threadsNeedingUser(sessions: sessions, list: list, outOfDate: []) == ["a", "b"])
        #expect(threadsNeedingUser(sessions: sessions, list: list, outOfDate: ["P"]) == ["a"])
    }

    @Test("Only a run that started after the dismissal brings it back")
    func returns() {
        var choices = ThreadChoices()
        choices.dismiss(thread(status: "running"), needsUser: false, now: 500)
        // The same run goes on and ends, and another message is queued
        for activity in [T3Activity(isActive: true, startedAt: 400), T3Activity(startedAt: 400)] {
            choices.update([thread(run: "r2")], activity: ["a": activity])
            #expect(choices.isDismissed("a"))
        }
        choices.update([thread()], activity: ["a": T3Activity(isActive: true, startedAt: 501)])
        #expect(!choices.isDismissed("a"))
        #expect(rows([:], list(thread()), choices).count == 1)
    }

    @Test("Without T3's database, a new run in its list does, unless it is only queued or the list is old")
    func returnsByList() {
        var choices = ThreadChoices()
        choices.dismiss(thread(), needsUser: false, now: 500)
        choices.update([thread()], activity: [:])
        choices.update([thread(status: "queued", run: "r2")], activity: [:])
        choices.update([thread(run: nil)], activity: [:])
        choices.update([thread(run: "r2")], activity: [:], outOfDate: ["P"])
        #expect(choices.isDismissed("a"))
        choices.update([thread(status: "running", run: "r2")], activity: [:])
        #expect(!choices.isDismissed("a"))
    }

    @Test("A database that no longer says when runs started leaves it to the list", arguments: [[:], ["a": T3Activity()]])
    func noStartTimes(activity: [String: T3Activity]) {
        var choices = ThreadChoices()
        choices.dismiss(thread(), needsUser: false, now: 500)
        choices.update([thread()], activity: activity)
        #expect(choices.isDismissed("a"))
        choices.update([thread(status: "running", run: "r2")], activity: activity)
        #expect(!choices.isDismissed("a"))
    }

    @Test("A message that was already queued brings the thread back once it runs")
    func alreadyQueued() {
        // Dismissed while only queued, and while an earlier run was going on
        for status in ["queued", "running"] {
            var choices = ThreadChoices()
            choices.dismiss(thread(status: status, run: "r2"), needsUser: false, now: 500)
            choices.update([thread(status: status, run: "r2")], activity: [:])
            choices.update([thread(status: "starting", run: "r2")], activity: [:])
            #expect(choices.isDismissed("a"))
            choices.update([thread(status: "running", run: "r2")], activity: [:])
            #expect(!choices.isDismissed("a"))
        }
    }

    // MARK: - Snoozing

    @Test("A snoozed thread is hidden until the snooze ends, unless it needs the user")
    func snooze() {
        let until = "1970-01-01T00:16:40.000Z"  // 1000
        let snoozed = list(thread(snoozed: true, until: until))
        #expect(rows([:], snoozed, now: 999).isEmpty)
        #expect(rows(["s": session()], snoozed, now: 999).isEmpty)
        #expect(rows([:], snoozed, now: 1000).count == 1)
        #expect(rows([:], list(thread(until: until)), now: 999).count == 1)
        #expect(rows([:], list(thread(snoozed: true))).isEmpty)
        #expect(rows([:], list(thread(waiting: true, snoozed: true, until: until)), now: 999).count == 1)
        #expect(rows(["s": session("waiting")], snoozed, now: 999).count == 1)
    }

    @Test("Reads T3's snooze fields, which may be missing")
    func snoozeFields() {
        let json = #"[{"threadId":"a","projectId":"P","settled":false,"snoozed":true,"snoozedUntil":"x"},{"threadId":"b","projectId":"P","snoozed":null}]"#
        guard case .threads(let threads) = parseT3Answer(exitStatus: 0, output: Data(json.utf8), errors: "") else {
            Issue.record("not read")
            return
        }
        #expect(threads.map(\.snoozed) == [true, false])
        #expect(threads.map(\.snoozedUntil) == ["x", nil])
    }

    // MARK: - File

    private func withFile(_ contents: String?, _ body: (ThreadChoicesFile, URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("choices.json")
        if let contents { try Data(contents.utf8).write(to: url) }
        try body(ThreadChoicesFile(path: url.path), folder)
    }

    @Test("Saved choices come back, in a file only the user can read")
    func saved() throws {
        try withFile(nil) { file, folder in
            #expect(file.load() == ThreadChoices())
            var choices = ThreadChoices()
            choices.togglePin("a")
            choices.rename("b", to: nil)
            choices.focus("a")
            choices.dismiss(thread("c"), needsUser: false, now: 500)
            #expect(file.save(choices))
            #expect(file.load() == choices)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["choices.json"])
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
        }
    }

    @Test("An odd field costs only itself, and the original is kept")
    func oddEntry() throws {
        let json = #"{"threads":{"a":{"isPinned":true,"later":1},"b":{"isPinned":"x","name":"Mine"},"c":5},"focused":7}"#
        try withFile(json) { file, folder in
            let choices = try #require(file.load())
            #expect(choices.isPinned("a"))
            #expect(choices.threads["b"]?.name == "Mine")
            #expect(choices.threads.count == 2)
            #expect(choices.focused == nil)
            let copies = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains(".damaged-") }
            #expect(copies.count == 1)
            #expect(try String(contentsOf: folder.appendingPathComponent(copies[0]), encoding: .utf8) == json)
        }
    }

    @Test("A damaged file is copied aside, and one that can't be opened isn't replaced")
    func damaged() throws {
        try withFile("not json") { file, folder in
            #expect(file.load() == ThreadChoices())
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(names.contains { $0.hasPrefix("choices.json.damaged-") })
        }
        try withFile("{}") { file, _ in
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            #expect(file.load() == nil)
        }
    }
}
