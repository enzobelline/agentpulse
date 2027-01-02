/// Tests for the pure window-layout logic behind the snap/tile features:
/// snap-position geometry, Terminal window-list parsing, tile planning
/// (dedup + deterministic ordering), grid math, and TTY ordering.

import CoreGraphics
import Foundation
import Testing
@testable import AgentPulseLib

struct WindowLayoutTests {

    // MARK: - Helpers

    private let visible = CGRect(x: 0, y: 25, width: 1000, height: 775)

    private func record(_ tty: String, id: CGWindowID?, x: CGFloat = 0, y: CGFloat = 0) -> TerminalWindowRecord {
        TerminalWindowRecord(tty: tty, windowId: id, frame: CGRect(x: x, y: y, width: 800, height: 600))
    }

    private func session(tty: String?) -> Session {
        Session(name: "test", status: "running", updatedAt: 1000, startedAt: 1000, tty: tty)
    }

    // MARK: - SnapPosition geometry

    @Test("Halves split the visible frame exactly")
    func halves() {
        let window = CGRect(x: 10, y: 10, width: 400, height: 300)
        #expect(SnapPosition.leftHalf.rect(in: visible, windowFrame: window)
            == CGRect(x: 0, y: 25, width: 500, height: 775))
        #expect(SnapPosition.rightHalf.rect(in: visible, windowFrame: window)
            == CGRect(x: 500, y: 25, width: 500, height: 775))
        #expect(SnapPosition.topHalf.rect(in: visible, windowFrame: window)
            == CGRect(x: 0, y: 25, width: 1000, height: 387.5))
        #expect(SnapPosition.bottomHalf.rect(in: visible, windowFrame: window)
            == CGRect(x: 0, y: 412.5, width: 1000, height: 387.5))
    }

    @Test("Maximize fills the visible frame")
    func maximize() {
        #expect(SnapPosition.maximize.rect(in: visible, windowFrame: .null) == visible)
    }

    @Test("Center keeps the window size and centers it")
    func centerKeepsSize() {
        let window = CGRect(x: 10, y: 10, width: 400, height: 300)
        let rect = SnapPosition.center.rect(in: visible, windowFrame: window)
        #expect(rect.size == window.size)
        #expect(rect.midX == visible.midX)
        #expect(rect.midY == visible.midY)
    }

    @Test("Center of a null frame falls back to half the visible size")
    func centerNullFrame() {
        let rect = SnapPosition.center.rect(in: visible, windowFrame: .null)
        #expect(rect.size == CGSize(width: 500, height: 387.5))
        #expect(rect.midX == visible.midX)
    }

    // MARK: - parseTerminalWindowList

    @Test("Parses tty, window id, and bounds")
    func parseValidLine() {
        let records = parseTerminalWindowList("/dev/ttys003|4021|10|25|810|625\n")
        #expect(records == [
            TerminalWindowRecord(tty: "/dev/ttys003", windowId: 4021, frame: CGRect(x: 10, y: 25, width: 800, height: 600)),
        ])
    }

    @Test("Drops malformed lines, keeps valid ones")
    func parseMalformed() {
        let output = """
        garbage
        /dev/ttys003|4021|10|25|810
        /dev/ttys004|7|0|0|100|100
        """
        let records = parseTerminalWindowList(output)
        #expect(records.count == 1)
        #expect(records[0].tty == "/dev/ttys004")
    }

    @Test("Non-numeric window id parses as nil (frame fallback)")
    func parseNonNumericId() {
        let records = parseTerminalWindowList("/dev/ttys003|missing value|10|25|810|625\n")
        #expect(records.count == 1)
        #expect(records[0].windowId == nil)
    }

    @Test("Empty output parses to no records")
    func parseEmpty() {
        #expect(parseTerminalWindowList("").isEmpty)
    }

    // MARK: - planTileWindows

    @Test("Windows are ordered by session priority, not report order")
    func planOrdering() {
        let records = [record("/dev/ttys002", id: 2), record("/dev/ttys001", id: 1)]
        let plan = planTileWindows(records: records, orderedTtys: ["/dev/ttys001", "/dev/ttys002"])
        #expect(plan.map(\.windowId) == [1, 2])
    }

    @Test("A window hosting several sessions ranks by its best session")
    func planBestTabWins() {
        // Window 9 is reported first under a low-priority tab's tty, then
        // under the top-priority tty; it must rank first, once.
        let records = [
            record("/dev/ttys005", id: 9),
            record("/dev/ttys001", id: 7),
            record("/dev/ttys002", id: 9),
        ]
        let plan = planTileWindows(records: records, orderedTtys: ["/dev/ttys002", "/dev/ttys001", "/dev/ttys005"])
        #expect(plan.map(\.windowId) == [9, 7])
    }

    @Test("Windows without ids dedupe by frame")
    func planFrameDedupe() {
        let records = [
            record("/dev/ttys001", id: nil, x: 0),
            record("/dev/ttys002", id: nil, x: 0),
            record("/dev/ttys003", id: nil, x: 500),
        ]
        let plan = planTileWindows(records: records, orderedTtys: ["/dev/ttys001", "/dev/ttys002", "/dev/ttys003"])
        #expect(plan.count == 2)
    }

    @Test("Unknown ttys rank last")
    func planUnknownTty() {
        let records = [record("/dev/ttys099", id: 5), record("/dev/ttys001", id: 1)]
        let plan = planTileWindows(records: records, orderedTtys: ["/dev/ttys001"])
        #expect(plan.map(\.windowId) == [1, 5])
    }

    // MARK: - tileTargets

    private func plan(_ ids: ClosedRange<CGWindowID>) -> [TerminalWindowRecord] {
        ids.map { record("/dev/ttys00\($0)", id: $0) }
    }

    @Test("Unreachable windows don't use up tile slots")
    func targetsBackfill() {
        // 1-4 rank highest but are on another Space.
        let targets = tileTargets(plan: plan(1...6), limit: 4) { $0.windowId! > 4 ? $0.windowId : nil }
        #expect(targets.windows == [5, 6])
        #expect(targets.skipped == 4)
        #expect(targets.droppedByCap == 0)
    }

    @Test("The highest-ranked reachable windows fill the grid; the rest are beyond the cap")
    func targetsCap() {
        let targets = tileTargets(plan: plan(1...7), limit: 4) { $0.windowId == 2 ? nil : $0.windowId }
        #expect(targets.windows == [1, 3, 4, 5])
        #expect(targets.skipped == 1)
        #expect(targets.droppedByCap == 2)
    }

    @Test("Sessions sharing a window use one slot")
    func targetsSharedWindow() {
        let records = (1...4).map { record("/dev/ttys00\($0)", id: 9) }
            + [record("/dev/ttys005", id: 5), record("/dev/ttys006", id: 6)]
        let plan = planTileWindows(records: records, orderedTtys: records.map(\.tty))
        let targets = tileTargets(plan: plan, limit: 4) { $0.windowId }
        #expect(targets.windows == [9, 5, 6])
        #expect(targets.droppedByCap == 0)
    }

    @Test("Two plan entries resolving to the same window use one slot")
    func targetsSameElement() {
        let targets = tileTargets(plan: plan(1...3), limit: 4) { _ in 1 }
        #expect(targets.windows == [1])
        #expect(targets.skipped == 0)
        #expect(targets.droppedByCap == 0)
    }

    // MARK: - gridCells

    @Test("A lone window has no grid, so tiling leaves it where it is")
    func gridOne() {
        #expect(gridCells(count: 1, in: visible).isEmpty)
    }

    @Test("Two windows split into side-by-side halves")
    func gridTwo() {
        let cells = gridCells(count: 2, in: visible)
        #expect(cells == [
            CGRect(x: 0, y: 25, width: 500, height: 775),
            CGRect(x: 500, y: 25, width: 500, height: 775),
        ])
    }

    @Test("Five windows form a 3x2 grid, filled row-major")
    func gridFive() {
        let cells = gridCells(count: 5, in: visible)
        #expect(cells.count == 5)
        let width = visible.width / 3
        let height = visible.height / 2
        #expect(cells[0] == CGRect(x: 0, y: 25, width: width, height: height))
        #expect(cells[2] == CGRect(x: 2 * width, y: 25, width: width, height: height))
        #expect(cells[3] == CGRect(x: 0, y: 25 + height, width: width, height: height))
        #expect(cells[4] == CGRect(x: width, y: 25 + height, width: width, height: height))
    }

    @Test("Zero windows yields no cells")
    func gridZero() {
        #expect(gridCells(count: 0, in: visible).isEmpty)
    }

    // MARK: - orderedTileTtys

    @Test("A failed session is tiled like a done one")
    func failedTiles() {
        func tier(_ status: String, now: TimeInterval) -> Int {
            tileSortKey(key: "s", session: Session(name: "p", status: status, updatedAt: 100), pinnedSessions: [], now: now).0
        }
        for now in [110.0, 1000] { #expect(tier("failed", now: now) == tier("done", now: now)) }
    }

    private func session(status: String, tty: String?, updatedAt: TimeInterval = 1000) -> Session {
        Session(name: "test", status: status, updatedAt: updatedAt, startedAt: 1000, tty: tty)
    }

    @Test("Triage order: waiting, then done, then running")
    func ttysTriageOrder() {
        let sessions = [
            (key: "a", value: session(status: "running", tty: "/dev/ttys001")),
            (key: "b", value: session(status: "done", tty: "/dev/ttys002")),
            (key: "c", value: session(status: "waiting", tty: "/dev/ttys003")),
        ]
        // now = 1_000_000 is far past the just-finished window → b falls to
        // tier 3 (older done), so the ordering is unchanged from before.
        let ttys = orderedTileTtys(sessions: sessions, pinnedSessions: [], now: 1_000_000)
        #expect(ttys == ["/dev/ttys003", "/dev/ttys002", "/dev/ttys001"])
    }

    @Test("Champion beats waiting")
    func ttysChampionBeatsWaiting() {
        let sessions = [
            (key: "a", value: session(status: "waiting", tty: "/dev/ttys001")),
            (key: "b", value: session(status: "running", tty: "/dev/ttys002")),
        ]
        let ttys = orderedTileTtys(
            sessions: sessions,
            pinnedSessions: [],
            championSession: "b",
            now: 1_000_000
        )
        #expect(ttys == ["/dev/ttys002", "/dev/ttys001"])
    }

    @Test("Just-finished done beats older done")
    func ttysJustFinishedBeatsOlderDone() {
        let sessions = [
            (key: "old", value: session(status: "done", tty: "/dev/ttys001", updatedAt: 500)),
            (key: "fresh", value: session(status: "done", tty: "/dev/ttys002", updatedAt: 990)),
        ]
        // now = 1000, window = 30 → fresh.updatedAt = 990 is inside (tier 2),
        // old.updatedAt = 500 is outside (tier 3).
        let ttys = orderedTileTtys(sessions: sessions, pinnedSessions: [], now: 1000)
        #expect(ttys == ["/dev/ttys002", "/dev/ttys001"])
    }

    @Test("Pinned breaks ties within a triage tier")
    func ttysPriorityOrder() {
        let sessions = [
            (key: "a", value: session(tty: "/dev/ttys001")),
            (key: "b", value: session(tty: "/dev/ttys002")),
        ]
        let ttys = orderedTileTtys(sessions: sessions, pinnedSessions: ["b"], now: 1_000_000)
        #expect(ttys == ["/dev/ttys002", "/dev/ttys001"])
    }

    @Test("Pinned does not outrank a session that is blocked on the user")
    func ttysWaitingBeatsPinned() {
        let sessions = [
            (key: "a", value: session(status: "waiting", tty: "/dev/ttys001")),
            (key: "b", value: session(status: "running", tty: "/dev/ttys002")),
        ]
        let ttys = orderedTileTtys(sessions: sessions, pinnedSessions: ["b"], now: 1_000_000)
        #expect(ttys == ["/dev/ttys001", "/dev/ttys002"])
    }

    @Test("Shared and invalid ttys are deduped and dropped")
    func ttysDedupeAndValidate() {
        let sessions = [
            (key: "a", value: session(tty: "/dev/ttys001")),
            (key: "b", value: session(tty: "/dev/ttys001")),
            (key: "c", value: session(tty: "??")),
            (key: "d", value: session(tty: nil)),
        ]
        let ttys = orderedTileTtys(sessions: sessions, pinnedSessions: [], now: 1_000_000)
        #expect(ttys == ["/dev/ttys001"])
    }
}
