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

    init(_ frames: [String: CGRect]) { self.frames = frames }

    mutating func arrange(_ targets: [String: CGRect]) {
        var moves: [LayoutHistory<String>.Move] = []
        for (window, target) in targets.sorted(by: { $0.key < $1.key }) {
            let before = frames[window]!
            var actual = target
            actual.size.height -= quantize
            frames[window] = actual
            moves.append(.init(window: window, before: before, after: actual))
        }
        history.record(moves)
    }

    mutating func restore() {
        var frames = self.frames
        history.restore(
            currentFrame: { frames[$0] },
            setFrame: { window, frame in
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
