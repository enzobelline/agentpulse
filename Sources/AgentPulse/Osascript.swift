/// Osascript.swift
///
/// Shared runner for AppleScript executed via /usr/bin/osascript. Runs off
/// the main thread, captures stdout and stderr separately, checks the exit
/// status, and delivers the result on the main thread — so callers can tell
/// "script ran and found nothing" apart from "script failed" (e.g. a denied
/// Apple Events Automation permission, TCC error -1743). Pass untrusted text
/// as `values`, never inside the script.

import AgentPulseLib
import Foundation

enum Osascript {
    struct Failure: Error {
        let status: Int32
        let stderr: String

        /// True when the failure is macOS refusing Apple Events to the
        /// target app (Automation permission denied or not yet granted).
        var isAutomationDenied: Bool {
            stderr.contains("-1743") || stderr.contains("Not authorized")
        }

        var message: String {
            isAutomationDenied
                ? "AgentPulse isn't allowed to control Terminal. Turn it on in System Settings → Privacy & Security → Automation."
                : "Terminal didn't respond."
        }
    }

    static func run(
        _ script: String,
        values: [String] = [],
        completion: @escaping @MainActor @Sendable (Result<String, Failure>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = osascriptArguments(script: script, values: values)
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            do {
                try process.run()
                let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                process.waitUntilExit()
                let status = process.terminationStatus
                DispatchQueue.main.async {
                    if status == 0 {
                        completion(.success(stdout))
                    } else {
                        completion(.failure(Failure(status: status, stderr: stderr)))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(Failure(status: -1, stderr: error.localizedDescription)))
                }
            }
        }
    }
}
