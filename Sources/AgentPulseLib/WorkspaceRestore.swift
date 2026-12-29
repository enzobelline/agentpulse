/// WorkspaceRestore.swift
///
/// Pure logic behind saving and restoring a workspace's window positions.
/// Opening and moving the windows happens in AgentPulse/WorkspaceManager.swift.

import CoreGraphics
import Darwin
import Foundation

/// A window and where it should go (CG coordinates, top-left origin).
public struct WindowPlacement: Equatable, Sendable {
    public let windowId: CGWindowID
    public let frame: CGRect

    public init(windowId: CGWindowID, frame: CGRect) {
        self.windowId = windowId
        self.frame = frame
    }
}

public struct WorkspaceRestorePlan: Equatable, Sendable {
    /// Sessions to resume in new windows, in saved order.
    public var reopen: [String] = []
    /// Windows of sessions that are still open, one entry per window.
    public var placements: [WindowPlacement] = []
    /// Ended sessions that weren't running in a terminal, so aren't resumed.
    public var leftAlone: [String] = []

    /// True if there was nothing to do except leave sessions alone.
    public var onlyLeavesAlone: Bool {
        reopen.isEmpty && placements.isEmpty && !leftAlone.isEmpty
    }
}

/// Sorts a workspace's sessions into those to resume and those whose window
/// only has to move. `running` has every session Claude is still running, with
/// its TTY if it has one; resuming one of those would make a second copy.
/// `windows` are the Terminal windows showing those TTYs. Sessions in
/// `justOpened` count as running, though Claude may not list them yet.
///
/// Sessions in `withoutTerminal` ran inside another app when saved, such as
/// T3, which stops Claude while a thread is idle. The thread still continues
/// there, so resuming it in Terminal would make a second copy.
public func planWorkspaceRestore(
    sessions: [(id: String, frame: CGRect?)],
    running: [String: String?],
    windows: [TerminalWindowRecord],
    justOpened: Set<String> = [],
    withoutTerminal: Set<String> = []
) -> WorkspaceRestorePlan {
    var plan = WorkspaceRestorePlan()
    for (id, frame) in sessions {
        guard let tty = running[id] else {
            if withoutTerminal.contains(id) {
                if !plan.leftAlone.contains(id) { plan.leftAlone.append(id) }
            } else if isValidSessionId(id), !justOpened.contains(id), !plan.reopen.contains(id) {
                plan.reopen.append(id)
            }
            continue
        }
        guard let tty, let frame,
              let windowId = windows.first(where: { $0.tty == tty })?.windowId,
              !plan.placements.contains(where: { $0.windowId == windowId }) else { continue }
        plan.placements.append(WindowPlacement(windowId: windowId, frame: frame))
    }
    return plan
}

/// Those of `placements` whose window isn't already in place, going by where
/// Terminal says it is. Accessibility can't see windows on other Spaces, but
/// one that needn't move is no problem.
public func outOfPlace(_ placements: [WindowPlacement], windows: [TerminalWindowRecord]) -> [WindowPlacement] {
    placements.filter { placement in
        !windows.contains { $0.windowId == placement.windowId && framesMatch($0.frame, placement.frame) }
    }
}

/// Why a saved session has no window position, or nil if it has one.
/// `positionsRecorded` is false when Terminal was never asked.
public func missingPositionNote(hasPosition: Bool, positionsRecorded: Bool) -> String? {
    if hasPosition { return nil }
    return positionsRecorded ? "not in Terminal" : "position not saved"
}

/// Sessions resumed moments ago. Claude lists a session only once it has
/// started, so until then a second Restore All would open it again.
public struct RecentlyOpened {
    /// Long enough for a slow shell and Claude to start, short enough that a
    /// window the user closed again can soon be reopened.
    private static let startupTime: TimeInterval = 30
    private var openedAt: [String: Date] = [:]

    public init() {}

    public mutating func add(_ sessionId: String, at now: Date = Date()) {
        openedAt[sessionId] = now
    }

    public func ids(at now: Date = Date()) -> Set<String> {
        Set(openedAt.filter { (0..<Self.startupTime).contains(now.timeIntervalSince($0.value)) }.keys)
    }
}

/// `frame`, changed only if its title bar would be out of reach, for example
/// because its display was unplugged. It then moves to the nearest of
/// `screens` (visible areas, main one first), shrinking if it doesn't fit.
public func reachableFrame(_ frame: CGRect, on screens: [CGRect]) -> CGRect {
    let titleBar = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 28)
    let isReachable = screens.contains {
        let visible = $0.intersection(titleBar)
        return !visible.isNull && visible.height >= 14 && visible.width >= min(100, frame.width)
    }
    guard !isReachable else { return frame }

    func distance(_ screen: CGRect) -> CGFloat {
        let dx = max(screen.minX - frame.midX, 0, frame.midX - screen.maxX)
        let dy = max(screen.minY - frame.midY, 0, frame.midY - screen.maxY)
        return hypot(dx, dy)
    }
    guard let screen = screens.min(by: { distance($0) < distance($1) }) else { return frame }
    let width = min(frame.width, screen.width)
    let height = min(frame.height, screen.height)
    return CGRect(
        x: min(max(frame.minX, screen.minX), screen.maxX - width),
        y: min(max(frame.minY, screen.minY), screen.maxY - height),
        width: width, height: height)
}

/// Session id → process id, from `claude agents --json`. Nil if the output
/// isn't a session list.
public func parseClaudeAgentPids(_ data: Data) -> [String: Int]? {
    guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
    var pids: [String: Int] = [:]
    for entry in list {
        if let id = entry["sessionId"] as? String, let pid = entry["pid"] as? Int { pids[id] = pid }
    }
    return pids
}

/// The terminal a process belongs to, such as "/dev/ttys003". Nil if it has none.
public func terminalOfProcess(_ pid: Int) -> String? {
    guard let pid = pid_t(exactly: pid), pid > 0 else { return nil }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&query, 4, &info, &size, nil, 0) == 0, size > 0,
          info.kp_eproc.e_tdev != -1,
          let name = devname(info.kp_eproc.e_tdev, S_IFCHR) else { return nil }
    let tty = "/dev/" + String(cString: name)
    return isValidTTY(tty) ? tty : nil
}
