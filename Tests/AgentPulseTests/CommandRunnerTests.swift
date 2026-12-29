/// Tests that a misbehaving tool can't hang the app's checks.

import Foundation
import Testing
@testable import AgentPulseLib

struct CommandRunnerTests {
    private func sh(_ script: String, timeout: TimeInterval = 5) -> (CommandRunner.Output?, TimeInterval) {
        let start = Date()
        let result = CommandRunner.run("/bin/sh", ["-c", script], timeout: timeout)
        return (result, Date().timeIntervalSince(start))
    }

    @Test("Returns the status and both outputs")
    func basics() {
        let (result, _) = sh("echo out; echo err >&2; exit 3")
        #expect(result?.status == 3)
        #expect(result.map { String(decoding: $0.output, as: UTF8.self) } == "out\n")
        #expect(result?.errors == "err\n")
        #expect(CommandRunner.run("/nonexistent", []) == nil)
    }

    @Test("Doesn't wait for a background process that keeps the output open")
    func backgroundProcess() {
        let (result, seconds) = sh("echo out; sleep 4 & exit 0")
        #expect(result?.status == 0)
        #expect(seconds < 3)
    }

    @Test("A lot of output on both sides isn't lost")
    func largeOutput() {
        let (result, _) = sh("head -c 300000 /dev/zero >&2; head -c 300000 /dev/zero")
        #expect(result?.status == 0)
        #expect(result?.output.count == 300_000)
    }

    @Test("Stops a tool that ignores being asked to stop")
    func ignoresTermination() {
        let (result, seconds) = sh("trap '' TERM; while :; do :; done", timeout: 0.5)
        #expect(result != nil && result?.status != 0)
        #expect(seconds < 4)
    }
}
