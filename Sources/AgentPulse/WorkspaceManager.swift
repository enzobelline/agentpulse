import Foundation
import Observation
import AgentPulseLib

// MARK: - Models

struct WorkspaceSession: Codable {
    var sessionId: String
    var directory: String
    var displayName: String?
    var promptTimeline: [String]?
    /// Where the session's Terminal window was, in CG coordinates. Nil for
    /// sessions outside Terminal and workspaces saved by older versions.
    var windowFrame: CGRect?
    /// True if the session was running without a terminal, inside an app such
    /// as T3. Nil if that isn't certain, and in older workspaces.
    var ranWithoutTerminal: Bool?
    /// See `Session.t3Thread`. Nil in older workspaces.
    var t3Thread: String?
}

struct WorkspaceSnapshot: Codable, Identifiable {
    var id: String  // UUID
    var name: String
    var createdAt: TimeInterval
    var sessions: [WorkspaceSession]
    /// True once Terminal was asked for window positions, so a session
    /// without one isn't in Terminal. Nil if it couldn't be asked, and in
    /// workspaces saved by older versions.
    var positionsRecorded: Bool?
}

struct WorkspaceFile: Codable {
    var workspaces: [WorkspaceSnapshot]
}

// MARK: - Manager

@MainActor
@Observable
final class WorkspaceManager {
    static let shared = WorkspaceManager()

    /// Goes up with every write, so an open list can reload.
    private(set) var changeCount = 0

    private let filePath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.claude/agentpulse-workspaces.json"
    }()

    // MARK: - CRUD

    func loadAll() -> [WorkspaceSnapshot] {
        guard FileManager.default.fileExists(atPath: filePath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
              let file = try? JSONDecoder().decode(WorkspaceFile.self, from: data) else {
            return []
        }
        return file.workspaces.sorted { $0.createdAt > $1.createdAt }
    }

    /// Saves at once, then adds window positions when Terminal reports them,
    /// so a slow or refused answer can't cost the user the workspace.
    /// `onPositionsUnavailable` is called if Terminal can't be asked.
    func save(
        sessions: [String: Session],
        onPositionsUnavailable: @escaping @MainActor @Sendable () -> Void
    ) {
        var workspaces = loadAll()

        let snapshot = WorkspaceSnapshot(
            id: UUID().uuidString,
            name: defaultName(),
            createdAt: Date().timeIntervalSince1970,
            sessions: sessions.map { key, session in
                WorkspaceSession(
                    sessionId: key,
                    directory: session.directory ?? session.name,
                    displayName: session.displayName,
                    promptTimeline: session.promptTimeline,
                    ranWithoutTerminal: Self.runsWithoutTerminal(session) ? true : nil,
                    t3Thread: session.t3Thread
                )
            }
        )

        workspaces.insert(snapshot, at: 0)
        persist(workspaces)

        let ttys = sessions.compactMapValues { $0.tty?.trimmingCharacters(in: .whitespaces) }
        WindowControl.queryWindows(ttys: Array(ttys.values)) { [self] result in
            guard case .success(let windows) = result else { return onPositionsUnavailable() }
            var workspaces = loadAll()
            guard let index = workspaces.firstIndex(where: { $0.id == snapshot.id }) else { return }
            for i in workspaces[index].sessions.indices {
                guard let tty = ttys[workspaces[index].sessions[i].sessionId] else { continue }
                workspaces[index].sessions[i].windowFrame = windows.first { $0.tty == tty }?.frame
            }
            workspaces[index].positionsRecorded = true
            persist(workspaces)
        }
    }

    func rename(id: String, newName: String) {
        var workspaces = loadAll()
        if let idx = workspaces.firstIndex(where: { $0.id == id }) {
            workspaces[idx].name = newName
            persist(workspaces)
        }
    }

    func delete(id: String) {
        var workspaces = loadAll()
        workspaces.removeAll { $0.id == id }
        persist(workspaces)
    }

    // MARK: - Restore

    private var isRestoring = false
    private var recentlyOpened = RecentlyOpened()

    /// Resumes the sessions that have ended and puts every window back where
    /// it was saved. Sessions Claude is still running aren't opened again.
    func restore(_ snapshot: WorkspaceSnapshot, using actions: SessionActions) {
        // A second click would resume sessions that are only just starting.
        guard !isRestoring else { return }
        isRestoring = true
        Task { @MainActor in
            defer { isRestoring = false }
            let problem = await performRestore(snapshot, using: actions)
            WindowControl.activateTerminal()
            if let problem { SessionActions.showError("Workspace Not Fully Restored", problem) }
        }
    }

    /// Returns what to tell the user if something couldn't be restored.
    private func performRestore(_ snapshot: WorkspaceSnapshot, using actions: SessionActions) async -> String? {
        let running = await runningSessions(actions.store.sessions)
        let query = await withCheckedContinuation { continuation in
            let ttys = snapshot.sessions.compactMap { running[$0.sessionId] ?? nil }
            WindowControl.queryWindows(ttys: ttys) { continuation.resume(returning: $0) }
        }
        let windows: [TerminalWindowRecord]
        switch query {
        case .success(let records): windows = records
        case .failure(let failure): return failure.message
        }
        // The list may have loaded this before Save added the positions.
        let snapshot = loadAll().first { $0.id == snapshot.id } ?? snapshot
        let plan = planWorkspaceRestore(
            sessions: snapshot.sessions.map { ($0.sessionId, $0.windowFrame) },
            running: running, windows: windows, justOpened: recentlyOpened.ids(),
            withoutTerminal: Set(snapshot.sessions.filter {
                $0.ranWithoutTerminal == true || $0.t3Thread != nil
            }.map(\.sessionId)))
        if plan.onlyLeavesAlone {
            return "Its sessions ran in another app, not in Terminal. Continue them there."
        }

        // Reopen first: that needs no window permission, so waiting for the
        // user to grant it can't hold it up.
        var opened: [WindowPlacement] = []
        for id in plan.reopen {
            guard let session = snapshot.sessions.first(where: { $0.sessionId == id }) else { continue }
            switch await actions.resumeInNewWindow(directory: session.directory, sessionId: id) {
            case .success(let windowId):
                recentlyOpened.add(id)
                if let windowId, let frame = session.windowFrame {
                    opened.append(WindowPlacement(windowId: windowId, frame: frame))
                }
            case .failure(let failure):
                return failure.message
            }
        }

        guard !plan.placements.isEmpty || !opened.isEmpty else { return nil }
        guard await WindowControl.requestAccess() else {
            return "\(AccessFailure.refused.message) to put windows back in place."
        }
        let existing = await WindowControl.place(plan.placements, attempts: 1, undoable: true)
        if let failure = existing.failure { return "\(failure.message). Some windows weren't moved." }
        let new = await WindowControl.place(opened, attempts: 10, undoable: false)
        if let failure = new.failure { return "\(failure.message). Some windows weren't moved." }
        let missed = outOfPlace(existing.notFound, windows: windows).count + new.notFound.count
        guard missed > 0 else { return nil }
        return missed == 1
            ? "1 window wasn't moved. It may be on another Space."
            : "\(missed) windows weren't moved. They may be on another Space."
    }

    /// Both the hook and the process itself must say so: a wrong answer would
    /// stop Restore All from reopening the session.
    private static func runsWithoutTerminal(_ session: Session) -> Bool {
        guard session.tty == nil, let pid = session.pid,
              isProcessAlive(pid, lastSeen: session.updatedAt) else { return false }
        return terminalOfProcess(pid) == nil
    }

    /// Sessions that are still running, with their TTY. Claude knows about
    /// those that have left the list. If it can't say, the hook's own copy of
    /// each open session does.
    private func runningSessions(_ listed: [String: Session]) async -> [String: String?] {
        var pids = listed.compactMapValues { session in
            session.pid.flatMap { isProcessAlive($0, lastSeen: session.updatedAt) ? $0 : nil }
        }
        pids.merge(await ClaudeStatusPoller.runningPids() ?? SessionHistory.shared.runningPids()) { $1 }
        return pids.mapValues { terminalOfProcess($0) }
    }

    // MARK: - Helpers

    private func defaultName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h:mm a"
        return formatter.string(from: Date())
    }

    private func persist(_ workspaces: [WorkspaceSnapshot]) {
        let file = WorkspaceFile(workspaces: workspaces)
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? data.write(to: URL(fileURLWithPath: filePath), options: .atomic)
        changeCount += 1
    }

    // MARK: - Relative Time

    static func relativeTime(_ timestamp: TimeInterval) -> String {
        let now = Date().timeIntervalSince1970
        let seconds = Int(now - timestamp)

        if seconds < 60 { return "just now" }

        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }

        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }

        let days = hours / 24
        if days < 7 { return "\(days)d ago" }

        let weeks = days / 7
        if weeks < 4 { return "\(weeks)w ago" }

        let months = days / 30
        if months < 12 { return "\(months)mo ago" }

        return "\(days / 365)y ago"
    }
}
