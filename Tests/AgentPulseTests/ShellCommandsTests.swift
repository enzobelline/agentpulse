/// Tests for the text AgentPulse hands to shells, osascript and
/// terminal-notifier. The values run through the real programs, since only
/// they decide what quoting means. Nothing here opens a window or a banner.
/// Compare Strings, not bytes: Process decomposes accents (é → e + accent).

import Foundation
import Testing
@testable import AgentPulseLib

struct ShellCommandsTests {

    static let awkward = [
        "", "plain", "with space", "it's", "a\"b", "back\\slash", "ends\\", "\\'; echo HACKED #",
        "$(echo HACKED)", "`echo HACKED`", "${HOME}", "a; echo HACKED", "a && echo HACKED", "hist!!ory",
        "'; echo HACKED; '", "\"; echo HACKED; \"", "\" & (do shell script \"echo HACKED\") & \"",
        "~", "*", "-n", "[x", "{a=b;}", "café 日本 🎉", "cafe\u{301}", "quote'\u{301}; echo HACKED",
        "new\nline", "tab\there", "ctrl\u{3}; echo HACKED", "\u{15}'\\; echo HACKED\r",
    ]

    private func run(_ path: String, _ arguments: [String], in folder: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let folder { process.currentDirectoryURL = URL(fileURLWithPath: folder) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test("A quoted value reaches the shell unchanged", arguments: ["/bin/zsh", "/bin/bash", "/bin/sh"])
    func quoteRoundTrip(shell: String) throws {
        let flags = shell == "/bin/zsh" ? ["-f", "-c"] : ["-c"]
        for value in Self.awkward {
            let out = try run(shell, flags + ["printf %s \(shellQuote(value))"])
            #expect(out == value, "\(value.debugDescription)")
        }
    }

    @Test("Quoted text has no raw control characters for Terminal to act on")
    func noRawControls() {
        for value in Self.awkward {
            #expect(!shellQuote(value).unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })
        }
    }

    @Test("Quotes and backslashes sit outside single quotes, as fish needs")
    func fishSafe() {
        #expect(shellQuote("a\\'b") == "'a'\\\\''\\''b'")
    }

    @Test("cd enters a folder whose name looks like a command")
    func changesDirectory() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        for name in ["$(touch HACKED)", "`touch HACKED`", "a\"; touch HACKED; \"", "it's\\", "\u{3}; touch HACKED"] {
            let folder = base.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: folder.appendingPathComponent("marker"))
            let command = terminalCommand(directory: folder.path, then: "cat marker")
            #expect(try run("/bin/zsh", ["-f", "-c", command], in: base.path) == "ok", "\(name.debugDescription)")
        }
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("HACKED").path))
    }

    @Test("osascript receives values as text, never as script")
    func osascriptValues() throws {
        let echo = "on run argv\nreturn item 1 of argv\nend run"
        for value in Self.awkward {
            let out = try run("/usr/bin/osascript", osascriptArguments(script: echo, values: [value]))
            #expect(out == value + "\n", "\(value.debugDescription)")
        }
    }

    @Test("The AppleScripts compile", arguments: [openTerminalScript, displayNotificationScript])
    func scriptsCompile(script: String) throws {
        let output = NSTemporaryDirectory() + UUID().uuidString + ".scpt"
        defer { try? FileManager.default.removeItem(atPath: output) }
        #expect(try run("/usr/bin/osacompile", ["-o", output, "-e", script]) == "")
    }

    @Test("A clicked banner's command starts the app with the session key")
    func attachRoundTrip() throws {
        for key in ["0b9c-uuid", "/Users/me/it's $(echo HACKED)", "-x"] {
            let command = try #require(attachCommand(executable: "/usr/bin/printf", sessionKey: key))
            #expect(command.hasPrefix("'/usr/bin/printf' --attach "))
            // Swap in printf so the shell shows the arguments the app would get.
            let shown = command.replacingOccurrences(of: "'/usr/bin/printf'", with: "/usr/bin/printf '%s\\n' app")
            let words = try run("/bin/sh", ["-c", shown]).split(separator: "\n").map(String.init)
            #expect(attachRequest(in: words) == key)
        }
    }

    @Test("An unusable key gets no click command, and a normal launch is no request")
    func attachRejects() {
        #expect(attachCommand(executable: "/x", sessionKey: "") == nil)
        #expect(attachCommand(executable: "/x", sessionKey: "a\nb") == nil)
        #expect(attachRequest(in: ["app"]) == nil)
        #expect(attachRequest(in: ["app", "--attach"]) == nil)
        #expect(attachRequest(in: ["app", "--attach", ""]) == nil)
        #expect(attachRequest(in: ["app", "-NSDocumentRevisionsDebugMode", "YES"]) == nil)
    }

    @Test("terminal-notifier values start with the backslash it strips")
    func notifierArguments() {
        #expect(terminalNotifierArguments(title: "T", body: "[draft]", group: "/p", soundName: "Purr", clickCommand: "go")
            == ["-title", "\\T", "-message", "\\[draft]", "-sound", "\\Purr", "-group", "\\/p", "-execute", "\\go"])
        #expect(terminalNotifierArguments(title: "T", body: "-help", group: nil, soundName: nil, clickCommand: nil)
            == ["-title", "\\T", "-message", "\\-help"])
    }
}
