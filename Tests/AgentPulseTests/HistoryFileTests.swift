/// Tests for the history file shared with update_status.py: entries must
/// survive damage, concurrent writers and unreadable files.

import Foundation
import Testing
@testable import AgentPulseLib

struct HistoryFileTests {

    /// Runs `body` with a history file in its own temp folder.
    private func withTemp(_ contents: String? = nil, _ body: (HistoryFile, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.json")
        if let contents { try contents.write(to: url, atomically: true, encoding: .utf8) }
        try body(HistoryFile(path: url.path, lockPath: dir.path + "/lock"), url)
    }

    private func entry(_ id: String) -> HistoryEntry {
        HistoryEntry(symbol: "◆", directory: "/p", summary: "Work", sessionId: id, startedAt: 1, endedAt: 2)
    }

    private func json(_ id: String) -> String {
        #"{"symbol":"◆","directory":"/p","summary":"Work","session_id":"\#(id)","started_at":1,"ended_at":2,"final_cost":1.5,"model":"m","turn_count":3}"#
    }

    private func damagedCopies(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            .filter { $0.contains(".damaged-") }
    }

    @Test("Add, remove and clear")
    func basics() throws {
        try withTemp { file, url in
            #expect(file.load().isEmpty)
            #expect(file.add(entry("a")))
            #expect(file.add(entry("b")))
            #expect(file.load().map(\.sessionId) == ["b", "a"])
            #expect(file.remove(sessionId: "a"))
            #expect(file.load().map(\.sessionId) == ["b"])
            #expect(file.clear())
            #expect(file.load().isEmpty)
            try #expect(damagedCopies(url).isEmpty)
        }
    }

    @Test("The file and its copies can't be read by other accounts", arguments: [nil, "{\"damaged"])
    func isPrivate(contents: String?) throws {
        try withTemp(contents) { file, url in
            #expect(file.add(entry("a")))
            let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            #expect(names.count == (contents == nil ? 2 : 3))
            for name in names where name != "lock" {
                let path = url.deletingLastPathComponent().path + "/" + name
                #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
            }
        }
    }

    @Test("One damaged entry doesn't hide or erase the others")
    func damagedEntry() throws {
        try withTemp("[\(json("a")), {\"session_id\": 5}, \(json("b"))]") { file, url in
            #expect(file.load().map(\.sessionId) == ["a", "b"])
            #expect(file.add(entry("c")))
            #expect(file.load().map(\.sessionId) == ["c", "a", "b"])
            try #expect(damagedCopies(url).count == 1)
        }
    }

    @Test("Half an emoji loses only that character, not the entry")
    func halfEmoji() throws {
        let broken = json("a").replacingOccurrences(of: "Work", with: #"Fix 😀 \ud83d"#)
        try withTemp("[\(broken), \(json("b"))]") { file, url in
            #expect(file.load().map(\.summary) == ["Fix 😀 \u{FFFD}", "Work"])
            #expect(file.add(entry("c")))
            #expect(file.load().map(\.sessionId) == ["c", "a", "b"])
            try #expect(damagedCopies(url).isEmpty)
        }
    }

    @Test("A truncated file is copied aside before it is replaced")
    func truncatedFile() throws {
        let original = "[\(json("a")), {\"symb"
        try withTemp(original) { file, url in
            #expect(file.add(entry("c")))
            #expect(file.load().map(\.sessionId) == ["c"])
            let copy = try #require(try damagedCopies(url).first)
            let saved = try String(contentsOf: url.deletingLastPathComponent().appendingPathComponent(copy), encoding: .utf8)
            #expect(saved == original)
        }
    }

    @Test("A file that can't be opened is left alone")
    func unreadableFile() throws {
        try withTemp("[\(json("a"))]") { file, url in
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
            #expect(!file.add(entry("c")))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            #expect(file.load().map(\.sessionId) == ["a"])
        }
    }

    @Test("Re-recording a session keeps the cost the hook computed")
    func keepsFinals() throws {
        try withTemp("[\(json("a"))]") { file, _ in
            #expect(file.add(entry("a")))
            let saved = try #require(file.load().first)
            #expect(saved.finalCost == 1.5)
            #expect(saved.model == "m")
            #expect(saved.turnCount == 3)
        }
    }

    @Test("Re-recording a session keeps its custom name unless there is a new one")
    func keepsName() throws {
        try withTemp { file, _ in
            var named = entry("a")
            named.displayName = "Mine"
            file.add(named)
            file.add(entry("a"))
            #expect(file.load().first?.displayName == "Mine")
            named.displayName = "New"
            file.add(named)
            #expect(file.load().first?.displayName == "New")
        }
    }

    @Test("Clearing deletes copies of the history but nothing else")
    func clearDeletesCopies() throws {
        try withTemp("[\(json("a")), {\"symb") { file, url in
            file.add(entry("b"))
            let folder = url.deletingLastPathComponent()
            for name in ["history.json.pre-backfill-bak.123", "history.json.tmp", "history.json.other", "notes.damaged-1"] {
                try Data().write(to: folder.appendingPathComponent(name))
            }
            #expect(file.clear())
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(Set(left) == ["history.json", "history.json.other", "notes.damaged-1", "lock"])
        }
    }

    @Test("Simultaneous writers all keep their entries")
    func concurrentWriters() throws {
        try withTemp { file, _ in
            DispatchQueue.concurrentPerform(iterations: 40) { i in
                file.add(HistoryEntry(symbol: "◆", directory: "/p", summary: "Work", sessionId: "s\(i)", startedAt: 1, endedAt: 2))
            }
            #expect(Set(file.load().map(\.sessionId)) == Set((0..<40).map { "s\($0)" }))
        }
    }
}
