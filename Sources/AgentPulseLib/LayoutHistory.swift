/// LayoutHistory.swift
///
/// Pure bookkeeping behind the Undo button: remembers where the user had each
/// window before a snap, tile or workspace moved it. The Accessibility side effects live
/// in AgentPulse/WindowControl.swift.

import CoreGraphics

/// True when two frames match within `tolerance` points on every edge.
public func framesMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
    abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance
        && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
}

/// The kind of action that moved a window, named on the Undo button.
public enum Arrangement: String {
    case tile = "Tile"
    case snap = "Snap"
    case workspace = "Restore"
}

/// Tracks two frames per window: `original` (the user's own layout) and
/// `arranged` (where the last snap/tile left it). Restore switches between
/// the two, so pressing it twice returns to the arranged layout.
public struct LayoutHistory<Window: Equatable> {
    /// One window moved by a snap/tile. `after` must be the frame the window
    /// really ended up with: Terminal rounds sizes to its character grid.
    public struct Move {
        public let window: Window
        public let before: CGRect
        public let after: CGRect
        fileprivate var interrupted: Interruption?

        public init(window: Window, before: CGRect, after: CGRect) {
            self.window = window
            self.before = before
            self.after = after
        }

        /// A move that failed, leaving the window somewhere on the way to
        /// `target` that couldn't be read.
        public init(window: Window, before: CGRect, interruptedOnTheWayTo target: CGRect) {
            self.init(window: window, before: before, after: target)
            interrupted = Interruption(from: before, to: target)
        }
    }

    /// A move that failed partway. A window's size and position are set
    /// separately, so it may have a new size in its old place. Its top-left
    /// corner is still at one end of the move, unless the user moved it since.
    fileprivate struct Interruption {
        let from: CGRect
        let to: CGRect

        func couldHaveLeft(_ frame: CGRect) -> Bool {
            [from, to].contains { framesMatch(CGRect(origin: $0.origin, size: frame.size), frame) }
        }
    }

    private struct Entry {
        let window: Window
        let arrangement: Arrangement
        var original: CGRect
        var arranged: CGRect
        /// Moved by an earlier snap/tile, not the latest one.
        var isOlder = false
        /// True while the window is in the user's own layout, after a Restore.
        var showsOriginal = false
        /// Set while the latest move of this window is unfinished.
        var interrupted: Interruption?

        /// True if `frame` is where the last snap, tile or Restore left it.
        func isWhereWeLeftIt(_ frame: CGRect) -> Bool {
            interrupted?.couldHaveLeft(frame) ?? framesMatch(showsOriginal ? original : arranged, frame)
        }
    }

    /// What asking a window for its frame found.
    public enum Lookup {
        case frame(CGRect)
        case closed
        /// The window may still exist, but macOS or its app didn't let us look.
        case unreachable
    }

    private var entries: [Entry] = []

    public init() {}

    public var canRestore: Bool { !entries.isEmpty }

    /// What the next `restore` does, such as "Undo Tile". Nil if nothing.
    public var restoreTitle: String? {
        guard let first = entries.first else { return nil }
        let verb = undoesNext ? "Undo" : "Redo"
        let isMixed = entries.contains { $0.arrangement != first.arrangement }
        return "\(verb) \(isMixed ? "Moves" : first.arrangement.rawValue)"
    }

    /// After a partly failed Restore, finish it rather than reversing it.
    private var undoesNext: Bool { entries.contains { !$0.showsOriginal } }

    /// Records a snap/tile. A window still where the previous action put it
    /// keeps its saved original; any other window's `before` frame is the
    /// user's own placement and becomes its original.
    ///
    /// Windows moved by earlier actions stay restorable, so snapping several
    /// one by one and then restoring brings them all back.
    ///
    /// Restoring a workspace starts afresh, and so does the first snap/tile
    /// after it: undoing one must not also undo the other. That holds even if
    /// every window was already in its saved place (no `moves`). Only windows left
    /// partway through a move are kept, as their place exists nowhere else.
    public mutating func record(_ moves: [Move], as arrangement: Arrangement) {
        guard !moves.isEmpty || arrangement == .workspace else { return }
        let previous = entries.filter {
            let startsAfresh = arrangement == .workspace || $0.arrangement == .workspace
            return $0.interrupted != nil || (!$0.showsOriginal && !startsAfresh)
        }

        let moved = moves.map { move in
            let known = previous.first {
                $0.window == move.window && $0.isWhereWeLeftIt(move.before)
            }
            return Entry(
                window: move.window, arrangement: arrangement, original: known?.original ?? move.before, arranged: move.after,
                interrupted: move.interrupted)
        }
        let older = previous.filter { entry in !moves.contains { $0.window == entry.window } }
            .map { entry in
                var entry = entry
                entry.isOlder = true
                return entry
            }

        entries = moved + older
    }

    /// Switches every remembered window to its other layout. `setFrame` moves
    /// the window and returns the frame it ended up with, or nil if it couldn't
    /// be moved.
    ///
    /// Closed windows are dropped. A window that can't be reached or moved
    /// keeps both its frames, even if it was left partway, and the next
    /// Restore tries it again.
    ///
    /// A window from an earlier action that the user has since moved by hand
    /// is where they want it, so it is left there and forgotten.
    public mutating func restore(
        currentFrame: (Window) -> Lookup,
        setFrame: (Window, CGRect) -> CGRect?
    ) {
        let toOriginals = undoesNext
        entries = entries.compactMap { entry in
            if toOriginals, entry.showsOriginal, entry.interrupted == nil { return entry }
            let current: CGRect
            switch currentFrame(entry.window) {
            case .frame(let frame): current = frame
            case .closed: return nil
            case .unreachable: return entry
            }
            let isWhereWeLeftIt = entry.isWhereWeLeftIt(current)
            if toOriginals, entry.isOlder, !isWhereWeLeftIt { return nil }
            var entry = entry
            // Save the layout being left as it is now, so manual tweaks
            // survive a round trip. A half-finished move isn't a layout.
            if entry.interrupted == nil || !isWhereWeLeftIt {
                if toOriginals { entry.arranged = current } else { entry.original = current }
            }
            let target = toOriginals ? entry.original : entry.arranged
            guard let result = setFrame(entry.window, target) else {
                entry.interrupted = Interruption(from: current, to: target)
                return entry
            }
            if toOriginals { entry.original = result } else { entry.arranged = result }
            entry.interrupted = nil
            entry.showsOriginal = toOriginals
            return entry
        }
    }
}
