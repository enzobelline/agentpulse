import Foundation

enum Constants {
    static let statusFile: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.claude/session-status.json"
    }()

    /// Held by both the app and update_status.py while writing shared files.
    static let lockFile = statusFile + ".lock"

    static let claudeDir: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.claude"
    }()

    static let workspacesFile = "\(claudeDir)/agentpulse-workspaces.json"

    /// Written by T3; its thread links need it.
    static let t3EnvironmentFile: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.t3/userdata/environment-id"
    }()

    /// T3's own database. Only ever read.
    static let t3DatabaseFile: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.t3/userdata/statev2.sqlite"
    }()

    static let spinnerFrames: [String] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    static let iconWaiting  = "⏸"
    static let iconDone     = "✓"
    static let iconSleeping = "○"
    static let iconFailed   = "✗"
    static let iconStopped  = "⊘"
    static let iconStarting = "◌"

    static let maxVisibleRange = 1...7
    static let autoClearOptions = [0, 5, 15, 30, 60, 180, 1440]
}
