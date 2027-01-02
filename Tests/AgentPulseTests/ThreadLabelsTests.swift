/// Tests for the "New" and "Failed" labels. Times are made up: labels are
/// followed since 100.

import Foundation
import Testing
@testable import AgentPulseLib

struct ThreadLabelsTests {
    private func thread(_ status: String = "completed", run: String? = "r1", waiting: Bool = false,
                        settled: Bool = false, parent: String? = nil) -> T3Thread {
        T3Thread(threadId: "a", projectId: "P", title: "A", status: status, waitingForInput: waiting,
                 settled: settled, latestRunId: run, relationshipToParent: parent)
    }

    private func finished(_ status: String = "completed", run: String = "r1", at: TimeInterval = 200,
                          active: Bool = false, visited: TimeInterval? = nil, opened: TimeInterval? = nil) -> T3Activity {
        T3Activity(finished: FinishedRun(id: run, status: status, at: at), isActive: active,
                   lastVisitedAt: visited, openedAt: opened)
    }

    /// The label after each of `steps` in turn, long after all of them.
    private func label(_ steps: T3Activity..., mark: TimeInterval? = nil, then last: T3Activity? = nil) -> ThreadLabel? {
        var labels = ThreadLabels(since: 100)
        for step in steps { labels.update([thread()], activity: ["a": step], now: 500) }
        if let mark { labels.mark("a", as: .new, now: mark) }
        if let last { labels.update([thread()], activity: ["a": last], now: 500) }
        return labels.label(for: "a", now: 1000)
    }

    // MARK: - With T3's database

    @Test("Only finished and failed threads get a label", arguments: [
        ("completed", ThreadLabel.new), ("failed", .failed), ("interrupted", nil), ("cancelled", nil),
    ] as [(String, ThreadLabel?)])
    func byStatus(status: String, expected: ThreadLabel?) {
        #expect(label(finished(status)) == expected)
    }

    @Test("Only threads that finish after the update get one")
    func since() {
        #expect(label(finished(at: 100)) == nil)
        #expect(label(finished(at: 101)) == .new)
    }

    @Test("Opened means visited at or after the finish, or opened after it")
    func opened() {
        #expect(label(finished(visited: 199.999, opened: 200)) == .new)
        #expect(label(finished(visited: 200)) == nil)
        #expect(label(finished(opened: 200.001)) == nil)
        // Seen only later
        #expect(label(finished(), finished(opened: 300)) == nil)
        // T3's own "mark unread" after that doesn't bring it back
        #expect(label(finished(), finished(opened: 300), finished(visited: 199.999, opened: 150)) == nil)
    }

    @Test("A new run clears the label, and its own finish brings a new one")
    func runsAgain() {
        #expect(label(finished(), finished(active: true)) == nil)
        #expect(label(finished(), finished(active: true), finished(run: "r2", at: 300)) == .new)
        #expect(label(finished(), finished(active: true), finished("interrupted", run: "r2", at: 300)) == nil)
        // Undoing the new run makes the old one the latest again
        #expect(label(finished(), finished(active: true), finished()) == nil)
        // Missed between two reads
        #expect(label(finished("failed"), finished(run: "r2", at: 300)) == .new)
    }

    @Test("A mark lasts until the next opening or run, whatever was visited before")
    func marked() {
        let seen = finished(visited: 200, opened: 250)
        #expect(label(seen) == nil)
        #expect(label(seen, mark: 400) == .new)
        #expect(label(seen, mark: 400, then: finished(visited: 390, opened: 400)) == .new)
        #expect(label(seen, mark: 400, then: finished(visited: 450, opened: 250)) == .new)
        #expect(label(seen, mark: 400, then: finished(visited: 200, opened: 401)) == nil)
        #expect(label(seen, mark: 400, then: finished(active: true)) == nil)
        #expect(label(finished("interrupted"), mark: 400, then: finished("interrupted")) == .new)
    }

    @Test("The label waits until T3 has noted that the user was watching")
    func delay() {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: ["a": finished()], now: 201)
        #expect(labels.label(for: "a", now: 211) == nil)
        #expect(labels.label(for: "a", now: 212) == .new)
        labels.mark("a", as: .new, now: 205)
        #expect(labels.label(for: "a", now: 205) == .new)
    }

    // MARK: - Either way

    @Test("Opening from AgentPulse clears it, also if the database says less", arguments: [true, false])
    func openedHere(hasDatabase: Bool) {
        let activity = hasDatabase ? ["a": finished()] : [:]
        var labels = ThreadLabels(since: 100)
        labels.update([thread("running")], activity: [:], now: 150)
        labels.update([thread()], activity: activity, now: 300)
        #expect(labels.label(for: "a", now: 400) == .new)
        labels.open("a", now: 400)
        #expect(labels.label(for: "a", now: 400) == nil)
        labels.update([thread()], activity: activity, now: 500)
        #expect(labels.label(for: "a", now: 1000) == nil)
        // The database coming back doesn't bring the label back
        labels.update([thread()], activity: ["a": finished()], now: 500)
        #expect(labels.label(for: "a", now: 1000) == nil)
    }

    @Test("Settling clears it for good, unless the thread runs again")
    func settled() {
        for activity in [["a": finished()], [:]] {
            var labels = ThreadLabels(since: 100)
            labels.update([thread("running")], activity: [:], now: 150)
            labels.update([thread()], activity: activity, now: 300)
            #expect(labels.label(for: "a", now: 1000) == .new)
            labels.update([thread(settled: true)], activity: [:], now: 400)
            #expect(labels.label(for: "a", now: 1000) == nil)
            labels.update([thread()], activity: activity, now: 500)
            #expect(labels.label(for: "a", now: 1000) == nil)
            labels.update([thread(run: "r2")], activity: activity.isEmpty ? [:] : ["a": finished(run: "r2", at: 600)], now: 600)
            #expect(labels.label(for: "a", now: 1000) == .new)
        }
    }

    @Test("Helper threads get none and can't be marked; other threads agents start do")
    func helpers() {
        var labels = ThreadLabels(since: 100)
        labels.update([thread(parent: "subagent")], activity: ["a": finished()], now: 300)
        labels.mark("a", as: .new, now: 300)
        #expect(!labels.canMark("a"))
        #expect(labels.label(for: "a", now: 1000) == nil)
        labels.update([thread(parent: "fork")], activity: ["a": finished()], now: 300)
        #expect(labels.canMark("a"))
        #expect(labels.label(for: "a", now: 1000) == .new)
    }

    @Test("Labels survive a restart, and an unreadable entry costs only itself")
    func saved() throws {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: ["a": finished()], now: 300)
        labels.mark("a", as: .failed, now: 400)
        let loaded = try JSONDecoder().decode(ThreadLabels.self, from: JSONEncoder().encode(labels))
        #expect(loaded == labels)
        #expect(loaded.label(for: "a", now: 1000) == .failed)
        let odd = #"{"since":100,"states":{"a":{"label":"new"},"b":{"label":"something new"}},"more":1}"#
        let partly = try JSONDecoder().decode(ThreadLabels.self, from: Data(odd.utf8))
        #expect(partly.since == 100)
        #expect(partly.label(for: "a", now: 1000) == .new)
        #expect(!partly.canMark("b"))
    }

    @Test("A thread missing from the list is remembered for a day")
    func missing() {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: ["a": finished()], now: 300)
        labels.open("a", now: 400)
        labels.update([], activity: [:], now: 500)
        labels.update([thread()], activity: ["a": finished()], now: 600)
        #expect(labels.label(for: "a", now: 1000) == nil)
        labels.update([], activity: [:], now: 700)
        labels.update([], activity: [:], now: 700 + 24 * 3600 - 1)
        #expect(labels.canMark("a"))
        labels.update([], activity: [:], now: 700 + 24 * 3600)
        #expect(!labels.canMark("a"))
    }

    // MARK: - Without the database

    /// The label after T3's list has said each of these in turn.
    private func listLabel(_ steps: T3Thread..., outOfDate: Set<String> = []) -> ThreadLabel? {
        var labels = ThreadLabels(since: 100)
        for step in steps { labels.update([step], activity: [:], now: 300) }
        labels.update([steps.last!], activity: [:], outOfDate: outOfDate, now: 300)
        return labels.label(for: "a", now: 1000)
    }

    @Test("Without the database, only a finish that was followed counts")
    func listOnly() {
        #expect(listLabel(thread()) == nil)
        #expect(listLabel(thread("running"), thread()) == .new)
        #expect(listLabel(thread("running"), thread("failed")) == .failed)
        #expect(listLabel(thread("running"), thread("interrupted")) == nil)
        #expect(listLabel(thread(), thread(run: "r2")) == .new)
        #expect(listLabel(thread("running"), thread(), thread("running", run: "r2")) == nil)
        // A queued message is the latest run, but it hasn't finished
        #expect(listLabel(thread("running"), thread("queued", run: "r2")) == nil)
        #expect(listLabel(thread("running"), thread(run: nil)) == nil)
    }

    @Test("An out-of-date list changes nothing")
    func listOutOfDate() {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: [:], now: 200)
        labels.mark("a", as: .new, now: 300)
        labels.update([thread("running")], activity: [:], outOfDate: ["P"], now: 400)
        #expect(labels.label(for: "a", now: 1000) == .new)
        labels.update([thread("running")], activity: [:], now: 400)
        #expect(labels.label(for: "a", now: 1000) == nil)
    }

    @Test("Opening a thread before its next run doesn't clear that run's label")
    func openedBeforeRun() {
        // Lost after a finish was read, and after settling
        for first in [thread(), thread(settled: true)] {
            var labels = ThreadLabels(since: 100)
            labels.update([first], activity: first.settled ? [:] : ["a": finished()], now: 300)
            labels.open("a", now: 400)
            labels.update([thread("running", run: "r2")], activity: [:], now: 500)
            labels.update([thread(run: "r2")], activity: [:], now: 600)
            labels.update([thread(run: "r2")], activity: [:], now: 700)
            #expect(labels.label(for: "a", now: 1000) == .new)
            labels.open("a", now: 800)
            #expect(labels.label(for: "a", now: 1000) == nil)
        }
    }

    @Test("A thread first seen watching a pull request isn't new when that ends")
    func firstSeenWatching() {
        #expect(listLabel(thread("waiting"), thread()) == nil)
        #expect(listLabel(thread("waiting"), thread("running", run: "r2"), thread("waiting", run: "r2"), thread(run: "r2")) == .new)
    }

    @Test("A list older than the last database read, or not asked for yet, isn't trusted")
    func distrusted() {
        let askedAt: [String: TimeInterval] = ["old": 100, "soon": 101.9, "fine": 102, "broken": 200]
        #expect(projectsToDistrust(["old", "soon", "fine", "broken", "never"], problems: ["broken"],
                                   askedAt: askedAt, databaseReadAt: 100) == ["old", "soon", "broken", "never"])
    }

    @Test("One failed read of the database changes nothing", arguments: ["running", "completed"])
    func failedRead(listStatus: String) {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: ["a": finished(run: "r2", at: 200)], now: 300)
        let before = labels
        let stale = projectsToDistrust(["P"], problems: [], askedAt: ["P": 290], databaseReadAt: 300)
        labels.update([thread(listStatus)], activity: [:], outOfDate: stale, now: 301)
        #expect(labels == before)
    }

    @Test("Opening in T3 clears a label even if the list had named another run")
    func otherRunInList() {
        var labels = ThreadLabels(since: 100)
        labels.update([thread(run: "r0")], activity: ["a": finished(run: "r2", visited: 200)], now: 300)
        labels.update([thread(run: "r1")], activity: [:], now: 400)
        #expect(labels.label(for: "a", now: 1000) == .new)
        labels.update([thread(run: "r1")], activity: ["a": finished(run: "r2", visited: 200)], now: 500)
        #expect(labels.label(for: "a", now: 1000) == nil)
    }

    @Test("A finish missed while the database was away counts once it is back, and a mark stays")
    func databaseReturns() {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: [:], now: 300)
        #expect(labels.label(for: "a", now: 1000) == nil)
        var marked = labels
        labels.update([thread()], activity: ["a": finished()], now: 300)
        #expect(labels.label(for: "a", now: 1000) == .new)
        marked.mark("a", as: .new, now: 400)
        marked.update([thread()], activity: ["a": finished(visited: 200)], now: 500)
        #expect(marked.label(for: "a", now: 1000) == .new)
    }

    // MARK: - Rows

    private func row(_ status: String, updatedAt: TimeInterval = 1, thread: String? = "a") -> Session {
        var row = Session(name: "repo", status: status, updatedAt: updatedAt)
        row.t3Thread = thread
        return row
    }

    @Test("Live and kept rows show labels, but not while busy; the count is by thread")
    func rows() {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: ["a": finished()], now: 300)
        for status in ["done", "failed", "stopped", outOfDateStatus] {
            #expect(rowLabels(["s": row(status)], labels: labels, now: 1000) == ["s": .new])
        }
        for status in ["running", "waiting", "starting"] {
            #expect(rowLabels(["s": row(status)], labels: labels, now: 1000).isEmpty)
        }
        let rows = ["s": row("done"), "t3:a": row("done"), "terminal": row("done", thread: nil)]
        let shown = rowLabels(rows, labels: labels, now: 1000)
        #expect(Set(shown.keys) == ["s", "t3:a"])
        #expect(justFinishedThreads(rows, labels: labels, now: 1000) == ["a"])
    }

    @Test("Seeing a label clears it, unless it is held back or the user chose it; the next finish shows again")
    func see() {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: ["a": finished(at: 200)], now: 205)
        labels.see(["a"], now: 205)  // not shown yet
        #expect(labels.label(for: "a", now: 300) == .new)
        labels.see(["b"], now: 300)
        #expect(labels.label(for: "a", now: 300) == .new)
        labels.see(["a"], now: 300)
        #expect(labels.label(for: "a", now: 300) == nil)
        labels.update([thread()], activity: ["a": finished(at: 200)], now: 310)
        #expect(labels.label(for: "a", now: 310) == nil)

        labels.mark("a", as: .new, now: 320)
        labels.see(["a"], now: 330)
        #expect(labels.label(for: "a", now: 330) == .new)
        #expect(justFinishedThreads(["s": row("done")], labels: labels, now: 330).isEmpty)
        labels.update([thread(run: "r2")], activity: ["a": finished(run: "r2", at: 400)], now: 420)
        #expect(justFinishedThreads(["s": row("done")], labels: labels, now: 420) == ["a"])
    }

    @Test("A finished T3 row without a label sorts with the kept ones; Terminal rows stay where they were")
    func unlabeledOrder() {
        let rows = ["live": row("done", updatedAt: 5), "stopped": row("stopped", updatedAt: 3),
                    "t3:new": row("done", updatedAt: 6), "t3:old": row("done", updatedAt: 1),
                    "run": row("running"), "wait": row("waiting", updatedAt: 9),
                    "terminal": row("done", updatedAt: 2, thread: nil)]
        func keys(pinned: [String] = [], focus: String? = nil, mayGetLabel: Set<String> = []) -> [String] {
            sortedByPriority(rows.map { $0 }, pinnedSessions: pinned, championSession: focus, mayGetLabel: mayGetLabel).map(\.key)
        }
        #expect(keys() == ["terminal", "wait", "run", "t3:new", "live", "stopped", "t3:old"])
        #expect(keys(pinned: ["live"], focus: "stopped").prefix(3) == ["stopped", "live", "terminal"])
        // Just finished: still among the running ones
        #expect(keys(mayGetLabel: ["live"]) == ["terminal", "wait", "run", "live", "t3:new", "stopped", "t3:old"])
    }

    @Test("A row that just finished keeps its place until its label shows, or it turns out to be opened")
    func awaitingLabel() {
        func awaiting(_ key: String, _ labels: ThreadLabels, now: TimeInterval, status: String = "done") -> Bool {
            rowsAwaitingLabel([key: row(status, updatedAt: 200)], labels: labels, now: now) == [key]
        }
        // The hook has reported the finish, T3 not yet
        var labels = ThreadLabels(since: 100)
        #expect(awaiting("s", labels, now: 200))
        #expect(awaiting("s", labels, now: 211.9))
        #expect(!awaiting("s", labels, now: 212))
        #expect(!awaiting("s", labels, now: 200, status: "running"))
        // A kept row's time moves for other reasons too, so it doesn't count
        #expect(!awaiting("t3:a", labels, now: 200))
        // T3 says it finished a little later than the hook did
        labels.update([thread()], activity: ["a": finished(at: 205)], now: 206)
        for key in ["s", "t3:a"] {
            #expect(awaiting(key, labels, now: 216.9))
            #expect(!awaiting(key, labels, now: 217))
        }
        #expect(labels.label(for: "a", now: 217) == .new)
        labels.update([thread()], activity: ["a": finished(at: 205, visited: 205)], now: 214)
        #expect(!awaiting("t3:a", labels, now: 214))
    }

    @Test("A terminal session never waits for a label")
    func terminalDoesNotWait() {
        #expect(rowsAwaitingLabel(["s": row("done", updatedAt: 200, thread: nil)], labels: ThreadLabels(since: 100), now: 200).isEmpty)
    }

    @Test("Labeled rows sort below waiting, above running; focused and pinned stay first")
    func order() {
        let rows = ["focus": row("running"), "pin": row("running"), "wait": row("waiting", updatedAt: 9),
                    "live": row("done", updatedAt: 2), "t3:kept": row("failed", updatedAt: 3),
                    "run": row("running"), "t3:old": row("done")]
        let keys = sortedByPriority(rows.map { $0 }, pinnedSessions: ["pin"], championSession: "focus",
                                    labels: ["live": .new, "t3:kept": .failed]).map(\.key)
        #expect(keys == ["focus", "pin", "wait", "live", "t3:kept", "run", "t3:old"])
        let pinned = sortedByPriority(rows.map { $0 }, pinnedSessions: ["t3:kept"], labels: ["t3:kept": .failed]).map(\.key)
        #expect(pinned.first == "t3:kept")
    }
}
