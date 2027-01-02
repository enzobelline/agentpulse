import SwiftUI
import AgentPulseLib

enum PopoverTab: String, CaseIterable {
    case active = "Active"
    case workspaces = "Workspaces"
    case history = "History"
    case settings = "Settings"
}

struct PopoverContentView: View {
    var store: SessionStore
    var dismiss: (() -> Void)?
    /// Keeps the popover up long enough to read a message, then closes it.
    var holdOpen: (() -> Void)?
    var actions: SessionActions
    @State private var selectedTab: PopoverTab = .active
    @State private var spinnerIdx = 0
    @State private var tick = 0  // drives live timestamp updates
    @State private var showSavedConfirmation = false
    @State private var editingSessionId: String?
    @State private var tileSummary: String?
    @State private var tileSummaryGeneration = 0
    private let layoutState = WindowLayoutState.shared
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            // Tab bar
            HStack(spacing: 0) {
                ForEach(PopoverTab.allCases, id: \.self) { tab in
                    Button {
                        withAnimation(.interactiveSpring(response: 0.35, dampingFraction: 0.8)) {
                            selectedTab = tab
                        }
                    } label: {
                        Text(tabLabel(tab))
                            .font(.system(size: 12, weight: selectedTab == tab ? .semibold : .regular))
                            .foregroundStyle(selectedTab == tab ? .primary : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(selectedTab == tab ? Color.primary.opacity(0.08) : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)

            Divider()

            // Content
            Group {
                switch selectedTab {
                case .active:
                    sessionsContent
                case .workspaces:
                    WorkspaceListView(store: store, actions: actions, dismiss: dismiss)
                case .history:
                    HistoryView(actions: actions, dismiss: dismiss)
                case .settings:
                    SettingsView(store: store)
                }
            }
            .transition(.opacity.animation(.easeInOut(duration: 0.15)))
        }
        .frame(width: 500, height: 350)
        .onReceive(timer) { _ in
            spinnerIdx = (spinnerIdx + 1) % Constants.spinnerFrames.count
            tick += 1
        }
    }

    // MARK: - Tab Labels

    private func tabLabel(_ tab: PopoverTab) -> String {
        switch tab {
        case .active: return "Current (\(store.rows.count))"
        case .workspaces: return "Workspaces"
        case .history: return "History"
        case .settings: return "Settings"
        }
    }

    // MARK: - Sessions Tab

    private var sessionsContent: some View {
        // Snapshot the sessions dict once per render so rows, counts, and
        // footer all read from the same in-time-consistent state. Without
        // this, @Observable can trigger partial re-renders that leave the
        // footer counting one version while rows render another.
        let sessions = store.sessions
        let rows = store.rows
        let labels = store.t3Threads.labels(of: rows)
        let grouped = groupSessions(rows, labels: labels)
        let counts = countStatuses(rows)
        let clearable = clearableRows(rows, sessions: sessions)

        return VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("○")
                        .font(.system(size: 32))
                        .foregroundStyle(.quaternary)
                    Text("No active sessions")
                        .foregroundStyle(.secondary)
                    Text("Start a Claude Code session to see it here")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(grouped.enumerated()), id: \.offset) { groupIdx, group in
                            // Group header
                            if grouped.count > 1 {
                                if groupIdx > 0 {
                                    Divider().padding(.horizontal, 16).padding(.vertical, 4)
                                }
                                Text(URL(fileURLWithPath: group.directory).lastPathComponent)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 16)
                                    .padding(.top, groupIdx == 0 ? 6 : 2)
                                    .padding(.bottom, 2)
                            }

                            ForEach(group.items, id: \.key) { key, session in
                                SessionRowView(
                                    key: key,
                                    session: session,
                                    actions: actions,
                                    spinnerIdx: spinnerIdx,
                                    label: labels[key],
                                    isPinned: store.settings.pinnedSessions.contains(key),
                                    isChampion: store.settings.championSession == key,
                                    hasOtherChampion: store.settings.championSession != nil
                                        && store.settings.championSession != key,
                                    tick: tick,
                                    problem: isKeptThread(key) ? session.t3Thread.flatMap(store.t3Threads.problem) : nil,
                                    isEditing: editingSessionId == key,
                                    onStartEdit: { editingSessionId = key },
                                    onCommitEdit: { newName in
                                        // Trim + cap at 40 chars to prevent runaway input
                                        // (stray keystrokes after the field gets focus-stuck).
                                        let clean = String(newName.trimmingCharacters(in: .whitespaces).prefix(40))
                                        store.renameSession(key, displayName: clean.isEmpty ? nil : clean)
                                        editingSessionId = nil
                                    },
                                    onCancelEdit: { editingSessionId = nil },
                                    dismiss: dismiss
                                )
                                // Force a fresh view identity when status or champion
                                // state changes so in-place mutations re-render.
                                .id("\(key):\(session.status):\(store.settings.championSession == key):\(labels[key]?.rawValue ?? "")")
                                Divider().padding(.horizontal, 16).opacity(0.5)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Divider()

            // Footer
            Divider()

            HStack(spacing: 6) {
                FooterButton(title: "Quit") {
                    confirmQuit()
                }

                if !sessions.isEmpty {
                    if showSavedConfirmation {
                        Text("Saved!")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .transition(.opacity)
                    } else {
                        FooterButton(title: "Save", color: .blue) {
                            WorkspaceManager.shared.save(sessions: sessions) {
                                showTileSummary(tiled: 0, skipped: 0, droppedByCap: 0, errorMessage: "Saved without window positions")
                            }
                            withAnimation { showSavedConfirmation = true }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                withAnimation { showSavedConfirmation = false }
                            }
                        }
                        .transition(.opacity)
                    }

                    if !clearable.isEmpty {
                        FooterButton(title: "Clear Done (\(clearable.count))") {
                            store.removeSessions(clearable)
                        }
                    }

                    if actions.hasTileableSessions {
                        FooterButton(title: "Tile Windows") {
                            actions.tileSessionWindows { tiled, skipped, droppedByCap, errorMessage in
                                showTileSummary(tiled: tiled, skipped: skipped, droppedByCap: droppedByCap, errorMessage: errorMessage)
                                holdOpen?()
                            }
                        }
                    }

                }

                // Outside the sessions check: windows stay arranged after
                // their sessions end, so the way back must stay too.
                if let title = layoutState.restoreTitle {
                    FooterButton(title: title) {
                        actions.restoreWindowLayout { message in
                            showTileSummary(tiled: 0, skipped: 0, droppedByCap: 0, errorMessage: message)
                            holdOpen?()
                        }
                    }
                }

                if let tileSummary {
                    Text(tileSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }

                Spacer()

                if counts.running > 0 {
                    Text("\(counts.running) running")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                if counts.waiting > 0 {
                    Text("· \(counts.waiting) waiting")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if counts.failed > 0 {
                    Text("· \(counts.failed) failed")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                if counts.done > 0 {
                    Text("· \(counts.done) done")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    // MARK: - Tile feedback

    private func showTileSummary(tiled: Int, skipped: Int, droppedByCap: Int, errorMessage: String?) {
        let text: String
        if let errorMessage {
            text = errorMessage
        } else if tiled == 0 {
            text = skipped > 0 ? "No windows on this Space" : "No windows found"
        } else {
            var parts = ["Tiled \(tiled)"]
            if skipped > 0 { parts.append("\(skipped) on other Spaces") }
            if droppedByCap > 0 { parts.append("\(droppedByCap) beyond cap") }
            text = parts.joined(separator: " · ")
        }
        tileSummaryGeneration += 1
        let generation = tileSummaryGeneration
        withAnimation { tileSummary = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            // Only the newest summary's timer may clear the text.
            if tileSummaryGeneration == generation {
                withAnimation { tileSummary = nil }
            }
        }
    }

    // MARK: - Grouping

    private func groupSessions(
        _ sessions: [String: Session], labels: [String: ThreadLabel]
    ) -> [(directory: String, items: [(key: String, session: Session)])] {
        let sorted = AgentPulseLib.sortedByPriority(
            sessions.map { $0 },
            pinnedSessions: store.settings.pinnedSessions,
            championSession: store.settings.championSession,
            labels: labels,
            mayGetLabel: store.t3Threads.rowsAwaitingLabel(sessions)
        )
        var groups: [(directory: String, items: [(key: String, session: Session)])] = []
        var groupIndex: [String: Int] = [:]
        for (key, session) in sorted {
            let dir = session.directory ?? session.name
            // T3's worktrees go under their project, where the kept row will be
            let gk = AgentPulseLib.groupKey(
                forDirectory: session.t3Thread == nil ? dir : store.t3Threads.mainFolder(of: dir))
            if let idx = groupIndex[gk] {
                groups[idx].items.append((key: key, session: session))
            } else {
                groupIndex[gk] = groups.count
                groups.append((directory: gk, items: [(key: key, session: session)]))
            }
        }
        return groups
    }

    // MARK: - Footer button

    /// The footer's shared plain-caption button style (hover cursor included),
    /// so the five footer buttons can't drift apart.
    private struct FooterButton: View {
        let title: String
        var color: Color = .secondary
        let action: () -> Void

        init(title: String, color: Color = .secondary, action: @escaping () -> Void) {
            self.title = title
            self.color = color
            self.action = action
        }

        var body: some View {
            Button(title, action: action)
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(color)
                .onHover { h in if h { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() } }
        }
    }

    private func confirmClearAll() {
        let alert = NSAlert()
        alert.messageText = "Clear All Sessions?"
        alert.informativeText = "This will remove all sessions from the list. They can still be resumed from History."
        alert.addButton(withTitle: "Clear All")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        if alert.runModal() == .alertFirstButtonReturn {
            store.removeSessions(Array(store.sessions.keys))
        }
    }

    private func confirmQuit() {
        let alert = NSAlert()
        alert.messageText = "Quit AgentPulse?"
        alert.informativeText = "AgentPulse will stop monitoring your sessions."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        if alert.runModal() == .alertFirstButtonReturn {
            NSApplication.shared.terminate(nil)
        }
    }

    private func countStatuses(_ sessions: [String: Session]) -> (running: Int, waiting: Int, failed: Int, done: Int) {
        var r = 0, w = 0, f = 0, d = 0
        for s in sessions.values {
            switch s.status {
            case "running": r += 1
            case "waiting": w += 1
            case "failed": f += 1
            case "done": d += 1
            default: break
            }
        }
        return (r, w, f, d)
    }
}

// MARK: - Session Row

struct SessionRowView: View {
    let key: String
    let session: Session
    let actions: SessionActions
    var spinnerIdx: Int = 0
    var label: ThreadLabel?
    var isPinned: Bool = false
    var isChampion: Bool = false
    var hasOtherChampion: Bool = false
    var tick: Int = 0  // triggers duration recalculation
    var problem: String?  // why a kept T3 row may be out of date
    var isEditing: Bool = false
    var onStartEdit: () -> Void = {}
    var onCommitEdit: (String) -> Void = { _ in }
    var onCancelEdit: () -> Void = {}
    var dismiss: (() -> Void)?

    @State private var isHovered = false
    @State private var editBuffer: String = ""
    @State private var suggestedName = ""
    @FocusState private var editFieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            // Status indicator dot
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)

            Text(statusIcon)
                .font(.system(size: 13, design: .monospaced))
                .frame(width: 18)

            // Symbol + worktree lineage
            Text(symbolDisplay)
                .font(.system(size: 13))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if isChampion {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.yellow)
                            .help("Focused session — ranks above everything in rows and tiling")
                    }
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                    }
                    if isEditing {
                        TextField("", text: $editBuffer)
                            .font(.system(size: 14))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .focused($editFieldFocused)
                            .onAppear {
                                editBuffer = session.displayName ?? AgentPulseLib.displaySummary(for: session)
                                suggestedName = editBuffer
                                editFieldFocused = true
                            }
                            .onChange(of: editBuffer) { _, newValue in
                                // Hard cap input length so a focus-stuck field
                                // can't accumulate an entire paragraph.
                                if newValue.count > 40 {
                                    editBuffer = String(newValue.prefix(40))
                                }
                            }
                            .onSubmit { commitEdit() }
                            .onChange(of: editFieldFocused) { _, focused in
                                if !focused && isEditing { commitEdit() }
                            }
                            .onExitCommand {
                                onCancelEdit()
                            }
                    } else {
                        Text(summaryText)
                            .font(.system(size: 14))
                            .lineLimit(1)
                    }
                    if let label {
                        Text(label == .failed ? "Failed" : "New")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(label == .failed ? Color.red : Color.blue))
                            .fixedSize()
                    }
                }

                HStack(spacing: 6) {
                    if !hasLineage {
                        Text(directoryName)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }

                    if let problem {
                        Text("— \(problem)")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                    }

                    if let word = statusWord(session.status), label != .failed {
                        Text("— \(word)")
                            .font(.system(size: 12))
                            .foregroundStyle(session.status == "failed" ? Color.red : Color.secondary)
                    }

                    if let activity = AgentPulseLib.displayActivity(for: session),
                       session.status == "running" {
                        Text("— \(activity)")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer()

            if let pct = session.contextPct {
                Text("\(Int(pct.rounded()))%")
                    .font(.system(size: 12))
                    .foregroundStyle(contextColor(for: pct))
                    .monospacedDigit()
            }

            if !liveDuration.isEmpty {
                Text(liveDuration)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(isHovered ? Color.primary.opacity(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .opacity(label == nil && (isFinished(session.status) || session.status == outOfDateStatus) ? 0.6 : 1.0)
        .onTapGesture {
            dismiss?()
            actions.openSession(key: key)
        }
        .contextMenu {
            Button(session.t3Thread == nil ? "Go to Terminal" : "Open in T3") {
                dismiss?()
                actions.openSession(key: key)
            }

            if label == nil, actions.canMarkAsNew(session) {
                Button("Mark as New") {
                    actions.markAsNew(session)
                }
            }

            if isKeptThread(key) {
                Button("Copy Path") {
                    actions.copyPath(key: key)
                }
            } else {
                sessionMenu
            }
        }
    }

    /// Saves the name, unless it is still the suggested one: saving that would
    /// keep showing an old title or prompt as the user's own name.
    private func commitEdit() {
        // The field stops at 40 characters, so a longer suggestion is cut
        if editBuffer == suggestedName || editBuffer == String(suggestedName.prefix(40)) {
            onCancelEdit()
        } else {
            onCommitEdit(editBuffer.trimmingCharacters(in: .whitespaces))
        }
    }

    /// The menu of a session whose Claude is running.
    @ViewBuilder private var sessionMenu: some View {
        // Inline section, not a Menu submenu: SwiftUI submenus inside a
        // .contextMenu don't reliably expand when hosted in a menubar
        // popover.
        if session.t3Thread == nil {
            Section("Snap Window") {
                ForEach(SnapPosition.allCases) { position in
                    Button("Snap \(position.label)") {
                        dismiss?()
                        actions.snapTerminal(key: key, position: position)
                    }
                }
            }
        }

        Divider()

        Button(focusMenuLabel) {
            actions.toggleChampion(key: key)
        }

        Button(actions.isPinned(key: key) ? "Unpin" : "Pin") {
            actions.togglePin(key: key)
        }

        Button("Rename") {
            onStartEdit()
        }

        Divider()

        Button("Open New Session") {
            actions.openNewSession(directory: session.directory ?? session.name)
        }

        Button("Create New Worktree") {
            actions.createWorktree(directory: session.directory ?? session.name)
        }

        Divider()

        Button("Copy Session ID") {
            actions.copySessionId(key: key)
        }

        Button("Copy Path") {
            actions.copyPath(key: key)
        }

        Divider()

        Button("Dismiss") {
            actions.dismissSession(key: key)
        }
    }

    private var statusIcon: String {
        switch session.status {
        case "running": return Constants.spinnerFrames[spinnerIdx % Constants.spinnerFrames.count]
        case "waiting": return Constants.iconWaiting
        case "done":    return Constants.iconDone
        case "failed":  return Constants.iconFailed
        case "stopped": return Constants.iconStopped
        case "starting": return Constants.iconStarting
        default:        return Constants.iconSleeping
        }
    }

    private var focusMenuLabel: String {
        if isChampion { return "Clear Focus" }
        return hasOtherChampion ? "Focus Session (replaces current)" : "Focus Session"
    }

    private var statusColor: Color {
        switch session.status {
        case "running", "starting": return .green
        case "failed":  return .red
        case "waiting": return .orange
        case "done":    return .gray
        default:        return .gray.opacity(0.5)
        }
    }

    // Worktree lineage: "◆ falcon → myrepo" or just "◆"
    private var symbolDisplay: String {
        let dirName = URL(fileURLWithPath: session.directory ?? session.name).lastPathComponent
        let symbol = AgentPulseLib.displaySymbol(for: session)
        if let lineage = AgentPulseLib.worktreeLineage(directoryName: dirName) {
            return "\(symbol) \(lineage.word) → \(lineage.repo)"
        }
        return symbol
    }

    private var hasLineage: Bool {
        let dirName = URL(fileURLWithPath: session.directory ?? session.name).lastPathComponent
        return AgentPulseLib.worktreeLineage(directoryName: dirName) != nil
    }

    private var summaryText: String {
        AgentPulseLib.composedRowLabel(
            displayName: session.displayName,
            summary: AgentPulseLib.displaySummary(for: session)
        )
    }

    private var directoryName: String {
        URL(fileURLWithPath: session.directory ?? session.name).lastPathComponent
    }

    private func contextColor(for pct: Double) -> Color {
        if pct < 40 { return .green }
        if pct < 70 { return .yellow }
        return .red
    }

    // Live-updating duration — `tick` dependency forces recalculation every second
    private var liveDuration: String {
        _ = tick
        let now = Date().timeIntervalSince1970
        guard session.updatedAt > 0 else { return "" }
        let seconds = now - session.updatedAt
        let minutes = Int(seconds) / 60
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h\(minutes % 60 > 0 ? "\(minutes % 60)m" : "")" }
        return "\(hours / 24)d"
    }
}
