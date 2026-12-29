/// CommandRunner.swift
///
/// Runs `claude` and `t3` to ask them for their state.

import Foundation

public enum CommandRunner {
    public struct Output: Sendable {
        public let status: Int32
        public let output: Data
        public let errors: String
    }

    /// Runs a command-line tool and waits for it, so call it off the main
    /// thread. Nil if it couldn't be started. After `timeout` seconds it is
    /// stopped, which gives a non-zero status.
    ///
    /// Output goes to files, not pipes: a full pipe would block the tool, and
    /// one inherited by a background process would keep us waiting for it.
    public static func run(
        _ executable: String, _ arguments: [String], path: [String] = [], timeout: TimeInterval = 5
    ) -> Output? {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("agentpulse-\(UUID().uuidString)")
        let outputFile = folder.appendingPathComponent("out"), errorFile = folder.appendingPathComponent("err")
        guard (try? files.createDirectory(at: folder, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])) != nil else { return nil }
        defer { try? files.removeItem(at: folder) }
        guard files.createFile(atPath: outputFile.path, contents: nil),
              files.createFile(atPath: errorFile.path, contents: nil),
              let output = try? FileHandle(forWritingTo: outputFile),
              let errors = try? FileHandle(forWritingTo: errorFile) else { return nil }
        defer {
            try? output.close()
            try? errors.close()
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // Apps started by launchd don't get the user's shell PATH.
        let searchPath = (path + ["/usr/bin", "/bin"]).joined(separator: ":")
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": searchPath]) { $1 }
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        guard (try? process.run()) != nil else { return nil }
        if ended.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if ended.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                ended.wait()
            }
        }
        return Output(
            status: process.terminationStatus,
            output: (try? Data(contentsOf: outputFile)) ?? Data(),
            errors: (try? Data(contentsOf: errorFile)).map { String(decoding: $0, as: UTF8.self) } ?? "")
    }
}
