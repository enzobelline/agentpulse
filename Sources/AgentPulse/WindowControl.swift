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

// MARK: - Failures

/// Why windows can't be read or moved right now. Permission can go away
/// partway through an action: macOS 27.3 lets users choose to be asked every
/// time. Other AX errors concern one window, for example a closed one.
enum AccessFailure: Error {
    case refused
    case noResponse

    init?(_ error: AXError) {
        switch error {
        case .apiDisabled: self = .refused
        // Without permission the error isn't always apiDisabled.
        case .cannotComplete: self = AXIsProcessTrusted() ? .noResponse : .refused
        default: return nil
        }
    }

    var message: String {
        switch self {
        case .refused:
            "\(windowControlPermissionName(on: ProcessInfo.processInfo.operatingSystemVersion)) permission needed"
        case .noResponse:
            "Terminal didn't respond"
        }
    }
}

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
        read(attribute).value
    }

    func read(_ attribute: NSAccessibility.Attribute) -> (value: AnyObject?, failure: AccessFailure?) {
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value)
        return (error == .success ? value : nil, AccessFailure(error))
    }

    func readWrapped<T>(_ attribute: NSAccessibility.Attribute) -> Result<T?, AccessFailure> {
        let (value, failure) = read(attribute)
        if let failure { return .failure(failure) }
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return .success(nil) }
        return .success((value as! AXValue).toValue())
    }

    @discardableResult
    func setValue(_ attribute: NSAccessibility.Attribute, _ value: AnyObject) -> AccessFailure? {
        AccessFailure(AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value))
    }

    func setWrappedValue<T>(_ attribute: NSAccessibility.Attribute, _ value: T, _ type: AXValueType) -> AccessFailure? {
        guard let axValue = AXValue.from(value: value, type: type) else { return nil }
        return setValue(attribute, axValue)
    }

    func getPid() -> pid_t? {
        var pid = pid_t(0)
        guard AXUIElementGetPid(self, &pid) == .success else { return nil }
        return pid
    }
}

// MARK: - Window element (slimmed-down port of Rectangle's AccessibilityElement)

final class WindowElement: Equatable {
    private let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }

    var windowId: CGWindowID? {
        var id = CGWindowID(0)
        guard _AXUIElementGetWindow(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    /// Frame in CG coordinates (origin at the top-left of the primary
    /// display), or nil when the window is closed. Each read is a
    /// cross-process AX round-trip — cache it when looping over windows.
    ///
    /// A failure comes from the read that failed. Asking again to find out why
    /// could succeed, and a refused window would then look closed.
    func readFrame() -> Result<CGRect?, AccessFailure> {
        do {
            guard let position: CGPoint = try element.readWrapped(.position).get(),
                  let size: CGSize = try element.readWrapped(.size).get() else { return .success(nil) }
            return .success(CGRect(origin: position, size: size))
        } catch {
            // Once Terminal has quit, its windows are closed, not unreachable.
            guard let pid = element.getPid(), kill(pid, 0) == 0 else { return .success(nil) }
            return .failure(error)
        }
    }

    /// The frame, or nil when it can't be read for any reason.
    var frame: CGRect? {
        try? readFrame().get()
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
    ///
    /// Stops at the first call macOS or Terminal doesn't answer, and returns
    /// why. The window may then have been moved partway.
    @discardableResult
    func setFrame(_ frame: CGRect) -> AccessFailure? {
        let app = appElement
        let hadEnhancedUI = app?.getValue(.enhancedUserInterface) as? Bool ?? false
        if hadEnhancedUI {
            app?.setValue(.enhancedUserInterface, kCFBooleanFalse)
        }

        let failure = element.setWrappedValue(.size, frame.size, .cgSize)
            ?? element.setWrappedValue(.position, frame.origin, .cgPoint)
            ?? element.setWrappedValue(.size, frame.size, .cgSize)

        if hadEnhancedUI {
            app?.setValue(.enhancedUserInterface, kCFBooleanTrue)
        }
        return failure
    }

    static func == (lhs: WindowElement, rhs: WindowElement) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

// MARK: - Observable layout state

/// Published window-control state the popover can observe, so button
/// visibility doesn't depend on unrelated re-renders.
@MainActor
@Observable
final class WindowLayoutState {
    static let shared = WindowLayoutState()
    /// Title of the Undo button, or nil when there is nothing to undo.
    fileprivate(set) var restoreTitle: String?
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
    /// click order. Kept short-lived: the poll gives up after 60s so a
    /// grant minutes later can't replay a long-forgotten click.
    private static var pendingActions: [(action: @MainActor () -> Void, onUnavailable: @MainActor () -> Void)] = []

    /// Runs `action` if Accessibility permission is granted. Otherwise shows
    /// the system prompt and polls for the grant for up to 60s, running every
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
        poll(every: 1, attempts: 60, step: {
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

    /// `withAccessibility` for async callers: false if it wasn't granted.
    static func requestAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            withAccessibility({ continuation.resume(returning: true) },
                              onUnavailable: { continuation.resume(returning: false) })
        }
    }

    // MARK: Terminal lookup

    private static var terminalApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: terminalBundleId).first
    }

    private static func terminalWindowElements() -> Result<[WindowElement], AccessFailure> {
        guard let app = terminalApp else { return .success([]) }
        let result = AXUIElementCreateApplication(app.processIdentifier).read(.windows)
        if let failure = result.failure { return .failure(failure) }
        return .success((result.value as? [AXUIElement] ?? []).map(WindowElement.init))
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

    // MARK: Layout history (Rectangle's restore concept)

    /// Where the user had each window before AgentPulse moved it, so one bad
    /// click is reversible. The rules live in LayoutHistory (AgentPulseLib).
    private static var layoutHistory = LayoutHistory<WindowElement>()

    private static func recordAction(_ moves: [LayoutHistory<WindowElement>.Move], as arrangement: Arrangement) {
        layoutHistory.record(moves, as: arrangement)
        WindowLayoutState.shared.restoreTitle = layoutHistory.restoreTitle
    }

    /// Switches between the user's layout and the arranged one. Returns why if
    /// some windows couldn't be moved; those are tried again next time.
    static func restoreLastLayout() -> AccessFailure? {
        var failure: AccessFailure?
        layoutHistory.restore(
            currentFrame: { window in
                // After one failure the rest would fail too, each after a wait.
                guard failure == nil else { return .unreachable }
                switch window.readFrame() {
                case .success(let frame?): return .frame(frame)
                case .success(nil): return .closed
                case .failure(let reason):
                    failure = reason
                    return .unreachable
                }
            },
            setFrame: { window, frame in
                failure = window.setFrame(frame)
                guard failure == nil else { return nil }
                return window.frame ?? frame
            }
        )
        WindowLayoutState.shared.restoreTitle = layoutHistory.restoreTitle
        terminalApp?.activate()
        return failure
    }

    /// Moves `window` and describes the move for `recordAction`, using the
    /// frame the window actually ended up with, not the one we asked for —
    /// Terminal quantizes resizes to its character-cell grid (verified live:
    /// requested 756x894, got 755x880), and the repeat-action guard compares
    /// against real frames. A window moved partway is described too, so
    /// Restore can undo it.
    private static func move(
        _ window: WindowElement, from before: CGRect, to target: CGRect
    ) -> (move: LayoutHistory<WindowElement>.Move, failure: AccessFailure?) {
        window.unminimizeIfNeeded()
        let failure = window.setFrame(target)
        if let after = window.frame {
            return (.init(window: window, before: before, after: after), failure)
        }
        return failure == nil
            ? (.init(window: window, before: before, after: target), nil)
            : (.init(window: window, before: before, interruptedOnTheWayTo: target), failure)
    }

    // MARK: Snap

    private static func applySnap(_ window: WindowElement, to position: SnapPosition) -> AccessFailure? {
        let current: CGRect
        switch window.readFrame() {
        case .success(let frame?): current = frame
        case .success(nil): return nil
        case .failure(let failure): return failure
        }
        guard let visible = visibleScreenRect(for: current) else { return nil }
        let target = position.rect(in: visible, windowFrame: current)
        let (move, failure) = move(window, from: current, to: target)
        recordAction([move], as: .snap)
        terminalApp?.activate()
        return failure
    }

    /// Snaps the Terminal window with the given CGWindowID, polling briefly
    /// for it to appear in the AX window list (a just-created or
    /// just-raised window can lag). Call it only after raising the window:
    /// when ids can't be compared, Terminal's focused window is used. A
    /// focused window with a different id is never moved. `onFailure` receives
    /// the reason, or nil when the window couldn't be found.
    static func snapTerminalWindow(
        withId windowId: CGWindowID?,
        to position: SnapPosition,
        onFailure: @escaping @MainActor (AccessFailure?) -> Void
    ) {
        func snap(_ window: WindowElement) {
            if let failure = applySnap(window, to: position) { onFailure(failure) }
        }
        guard let windowId else {
            guard let window = focusedTerminalWindowElement() else { return onFailure(nil) }
            snap(window)
            return
        }
        var lastFailure: AccessFailure?
        poll(every: 0.3, attempts: 10, step: {
            switch terminalWindowElements() {
            case .success(let windows):
                lastFailure = nil
                guard let window = windows.first(where: { $0.windowId == windowId }) else { return false }
                snap(window)
                return true
            case .failure(.refused):
                onFailure(.refused)
                return true
            case .failure(let failure):
                lastFailure = failure // Terminal may still be starting
                return false
            }
        }, onTimeout: {
            guard let window = focusedTerminalWindowElement(), window.windowId == nil else { return onFailure(lastFailure) }
            snap(window)
        })
    }

    /// Asks Terminal which windows show `ttys`, and where they are. Needs only
    /// the Automation permission, and sees windows on every Space. If Terminal
    /// isn't running it has none, and asking would launch it.
    static func queryWindows(
        ttys: [String],
        completion: @escaping @MainActor @Sendable (Result<[TerminalWindowRecord], Osascript.Failure>) -> Void
    ) {
        let safeTtys = ttys.filter { isValidTTY($0) }
        guard !safeTtys.isEmpty, terminalApp != nil else { return completion(.success([])) }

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

        Osascript.run(script) { completion($0.map(parseTerminalWindowList)) }
    }

    // MARK: Place

    /// Moves windows to saved frames. Repeats the search up to `attempts`
    /// times, because a new window can take a moment to appear. `undoable` is
    /// false for windows that had no place of the user's own before.
    ///
    /// Returns the windows that weren't found (usually on another Space), and
    /// why if macOS or Terminal stopped the action.
    static func place(
        _ placements: [WindowPlacement], attempts: Int, undoable: Bool
    ) async -> (notFound: [WindowPlacement], failure: AccessFailure?) {
        let screens = NSScreen.screens.map { flipped($0.visibleFrame) }
        var remaining = placements
        var moves: [LayoutHistory<WindowElement>.Move] = []
        var failure: AccessFailure?
        defer { if undoable, !moves.isEmpty { recordAction(moves, as: .workspace) } }

        for attempt in 1...max(attempts, 1) {
            if attempt > 1 { try? await Task.sleep(for: .milliseconds(300)) }
            switch terminalWindowElements() {
            case .failure(.refused):
                return (remaining, .refused)
            case .failure(let reason):
                failure = reason // Terminal may still be starting
                continue
            case .success(let windows):
                failure = nil
                for window in windows {
                    guard let id = window.windowId,
                          let index = remaining.firstIndex(where: { $0.windowId == id }) else { continue }
                    let current: CGRect
                    switch window.readFrame() {
                    case .success(let frame?): current = frame
                    case .success(nil): continue
                    case .failure(let reason): return (remaining, reason)
                    }
                    let target = reachableFrame(remaining.remove(at: index).frame, on: screens)
                    if framesMatch(current, target) {
                        window.unminimizeIfNeeded()
                        continue
                    }
                    let result = move(window, from: current, to: target)
                    moves.append(result.move)
                    if let reason = result.failure { return (remaining, reason) }
                }
            }
            if remaining.isEmpty { break }
        }
        // Nothing had to move, but undoing an older action would now break up
        // the restored layout. After a failure that action can still be undone.
        if undoable, moves.isEmpty, failure == nil { recordAction([], as: .workspace) }
        return (remaining, failure)
    }

    static func activateTerminal() {
        terminalApp?.activate()
    }

    // MARK: Tile

    /// Tiles the Terminal windows hosting `ttys` into a grid, in the given
    /// order (pass session-priority order so the layout is deterministic).
    /// The AppleScript reports every matching tab with its window's id, the
    /// pure planner in AgentPulseLib dedupes windows and ranks each by its
    /// best-priority session, and windows resolve to AX elements by
    /// CGWindowID (frame matching only as fallback).
    ///
    /// `completion` receives (tiled, skipped, droppedByCap, errorMessage) on
    /// the main thread. `skipped` and `droppedByCap` are described on
    /// `TileTargets`; `errorMessage` is non-nil when a permission is
    /// missing or Terminal didn't answer, even if some windows were tiled.
    static func tileTerminalWindows(
        ttys: [String],
        completion: @escaping @MainActor @Sendable (Int, Int, Int, String?) -> Void
    ) {
        let safeTtys = ttys.filter { isValidTTY($0) }
        guard !safeTtys.isEmpty else {
            completion(0, 0, 0, nil)
            return
        }

        queryWindows(ttys: safeTtys) { result in
            switch result {
            case .success(let records):
                let plan = planTileWindows(records: records, orderedTtys: safeTtys)
                tileWindows(plan: plan, completion: completion)
            case .failure(let failure):
                let message = failure.isAutomationDenied
                    ? "Terminal automation blocked (System Settings → Automation)"
                    : "Couldn't query Terminal windows"
                completion(0, 0, 0, message)
            }
        }
    }

    private static func tileWindows(
        plan: [TerminalWindowRecord],
        completion: @MainActor @Sendable (Int, Int, Int, String?) -> Void
    ) {
        guard !plan.isEmpty else {
            completion(0, 0, 0, nil)
            return
        }
        // Fetch each AX window's id and frame once — both are cross-process
        // calls that must not be repeated per planned window.
        let elements: [WindowElement]
        switch terminalWindowElements() {
        case .success(let windows): elements = windows
        case .failure(let failure): return completion(0, 0, 0, failure.message)
        }
        var axWindows: [(element: WindowElement, id: CGWindowID?, frame: CGRect)] = []
        for element in elements {
            switch element.readFrame() {
            case .success(let frame?): axWindows.append((element, element.windowId, frame))
            case .success(nil): continue
            // Nothing has moved yet, and without this frame Restore couldn't
            // put the window back.
            case .failure(let failure): return completion(0, 0, 0, failure.message)
            }
        }

        // Terminal can see a window that AX doesn't — usually one on another
        // Space, whose windows the AX API doesn't vend.
        let selection = tileTargets(plan: plan) { planned in
            axWindows.first { ax in
                if let plannedId = planned.windowId, let axId = ax.id {
                    return plannedId == axId
                }
                return framesMatch(ax.frame, planned.frame)
            }?.element
        }
        let targets = selection.windows.compactMap { window in
            axWindows.first { $0.element == window }
        }
        guard !targets.isEmpty,
              let visible = visibleScreenRect(for: targets[0].frame) else {
            completion(0, selection.skipped, 0, nil)
            return
        }

        let cells = gridCells(count: targets.count, in: visible)
        guard !cells.isEmpty else {
            return completion(0, selection.skipped, 0, "Only 1 window on this Space")
        }
        var moves: [LayoutHistory<WindowElement>.Move] = []
        var failure: AccessFailure?
        for (target, cell) in zip(targets, cells) where failure == nil {
            let result = move(target.element, from: target.frame, to: cell)
            moves.append(result.move)
            failure = result.failure
        }
        recordAction(moves, as: .tile)
        terminalApp?.activate()
        completion(moves.count, selection.skipped, selection.droppedByCap, failure?.message)
    }
}
