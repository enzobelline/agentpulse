import AppKit
import AgentPulseLib

/// Encapsulates session actions that require AppKit (osascript, pasteboard, alerts).
/// Called from SwiftUI views via closures.
@MainActor
final class SessionActions {
    let store: SessionStore

    init(store: SessionStore) {
        self.store = store
    }

    // MARK: - Open Session

    /// Goes to the session's Terminal tab, or its thread in T3.
    func openSession(key: String) {
        // The row may have gone while its menu was open
        if let thread = keptThreadId(key) { return openT3Thread(thread) }
        attachToSession(key: key)
    }

    func openT3Thread(_ thread: String) {
        let environment = (try? String(contentsOfFile: Constants.t3EnvironmentFile, encoding: .utf8)) ?? ""
        guard let link = t3ThreadLink(environment: environment, thread: thread),
              NSWorkspace.shared.open(link) else {
            Self.showError("Couldn't Open T3", "Open the thread from T3 itself.")
            return
        }
        store.t3Threads.markOpened(thread)
    }

    /// Opens the session whose banner was clicked. `notified` is the session
    /// as it was when the banner appeared, used once it has left the list.
    func openFromNotification(key: String, notified: Session?) {
        guard let session = store.sessions[key] ?? notified else {
            // The app has restarted since. T3 may have ended an idle thread's
            // Claude by now, but the thread itself is still there.
            if let thread = SessionHistory.shared.load().first(where: { $0.sessionId == key })?.t3Thread {
                openT3Thread(thread)
            }
            return
        }
        attach(to: session, key: key)
    }

    private enum AttachScriptResult {
        case found(CGWindowID?)
        case notFound
    }

    /// Selects and raises the session's Terminal tab if it still exists,
    /// otherwise opens a new Terminal window that resumes the session, or just
    /// goes to its directory if Claude is still running somewhere else.
    /// A T3 thread opens in T3 instead, and `handle` isn't called.
    /// `handle` receives the resulting window's CGWindowID on the main
    /// thread (nil when it couldn't be determined), or the failure when no
    /// window could be raised or opened.
    private func attachToSession(
        key: String,
        then handle: @escaping @MainActor @Sendable (Result<CGWindowID?, Osascript.Failure>) -> Void = { _ in }
    ) {
        attach(to: store.sessions[key], key: key, then: handle)
    }

    private func attach(
        to session: Session?,
        key: String,
        then handle: @escaping @MainActor @Sendable (Result<CGWindowID?, Osascript.Failure>) -> Void = { _ in }
    ) {
        // Try TTY attach for any status — the AppleScript's "not found" path
        // gracefully falls back to openTerminal if the window actually is gone.
        switch resolveAttachAction(session: session, sessionKey: key) {
        case .openTerminal(let dir):
            openTerminal(running: terminalCommand(directory: dir), then: handle)
        case .openT3Thread(let thread):
            openT3Thread(thread)
        case .activateWindow(let tty):
            runAttachScript(tty: tty) { [weak self] result in
                switch result {
                case .found(let windowId):
                    handle(.success(windowId))
                case .notFound:
                    self?.openTerminal(running: reopenCommand(session: session, sessionKey: key), then: handle)
                }
            }
        }
    }

    /// Runs the AppleScript that selects and raises the Terminal tab for
    /// `tty`. Reports the raised window's id (Terminal's AppleScript window
    /// id is its CGWindowID) so callers can address that exact window. The id
    /// is read first: `w` means "window N", and raising a window renumbers them.
    private func runAttachScript(tty: String, completion: @escaping @MainActor @Sendable (AttachScriptResult) -> Void) {
        let script = """
            tell application "Terminal"
                repeat with w in windows
                    try
                        repeat with t in tabs of w
                            if tty of t is "\(tty)" then
                                set windowId to id of w
                                set selected tab of w to t
                                set frontmost of w to true
                                activate
                                return "found:" & windowId
                            end if
                        end repeat
                    end try
                end repeat
                return "not found"
            end tell
            """
        Osascript.run(script) { result in
            guard case .success(let output) = result else {
                completion(.notFound)
                return
            }
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("found") {
                completion(.found(trimmed.split(separator: ":").last.flatMap { CGWindowID($0) }))
            } else {
                completion(.notFound)
            }
        }
    }

    private func openTerminal(
        running command: String,
        then handle: @escaping @MainActor @Sendable (Result<CGWindowID?, Osascript.Failure>) -> Void = { _ in }
    ) {
        Osascript.run(openTerminalScript, values: [command]) { result in
            handle(result.map { CGWindowID($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        }
    }

    // MARK: - Window Snapping (Accessibility API, technique from Rectangle)

    /// Attaches to the session's Terminal tab (or opens a fresh window),
    /// then moves/resizes that exact window, addressed by its CGWindowID.
    /// If Accessibility permission is missing, the system prompt is shown
    /// and the snap runs once granted (bounded — see withAccessibility).
    /// If the window can't be reached, nothing moves and the user is told why.
    func snapTerminal(key: String, position: SnapPosition) {
        WindowControl.withAccessibility({ [weak self] in
            self?.attachToSession(key: key) { result in
                switch result {
                case .success(let windowId):
                    WindowControl.snapTerminalWindow(withId: windowId, to: position) { failure in
                        Self.showError("Couldn't Snap Window", failure.map { "\($0.message)." }
                            ?? "The session's Terminal window couldn't be found.")
                    }
                case .failure(let failure):
                    Self.showError("Couldn't Snap Window", failure.message)
                }
            }
        }, onUnavailable: {
            Self.showError("Couldn't Snap Window", "\(AccessFailure.refused.message).")
        })
    }

    /// The popover closes before these actions run, so its footer can't show this.
    /// Runs from the run loop because a modal alert inside a main-queue block
    /// would hold up session updates until it is dismissed.
    static func showError(_ title: String, _ message: String) {
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    /// True when at least one tracked session has a window we could tile.
    var hasTileableSessions: Bool {
        store.sessions.values.contains { session in
            session.tty.map { isValidTTY($0) } == true
        }
    }

    /// Tiles the windows hosting tracked sessions into a grid, in triage
    /// order: waiting sessions top-left, then done, then running — the grid
    /// reads as "what demands me most". Re-clicking Tile re-sorts by the
    /// current statuses.
    /// `completion` receives (tiled, skippedByAX, droppedByCap, errorMessage):
    /// - tiled: windows actually moved
    /// - skippedByAX: windows seen by Terminal but not vended by AX (other Space)
    /// - droppedByCap: windows left out because the grid was full
    /// - errorMessage: non-nil when a permission is missing or Terminal didn't answer
    func tileSessionWindows(completion: @escaping @MainActor @Sendable (Int, Int, Int, String?) -> Void) {
        WindowControl.withAccessibility({ [weak self] in
            guard let self else { return }
            let ttys = orderedTileTtys(
                sessions: self.store.sessions.map { $0 },
                pinnedSessions: self.store.settings.pinnedSessions,
                championSession: self.store.settings.championSession
            )
            WindowControl.tileTerminalWindows(ttys: ttys, completion: completion)
        }, onUnavailable: {
            completion(0, 0, 0, AccessFailure.refused.message)
        })
    }

    /// Puts the windows AgentPulse moved back where they were.
    /// `onFailure` receives a message when some couldn't be moved.
    func restoreWindowLayout(onFailure: @escaping @MainActor (String) -> Void) {
        WindowControl.withAccessibility({
            if let failure = WindowControl.restoreLastLayout() { onFailure(failure.message) }
        }, onUnavailable: {
            onFailure(AccessFailure.refused.message)
        })
    }

    // MARK: - New

    /// Whether "Mark as New" makes sense for a row without a label.
    func canMarkAsNew(_ row: Session) -> Bool {
        isFinished(row.status) && row.t3Thread.map(store.t3Threads.canMark) == true
    }

    func markAsNew(_ row: Session) {
        guard let thread = row.t3Thread else { return }
        store.t3Threads.markAsNew(thread, failed: row.status == "failed")
    }

    // MARK: - Pin / Unpin

    func togglePin(key: String) {
        store.togglePin(key)
    }

    // MARK: - Champion (Focus Session)

    /// True when `key` is the current champion.
    func isChampion(key: String) -> Bool {
        store.focusedKey(in: store.rows) == key
    }

    /// Toggle champion status for `key`: if already champion, clear; else
    /// become the sole champion (replacing any previous).
    func toggleChampion(key: String) {
        store.setChampion(isChampion(key: key) ? nil : key)
    }

    // MARK: - Dismiss

    /// Terminal sessions return with their next event, T3 threads with their
    /// next run.
    func dismissSession(key: String) {
        if let thread = store.sessions[key]?.t3Thread ?? keptThreadId(key), store.t3Threads.dismiss(thread) { return }
        store.removeSessions([key])
    }

    // MARK: - Copy

    func copySessionId(key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
    }

    func copyPath(key: String) {
        let session = store.rows[key]
        let path = session?.directory ?? session?.name ?? key
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    // MARK: - Resume (History)

    func resumeSession(directory: String, sessionId: String) {
        launchResumeScript(directory: directory, sessionId: sessionId, extraFlags: "")
    }

    /// Resumes a session in a new Terminal window and returns its window id.
    func resumeInNewWindow(directory: String, sessionId: String) async -> Result<CGWindowID?, Osascript.Failure> {
        guard isValidSessionId(sessionId) else { return .success(nil) }
        return await withCheckedContinuation { continuation in
            openTerminal(running: terminalCommand(directory: directory, then: "claude --resume \(sessionId)")) {
                continuation.resume(returning: $0)
            }
        }
    }

    func resumeSessionDangerous(directory: String, sessionId: String) {
        launchResumeScript(directory: directory, sessionId: sessionId,
                           extraFlags: " --dangerously-skip-permissions")
    }

    private func launchResumeScript(directory: String, sessionId: String, extraFlags: String) {
        guard isValidSessionId(sessionId) else { return }
        // Unique per session — workspace Restore All fires several resumes in
        // quick succession, and a shared path could be overwritten before
        // Terminal executes the earlier script.
        let tmpPath = NSTemporaryDirectory() + "agentpulse-resume-\(sessionId).command"
        let command = terminalCommand(directory: directory, then: "claude --resume \(sessionId)\(extraFlags)")
        let script = "#!/bin/bash\n\(command)\n"
        do {
            try script.write(toFile: tmpPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpPath)
            NSWorkspace.shared.open(URL(fileURLWithPath: tmpPath))
        } catch {}
    }

    func copyResumeCommand(directory: String, sessionId: String) {
        guard isValidSessionId(sessionId) else { return }
        let command = terminalCommand(directory: directory, then: "claude --resume \(sessionId)")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    // MARK: - Open New Session

    func openNewSession(directory: String) {
        openTerminal(running: terminalCommand(directory: directory))
    }

    // MARK: - Worktree

    func createWorktree(directory: String) {
        WorktreeManager().branchFromSession(directory: directory)
    }
}
