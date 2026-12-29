import AppKit
import AgentPulseLib

@MainActor
final class NotificationManager {
    static let shared = NotificationManager()

    /// Sent by the short-lived process a clicked banner starts (see
    /// main.swift) to the running app. `object` is the session key.
    nonisolated static let attachNotification = Notification.Name("com.agentpulse.menubar.attach")

    private let terminalNotifierPath: String? = {
        let paths = [
            "/opt/homebrew/bin/terminal-notifier",
            "/usr/local/bin/terminal-notifier",
        ]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Sessions as they were when their banner was posted, so a click still
    /// works after the session has left the list.
    private var notified: [String: Session] = [:]

    private init() {}

    /// Calls `onClick` with the session whose banner was clicked. The session
    /// is nil when its banner was posted before the app last started.
    func setup(onClick: @escaping @MainActor @Sendable (String, Session?) -> Void) {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.attachNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let key = notification.object as? String else { return }
            MainActor.assumeIsolated { onClick(key, self?.notified[key]) }
        }
    }

    func postNotification(title: String, body: String, key: String, session: Session, soundEnabled: Bool, soundName: String = "Glass") {
        let sound = soundEnabled ? soundName : nil
        guard let terminalNotifierPath else {
            // Clicks can't be handled here: macOS credits these banners to
            // Script Editor.
            Osascript.run(displayNotificationScript, values: [title, body] + (sound.map { [$0] } ?? [])) { _ in }
            return
        }
        notified[key] = session
        let process = Process()
        process.executableURL = URL(fileURLWithPath: terminalNotifierPath)
        process.arguments = terminalNotifierArguments(
            title: title,
            body: body,
            // Notifications from the same project replace each other
            group: session.directory,
            soundName: sound,
            clickCommand: Bundle.main.executablePath.flatMap { attachCommand(executable: $0, sessionKey: key) }
        )
        try? process.run()
    }

    /// Play a named system sound without showing a notification banner.
    func playSoundOnly(_ soundName: String = "Glass") {
        NSSound(named: NSSound.Name(soundName))?.play()
    }
}
