import AppKit
import Carbon.HIToolbox
import SwiftUI
import AgentPulseLib

@MainActor
final class StatusBarController: NSObject, SessionStoreDelegate, NSPopoverDelegate {
    let store: SessionStore
    private let statusItem: NSStatusItem
    private let worktreeManager = WorktreeManager()
    private var spinnerIdx = 0
    private var popover: NSPopover
    private var globalHotkey: GlobalHotkey?
    private var animationTimer: Timer?
    private let transcriptWatcher = TranscriptWatcher()

    init(store: SessionStore) {
        self.store = store
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        statusItem.button?.title = Constants.iconSleeping
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover(_:))

        popover.contentSize = NSSize(width: 500, height: 350)
        popover.behavior = .transient
        popover.delegate = self
        let actions = SessionActions(store: store)
        popover.contentViewController = NSHostingController(
            rootView: PopoverContentView(store: store, dismiss: { [weak self] in
                self?.popover.performClose(nil)
            }, holdOpen: { [weak self] in
                self?.holdPopoverOpen()
            }, actions: actions)
        )

        registerGlobalHotkey()
        startAnimationTimer()
        transcriptWatcher.store = store
        transcriptWatcher.sync()
    }

    // MARK: - Popover

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            // .accessory apps don't auto-activate, and without activation
            // NSPopover's .transient behavior can't detect outside clicks.
            NSApp.activate(ignoringOtherApps: true)
            store.t3Threads.checkNow(sessions: store.sessions)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private var popoverHold: Task<Void, Never>?
    private var popoverClickMonitor: Any?

    /// Shows a message in the popover for two seconds, then closes it. Without
    /// this, Tile and Undo close it at once when they bring Terminal forward,
    /// and leave it open when they don't. A click inside keeps it open.
    private func holdPopoverOpen() {
        guard popover.isShown else { return }
        endPopoverHold()
        popover.behavior = .applicationDefined
        popoverClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.popover.contentViewController?.view.window else { return }
                self.endPopoverHold()
                // Needed for .transient to notice clicks outside.
                NSApp.activate(ignoringOtherApps: true)
            }
            return event
        }
        popoverHold = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.popover.close()
        }
    }

    private func endPopoverHold() {
        popoverHold?.cancel()
        popoverHold = nil
        if let popoverClickMonitor { NSEvent.removeMonitor(popoverClickMonitor) }
        popoverClickMonitor = nil
        popover.behavior = .transient
    }

    // MARK: - Global Hotkey

    private func registerGlobalHotkey() {
        globalHotkey = GlobalHotkey("a", modifiers: controlKey | optionKey) { [weak self] in
            self?.togglePopover(nil)
        }
    }

    // MARK: - NSPopoverDelegate

    nonisolated func popoverDidClose(_ notification: Notification) {
        // Force an immediate title refresh so the menu bar doesn't stay frozen
        // with stale state after the popover closes. Without this, the user
        // waits up to ~1s for the next animation-timer tick.
        MainActor.assumeIsolated {
            endPopoverHold()
            updateTitle()
        }
    }

    // MARK: - SessionStoreDelegate

    nonisolated func sessionStoreDidUpdate() {
        MainActor.assumeIsolated {
            transcriptWatcher.sync()
            refresh()
        }
    }

    // MARK: - Refresh

    func refresh() {
        updateTitle()
    }

    func checkFirstRun() {
        guard !store.settings.firstRunComplete else { return }
        store.settings.firstRunComplete = true
        store.saveSettings()
    }

    // MARK: - Animation

    private func startAnimationTimer() {
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateTitle()
            }
        }
        RunLoop.current.add(timer, forMode: .common)
        animationTimer = timer
    }

    // MARK: - Title

    private func updateTitle() {
        // Freeze the title while the popover is open. Any width change in the
        // status-item button moves its anchor rect, leaving the popover's arrow
        // pointing at stale coordinates. We keep the spinner index advancing so
        // animation resumes cleanly once the popover closes.
        spinnerIdx = (spinnerIdx + 1) % Constants.spinnerFrames.count
        if popover.isShown { return }

        let rows = store.rows
        let labels = store.t3Threads.labels(of: rows)
        let newCount = newCountText(rows, labels: labels)
        let all = menuBarRows(rows)
        guard !all.isEmpty else {
            statusItem.button?.title = [Constants.iconSleeping, newCount].compactMap { $0 }.joined(separator: " ")
            return
        }

        let sorted = AgentPulseLib.sortedByPriority(
            all.map { $0 },
            pinnedSessions: store.settings.pinnedSessions,
            championSession: store.settings.championSession,
            labels: labels,
            mayGetLabel: store.t3Threads.rowsAwaitingLabel(rows)
        )
        let pinnedSet = Set(store.settings.pinnedSessions)
        let maxVisible = store.settings.maxVisibleSessions

        let allPinned = sorted.filter { pinnedSet.contains($0.key) }
        let allUnpinned = sorted.filter { !pinnedSet.contains($0.key) }
        let unpinnedSlots = max(0, maxVisible - allPinned.count)
        let pinnedVisible = allPinned
        let unpinnedVisible = Array(allUnpinned.prefix(unpinnedSlots))
        let overflow = sorted.count - pinnedVisible.count - unpinnedVisible.count

        var allParts: [String] = []

        if !pinnedVisible.isEmpty {
            var pinnedParts: [String] = []
            for (_, session) in pinnedVisible {
                let icon = iconFor(session)
                let sym = AgentPulseLib.displaySymbol(for: session)
                pinnedParts.append("\(icon) \(sym)")
            }
            allParts.append("[ \(pinnedParts.joined(separator: "  ")) ]")
        }

        for (_, session) in unpinnedVisible {
            let icon = iconFor(session)
            let sym = AgentPulseLib.displaySymbol(for: session)
            allParts.append("\(icon) \(sym)")
        }

        if overflow > 0 {
            allParts.append("(\(overflow))")
        }

        if let newCount { allParts.append(newCount) }

        statusItem.button?.title = allParts.joined(separator: " ")
    }

    private func iconFor(_ s: Session) -> String {
        switch s.status {
        case "running": return Constants.spinnerFrames[spinnerIdx]
        case "waiting": return Constants.iconWaiting
        case "done":    return Constants.iconDone
        case "failed":  return Constants.iconFailed
        case "stopped": return Constants.iconStopped
        case "starting": return Constants.iconStarting
        default:        return Constants.iconSleeping
        }
    }
}
