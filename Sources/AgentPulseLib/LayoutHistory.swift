/// LayoutHistory.swift
///
/// Pure bookkeeping behind Restore Layout: remembers where the user had each
/// window before a snap or tile moved it. The Accessibility side effects live
/// in AgentPulse/WindowControl.swift.

import CoreGraphics

/// True when two frames match within `tolerance` points on every edge.
public func framesMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
    abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance
        && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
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

        public init(window: Window, before: CGRect, after: CGRect) {
            self.window = window
            self.before = before
            self.after = after
        }
    }

    private struct Entry {
        let window: Window
        var original: CGRect
        var arranged: CGRect
    }

    private var entries: [Entry] = []
    /// True while the user's own layout is showing, after a Restore.
    private var showingOriginals = false

    public init() {}

    public var canRestore: Bool { !entries.isEmpty }

    /// Records a snap/tile. A window still where the previous action put it
    /// keeps its saved original; any other window's `before` frame is the
    /// user's own placement and becomes its original.
    ///
    /// Windows from the previous action that this one didn't touch stay
    /// restorable only if the two actions overlap. An unrelated action starts
    /// a new history.
    public mutating func record(_ moves: [Move]) {
        guard !moves.isEmpty else { return }
        let previous = showingOriginals ? [] : entries
        var continuesPrevious = false

        let moved = moves.map { move in
            let known = previous.first {
                $0.window == move.window && framesMatch($0.arranged, move.before)
            }
            if known != nil { continuesPrevious = true }
            return Entry(window: move.window, original: known?.original ?? move.before, arranged: move.after)
        }
        let untouched = continuesPrevious
            ? previous.filter { entry in !moves.contains { $0.window == entry.window } }
            : []

        entries = moved + untouched
        showingOriginals = false
    }

    /// Switches every remembered window to its other layout. `currentFrame`
    /// returns nil for a window that no longer exists, which drops it.
    /// `setFrame` moves the window and returns the frame it ended up with.
    public mutating func restore(
        currentFrame: (Window) -> CGRect?,
        setFrame: (Window, CGRect) -> CGRect
    ) {
        entries = entries.compactMap { entry in
            guard let current = currentFrame(entry.window) else { return nil }
            var entry = entry
            // Save the layout being left as it is now, so manual tweaks
            // survive a round trip.
            if showingOriginals {
                entry.original = current
                entry.arranged = setFrame(entry.window, entry.arranged)
            } else {
                entry.arranged = current
                entry.original = setFrame(entry.window, entry.original)
            }
            return entry
        }
        showingOriginals = !entries.isEmpty && !showingOriginals
    }
}
