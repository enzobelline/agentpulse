/// WindowLayout.swift
///
/// Pure window-layout logic for the snap/tile features: snap-position
/// geometry, Terminal window-list parsing, tile planning, and grid math.
/// The AppKit/Accessibility side effects live in AgentPulse/WindowControl.swift.
///
/// Snap geometry adapted from Rectangle — https://github.com/rxhanson/Rectangle
/// MIT License, Copyright (c) 2019 Ryan Hanson.

import CoreGraphics
import Foundation

// MARK: - Snap positions

public enum SnapPosition: String, CaseIterable, Identifiable, Sendable {
    case leftHalf
    case rightHalf
    case topHalf
    case bottomHalf
    case maximize
    case center

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .leftHalf: return "Left Half"
        case .rightHalf: return "Right Half"
        case .topHalf: return "Top Half"
        case .bottomHalf: return "Bottom Half"
        case .maximize: return "Maximize"
        case .center: return "Center"
        }
    }

    /// Target rect within `visible` (both in CG coordinates, top-left origin).
    /// `windowFrame` is the window's current frame, used by `.center`.
    public func rect(in visible: CGRect, windowFrame: CGRect) -> CGRect {
        switch self {
        case .leftHalf:
            return CGRect(x: visible.minX, y: visible.minY, width: visible.width / 2, height: visible.height)
        case .rightHalf:
            return CGRect(x: visible.midX, y: visible.minY, width: visible.width / 2, height: visible.height)
        case .topHalf:
            return CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: visible.height / 2)
        case .bottomHalf:
            return CGRect(x: visible.minX, y: visible.midY, width: visible.width, height: visible.height / 2)
        case .maximize:
            return visible
        case .center:
            let size = windowFrame.isNull ? CGSize(width: visible.width / 2, height: visible.height / 2) : windowFrame.size
            return CGRect(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
        }
    }
}

// MARK: - Terminal window-list parsing

/// One matching tab reported by the tile AppleScript. A window hosting
/// several tracked sessions appears once per matching tab, all sharing the
/// same `windowId`/`frame`.
public struct TerminalWindowRecord: Equatable, Sendable {
    public let tty: String
    public let windowId: CGWindowID?
    public let frame: CGRect

    public init(tty: String, windowId: CGWindowID?, frame: CGRect) {
        self.tty = tty
        self.windowId = windowId
        self.frame = frame
    }
}

/// Parses AppleScript output lines of "tty|windowId|left|top|right|bottom".
/// Terminal reports bounds in the same top-left-origin space as the AX API.
/// Malformed lines are dropped; a non-numeric windowId yields nil (frame
/// matching is the fallback).
public func parseTerminalWindowList(_ output: String) -> [TerminalWindowRecord] {
    output.split(separator: "\n").compactMap { line in
        let parts = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 6,
              let left = Double(parts[2]), let top = Double(parts[3]),
              let right = Double(parts[4]), let bottom = Double(parts[5]) else { return nil }
        return TerminalWindowRecord(
            tty: parts[0],
            windowId: UInt32(parts[1]),
            frame: CGRect(x: left, y: top, width: right - left, height: bottom - top)
        )
    }
}

// MARK: - Tile planning

/// Reduces per-tab records to unique windows in deterministic tile order.
///
/// A window's rank is the BEST (lowest) priority index among all of its
/// tracked sessions, so a window hosting a pinned session tab sorts by the
/// pinned session even when a lower-priority tab appears first in tab order.
/// Windows are deduplicated by windowId when available, else by frame.
public func planTileWindows(records: [TerminalWindowRecord], orderedTtys: [String]) -> [TerminalWindowRecord] {
    let rank = Dictionary(uniqueKeysWithValues: orderedTtys.enumerated().map { ($1, $0) })

    var best: [(record: TerminalWindowRecord, rank: Int)] = []
    for record in records {
        let recordRank = rank[record.tty] ?? Int.max
        let existingIndex = best.firstIndex { entry in
            if let a = entry.record.windowId, let b = record.windowId {
                return a == b
            }
            return entry.record.frame == record.frame
        }
        if let existingIndex {
            if recordRank < best[existingIndex].rank {
                best[existingIndex] = (record, recordRank)
            }
        } else {
            best.append((record, recordRank))
        }
    }
    return best.sorted { $0.rank < $1.rank }.map(\.record)
}

/// Splits `visible` into a near-square grid of `count` cells, filled
/// left-to-right, top-to-bottom (CG coordinates, top-left origin).
public func gridCells(count: Int, in visible: CGRect) -> [CGRect] {
    guard count > 0 else { return [] }
    let cols = Int(ceil(sqrt(Double(count))))
    let rows = Int(ceil(Double(count) / Double(cols)))
    let cellWidth = visible.width / CGFloat(cols)
    let cellHeight = visible.height / CGFloat(rows)
    return (0..<count).map { i in
        CGRect(
            x: visible.minX + CGFloat(i % cols) * cellWidth,
            y: visible.minY + CGFloat(i / cols) * cellHeight,
            width: cellWidth,
            height: cellHeight
        )
    }
}

// MARK: - TTY ordering

/// Default cap on how many windows the tile action will arrange. Four fits a
/// 2×2 grid, which is where a tiled layout stops being useful (anything past
/// that is unreadable Terminal fonts). Sessions past the cap stay in the
/// popover list but aren't moved on screen.
public let defaultTileLimit = 4

/// Default "just finished" window: a done session within this many seconds
/// of its last update ranks above older done sessions so the result of a
/// completed task is where you expect it right after it lands.
public let defaultJustFinishedWindow: TimeInterval = 30

/// Tile order is triage order: the grid reads top-left → bottom-right as
/// "what demands me most".
///
/// Tiers, high → low:
///   0. Champion — single user-focused session beats everything.
///   1. Waiting — blocked on user input.
///   2. Just-finished — `status == "done"` with `updatedAt` within
///      `justFinishedWindow` seconds of `now`. Catches you at the deciding
///      moment right after a session completes a task.
///   3. Done (older).
///   4. Running.
///
/// Pinned breaks ties within a tier; then the timestamp (oldest attention
/// first; running sessions by start time).
public func tileSortKey(
    key: String,
    session s: Session,
    pinnedSessions: [String],
    championSession: String? = nil,
    now: TimeInterval,
    justFinishedWindow: TimeInterval = defaultJustFinishedWindow
) -> (Int, Int, TimeInterval) {
    let tier: Int
    if championSession == key {
        tier = 0
    } else {
        switch s.status {
        case "waiting":
            tier = 1
        case "done":
            tier = (now - s.updatedAt) <= justFinishedWindow ? 2 : 3
        default:
            tier = 4
        }
    }
    let pinnedRank = pinnedSessions.contains(key) ? 0 : 1
    let t = tier == 4 ? (s.startedAt ?? s.updatedAt) : s.updatedAt
    return (tier, pinnedRank, t)
}

/// Result of ordering sessions for tiling: `ttys` is the capped list (in
/// triage order), `droppedByCap` is how many additional tileable sessions
/// were elided because they didn't fit in the layout — surfaced to the UI
/// so "4 tiled · 2 beyond cap" can be distinguished from "4 tiled · 2 on
/// other Spaces" (AX-skipped).
public struct TileOrdering: Equatable, Sendable {
    public let ttys: [String]
    public let droppedByCap: Int

    public init(ttys: [String], droppedByCap: Int) {
        self.ttys = ttys
        self.droppedByCap = droppedByCap
    }
}

/// Orders sessions for tiling. Returns the capped TTY list (triage order,
/// see `tileSortKey`) and the count of sessions that would have been
/// tileable but were dropped because they exceeded `limit`. `now` defaults
/// to the current wall clock; pass it explicitly in tests for
/// deterministic just-finished behavior.
public func orderedTileOrdering(
    sessions: [(key: String, value: Session)],
    pinnedSessions: [String],
    championSession: String? = nil,
    now: TimeInterval? = nil,
    justFinishedWindow: TimeInterval = defaultJustFinishedWindow,
    limit: Int = defaultTileLimit
) -> TileOrdering {
    let clock = now ?? Date().timeIntervalSince1970
    let ordered = sessions.sorted {
        tileSortKey(
            key: $0.key, session: $0.value, pinnedSessions: pinnedSessions,
            championSession: championSession, now: clock, justFinishedWindow: justFinishedWindow
        ) <
        tileSortKey(
            key: $1.key, session: $1.value, pinnedSessions: pinnedSessions,
            championSession: championSession, now: clock, justFinishedWindow: justFinishedWindow
        )
    }
    var seen = Set<String>()
    var all: [String] = []
    for (_, session) in ordered {
        if let tty = session.tty?.trimmingCharacters(in: .whitespaces),
           isValidTTY(tty), seen.insert(tty).inserted {
            all.append(tty)
        }
    }
    let capped = Array(all.prefix(limit))
    return TileOrdering(ttys: capped, droppedByCap: all.count - capped.count)
}

/// Back-compat wrapper that only returns the capped TTY list. New callers
/// should use `orderedTileOrdering` to also surface the cap-drop count.
public func orderedTileTtys(
    sessions: [(key: String, value: Session)],
    pinnedSessions: [String],
    championSession: String? = nil,
    now: TimeInterval? = nil,
    justFinishedWindow: TimeInterval = defaultJustFinishedWindow,
    limit: Int = defaultTileLimit
) -> [String] {
    orderedTileOrdering(
        sessions: sessions, pinnedSessions: pinnedSessions,
        championSession: championSession, now: now,
        justFinishedWindow: justFinishedWindow, limit: limit
    ).ttys
}
