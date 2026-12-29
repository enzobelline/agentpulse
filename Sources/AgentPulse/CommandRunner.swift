import Foundation

/// Runs a command-line tool and waits for it. Call it off the main thread.
enum CommandRunner {
    struct Output {
        let status: Int32
        let output: Data
        let errors: String
    }

    /// Nil if the tool couldn't be started. It is stopped after `timeout`
    /// seconds, which gives a non-zero status.
    static func run(
        _ executable: String, _ arguments: [String], path: [String] = [], timeout: TimeInterval = 5
    ) -> Output? {
        // Apps started by launchd don't get the user's shell PATH.
        let searchPath = (path + ["/usr/bin", "/bin"]).joined(separator: ":")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": searchPath]) { $1 }
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let stdout = Pipe(), stderr = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        guard (try? process.run()) != nil else { return nil }
        let stop = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errors = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        stop.cancel()
        return Output(status: process.terminationStatus, output: output,
                      errors: String(decoding: errors, as: UTF8.self))
    }
}
