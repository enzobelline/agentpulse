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

/// Tile order is triage order: the grid reads top-left → bottom-right as
/// "what demands me most". Sessions blocked on the user (waiting) come
/// first, then finished ones (done), then running ones. Pinned breaks ties
/// within a tier, then the timestamp (oldest attention first; running
/// sessions by start time).
public func tileSortKey(key: String, session s: Session, pinnedSessions: [String]) -> (Int, Int, TimeInterval) {
    let tier: Int
    switch s.status {
    case "waiting": tier = 0
    case "done": tier = 1
    default: tier = 2
    }
    let pinnedRank = pinnedSessions.contains(key) ? 0 : 1
    let t = tier == 2 ? (s.startedAt ?? s.updatedAt) : s.updatedAt
    return (tier, pinnedRank, t)
}

/// The unique, valid TTYs of the given sessions in triage order (see
/// tileSortKey), for deterministic attention-first tile layouts.
public func orderedTileTtys(sessions: [(key: String, value: Session)], pinnedSessions: [String]) -> [String] {
    let ordered = sessions.sorted {
        tileSortKey(key: $0.key, session: $0.value, pinnedSessions: pinnedSessions) <
        tileSortKey(key: $1.key, session: $1.value, pinnedSessions: pinnedSessions)
    }
    var seen = Set<String>()
    var ttys: [String] = []
    for (_, session) in ordered {
        if let tty = session.tty?.trimmingCharacters(in: .whitespaces),
           isValidTTY(tty), seen.insert(tty).inserted {
            ttys.append(tty)
        }
    }
    return ttys
}
