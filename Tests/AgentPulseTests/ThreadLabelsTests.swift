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

    @Test("Labels survive a restart, and a thread that is gone is forgotten")
    func saved() throws {
        var labels = ThreadLabels(since: 100)
        labels.update([thread()], activity: ["a": finished()], now: 300)
        labels.mark("a", as: .failed, now: 400)
        let loaded = try JSONDecoder().decode(ThreadLabels.self, from: JSONEncoder().encode(labels))
        #expect(loaded == labels)
        #expect(loaded.label(for: "a", now: 1000) == .failed)
        labels.update([], activity: [:], now: 500)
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
        #expect(newCountText(rows, labels: shown) == "1 new")
        #expect(newCountText(rows, labels: [:]) == nil)
        #expect(newCountText(["x": row("failed", thread: "x"), "y": row("done", thread: "y")],
                             labels: ["x": .failed, "y": .new]) == "2 new")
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
