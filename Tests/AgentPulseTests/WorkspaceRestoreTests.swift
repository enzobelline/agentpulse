/// Tests for restoring a workspace: no session is opened twice, and no window
/// ends up where the user can't reach it.

import CoreGraphics
import Foundation
import Testing
@testable import AgentPulseLib

struct WorkspaceRestoreTests {

    private let left = CGRect(x: 0, y: 33, width: 700, height: 800)
    private let right = CGRect(x: 700, y: 33, width: 700, height: 800)
    private let screen = CGRect(x: 0, y: 33, width: 1512, height: 880)

    private func window(_ tty: String, _ id: CGWindowID?) -> TerminalWindowRecord {
        TerminalWindowRecord(tty: tty, windowId: id, frame: CGRect(x: 5, y: 50, width: 300, height: 200))
    }

    @Test("Ended sessions are resumed once; running ones only move")
    func plan() {
        let plan = planWorkspaceRestore(
            sessions: [("ended", left), ("open", right), ("ended", left), ("noFrame", nil)],
            running: ["open": "/dev/ttys001"],
            windows: [window("/dev/ttys001", 7)])
        #expect(plan.reopen == ["ended", "noFrame"])
        #expect(plan.placements == [WindowPlacement(windowId: 7, frame: right)])
    }

    @Test("A running session is never reopened, even if its window can't be placed")
    func runningElsewhere() {
        let plan = planWorkspaceRestore(
            sessions: [("noTTY", left), ("otherApp", left), ("oldSave", nil), ("noId", left)],
            running: ["noTTY": nil, "otherApp": "/dev/ttys002", "oldSave": "/dev/ttys003", "noId": "/dev/ttys004"],
            windows: [window("/dev/ttys003", 8), window("/dev/ttys004", nil)])
        #expect(plan == WorkspaceRestorePlan())
    }

    @Test("A session resumed moments ago isn't resumed again")
    func justOpened() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var recent = RecentlyOpened()
        recent.add("new", at: start)
        func reopened(after seconds: TimeInterval) -> [String] {
            planWorkspaceRestore(
                sessions: [("new", left), ("ended", right)], running: [:], windows: [],
                justOpened: recent.ids(at: start.addingTimeInterval(seconds))).reopen
        }
        #expect(reopened(after: 0) == ["ended"])
        #expect(reopened(after: 29) == ["ended"])
        #expect(reopened(after: 30) == ["new", "ended"])
        // The clock was set back: don't block the session until it catches up.
        #expect(reopened(after: -3600) == ["new", "ended"])
    }

    @Test("A session opened moments ago still moves once Claude lists it")
    func justOpenedAndListed() {
        let plan = planWorkspaceRestore(
            sessions: [("new", left)], running: ["new": "/dev/ttys001"],
            windows: [window("/dev/ttys001", 7)], justOpened: ["new"])
        #expect(plan.reopen.isEmpty)
        #expect(plan.placements == [WindowPlacement(windowId: 7, frame: left)])
    }

    @Test("A session that ran in another app is left alone; one that isn't certain is resumed")
    func ranWithoutTerminal() {
        let plan = planWorkspaceRestore(
            sessions: [("t3", nil), ("unknown", nil), ("ended", left), ("t3", nil)],
            running: [:], windows: [], withoutTerminal: ["t3"])
        #expect(plan.reopen == ["unknown", "ended"])
        #expect(plan.leftAlone == ["t3"])
        #expect(!plan.onlyLeavesAlone)
    }

    @Test("Says so only when leaving sessions alone is all there was to do")
    func onlyLeavesAlone() {
        func plan(running: [String: String?]) -> WorkspaceRestorePlan {
            planWorkspaceRestore(
                sessions: [("t3", nil), ("open", left)], running: running,
                windows: [window("/dev/ttys001", 7)], withoutTerminal: ["t3"])
        }
        #expect(!plan(running: ["open": "/dev/ttys001"]).onlyLeavesAlone)
        #expect(!plan(running: ["t3": nil]).onlyLeavesAlone)
        #expect(!WorkspaceRestorePlan().onlyLeavesAlone)
        #expect(planWorkspaceRestore(
            sessions: [("t3", nil)], running: [:], windows: [], withoutTerminal: ["t3"]).onlyLeavesAlone)
    }

    @Test("A window that couldn't be reached matters only if it's out of place")
    func inPlace() {
        let there = TerminalWindowRecord(tty: "/dev/ttys001", windowId: 7, frame: left.offsetBy(dx: 1, dy: 0))
        let moved = TerminalWindowRecord(tty: "/dev/ttys002", windowId: 8, frame: left)
        let placements = [7, 8, 9].map { WindowPlacement(windowId: $0, frame: $0 == 8 ? right : left) }
        #expect(outOfPlace(placements, windows: [there, moved]).map(\.windowId) == [8, 9])
    }

    @Test("A missing position says whether the session was outside Terminal")
    func positionNote() {
        #expect(missingPositionNote(hasPosition: true, positionsRecorded: true) == nil)
        #expect(missingPositionNote(hasPosition: true, positionsRecorded: false) == nil)
        #expect(missingPositionNote(hasPosition: false, positionsRecorded: true) == "not in Terminal")
        #expect(missingPositionNote(hasPosition: false, positionsRecorded: false) == "position not saved")
    }

    @Test("Tabs sharing a window move it once")
    func sharedWindow() {
        let plan = planWorkspaceRestore(
            sessions: [("a", left), ("b", right)],
            running: ["a": "/dev/ttys001", "b": "/dev/ttys002"],
            windows: [window("/dev/ttys001", 7), window("/dev/ttys002", 7)])
        #expect(plan.placements == [WindowPlacement(windowId: 7, frame: left)])
    }

    @Test("An ID that isn't one is never run")
    func hostileId() {
        let plan = planWorkspaceRestore(sessions: [("x; echo HACKED", left), ("", left)], running: [:], windows: [])
        #expect(plan.reopen.isEmpty)
    }

    @Test("A frame the user can reach is used exactly")
    func reachable() {
        let second = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        for frame in [left, right, screen, CGRect(x: 1300, y: 700, width: 700, height: 800),
                      CGRect(x: -1500, y: -100, width: 800, height: 600)] {
            #expect(reachableFrame(frame, on: [screen, second]) == frame)
        }
    }

    @Test("A window from an unplugged display moves onto one that is left")
    func unplugged() {
        #expect(reachableFrame(CGRect(x: 2000, y: 100, width: 700, height: 500), on: [screen])
            == CGRect(x: 812, y: 100, width: 700, height: 500))
        #expect(reachableFrame(CGRect(x: -3000, y: -900, width: 2500, height: 1400), on: [screen]) == screen)
        // Title bar above the screen, though the rest of the window shows.
        #expect(reachableFrame(CGRect(x: 100, y: -300, width: 700, height: 500), on: [screen])
            == CGRect(x: 100, y: 33, width: 700, height: 500))
        #expect(reachableFrame(left, on: []) == left)
    }

    @Test("Process IDs are read from `claude agents --json`")
    func agentPids() {
        let json = #"[{"sessionId":"a","pid":12,"status":"busy"},{"sessionId":"b"},{"pid":3}]"#
        #expect(parseClaudeAgentPids(Data(json.utf8)) == ["a": 12])
        #expect(parseClaudeAgentPids(Data("error".utf8)) == nil)
    }

    @Test("A process without a terminal has none")
    func noTerminal() {
        #expect(terminalOfProcess(1) == nil)
        #expect(terminalOfProcess(0) == nil)
        #expect(terminalOfProcess(99_999_999) == nil)
    }
}
