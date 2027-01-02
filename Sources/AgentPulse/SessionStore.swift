import Foundation
import Observation
import AgentPulseLib

// MARK: - Delegate

@MainActor
protocol SessionStoreDelegate: AnyObject {
    func sessionStoreDidUpdate()
}

// MARK: - SessionStore

@MainActor
@Observable
final class SessionStore {
    private(set) var sessions: [String: Session] = [:]
    var settings = Settings()
    let t3Threads = T3ThreadStore()

    /// What the list shows: the sessions, plus T3 threads whose Claude has
    /// been stopped. Anything that acts on a session uses `sessions` instead.
    var rows: [String: Session] { t3Threads.rows(with: sessions) }

    /// Keys of the pinned rows and of the focused one.
    func pinnedKeys(in rows: [String: Session]) -> [String] {
        pinnedRowKeys(rows, settings: settings, choices: t3Threads.choices ?? ThreadChoices())
    }

    func focusedKey(in rows: [String: Session]) -> String? {
        focusedRowKey(rows, settings: settings, choices: t3Threads.choices ?? ThreadChoices())
    }

    weak var delegate: SessionStoreDelegate?

    /// Shows a session's alert, with or without sound. Tests replace it.
    @ObservationIgnored var showBanner: (SessionAlert, String, Session, Bool) -> Void = { alert, key, session, withSound in
        NotificationManager.shared.postNotification(
            title: alert.title, body: alert.body, key: key, session: session,
            soundEnabled: withSound, soundName: alert.sound)
    }

    private var dispatchSource: DispatchSourceFileSystemObject?
    private var refreshTimer: Timer?
    private var lastMtime: TimeInterval = 0
    @ObservationIgnored private var permissionWatch = PermissionWatch()
    @ObservationIgnored private let claudePoller = ClaudeStatusPoller()
    @ObservationIgnored private var lastPermissionCheck = Date.distantPast
    @ObservationIgnored private var lastLeftoverCheck = Date.distantPast
    @ObservationIgnored private var hasLoaded = false
    /// Status changes of dismissed threads that haven't been alerted, by session.
    @ObservationIgnored private var heldAlerts: [String: (status: String, oldStatus: String?)] = [:]
    @ObservationIgnored private let file = StatusFileStore(path: Constants.statusFile, lockPath: Constants.lockFile)

    // MARK: - Load

    /// Returns false if the file exists but can't be read for now.
    @discardableResult
    func loadStatus() -> Bool {
        guard FileManager.default.fileExists(atPath: Constants.statusFile) else {
            hasLoaded = true
            return true
        }
        guard var decoded = file.load() else { return false }
        // Save it once at startup: after an edit by hand, Swift may accept
        // JSON that the hook doesn't
        if !hasLoaded { file.update { _ in true } }

        // Backfill symbols for sessions that predate the symbol pool
        var needsPersist = false
        for (key, session) in decoded.sessions where session.symbol == nil {
            let sym: String
            if let existing = decoded.symbolPool.assigned[key] {
                sym = existing
            } else if let next = decoded.symbolPool.available.first {
                decoded.symbolPool.available.removeFirst()
                decoded.symbolPool.assigned[key] = next
                sym = next
            } else {
                sym = "?"
            }
            decoded.sessions[key]?.symbol = sym
            needsPersist = true
        }

        // Pins, focus and names of T3 threads are kept by thread. Saved there
        // first, so a failure can't lose them.
        var synced = decoded
        var changed = false
        if t3Threads.changeChoices({ changed = $0.sync(with: &synced) }), changed {
            decoded = synced
            file.update { current in
                var choices = t3Threads.choices ?? ThreadChoices()
                return choices.sync(with: &current)
            }
        }

        // Settings first: they decide whether to notify
        settings = decoded.settings
        let transitions = detectStatusTransitions(old: hasLoaded ? sessions : nil, new: decoded.sessions)
        hasLoaded = true
        for change in transitions {
            guard let session = decoded.sessions[change.key] else { continue }
            postNotificationIfNeeded(key: change.key, session: session, oldStatus: change.oldStatus)
        }

        sessions = decoded.sessions
        // Prune pinned entries that reference non-existent sessions
        settings.pinnedSessions.removeAll { !sessions.keys.contains($0) }
        if let champion = settings.championSession, !sessions.keys.contains(champion) {
            settings.championSession = nil
            // Save it too, or resuming the session would focus it again.
            // Re-read under the lock: the session may be back by now.
            file.update { $0.clearMissingChampion() }
        }

        if needsPersist {
            file.update { current in
                current.sessions = decoded.sessions
                current.symbolPool = decoded.symbolPool
                return true
            }
        }
        return true
    }

    /// Update a session's context % in memory only (no file write).
    /// Called by TranscriptWatcher between hook events so the UI reflects
    /// the latest transcript state without waiting for Python to re-run.
    /// Python's next hook write will overwrite this value, which is fine —
    /// the file is still the canonical source at hook boundaries.
    func updateLiveContextPct(sessionId: String, pct: Double) {
        guard var session = sessions[sessionId] else { return }
        if session.contextPct == pct { return }
        session.contextPct = pct
        sessions[sessionId] = session
        delegate?.sessionStoreDidUpdate()
    }

    /// While a session awaits permission, ask Claude whether the user has
    /// answered yet. No hook fires for that.
    private func checkPendingPermissions() {
        let checked = permissionWatch.sessionsToCheck(sessions)
        guard !checked.isEmpty else { return }
        // Once approved, the only thing left to spot is another queued prompt,
        // so a long-running tool is checked less often.
        let anyWaiting = checked.keys.contains { sessions[$0]?.status == "waiting" }
        guard anyWaiting || Date().timeIntervalSince(lastPermissionCheck) >= 3 else { return }
        lastPermissionCheck = Date()
        claudePoller.poll { [weak self] states in
            guard let self else { return }
            let changes = self.permissionWatch.changes(sessions: self.sessions, checked: checked, states: states)
            if !changes.isEmpty { self.applyStatusChanges(changes) }
        }
    }

    /// Applies statuses learned from Claude rather than from a hook. Memory is
    /// updated too, so the reload doesn't alert the user to their own answer.
    private func applyStatusChanges(_ changes: [String: String]) {
        let now = Date().timeIntervalSince1970
        file.update { data in
            var changed = false
            for (key, status) in changes {
                // Skip if a hook got there first
                guard var session = data.sessions[key], session.updatedAt == sessions[key]?.updatedAt else { continue }
                session.status = status
                session.updatedAt = now
                if isFinished(status) {
                    session.pendingPermissions = nil
                    session.openTools = nil
                }
                data.sessions[key] = session
                sessions[key] = session
                changed = true
            }
            return changed
        }
        delegate?.sessionStoreDidUpdate()
    }

    /// Remove done sessions that have exceeded the auto-clear TTL, except
    /// ones the user pinned, focused or renamed.
    func clearExpiredSessions() {
        let keys = AgentPulseLib.expiredSessionKeys(
            sessions,
            ttlMinutes: settings.autoClearAfterMinutes,
            now: Date().timeIntervalSince1970,
            pinnedSessions: pinnedKeys(in: sessions),
            championSession: focusedKey(in: sessions)
        )
        guard !keys.isEmpty else { return }
        removeSessions(keys)
    }

    /// Check if sessions with stored PIDs are still alive; mark dead ones as done.
    func reapStaleSessions() {
        let reaped = AgentPulseLib.reapStaleSessions(sessions)

        // Find sessions that changed status (running/waiting → done) or were removed (done → gone)
        let markedDone = reaped.filter { $0.value.status == "done" && sessions[$0.key]?.status != "done" }
        let removed = sessions.keys.filter { reaped[$0] == nil }

        guard !markedDone.isEmpty || !removed.isEmpty else { return }

        // Record to history before removing — this is our most reliable
        // "session truly exited" signal (dead PID on a "done" session).
        // SessionEnd/"closed" is faster when it fires, but not guaranteed.
        let existingIds = Set(SessionHistory.shared.load().map(\.sessionId))

        // For sessions just marked done: record immediately if they have a real summary
        for (key, session) in markedDone {
            sessions[key] = session
            if AgentPulseLib.shouldRecordToHistory(session: session, sessionId: key, existingIds: existingIds, pidAlive: false) {
                SessionHistory.shared.addEntry(from: session, key: key)
            }
        }

        for key in removed {
            if let session = sessions[key],
               AgentPulseLib.shouldRecordToHistory(session: session, sessionId: key, existingIds: existingIds, pidAlive: false) {
                SessionHistory.shared.addEntry(from: session, key: key)
            }
            sessions.removeValue(forKey: key)
        }

        file.update { data in
            for (key, session) in markedDone {
                data.sessions[key]?.status = "done"
                data.sessions[key]?.summary = session.summary
                data.sessions[key]?.updatedAt = session.updatedAt
            }
            for key in removed {
                data.sessions.removeValue(forKey: key)
                // Release symbol back to pool
                if let sym = data.symbolPool.assigned.removeValue(forKey: key) {
                    data.symbolPool.available.append(sym)
                }
            }
            return true
        }
    }

    /// Before quitting, so a restart has the latest version to fall back on.
    func saveBackup() { file.flushBackup(now: true) }

    private func checkT3Threads() { t3Threads.tick(sessions: sessions) }

    /// Every 10 seconds, record sessions that ended after leaving the list.
    private func recordLeftoverSessions() {
        guard Date().timeIntervalSince(lastLeftoverCheck) >= 10 else { return }
        lastLeftoverCheck = Date()
        SessionHistory.shared.recordLeftovers(listed: Set(sessions.keys))
    }

    // MARK: - Save settings (read-then-write, preserving sessions)

    func saveSettings() {
        // Until the file has been read, these are only the defaults
        guard hasLoaded else { return }
        file.update { data in
            data.settings = settings
            return true
        }
    }

    // MARK: - Remove sessions (read-then-write, preserving others)

    func removeSessions(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        file.update { data in
            for key in keys {
                data.sessions.removeValue(forKey: key)
                // Release symbol back to pool
                if let sym = data.symbolPool.assigned.removeValue(forKey: key) {
                    data.symbolPool.available.append(sym)
                }
            }
            let keySet = Set(keys)
            data.settings.pinnedSessions.removeAll { keySet.contains($0) }
            if let champion = data.settings.championSession, keySet.contains(champion) {
                data.settings.championSession = nil
            }
            return true
        }
        // Update in-memory state
        for key in keys { sessions.removeValue(forKey: key) }
        let keySet = Set(keys)
        settings.pinnedSessions.removeAll { keySet.contains($0) }
        if let champion = settings.championSession, keySet.contains(champion) {
            settings.championSession = nil
        }
    }

    // MARK: - What the user chose for a row

    // `thread` is the row's T3 thread. It comes from the row itself, because
    // its session may have ended while the menu was open.

    /// Saves a choice for a T3 thread, or says that it couldn't.
    private func saveChoice(_ change: (inout ThreadChoices) -> Void) -> Bool {
        if t3Threads.changeChoices(change) { return true }
        SessionActions.showError("Couldn't Save Your Change",
                                 "AgentPulse can't read or write its file agentpulse-t3-choices.json in ~/.claude.")
        return false
    }

    func renameSession(_ key: String, thread: String?, displayName: String?) {
        // If this isn't saved, the old name would come back over the new one
        if let thread, !saveChoice({ $0.rename(thread, to: displayName) }) { return }
        guard !isKeptThread(key) else { return }
        sessions[key]?.displayName = displayName
        file.update { data in
            data.sessions[key]?.displayName = displayName
            return true
        }
        SessionHistory.shared.rename(key, to: displayName)
    }

    func togglePin(_ key: String, thread: String?) {
        if let thread {
            _ = saveChoice { $0.togglePin(thread) }
            return
        }
        file.update { data in
            if let idx = data.settings.pinnedSessions.firstIndex(of: key) {
                data.settings.pinnedSessions.remove(at: idx)
            } else {
                data.settings.pinnedSessions.append(key)
            }
            settings.pinnedSessions = data.settings.pinnedSessions
            return true
        }
    }

    /// Sets the champion session. Only one at a time — a new champion
    /// replaces any previous. Pass `nil` to clear.
    func setChampion(_ key: String?, thread: String?) {
        if let thread {
            guard saveChoice({ $0.focus(thread) }) else { return }
        } else {
            // If this fails, a Terminal session's focus still wins
            t3Threads.changeChoices { $0.focus(nil) }
        }
        let session = thread == nil ? key : nil
        guard session != settings.championSession else { return }
        file.update { data in
            data.settings.championSession = session
            settings.championSession = session
            return true
        }
    }

    /// Terminal sessions return with their next event, T3 threads with their
    /// next run or when they need the user. That can't be noticed for a thread T3's list doesn't have, so
    /// it is treated like a Terminal session.
    func dismiss(_ key: String, thread: String?) {
        if let thread = thread.flatMap(t3Threads.listed) {
            let needsUser = t3Threads.threadsNeedingUser(in: sessions).contains(thread.threadId)
            _ = saveChoice { $0.dismiss(thread, needsUser: needsUser, now: Date().timeIntervalSince1970) }
            return
        }
        if let thread, t3Threads.choices?.focused == thread, !saveChoice({ $0.focus(nil) }) { return }
        removeSessions([key])
    }

    // MARK: - File watching

    func startWatching() {
        // Watch the directory (not the file) because atomic renames change the inode
        let dirPath = Constants.claudeDir
        let fd = open(dirPath, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .attrib],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.checkForFileChanges()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        dispatchSource = source

        // 1-second timer as fallback + spinner/duration refresh driver
        // Use .common mode so the timer fires even while NSMenu is open
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.everySecond() }
        }
        RunLoop.current.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func everySecond() {
        checkForFileChanges()
        reapStaleSessions()
        clearExpiredSessions()
        recordLeftoverSessions()
        checkPendingPermissions()
        checkT3Threads()
        sendHeldAlerts()
        file.flushBackup()
        delegate?.sessionStoreDidUpdate()
    }

    func stopWatching() {
        dispatchSource?.cancel()
        dispatchSource = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // MARK: - Notifications

    private func postNotificationIfNeeded(key: String, session: Session, oldStatus: String?) {
        // Handle "closed" regardless of notification settings — history must always record
        if session.status == "closed", oldStatus != "closed" {
            // /clear fires SessionEnd+SessionStart without actually exiting.
            // Don't record to history if PID is still alive.
            let pidAlive = session.pid.map { isProcessAlive($0, lastSeen: session.updatedAt) } ?? false
            let existingIds = Set(SessionHistory.shared.load().map(\.sessionId))
            if AgentPulseLib.shouldRecordToHistory(session: session, sessionId: key, existingIds: existingIds, pidAlive: pidAlive) {
                SessionHistory.shared.addEntry(from: session, key: key)
            }
            removeSessions([key])
            return
        }

        let wantsNotification = settings.notificationsEnabled
        let wantsSound = settings.soundEnabled
        guard wantsNotification || wantsSound else { return }

        // The dismissal may be over already, if this is the thread's next run
        if let thread = session.t3Thread, t3Threads.choices?.isDismissed(thread) == true {
            heldAlerts[key] = (session.status, oldStatus)
            return
        }
        guard let alert = sessionAlert(
            for: session, oldStatus: oldStatus, t3Title: session.t3Thread.flatMap(t3Threads.list.title(ofThread:)),
            isHidden: session.t3Thread.map { t3Threads.isHidden($0, status: session.status) } ?? false,
            settings: settings) else { return }
        if wantsNotification {
            showBanner(alert, key, session, wantsSound)
        } else {
            NotificationManager.shared.playSoundOnly(alert.sound)
        }
    }

    /// T3 reports a new run a few seconds late. Alerts held back until then are
    /// sent if nothing has changed since.
    private func sendHeldAlerts() {
        for (key, held) in heldAlerts {
            guard let session = sessions[key], session.status == held.status, let thread = session.t3Thread else {
                heldAlerts[key] = nil
                continue
            }
            guard t3Threads.choices?.isDismissed(thread) == false else { continue }
            heldAlerts[key] = nil
            postNotificationIfNeeded(key: key, session: session, oldStatus: held.oldStatus)
        }
    }

    // MARK: - Private

    private func checkForFileChanges() {
        let attributes = try? FileManager.default.attributesOfItem(atPath: Constants.statusFile)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970
        guard StatusFileStore.needsLoad(modified: modified, lastLoaded: lastMtime, hasLoaded: hasLoaded),
              loadStatus() else { return }  // not read yet: try again next second
        lastMtime = modified ?? 0
        checkPendingPermissions()
        delegate?.sessionStoreDidUpdate()
    }
}
