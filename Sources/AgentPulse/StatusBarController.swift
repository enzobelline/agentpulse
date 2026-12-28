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
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    /// Ends when the popover closes, or after two seconds.
    private var popoverHold: Task<Void, Never>?

    /// Keeps the popover up long enough to read a message in it. It would
    /// otherwise close at once, because Tile and Undo bring Terminal forward.
    private func holdPopoverOpen() {
        guard popover.isShown else { return }
        popover.behavior = .applicationDefined
        popoverHold?.cancel()
        popoverHold = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            popover.behavior = .transient
            // Still in use if AgentPulse is in front: nothing took over, or
            // the user clicked back into it.
            if !NSApp.isActive { popover.performClose(nil) }
        }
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
            popoverHold?.cancel()
            popover.behavior = .transient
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

        let all = store.sessions
        guard !all.isEmpty else {
            statusItem.button?.title = Constants.iconSleeping
            return
        }

        let sorted = AgentPulseLib.sortedByPriority(
            all.map { $0 },
            pinnedSessions: store.settings.pinnedSessions,
            championSession: store.settings.championSession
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

        statusItem.button?.title = allParts.joined(separator: " ")
    }

    private func iconFor(_ s: Session) -> String {
        switch s.status {
        case "running": return Constants.spinnerFrames[spinnerIdx]
        case "waiting": return Constants.iconWaiting
        case "done":    return Constants.iconDone
        default:        return Constants.iconSleeping
        }
    }
}
