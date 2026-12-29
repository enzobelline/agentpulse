/// ClaudeStatusPoller.swift
///
/// Runs `claude agents --json`, the documented way to read session state from
/// outside Claude Code. If Claude isn't found or doesn't support it, statuses
/// simply come from the hooks alone.

import Foundation
import AgentPulseLib

@MainActor
final class ClaudeStatusPoller {
    private static let binDirs: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"]
    }()

    private var inFlight = false
    private var retryAfter = Date.distantPast

    /// Calls `completion` with session id → status. Skipped while a previous
    /// run is unfinished, and for a minute after a failure.
    func poll(completion: @escaping @MainActor @Sendable ([String: String]) -> Void) {
        guard !inFlight, Date() >= retryAfter else { return }
        // Apps started by launchd don't get the user's shell PATH.
        guard let claude = Self.binDirs.map({ "\($0)/claude" })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            retryAfter = Date().addingTimeInterval(60)
            return
        }
        inFlight = true
        let path = (Self.binDirs + ["/usr/bin", "/bin"]).joined(separator: ":")
        DispatchQueue.global(qos: .utility).async {
            let states = Self.run(claude, path: path)
            DispatchQueue.main.async {
                self.inFlight = false
                if let states {
                    completion(states)
                } else {
                    self.retryAfter = Date().addingTimeInterval(60)
                }
            }
        }
    }

    nonisolated private static func run(_ claude: String, path: String) -> [String: String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: claude)
        process.arguments = ["agents", "--json"]
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": path]) { $1 }
        let stdout = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        return process.terminationStatus == 0 ? parseClaudeAgents(data) : nil
    }
}
