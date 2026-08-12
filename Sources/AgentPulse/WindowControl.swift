/// WindowControl.swift
///
/// Moves and resizes Terminal windows via the macOS Accessibility API.
///
/// The core technique (AXUIElement attribute manipulation, the
/// size→position→size ordering, the AXEnhancedUserInterface workaround, and
/// the private _AXUIElementGetWindow window-id bridge) is adapted from
/// Rectangle — https://github.com/rxhanson/Rectangle
/// MIT License, Copyright (c) 2019 Ryan Hanson.
///
/// Windows are identified by CGWindowID wherever possible: the AppleScript
/// side reports `id of window` (Terminal's window id IS the CGWindowID) and
/// the AX side resolves it via _AXUIElementGetWindow, falling back to frame
/// matching only when ids are unavailable.

import AppKit
import ApplicationServices
import AgentPulseLib

/// Private HIServices symbol Rectangle uses for the same purpose; stable
/// across macOS releases. Returns the CGWindowID backing an AX window.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowId: UnsafeMutablePointer<CGWindowID>) -> AXError

// MARK: - AX plumbing (adapted from Rectangle's AXExtension.swift)

private extension NSAccessibility.Attribute {
    static let enhancedUserInterface = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
}

private extension AXValue {
    func toValue<T>() -> T? {
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        return AXValueGetValue(self, AXValueGetType(self), pointer) ? pointer.pointee : nil
    }

    static func from<T>(value: T, type: AXValueType) -> AXValue? {
        var value = value
        return withUnsafePointer(to: &value) { AXValueCreate(type, $0) }
    }
}

private extension AXUIElement {
    func getValue(_ attribute: NSAccessibility.Attribute) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) == .success else { return nil }
        return value
    }

    func getWrappedValue<T>(_ attribute: NSAccessibility.Attribute) -> T? {
        guard let value = getValue(attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue).toValue()
    }

    func setValue(_ attribute: NSAccessibility.Attribute, _ value: AnyObject) {
        AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value)
    }

    func setWrappedValue<T>(_ attribute: NSAccessibility.Attribute, _ value: T, _ type: AXValueType) {
        guard let axValue = AXValue.from(value: value, type: type) else { return }
        setValue(attribute, axValue)
    }

    func getPid() -> pid_t? {
        var pid = pid_t(0)
        guard AXUIElementGetPid(self, &pid) == .success else { return nil }
        return pid
    }
}

// MARK: - Window element (slimmed-down port of Rectangle's AccessibilityElement)

final class WindowElement {
    private let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }

    var windowId: CGWindowID? {
        var id = CGWindowID(0)
        guard _AXUIElementGetWindow(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    var position: CGPoint? {
        get { element.getWrappedValue(.position) }
        set {
            guard let newValue else { return }
            element.setWrappedValue(.position, newValue, .cgPoint)
        }
    }

    var size: CGSize? {
        get { element.getWrappedValue(.size) }
        set {
            guard let newValue else { return }
            element.setWrappedValue(.size, newValue, .cgSize)
        }
    }

    /// Frame in CG coordinates (origin at the top-left of the primary
    /// display). Each read is a cross-process AX round-trip — cache it when
    /// looping over windows.
    var frame: CGRect {
        guard let position, let size else { return .null }
        return CGRect(origin: position, size: size)
    }

    var isMinimized: Bool {
        element.getValue(.minimized) as? Bool ?? false
    }

    func unminimizeIfNeeded() {
        if isMinimized {
            element.setValue(.minimized, kCFBooleanFalse)
        }
    }

    private var appElement: AXUIElement? {
        guard let pid = element.getPid() else { return nil }
        return AXUIElementCreateApplication(pid)
    }

    /// The AX API only accepts size and position individually. Setting size,
    /// then position, then size again handles cross-display moves, where macOS
    /// clamps a window's size to the display it is currently on. The
    /// AXEnhancedUserInterface toggle works around apps that mis-handle
    /// resizing while that flag is set.
    func setFrame(_ frame: CGRect) {
        let app = appElement
        let hadEnhancedUI = app?.getValue(.enhancedUserInterface) as? Bool ?? false
        if hadEnhancedUI {
            app?.setValue(.enhancedUserInterface, kCFBooleanFalse)
        }

        size = frame.size
        position = frame.origin
        size = frame.size

        if hadEnhancedUI {
            app?.setValue(.enhancedUserInterface, kCFBooleanTrue)
        }
    }

    func isSameElement(as other: WindowElement) -> Bool {
        CFEqual(element, other.element)
    }
}

// MARK: - Observable layout state

/// Published window-control state the popover can observe, so button
/// visibility doesn't depend on unrelated re-renders.
@MainActor
@Observable
final class WindowLayoutState {
    static let shared = WindowLayoutState()
    fileprivate(set) var canRestore = false
}

// MARK: - Window control

@MainActor
enum WindowControl {
    private static let terminalBundleId = "com.apple.Terminal"

    // MARK: Polling

    /// Runs `step` immediately and then every `interval` until it returns
    /// true or `attempts` runs are exhausted, then calls `onTimeout`.
    private static func poll(
        every interval: TimeInterval,
        attempts: Int,
        step: @escaping @MainActor () -> Bool,
        onTimeout: @escaping @MainActor () -> Void = {}
    ) {
        if step() { return }
        guard attempts > 1 else {
            onTimeout()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
            poll(every: interval, attempts: attempts - 1, step: step, onTimeout: onTimeout)
        }
    }

    // MARK: Accessibility permission

    /// Actions waiting for the user to grant Accessibility permission, in
    /// click order. Kept short-lived: the poll gives up after 30s so a
    /// grant minutes later can't replay a long-forgotten click.
    private static var pendingActions: [(action: @MainActor () -> Void, onUnavailable: @MainActor () -> Void)] = []

    /// Runs `action` if Accessibility permission is granted. Otherwise shows
    /// the system prompt and polls for the grant for up to 30s, running every
    /// queued action in click order as soon as permission appears. On
    /// timeout, each queued action's `onUnavailable` fires instead — no
    /// click is ever silently swallowed or replayed stale.
    static func withAccessibility(
        _ action: @escaping @MainActor () -> Void,
        onUnavailable: @escaping @MainActor () -> Void = {}
    ) {
        if AXIsProcessTrusted() {
            action()
            return
        }
        let startPolling = pendingActions.isEmpty
        pendingActions.append((action, onUnavailable))
        // Literal for kAXTrustedCheckOptionPrompt — the C global is rejected
        // by Swift 6 strict concurrency (non-Sendable shared mutable state).
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
        guard startPolling else { return }
        poll(every: 1, attempts: 30, step: {
            guard AXIsProcessTrusted() else { return false }
            let queued = pendingActions
            pendingActions = []
            queued.forEach { $0.action() }
            return true
        }, onTimeout: {
            let queued = pendingActions
            pendingActions = []
            queued.forEach { $0.onUnavailable() }
        })
    }

    // MARK: Terminal lookup

    private static var terminalApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: terminalBundleId).first
    }

    private static func terminalWindowElements() -> [WindowElement] {
        guard let app = terminalApp else { return [] }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let windows = appElement.getValue(.windows) as? [AXUIElement] else { return [] }
        return windows.map(WindowElement.init)
    }

    private static func terminalWindowElement(withId windowId: CGWindowID) -> WindowElement? {
        terminalWindowElements().first { $0.windowId == windowId }
    }

    private static func focusedTerminalWindowElement() -> WindowElement? {
        guard let app = terminalApp else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        for attribute in [NSAccessibility.Attribute.focusedWindow, .mainWindow] {
            if let value = appElement.getValue(attribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
                return WindowElement(value as! AXUIElement)
            }
        }
        return nil
    }

    // MARK: Coordinates

    /// Converts between Cocoa (bottom-left origin) and CG/AX (top-left origin)
    /// coordinates. The conversion is its own inverse.
    private static func flipped(_ rect: CGRect) -> CGRect {
        guard let primary = NSScreen.screens.first else { return rect }
        return CGRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The visible frame (excludes menu bar and Dock), in CG coordinates, of
    /// the screen showing the window — the one with the largest overlap.
    private static func visibleScreenRect(for windowFrame: CGRect) -> CGRect? {
        let candidates = NSScreen.screens.map { flipped($0.visibleFrame) }
        guard !candidates.isEmpty else { return nil }
        if windowFrame.isNull {
            return (NSScreen.main?.visibleFrame).map(flipped) ?? candidates.first
        }
        let best = candidates.max { a, b in
            let ai = a.intersection(windowFrame)
            let bi = b.intersection(windowFrame)
            return ai.width * ai.height < bi.width * bi.height
        }
        if let best, !best.intersection(windowFrame).isEmpty {
            return best
        }
        return (NSScreen.main?.visibleFrame).map(flipped) ?? candidates.first
    }

    private static func approxEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance
            && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
    }

    // MARK: Layout history (Rectangle's restore concept)

    /// Frames of the windows touched by the last snap/tile, so one bad click
    /// is reversible. `lastApplied` remembers what the last action set, so
    /// repeating an action (double-click Tile, re-snap) does NOT overwrite
    /// the user's original layout with an already-arranged one.
    private static var lastLayout: [(window: WindowElement, frame: CGRect)] = []
    private static var lastApplied: [(window: WindowElement, frame: CGRect)] = []

    static var canRestoreLayout: Bool { !lastLayout.isEmpty }

    /// Records an action's before/after frames. If every window is still
    /// where the previous action put it, the saved "original" layout is kept
    /// — the user's real arrangement predates the previous action.
    private static func recordAction(
        previous: [(window: WindowElement, frame: CGRect)],
        applied: [(window: WindowElement, frame: CGRect)]
    ) {
        let stillInLastApplied = !lastApplied.isEmpty && !lastLayout.isEmpty
            && previous.allSatisfy { entry in
                lastApplied.contains {
                    $0.window.isSameElement(as: entry.window) && approxEqual($0.frame, entry.frame)
                }
            }
        if !stillInLastApplied {
            lastLayout = previous
        }
        lastApplied = applied
        WindowLayoutState.shared.canRestore = canRestoreLayout
    }

    static func restoreLastLayout() {
        // Drop windows that no longer exist; re-snapshot current frames so
        // Restore toggles between the two layouts instead of one-shotting.
        let layout = lastLayout.filter { !$0.window.frame.isNull }
        lastLayout = layout.map { ($0.window, $0.window.frame) }
        lastApplied = layout
        for entry in layout {
            entry.window.setFrame(entry.frame)
        }
        WindowLayoutState.shared.canRestore = canRestoreLayout
        terminalApp?.activate()
    }

    // MARK: Snap

    private static func applySnap(_ window: WindowElement, to position: SnapPosition) {
        let current = window.frame
        guard !current.isNull, let visible = visibleScreenRect(for: current) else { return }
        let target = position.rect(in: visible, windowFrame: current)
        window.unminimizeIfNeeded()
        window.setFrame(target)
        // Record the frame the window actually ended up with, not the one we
        // asked for — Terminal quantizes resizes to its character-cell grid
        // (verified live: requested 756x894, got 755x880), and the repeat-
        // action guard compares against real frames.
        recordAction(previous: [(window, current)], applied: [(window, window.frame)])
        terminalApp?.activate()
    }

    /// Snaps the Terminal window with the given CGWindowID, polling briefly
    /// for it to appear in the AX window list (a just-created or
    /// just-raised window can lag). When `windowId` is nil, or the window
    /// never appears and `fallbackToFocused` is set, Terminal's focused
    /// window is used as a last resort.
    static func snapTerminalWindow(withId windowId: CGWindowID?, to position: SnapPosition, fallbackToFocused: Bool = false) {
        guard let windowId else {
            if fallbackToFocused, let window = focusedTerminalWindowElement() {
                applySnap(window, to: position)
            }
            return
        }
        poll(every: 0.3, attempts: 10, step: {
            guard let window = terminalWindowElement(withId: windowId) else { return false }
            applySnap(window, to: position)
            return true
        }, onTimeout: {
            if fallbackToFocused, let window = focusedTerminalWindowElement() {
                applySnap(window, to: position)
            }
        })
    }

    // MARK: Tile

    /// Tiles the Terminal windows hosting `ttys` into a grid, in the given
    /// order (pass session-priority order so the layout is deterministic).
    /// The AppleScript reports every matching tab with its window's id, the
    /// pure planner in AgentPulseLib dedupes windows and ranks each by its
    /// best-priority session, and windows resolve to AX elements by
    /// CGWindowID (frame matching only as fallback).
    ///
    /// `completion` receives (tiled, skipped, errorMessage) on the main
    /// thread: `skipped` counts matched windows that couldn't be manipulated
    /// (typically on another Space); `errorMessage` is non-nil when the
    /// window query itself failed (e.g. Automation permission denied).
    static func tileTerminalWindows(
        ttys: [String],
        completion: @escaping @MainActor @Sendable (Int, Int, String?) -> Void
    ) {
        let safeTtys = ttys.filter { isValidTTY($0) }
        guard !safeTtys.isEmpty else {
            completion(0, 0, nil)
            return
        }

        let ttyList = safeTtys.map { "\"\($0)\"" }.joined(separator: ", ")
        let script = """
            tell application "Terminal"
                set ttyList to {\(ttyList)}
                set out to ""
                repeat with w in windows
                    try
                        repeat with t in tabs of w
                            if ttyList contains (tty of t) then
                                set b to bounds of w
                                set out to out & (tty of t) & "|" & (id of w) & "|" & (item 1 of b) & "|" & (item 2 of b) & "|" & (item 3 of b) & "|" & (item 4 of b) & linefeed
                            end if
                        end repeat
                    end try
                end repeat
                return out
            end tell
            """

        Osascript.run(script) { result in
            switch result {
            case .success(let output):
                let plan = planTileWindows(records: parseTerminalWindowList(output), orderedTtys: safeTtys)
                tileWindows(plan: plan, completion: completion)
            case .failure(let failure):
                let message = failure.isAutomationDenied
                    ? "Terminal automation blocked (System Settings → Automation)"
                    : "Couldn't query Terminal windows"
                completion(0, 0, message)
            }
        }
    }

    private static func tileWindows(
        plan: [TerminalWindowRecord],
        completion: @MainActor @Sendable (Int, Int, String?) -> Void
    ) {
        guard !plan.isEmpty else {
            completion(0, 0, nil)
            return
        }
        // Fetch each AX window's id and frame once — both are cross-process
        // calls that must not be repeated per planned window.
        let axWindows = terminalWindowElements().map { (element: $0, id: $0.windowId, frame: $0.frame) }

        var targets: [(window: WindowElement, frame: CGRect)] = []
        var skipped = 0
        for planned in plan {
            let match = axWindows.first { ax in
                if let plannedId = planned.windowId, let axId = ax.id {
                    return plannedId == axId
                }
                return !ax.frame.isNull && approxEqual(ax.frame, planned.frame)
            }
            guard let match else {
                // Terminal sees the window but AX doesn't — usually another
                // Space, whose windows the AX API doesn't vend.
                skipped += 1
                continue
            }
            if !(targets.contains { $0.window.isSameElement(as: match.element) }) {
                targets.append((match.element, match.frame))
            }
        }
        guard !targets.isEmpty,
              let visible = visibleScreenRect(for: targets[0].frame) else {
            completion(0, skipped, nil)
            return
        }

        let cells = gridCells(count: targets.count, in: visible)
        for (target, cell) in zip(targets, cells) {
            target.window.unminimizeIfNeeded()
            target.window.setFrame(cell)
        }
        // Applied frames are read back after setting: Terminal quantizes
        // resizes to its character-cell grid, and the repeat-action guard
        // compares against the frames windows really have.
        recordAction(
            previous: targets,
            applied: targets.map { ($0.window, $0.window.frame) }
        )
        terminalApp?.activate()
        completion(targets.count, skipped, nil)
    }
}
