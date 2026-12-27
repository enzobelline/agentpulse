import AppKit
import AgentPulseLib

// Started by a clicked banner: pass the session on to the running app and quit.
if let key = attachRequest(in: CommandLine.arguments) {
    DistributedNotificationCenter.default().postNotificationName(
        NotificationManager.attachNotification, object: key, userInfo: nil, deliverImmediately: true)
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let delegate: AppDelegate = MainActor.assumeIsolated {
    AppDelegate()
}
app.delegate = delegate

app.run()
