/// Tests for the shadow file, the last copy of a session that left the list
/// before reaching history.

import Foundation
import Testing
@testable import AgentPulseLib

struct ShadowFileTests {
    private static let now = Date().timeIntervalSince1970

    /// "live" is running; "dead" is not; "unknown" has no process ID.
    private func withTemp(_ body: (ShadowFile, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("shadow.json")
        let entry: [String: Any] = [
            "directory": "/p", "name": "p", "summary": "Fix parser", "symbol": "◆", "started_at": 1.5,
            "display_name": "Mine", "prompt_timeline": ["Fix parser"], "_updated": Self.now, "extra": "kept",
            "t3_thread": "t",
        ]
        let entries = [
            "live": entry.merging(["pid": Int(getpid())]) { $1 },
            "dead": entry.merging(["pid": 999_999]) { $1 },
            "unknown": entry,
        ]
        try JSONSerialization.data(withJSONObject: entries).write(to: url)
        try body(ShadowFile(path: url.path, lockPath: dir.path + "/lock"), url)
    }

    private func entries(_ url: URL) throws -> [String: [String: Any]] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]])
    }

    @Test("Only sessions whose process died are returned, with their details")
    func ended() throws {
        try withTemp { file, _ in
            let ended = file.endedSessions()
            #expect(Array(ended.keys) == ["dead"])
            let session = try #require(ended["dead"])
            #expect(session.summary == "Fix parser")
            #expect(session.t3Thread == "t")
            #expect(session.displayName == "Mine")
            #expect(session.startedAt == 1.5)
            #expect(session.promptTimeline == ["Fix parser"])
            #expect(abs(session.updatedAt - Self.now) < 0.001)
        }
    }

    @Test("Only sessions whose process is alive count as running")
    func running() throws {
        try withTemp { file, url in
            #expect(file.runningPids() == ["live": Int(getpid())])
            try FileManager.default.removeItem(at: url)
            #expect(file.runningPids().isEmpty)
        }
    }

    @Test("Half an emoji in one copy doesn't hide the others")
    func halfEmoji() throws {
        try withTemp { file, url in
            let text = try String(contentsOf: url, encoding: .utf8)
            try Data(text.replacingOccurrences(of: "Fix parser", with: #"Fix \ud83d"#).utf8).write(to: url)
            #expect(file.endedSessions()["dead"]?.summary == "Fix \u{FFFD}")
            #expect(file.runningPids().count == 1)
            file.rename("live", to: "New")
            #expect(try entries(url).count == 3)
        }
    }

    @Test("Clearing also deletes damaged copies, but nothing else")
    func clear() throws {
        try withTemp { file, url in
            let folder = url.deletingLastPathComponent()
            for name in ["shadow.json.damaged-1", "other.json.damaged-1"] {
                try Data().write(to: folder.appendingPathComponent(name))
            }
            file.clear()
            #expect(try Set(entries(url).keys) == ["live", "unknown"])
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(Set(left) == ["shadow.json", "other.json.damaged-1", "lock"])
        }
    }

    @Test("Removing never drops a running session")
    func removeEnded() throws {
        try withTemp { file, url in
            file.removeEnded(["live"])
            try #expect(entries(url).count == 3)
            file.removeEnded(nil)
            try #expect(Set(entries(url).keys) == ["live", "unknown"])
        }
    }

    @Test("Renaming changes only the name")
    func rename() throws {
        try withTemp { file, url in
            file.rename("live", to: "New")
            file.rename("dead", to: nil)
            file.rename("missing", to: "x")
            let saved = try entries(url)
            #expect(saved.count == 3)
            #expect(saved["live"]?["display_name"] as? String == "New")
            #expect(saved["live"]?["extra"] as? String == "kept")
            #expect(saved["dead"]?["display_name"] == nil)
        }
    }

    @Test("A damaged file is left alone")
    func damaged() throws {
        try withTemp { file, url in
            try "{\"dead\": ".write(to: url, atomically: true, encoding: .utf8)
            #expect(file.endedSessions().isEmpty)
            file.removeEnded(nil)
            try #expect(String(contentsOf: url, encoding: .utf8) == "{\"dead\": ")
        }
    }
}
