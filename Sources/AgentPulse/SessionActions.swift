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

    // MARK: - Go to Terminal

    func goToTerminal(key: String) {
        attachToSession(key: key)
    }

    /// Opens the session whose banner was clicked. `notified` is the session
    /// as it was when the banner appeared, used once it has left the list.
    func openFromNotification(key: String, notified: Session?) {
        guard let session = store.sessions[key] ?? notified else { return }
        attach(to: session, key: key)
    }

    private enum AttachScriptResult {
        case found(CGWindowID?)
        case notFound
    }

    /// Selects and raises the session's Terminal tab if it still exists,
    /// otherwise opens a new Terminal window at the session's directory.
    /// `handle` receives the resulting window's CGWindowID on the main
    /// thread (nil when it couldn't be determined).
    private func attachToSession(
        key: String,
        then handle: @escaping @MainActor @Sendable (CGWindowID?) -> Void = { _ in }
    ) {
        attach(to: store.sessions[key], key: key, then: handle)
    }

    private func attach(
        to session: Session?,
        key: String,
        then handle: @escaping @MainActor @Sendable (CGWindowID?) -> Void = { _ in }
    ) {
        // Try TTY attach for any status — the AppleScript's "not found" path
        // gracefully falls back to openTerminalAt if the window actually is gone.
        switch resolveAttachAction(session: session, sessionKey: key) {
        case .openTerminal(let dir):
            openTerminalAt(dir, then: handle)
        case .activateWindow(let tty):
            let fallbackDir = session?.directory ?? key
            runAttachScript(tty: tty) { [weak self] result in
                switch result {
                case .found(let windowId):
                    handle(windowId)
                case .notFound:
                    self?.openTerminalAt(fallbackDir, then: handle)
                }
            }
        }
    }

    /// Runs the AppleScript that selects and raises the Terminal tab for
    /// `tty`. Reports the raised window's id (Terminal's AppleScript window
    /// id is its CGWindowID) so callers can address that exact window.
    private func runAttachScript(tty: String, completion: @escaping @MainActor @Sendable (AttachScriptResult) -> Void) {
        let script = """
            tell application "Terminal"
                repeat with w in windows
                    try
                        repeat with t in tabs of w
                            if tty of t is "\(tty)" then
                                set selected tab of w to t
                                set frontmost of w to true
                                activate
                                return "found:" & (id of w)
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

    private func openTerminalAt(
        _ path: String,
        then handle: @escaping @MainActor @Sendable (CGWindowID?) -> Void = { _ in }
    ) {
        Osascript.run(openTerminalScript, values: [terminalCommand(directory: path)]) { result in
            guard case .success(let output) = result else {
                handle(nil)
                return
            }
            handle(CGWindowID(output.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
    }

    // MARK: - Window Snapping (Accessibility API, technique from Rectangle)

    /// Attaches to the session's Terminal tab (or opens a fresh window),
    /// then moves/resizes that exact window, addressed by its CGWindowID.
    /// If Accessibility permission is missing, the system prompt is shown
    /// and the snap runs once granted (bounded — see withAccessibility).
    func snapTerminal(key: String, position: SnapPosition) {
        WindowControl.withAccessibility { [weak self] in
            self?.attachToSession(key: key) { windowId in
                WindowControl.snapTerminalWindow(withId: windowId, to: position, fallbackToFocused: true)
            }
        }
    }

    /// True when at least one tracked session has a window we could tile.
    var hasTileableSessions: Bool {
        store.sessions.values.contains { session in
            session.tty.map { isValidTTY($0) } == true
        }
    }

    /// Tiles every window hosting a tracked session into a grid, in triage
    /// order: waiting sessions top-left, then done, then running — the grid
    /// reads as "what demands me most". Re-clicking Tile re-sorts by the
    /// current statuses. `completion` receives (tiled, skipped, errorMessage).
    /// `completion` receives (tiled, skippedByAX, droppedByCap, errorMessage):
    /// - tiled: windows actually moved
    /// - skippedByAX: windows seen by Terminal but not vended by AX (other Space)
    /// - droppedByCap: sessions beyond the tile cap and never asked to tile
    /// - errorMessage: non-nil when the Terminal query itself failed
    func tileSessionWindows(completion: @escaping @MainActor @Sendable (Int, Int, Int, String?) -> Void) {
        WindowControl.withAccessibility({ [weak self] in
            guard let self else { return }
            let ordering = orderedTileOrdering(
                sessions: self.store.sessions.map { $0 },
                pinnedSessions: self.store.settings.pinnedSessions,
                championSession: self.store.settings.championSession
            )
            guard !ordering.ttys.isEmpty else {
                completion(0, 0, ordering.droppedByCap, nil)
                return
            }
            WindowControl.tileTerminalWindows(ttys: ordering.ttys) { tiled, skipped, error in
                completion(tiled, skipped, ordering.droppedByCap, error)
            }
        }, onUnavailable: {
            completion(0, 0, 0, "Accessibility permission needed")
        })
    }

    /// Puts the windows touched by the last snap/tile back where they were.
    func restoreWindowLayout() {
        WindowControl.withAccessibility {
            WindowControl.restoreLastLayout()
        }
    }

    // MARK: - Pin / Unpin

    func togglePin(key: String) {
        store.togglePin(key)
    }

    func isPinned(key: String) -> Bool {
        store.settings.pinnedSessions.contains(key)
    }

    // MARK: - Champion (Focus Session)

    /// True when `key` is the current champion.
    func isChampion(key: String) -> Bool {
        store.settings.championSession == key
    }

    /// Toggle champion status for `key`: if already champion, clear; else
    /// become the sole champion (replacing any previous).
    func toggleChampion(key: String) {
        store.setChampion(isChampion(key: key) ? nil : key)
    }

    // MARK: - Dismiss

    func dismissSession(key: String) {
        store.removeSessions([key])
    }

    // MARK: - Copy

    func copySessionId(key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
    }

    func copyPath(key: String) {
        let path = store.sessions[key]?.directory ?? store.sessions[key]?.name ?? key
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    // MARK: - Resume (History)

    private func isValidSessionId(_ id: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    func resumeSession(directory: String, sessionId: String) {
        launchResumeScript(directory: directory, sessionId: sessionId, extraFlags: "")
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
        openTerminalAt(directory)
    }

    // MARK: - Worktree

    func createWorktree(directory: String) {
        WorktreeManager().branchFromSession(directory: directory)
    }
}
