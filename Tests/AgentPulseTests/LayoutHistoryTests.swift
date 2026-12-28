/// Tests for the Restore Layout bookkeeping: whatever sequence of tile, snap
/// and restore the user runs, their own arrangement must stay recoverable.

import CoreGraphics
import Testing
@testable import AgentPulseLib

/// Stand-in for the Terminal windows on screen, driven the way WindowControl
/// drives the real ones. `quantize` mimics Terminal rounding a requested size
/// down to its character grid.
private struct Desktop {
    var frames: [String: CGRect]
    var history = LayoutHistory<String>()
    var quantize: CGFloat = 0
    /// Windows macOS won't let us read, and ones it won't let us move.
    var unreadable: Set<String> = []
    var unmovable: Set<String> = []
    /// Windows macOS lets us resize but then not move: size is set first.
    var halfMovable: Set<String> = []

    init(_ frames: [String: CGRect]) { self.frames = frames }

    mutating func arrange(_ targets: [String: CGRect], as arrangement: Arrangement = .tile) {
        var moves: [LayoutHistory<String>.Move] = []
        for (window, target) in targets.sorted(by: { $0.key < $1.key }) {
            let before = frames[window]!
            var actual = target
            actual.size.height -= quantize
            frames[window] = actual
            moves.append(.init(window: window, before: before, after: actual))
        }
        history.record(moves, as: arrangement)
    }

    mutating func restore() {
        var frames = self.frames
        let (unreadable, unmovable, halfMovable) = (self.unreadable, self.unmovable, self.halfMovable)
        history.restore(
            currentFrame: { window in
                if unreadable.contains(window) { return .unreachable }
                return frames[window].map { .frame($0) } ?? .closed
            },
            setFrame: { window, frame in
                if unmovable.contains(window) { return nil }
                if halfMovable.contains(window) {
                    frames[window]?.size = frame.size
                    return nil
                }
                frames[window] = frame
                return frame
            }
        )
        self.frames = frames
    }
}

struct LayoutHistoryTests {

    private func rect(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 50, width: 400, height: 300) }
    private var userLayout: [String: CGRect] { ["a": rect(10), "b": rect(20), "c": rect(30)] }
    private var tiledAB: [String: CGRect] { ["a": rect(1000), "b": rect(2000)] }

    @Test("Nothing to restore until something is arranged")
    func emptyHistory() {
        var desktop = Desktop(userLayout)
        #expect(!desktop.history.canRestore)
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    @Test("Tile then Restore brings the user's layout back")
    func tileRestore() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        #expect(desktop.history.canRestore)
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    @Test("Tile, Restore, Tile, Restore still brings the user's layout back")
    func repeatedTileRestore() {
        var desktop = Desktop(userLayout)
        for _ in 0..<3 {
            desktop.arrange(tiledAB)
            #expect(desktop.frames["a"] == rect(1000))
            desktop.restore()
            #expect(desktop.frames == userLayout)
        }
    }

    @Test("Restore pressed repeatedly toggles between the two layouts")
    func restoreToggles() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        let tiled = desktop.frames
        desktop.restore()
        desktop.restore()
        #expect(desktop.frames == tiled)
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    @Test("Tiling again after toggling back to the tiled layout keeps the original")
    func tileAfterToggleBack() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.restore()
        desktop.restore()
        desktop.arrange(tiledAB)
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    @Test("Double-clicking Tile keeps the original, even when Terminal rounds sizes")
    func repeatedTileQuantized() {
        var desktop = Desktop(userLayout)
        desktop.quantize = 14
        desktop.arrange(tiledAB)
        desktop.arrange(tiledAB)
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    @Test("Tiling again with an extra window keeps the first windows' originals")
    func tileWithExtraWindow() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.arrange(["a": rect(1000), "b": rect(2000), "c": rect(3000)])
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    @Test("A window that drops out of the next tile is still restored")
    func tileWithSwappedWindow() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.arrange(["a": rect(1000), "c": rect(2000)])
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    @Test("Snapping one tiled window still restores the whole layout")
    func snapAfterTile() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.arrange(["a": rect(500)])
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    @Test("A window the user moved after tiling gets its new position as the original")
    func userMovedWindow() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.frames["a"] = rect(77)
        desktop.arrange(tiledAB)
        desktop.restore()
        #expect(desktop.frames["a"] == rect(77))
        #expect(desktop.frames["b"] == rect(20))
    }

    @Test("Changes made after a restore become the new original")
    func userMovedAfterRestore() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.restore()
        desktop.frames["a"] = rect(88)
        desktop.arrange(tiledAB)
        desktop.restore()
        #expect(desktop.frames["a"] == rect(88))
        #expect(desktop.frames["b"] == rect(20))
    }

    @Test("Windows snapped one by one are all restored, and toggle back together")
    func separateSnaps() {
        var desktop = Desktop(userLayout)
        desktop.arrange(["a": rect(1000)])
        desktop.arrange(["b": rect(2000)])
        desktop.arrange(["a": rect(500)])
        let snapped = desktop.frames
        desktop.restore()
        #expect(desktop.frames == userLayout)
        desktop.restore()
        #expect(desktop.frames == snapped)
    }

    @Test("Moving a tiled window by hand and then snapping it still restores the others")
    func snapAfterMovingTiledWindow() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.frames["a"] = rect(77)
        desktop.arrange(["a": rect(500)])
        desktop.restore()
        #expect(desktop.frames["a"] == rect(77))
        #expect(desktop.frames["b"] == rect(20))
    }

    @Test("A window moved by hand since an earlier snap is left where the user put it")
    func olderWindowMovedByHand() {
        var desktop = Desktop(userLayout)
        desktop.arrange(["a": rect(1000)])
        desktop.frames["a"] = rect(77)
        desktop.arrange(["b": rect(2000)])
        for expectedB in [rect(20), rect(2000)] {
            desktop.restore()
            #expect(desktop.frames["a"] == rect(77))
            #expect(desktop.frames["b"] == expectedB)
        }
    }

    @Test("Permission refused during Restore: trying again still restores every window")
    func refusedRestore() {
        for refused: Set<String> in [["a"], ["b"], ["a", "b"]] {
            for reading in [true, false] {
                var desktop = Desktop(userLayout)
                desktop.arrange(tiledAB)
                if reading { desktop.unreadable = refused } else { desktop.unmovable = refused }
                desktop.restore()
                desktop.restore()
                for window in refused { #expect(desktop.frames[window] == tiledAB[window]) }
                desktop.unreadable = []
                desktop.unmovable = []
                desktop.restore()
                #expect(desktop.frames == userLayout)
                desktop.restore()
                #expect(desktop.frames == userLayout.merging(tiledAB) { $1 })
            }
        }
    }

    @Test("Tiling after a partly refused Restore keeps the original of the window left behind")
    func tileAfterRefusedRestore() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.unmovable = ["b"]
        desktop.restore()
        desktop.unmovable = []
        desktop.arrange(tiledAB)
        desktop.restore()
        #expect(desktop.frames == userLayout)
    }

    // Sizes differ here, so a window resized but not moved is recognizable.
    private let bigLayout = [
        "a": CGRect(x: 100, y: 100, width: 600, height: 400),
        "b": CGRect(x: 300, y: 200, width: 700, height: 500),
    ]

    private func arrangeBig(_ desktop: inout Desktop, oneByOne: Bool) {
        if oneByOne {
            desktop.arrange(["a": tiledAB["a"]!])
            desktop.arrange(["b": tiledAB["b"]!])
        } else {
            desktop.arrange(tiledAB)
        }
    }

    @Test("A window left partway by Restore still gets back to both layouts", arguments: [true, false], ["a", "b"])
    func partlyMoved(oneByOne: Bool, refused: String) {
        var desktop = Desktop(bigLayout)
        arrangeBig(&desktop, oneByOne: oneByOne)
        desktop.halfMovable = [refused]
        desktop.restore()
        #expect(desktop.frames[refused] != tiledAB[refused])
        #expect(desktop.frames[refused] != bigLayout[refused])
        desktop.restore()
        desktop.halfMovable = []
        desktop.restore()
        #expect(desktop.frames == bigLayout)
        desktop.restore()
        #expect(desktop.frames == tiledAB)
    }

    @Test("Tiling after a window was left partway keeps its original", arguments: [true, false], ["a", "b"])
    func tileAfterPartlyMoved(oneByOne: Bool, refused: String) {
        var desktop = Desktop(bigLayout)
        arrangeBig(&desktop, oneByOne: oneByOne)
        desktop.halfMovable = [refused]
        desktop.restore()
        desktop.halfMovable = []
        desktop.arrange(tiledAB)
        desktop.restore()
        #expect(desktop.frames == bigLayout)
    }

    @Test("A window left partway when switching back to the arranged layout keeps its original", arguments: ["a", "b"])
    func partlyMovedSwitchingBack(refused: String) {
        for tileAgain in [true, false] {
            var desktop = Desktop(bigLayout)
            desktop.arrange(tiledAB)
            desktop.restore()
            desktop.halfMovable = [refused]
            desktop.restore()
            desktop.halfMovable = []
            if tileAgain { desktop.arrange(tiledAB) }
            desktop.restore()
            #expect(desktop.frames == bigLayout)
            desktop.restore()
            #expect(desktop.frames == tiledAB)
        }
    }

    @Test("A snap left partway, with its frame unreadable, can still be undone after another snap")
    func partlySnapped() {
        var desktop = Desktop(bigLayout)
        desktop.history.record([
            .init(window: "a", before: bigLayout["a"]!, interruptedOnTheWayTo: tiledAB["a"]!)
        ], as: .snap)
        desktop.frames["a"]?.size = tiledAB["a"]!.size
        desktop.arrange(["b": tiledAB["b"]!])
        desktop.restore()
        #expect(desktop.frames == bigLayout)
    }

    @Test("An older window left partway and then moved by hand stays where the user put it")
    func partlyMovedThenByHand() {
        var desktop = Desktop(bigLayout)
        arrangeBig(&desktop, oneByOne: true)
        desktop.halfMovable = ["a"]
        desktop.restore()
        desktop.halfMovable = []
        let byHand = CGRect(x: 555, y: 333, width: 640, height: 480)
        desktop.frames["a"] = byHand
        desktop.restore()
        #expect(desktop.frames["a"] == byHand)
    }

    @Test("The button says what it will do next")
    func title() {
        var desktop = Desktop(userLayout)
        #expect(desktop.history.restoreTitle == nil)
        desktop.arrange(tiledAB)
        #expect(desktop.history.restoreTitle == "Undo Tile")
        desktop.restore()
        #expect(desktop.history.restoreTitle == "Redo Tile")
        desktop.restore()
        #expect(desktop.history.restoreTitle == "Undo Tile")
        desktop.arrange(["c": rect(3000)], as: .snap)
        #expect(desktop.history.restoreTitle == "Undo Moves")
        desktop.restore()
        #expect(desktop.frames == userLayout)
        desktop.arrange(["c": rect(3000)], as: .workspace)
        #expect(desktop.history.restoreTitle == "Undo Restore")
    }

    @Test("Undo Restore returns to the layout just before it, not to an older one")
    func undoWorkspace() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        let tiled = desktop.frames
        desktop.arrange(["a": rect(3000), "c": rect(4000)], as: .workspace)
        let restored = desktop.frames
        #expect(desktop.history.restoreTitle == "Undo Restore")
        desktop.restore()
        #expect(desktop.frames == tiled)
        desktop.restore()
        #expect(desktop.frames == restored)
    }

    @Test("After a workspace whose windows were already in place, an older tile can't be undone")
    func workspaceWithoutMoves() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        let tiled = desktop.frames
        desktop.arrange([:]) // a tile that moved nothing changes nothing
        #expect(desktop.history.restoreTitle == "Undo Tile")
        desktop.arrange([:], as: .workspace)
        #expect(desktop.history.restoreTitle == nil)
        desktop.restore()
        #expect(desktop.frames == tiled)
    }

    @Test("Undoing a second workspace returns to the first")
    func undoSecondWorkspace() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB, as: .workspace)
        let first = desktop.frames
        desktop.arrange(["a": rect(3000)], as: .workspace)
        desktop.restore()
        #expect(desktop.frames == first)
    }

    @Test("Undo Tile after a restored workspace returns to the workspace")
    func tileAfterWorkspace() {
        var desktop = Desktop(userLayout)
        desktop.arrange(["a": rect(3000), "c": rect(4000)], as: .workspace)
        let restored = desktop.frames
        desktop.arrange(tiledAB)
        #expect(desktop.history.restoreTitle == "Undo Tile")
        desktop.restore()
        #expect(desktop.frames == restored)
    }

    @Test("Restoring a workspace keeps the place of a window left partway")
    func workspaceAfterInterruptedMove() {
        var desktop = Desktop(bigLayout)
        desktop.history.record([
            .init(window: "a", before: bigLayout["a"]!, interruptedOnTheWayTo: tiledAB["a"]!)
        ], as: .snap)
        desktop.frames["a"]?.size = tiledAB["a"]!.size
        desktop.arrange(["b": tiledAB["b"]!], as: .workspace)
        desktop.restore()
        #expect(desktop.frames["a"] == bigLayout["a"])
        #expect(desktop.frames["b"] == bigLayout["b"])
    }

    @Test("Closed windows are dropped; the rest still restore")
    func closedWindow() {
        var desktop = Desktop(userLayout)
        desktop.arrange(tiledAB)
        desktop.frames["a"] = nil
        desktop.restore()
        #expect(desktop.frames["a"] == nil)
        #expect(desktop.frames["b"] == rect(20))
        desktop.frames["b"] = nil
        desktop.restore()
        #expect(!desktop.history.canRestore)
    }
}
