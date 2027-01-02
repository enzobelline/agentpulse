/// Checks what the T3 rows work set out to do, in the app itself: its session
/// store, its files and the real hook script, with a stand-in for T3.

import Foundation
import SwiftUI
import Testing
@testable import AgentPulse
@testable import AgentPulseLib

@MainActor
@Suite(.serialized)
struct T3RowsTests {
    private func withWorld(_ body: (World) async throws -> Void) async throws {
        let world = try World()
        do { try await body(world) } catch { Issue.record(error) }
        try await world.close()
    }

    private func finished(_ title: String, _ status: String = "completed", ago: TimeInterval = 30) -> World.Thread {
        let now = Date().timeIntervalSince1970
        return .init(title: title, status: status, startedAt: now - ago - 10, finishedAt: now - ago)
    }

    // MARK: - Rows that tell the truth

    @Test("Live and kept rows show T3's title and its true status")
    func titlesAndStatuses() async throws {
        try await withWorld { world in
            let statuses = ["failed": "failed", "cancelled": "stopped", "interrupted": "stopped", "queued": "starting",
                            "preparing": "starting", "starting": "starting", "running": "running",
                            "completed": "done", "waiting": "done"]
            for status in statuses.keys { try world.setThread(status, finished("Title of \(status)", status)) }
            try world.changeThread("running") { $0.finishedAt = nil }
            try world.setThread("asking", .init(title: "Asking", status: "running", startedAt: world.start, waitingForInput: true))
            try world.setThread("live", finished("Live title", "failed"))
            try world.startClaude("s", thread: "live")
            try await world.wait("rows appear") { world.row("failed") != nil && world.row("live")?.status == "failed" }
            for (status, expected) in statuses {
                #expect(world.row(status)?.status == expected, "\(status)")
                #expect(world.row(status)?.summary == "Title of \(status)")
            }
            #expect(world.row("asking")?.status == "waiting")
            #expect(world.row("live")?.summary == "Live title")
            #expect(world.key("live") == "s")
            // Only for show: the file keeps the hook's own status
            #expect(try world.sessionKeysInStatusFile() == ["s"])
            #expect(world.store.sessions["s"]?.status == "done")
        }
    }

    // MARK: - "New" and "Failed"

    @Test("A finish gets a label and a count until the thread is opened in T3")
    func labels() async throws {
        try await withWorld { world in
            try world.setThread("fine", finished("Fine"))
            try world.setThread("broken", finished("Broken", "failed"))
            try world.setThread("stopped", finished("Stopped", "interrupted"))
            var watched = finished("Watched")
            watched.visitedAt = watched.finishedAt
            try world.setThread("watched", watched)
            var helper = finished("Helper")
            helper.relationship = "subagent"
            try world.setThread("helper", helper)
            try world.setThread("old", finished("Old", ago: 7200))
            try world.setThread("busy", .init(title: "Busy", status: "running", startedAt: world.start))
            try world.setThread("asking", .init(title: "Asking", status: "running", startedAt: world.start, waitingForInput: true))
            try world.startClaude("s", thread: "fine")
            try await world.wait("labels") { world.label("fine") == .new && world.label("broken") == .failed }
            for thread in ["stopped", "watched", "helper", "old", "busy", "asking"] { #expect(world.label(thread) == nil, "\(thread)") }
            #expect(world.justFinished == 2)
            let order = world.order
            #expect(order.first == "asking")
            #expect(Set(order[1...2]) == ["fine", "broken"])
            #expect(order[3] == "busy")

            world.restartApp()
            try await world.wait("labels after a restart") { world.justFinished == 2 }

            try world.changeThread("fine") { $0.openedAt = Date().timeIntervalSince1970 }
            try await world.wait("opened in T3") { world.label("fine") == nil }
            #expect(world.justFinished == 1)
            world.store.t3Threads.markOpened("broken")
            #expect(world.justFinished == 0)

            // "Mark as New" lasts until the thread is next opened
            world.store.t3Threads.markAsNew("fine", failed: false)
            try await world.waitForNews()
            #expect(world.label("fine") == .new)
            // Looking at the list doesn't clear it, so it isn't in the badge
            #expect(world.justFinished == 0)
            world.store.t3Threads.markSeen(world.store.rows)
            #expect(world.label("fine") == .new)
            try world.changeThread("fine") { $0.openedAt = Date().timeIntervalSince1970 + 1 }
            try await world.wait("opened again") { world.label("fine") == nil }

            // Choosing it again clears the label, and it stays cleared
            let actions = SessionActions(store: world.store)
            let row = try #require(world.row("fine"))
            actions.markAsNew(row)
            #expect(world.label("fine") == .new)
            actions.clearLabel(row)
            try await world.pass(seconds: 3.5)
            #expect(world.label("fine") == nil)
            actions.markAsNew(row)
            #expect(world.label("fine") == .new)

            // So do a new run and settling
            world.store.t3Threads.markAsNew("fine", failed: false)
            world.store.t3Threads.markAsNew("broken", failed: true)
            try world.changeThread("fine") {
                $0.run = 2; $0.status = "running"; $0.startedAt = Date().timeIntervalSince1970; $0.finishedAt = nil
            }
            try world.changeThread("broken") { $0.settled = true }
            world.store.t3Threads.checkNow(sessions: world.store.sessions)
            try await world.wait("new run and settling") { world.label("fine") == nil && world.row("broken") == nil }
        }
    }

    @Test("Looking at the list clears what had finished by then, and only that")
    func seen() async throws {
        try await withWorld { world in
            try world.setThread("a", finished("A"))
            try world.setThread("b", finished("B", "failed"))
            try world.setThread("busy", .init(title: "Busy", status: "running", startedAt: world.start))
            try world.startClaude("s", thread: "a")
            try await world.wait("badge") { world.justFinished == 2 }
            #expect(world.label("a") == .new)
            world.store.t3Threads.markSeen(world.store.rows)
            #expect(world.justFinished == 0)
            #expect(world.label("a") == nil)
            #expect(world.label("b") == nil)
            #expect(world.row("b")?.status == "failed")
            world.restartApp()
            try await world.waitForNews()
            #expect(world.justFinished == 0)

            // Finished, but its label is still held back: it wasn't in the list
            try world.changeThread("busy") { $0.status = "completed"; $0.finishedAt = Date().timeIntervalSince1970 }
            try await world.waitForNews()
            world.store.t3Threads.markSeen(world.store.rows)
            try await world.wait("the new finish") { world.justFinished == 1 }
            #expect(world.label("busy") == .new)
        }
    }

    @Test("Without T3's database, rows stay and opening from AgentPulse clears a label")
    func withoutDatabase() async throws {
        try await withWorld { world in
            try world.setThread("a", finished("A"))
            try world.startClaude("s", thread: "a")
            try await world.wait("label") { world.label("a") == .new }
            for file in ["", "-wal", "-shm"] { try FileManager.default.removeItem(atPath: Constants.t3DatabaseFile + file) }
            try await world.pass(seconds: 3.5)
            #expect(world.label("a") == .new)
            world.store.t3Threads.markOpened("a")
            try await world.pass(seconds: 3.5)
            #expect(world.label("a") == nil)
            #expect(world.row("a") != nil)
            #expect(!FileManager.default.fileExists(atPath: Constants.t3DatabaseFile))
        }
    }

    // MARK: - Things that stick

    @Test("Choices from before the update carry over, and survive Claude stopping and the app restarting")
    func choicesStick() async throws {
        try await withWorld { world in
            try world.setThread("a", finished("A"))
            try world.setThread("b", finished("B"))
            try world.startClaude("s", thread: "a", settings: ["pinned_sessions": ["s"], "champion_session": "s"])
            try await world.wait("rows") { world.row("a") != nil && world.row("b") != nil }
            #expect(world.isPinned("a"))
            #expect(world.store.focusedKey(in: world.store.rows) == "s")
            world.store.renameSession("s", thread: "a", displayName: "My name")

            try world.stopClaude("s")
            try await world.wait("kept row") { world.key("a") == "t3:a" }
            #expect(world.isPinned("a"))
            #expect(world.row("a")?.displayName == "My name")
            #expect(world.store.focusedKey(in: world.store.rows) == "t3:a")

            world.restartApp()
            try await world.wait("rows after a restart") { world.row("a") != nil }
            try world.startClaude("s2", thread: "a")
            try await world.wait("new session") { world.key("a") == "s2" }
            #expect(world.isPinned("a"))
            #expect(world.row("a")?.displayName == "My name")
            #expect(world.store.sessions["s2"]?.displayName == "My name")
            #expect(world.store.focusedKey(in: world.store.rows) == "s2")

            let permissions = try FileManager.default
                .attributesOfItem(atPath: Constants.claudeDir + "/agentpulse-t3-choices.json")[.posixPermissions] as? Int
            #expect(permissions == 0o600)
        }
    }

    @Test("A thread whose Claude has stopped can be pinned, focused, renamed and un-named")
    func keptRowChoices() async throws {
        try await withWorld { world in
            for id in ["a", "b", "c"] { try world.setThread(id, finished(id.uppercased(), ago: 7200)) }
            try world.startClaude("s", thread: "a")
            try world.startClaude("terminal")
            try await world.wait("rows") { world.row("c") != nil }
            world.store.togglePin("t3:b", thread: "b")
            #expect(world.order.first == "b")
            world.store.setChampion("t3:c", thread: "c")
            #expect(world.order.prefix(2) == ["c", "b"])
            world.store.setChampion("terminal", thread: nil)
            #expect(world.order.prefix(2) == ["terminal", "b"])
            world.store.setChampion("t3:c", thread: "c")
            #expect(world.store.focusedKey(in: world.store.rows) == "t3:c")
            #expect(world.store.settings.championSession == nil)
            world.store.renameSession("t3:b", thread: "b", displayName: "Named")
            #expect(world.row("b")?.displayName == "Named")
            world.store.renameSession("t3:b", thread: "b", displayName: nil)
            #expect(world.row("b")?.displayName == nil)
            world.store.togglePin("t3:b", thread: "b")
            #expect(!world.isPinned("b"))
            try await world.pass(seconds: 1)
            #expect(try world.sessionKeysInStatusFile() == ["s", "terminal"])
        }
    }

    @Test("Dismissing hides a thread until its next run and changes nothing in T3", arguments: [true, false])
    func dismiss(claudeIsOpen: Bool) async throws {
        try await withWorld { world in
            try world.setThread("a", finished("A"))
            try world.setThread("b", finished("B"))
            try world.startClaude("s", thread: "a")
            try await world.wait("rows") { world.row("a") != nil && world.row("b") != nil }
            let thread = claudeIsOpen ? "a" : "b"
            let before = world.databaseContents()
            world.store.togglePin(try #require(world.key(thread)), thread: thread)
            world.store.dismiss(try #require(world.key(thread)), thread: thread)
            #expect(world.row(thread) == nil)
            try await world.waitForNews()
            #expect(world.row(thread) == nil)
            world.restartApp()
            try await world.waitForNews()
            #expect(world.row(thread) == nil)
            #expect(world.databaseContents() == before)
            #expect(!world.callsToT3.isEmpty)
            #expect(world.callsToT3.allSatisfy { $0.hasPrefix("thread list --project ") && $0.hasSuffix(" --json") })

            try world.changeThread(thread) {
                $0.run = 2; $0.status = "running"; $0.startedAt = Date().timeIntervalSince1970; $0.finishedAt = nil
            }
            try await world.wait("it returns") { world.row(thread) != nil }
            #expect(world.isPinned(thread))
        }
    }

    @Test("A snoozed thread is hidden until its snooze ends, unless it needs the user")
    func snoozed() async throws {
        try await withWorld { world in
            let now = Date().timeIntervalSince1970
            for (id, end) in [("soon", now + 8), ("later", now + 3600), ("asking", now + 3600)] {
                var thread = finished(id)
                thread.snoozedUntil = end
                thread.waitingForInput = id == "asking"
                try world.setThread(id, thread)
            }
            try world.setThread("awake", finished("awake"))
            try world.startClaude("s", thread: "awake")
            try await world.wait("rows") { world.row("asking") != nil }
            #expect(world.row("soon") == nil)
            #expect(world.row("later") == nil)
            try await world.wait("the snooze ends") { world.row("soon") != nil }
            #expect(Date().timeIntervalSince1970 >= now + 8)
            #expect(world.row("later") == nil)
        }
    }

    @Test("Only Terminal rows offer a new session and a worktree")
    func menu() async throws {
        try await withWorld { world in
            @MainActor func menu(_ key: String, _ session: Session) -> String {
                var text = ""
                dump(SessionRowView(key: key, session: session, actions: SessionActions(store: world.store)).sessionMenu, to: &text)
                return text
            }
            var session = Session(name: "sample", status: "done", updatedAt: 0)
            let terminalOnly = ["Open New Session", "Create New Worktree", "Snap Window"]
            for item in terminalOnly + ["Pin", "Rename", "Dismiss"] { #expect(menu("s", session).contains("\"\(item)\""), "\(item)") }
            session.t3Thread = "a"
            for key in ["s", "t3:a"] {
                for item in terminalOnly { #expect(!menu(key, session).contains("\"\(item)\""), "\(item)") }
                for item in ["Focus Session", "Pin", "Rename", "Dismiss"] { #expect(menu(key, session).contains("\"\(item)\""), "\(item)") }
            }
        }
    }

    // MARK: - Alerts

    @Test("Alerts use T3's title, and stop while a thread is hidden unless a snoozed one needs the user")
    func alerts() async throws {
        try await withWorld { world in
            /// A prompt, then how the turn goes on, as the hook reports it.
            @MainActor func turn(_ thread: String, _ event: String = "Stop", _ status: String = "done") async throws {
                let session = "s-\(thread)"
                try world.hook("UserPromptSubmit", "running", session: session, thread: thread, ["prompt": "Refactor the parser"])
                try await world.wait("running") { world.store.sessions[session]?.status == "running" }
                world.forgetAlerts()
                try world.hook(event, status, session: session, thread: thread, ["tool_name": "Bash", "tool_input": [:]])
                try await world.wait("the turn goes on") { world.store.sessions[session]?.status == status }
            }
            for thread in ["a", "b"] {
                try world.setThread(thread, finished("Title \(thread)"))
                try world.startClaude("s-\(thread)", thread: thread)
            }
            try await world.wait("T3's titles") { ["a", "b"].allSatisfy { world.row($0)?.summary == "Title \($0)" } }
            try await turn("a")
            #expect(world.alerts == ["Claude Done: sample | Title a"])

            world.store.dismiss("s-a", thread: "a")
            try await turn("a")
            try await world.waitForNews()
            #expect(world.alerts == [])
            try await turn("b")
            #expect(world.alerts == ["Claude Done: sample | Title b"])
            try world.changeThread("a") {
                $0.run = 2; $0.status = "running"; $0.startedAt = Date().timeIntervalSince1970; $0.finishedAt = nil
            }
            try await world.wait("the next run brings it back") { world.row("a") != nil }
            try await turn("a")
            #expect(world.alerts == ["Claude Done: sample | Title a"])

            // Claude asks something before T3 has reported the new run
            world.store.dismiss("s-a", thread: "a")
            try await world.waitForNews()
            try await turn("a", "PermissionRequest", "waiting")
            #expect(world.alerts == [])
            try world.changeThread("a") { $0.run = 3; $0.startedAt = Date().timeIntervalSince1970 }
            try await world.wait("the alert that was held") { !world.alerts.isEmpty }
            try await world.pass(seconds: 0.5)
            #expect(world.alerts == ["Claude Waiting: sample | Title a"])

            try world.changeThread("b") { $0.snoozedUntil = Date().timeIntervalSince1970 + 3600 }
            world.store.t3Threads.checkNow(sessions: world.store.sessions)
            try await world.wait("snoozed") { world.row("b") == nil }
            try await turn("b")
            #expect(world.alerts == [])
            try await turn("b", "PermissionRequest", "waiting")
            #expect(world.alerts == ["Claude Waiting: sample | Title b"])
            #expect(world.row("b")?.status == "waiting")
        }
    }

    @Test("A turn ended by an API error shows as failed and alerts, in Terminal and in T3")
    func apiError() async throws {
        try await withWorld { world in
            try world.setThread("a", finished("Title a"))
            try world.startClaude("s", thread: "a")
            try world.startClaude("terminal")
            try await world.wait("T3's title") { world.row("a")?.summary == "Title a" }
            for (session, thread, body) in [("s", "a", "Title a"), ("terminal", nil, "Refactor the parser")] as [(String, String?, String)] {
                try world.hook("UserPromptSubmit", "running", session: session, thread: thread, ["prompt": "Refactor the parser"])
                try await world.wait("running") { world.store.sessions[session]?.status == "running" }
                world.forgetAlerts()
                // As sent by Claude Code 2.1.358
                try world.hook("StopFailure", "failed", session: session, thread: thread,
                               ["error": "rate_limit", "last_assistant_message": "API Error: Rate limit reached"])
                try await world.wait("failed") { world.store.rows[session]?.status == "failed" }
                #expect(world.alerts == ["Claude Failed: sample | \(body)"])
            }
            try await world.pass(seconds: 3)
            #expect(world.store.rows["s"]?.status == "failed")
            let clearable = clearableRows(world.store.rows, sessions: world.store.sessions)
            #expect(Set(clearable) == ["s", "terminal"])
            // A background agent goes on, also after the app has rewritten the file
            world.store.saveSettings()
            try world.hook("PreToolUse", "running", session: "terminal", ["tool_name": "Bash", "agent_id": "helper"])
            try await world.pass(seconds: 0.5)
            #expect(world.store.rows["terminal"]?.status == "failed")
            try world.hook("UserPromptSubmit", "running", session: "terminal", ["prompt": "Once more please"])
            try await world.wait("running again") { world.store.rows["terminal"]?.status == "running" }
        }
    }

    // MARK: - Rules

    @Test("With T3 closed, rows stay without a status and nothing is written for them")
    func t3Closed() async throws {
        try await withWorld { world in
            try world.setThread("a", finished("A"))
            try world.setThread("b", finished("B"))
            try world.startClaude("s", thread: "a")
            try await world.wait("rows") { world.row("b") != nil }
            world.setT3(closed: true)
            world.store.t3Threads.checkNow(sessions: world.store.sessions)
            try await world.wait("the row is marked out of date") { world.row("b")?.status == outOfDateStatus }
            #expect(world.store.t3Threads.problem(forThread: "b") == "T3 not running")
            #expect(try world.sessionKeysInStatusFile() == ["s"])
        }
    }
}
