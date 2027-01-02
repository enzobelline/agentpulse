/// Tests for the status file: broken text and damage must not cost the user
/// their sessions, pins, names or settings. Everything runs in temp folders.

import Foundation
import Testing
@testable import AgentPulseLib

struct StatusFileStoreTests {
    /// A folder for one test, with a clock the test controls.
    private final class Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var time = Date(timeIntervalSince1970: 1_000_000)
        let name: String
        var url: URL { folder.appendingPathComponent(name) }
        var backup: URL { folder.appendingPathComponent(name + ".backup") }

        init(_ contents: String? = nil, name: String = "session-status.json") throws {
            self.name = name
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let contents { try write(contents) }
        }
        deinit { try? FileManager.default.removeItem(at: folder) }

        /// A new store has no memory, like the app after a restart.
        func store() -> StatusFileStore {
            StatusFileStore(path: url.path, lockPath: folder.path + "/lock", now: { [unowned self] in time })
        }
        func write(_ text: String) throws { try Data(text.utf8).write(to: url) }
        func text() throws -> String { try String(contentsOf: url, encoding: .utf8) }
        func copies() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains(".damaged-") }.sorted()
        }
        /// The backups kept because the status file was started afresh.
        func keptBackups() throws -> [StatusFile] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .filter { $0.contains(".backup.before-reset-") }.sorted()
                .map { try JSONDecoder().decode(StatusFile.self, from: Data(contentsOf: folder.appendingPathComponent($0))) }
        }
        /// Names of the files, other than the lock, that other accounts can read.
        func readableByOthers() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
                let mode = try FileManager.default.attributesOfItem(atPath: folder.path + "/" + $0)[.posixPermissions] as? Int
                return $0 != "lock" && (mode ?? 0) & 0o077 != 0
            }.sorted()
        }
        func copyTexts() throws -> [String] {
            try copies().map { try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) }
        }
    }

    private static func json(summary: String = "Work", settings: String = #""waiting_sound":"Pop","pinned_sessions":["a"]"#) -> String {
        """
        {"sessions":{"a":{"name":"a","status":"done","updated_at":1,"summary":"\(summary)","display_name":"Größe 😀"},
        "b":{"name":"b","status":"running","updated_at":2,"symbol":"●"}},
        "settings":{\(settings)},"symbol_pool":{"available":["◆"],"assigned":{"b":"●"}}}
        """
    }
    private static let unparseable = ["", "null", "[]", #"{"sessions":{"a":{"na"#, #"{"sessions":{},"settings":{"x":NaN}}"#]

    private func pinB(_ store: StatusFileStore) -> Bool {
        store.update { $0.settings.pinnedSessions.append("b"); return true }
    }

    // MARK: Healthy and missing files

    @Test("A missing file starts empty, and needs no copy")
    func missing() throws {
        let fixture = try Fixture()
        let store = fixture.store()
        #expect(store.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        #expect(pinB(store))
        #expect(store.load()?.settings.pinnedSessions == ["b"])
        #expect(try fixture.copies().isEmpty)
    }

    @Test("Whole emoji and other languages are unchanged")
    func wholeText() throws {
        let text = "Größe 日本語 שלום 👩‍👩‍👧 🇰🇷"
        let fixture = try Fixture(Self.json(summary: text + #" \ud83d\ude00 \\ud83d"#))
        #expect(pinB(fixture.store()))
        #expect(fixture.store().load()?.sessions["a"]?.summary == text + #" 😀 \ud83d"#)
    }

    @Test("Reading a healthy file doesn't wait for the lock")
    func readsWithoutTheLock() throws {
        let fixture = try Fixture(Self.json())
        withFileLock(fixture.folder.path + "/lock") {  // would deadlock
            #expect(fixture.store().load()?.sessions.count == 2)
        }
    }

    @Test("Nothing is written when nothing changed")
    func noChange() throws {
        let fixture = try Fixture(Self.json())
        #expect(fixture.store().update { _ in false })
        #expect(try fixture.text() == Self.json())
    }

    // MARK: Half an emoji

    @Test("Half an emoji loses only that character", arguments: [
        (#"\ud83d"#, "\u{FFFD}"), (#"\ude00"#, "\u{FFFD}"), (#"\uD83Dx"#, "\u{FFFD}x"), (#"\ud83d\n"#, "\u{FFFD}\n"),
        (#"\ud83d\ud83d\ude00"#, "\u{FFFD}😀"), (#"\ude00\ud83d"#, "\u{FFFD}\u{FFFD}"), (#"\\\ud83d"#, "\\\u{FFFD}"),
        (#"\ud83d\\ude00"#, "\u{FFFD}\\ude00"), (#"\ud83d\u0041"#, "\u{FFFD}A"),
    ])
    func halfEmoji(escaped: String, expected: String) throws {
        let fixture = try Fixture(Self.json(summary: escaped))
        let store = fixture.store()
        let loaded = try #require(store.load())
        #expect(loaded.sessions["a"]?.summary == expected)
        #expect(loaded.sessions["a"]?.displayName == "Größe 😀")
        #expect(loaded.settings.waitingSound == "Pop")
        #expect(pinB(store))
        let saved = try #require(fixture.store().load())
        #expect(saved.sessions.count == 2)
        #expect(saved.sessions["a"]?.summary == expected)
        #expect(saved.settings.pinnedSessions == ["a", "b"])
        #expect(try fixture.copies().isEmpty)
    }

    @Test("Bytes that aren't UTF-8 lose only that character")
    func badBytes() throws {
        let fixture = try Fixture()
        let parts = Self.json(summary: "|").split(separator: "|", maxSplits: 1).map { Data($0.utf8) }
        try (parts[0] + Data([0xF0, 0x9F]) + parts[1]).write(to: fixture.url)
        let loaded = try #require(fixture.store().load())
        #expect(loaded.sessions["a"]?.summary?.contains("\u{FFFD}") == true)
        #expect(loaded.settings.pinnedSessions == ["a"])
    }

    // MARK: Damage

    @Test("A file that isn't JSON is restored from memory", arguments: unparseable)
    func restoredFromMemory(damage: String) throws {
        let fixture = try Fixture(Self.json())
        let store = fixture.store()
        _ = store.load()
        try? FileManager.default.removeItem(at: fixture.backup)
        try fixture.write(damage)
        let loaded = try #require(store.load())
        #expect(Set(loaded.sessions.keys) == ["a", "b"])
        #expect(loaded.settings.waitingSound == "Pop")
        #expect(try fixture.copyTexts() == (damage.isEmpty ? [] : [damage]))
        // The file itself is repaired, so the hook can use it again
        #expect(fixture.store().load()?.sessions.count == 2)
    }

    @Test("After a restart it is restored from the backup, pins included", arguments: unparseable)
    func restoredFromBackup(damage: String) throws {
        let fixture = try Fixture(Self.json())
        _ = fixture.store().load()
        try fixture.write(damage)
        let store = fixture.store()
        #expect(pinB(store))
        let loaded = try #require(store.load())
        #expect(loaded.sessions["a"]?.displayName == "Größe 😀")
        #expect(loaded.settings.pinnedSessions == ["a", "b"])
        #expect(loaded.settings.waitingSound == "Pop")
    }

    @Test("With no memory and no usable backup, the damaged file survives as a copy", arguments: [nil, "{\"sess"])
    func nothingToRestoreFrom(backup: String?) throws {
        let damage = #"{"settings":{"waiting_so"#
        let fixture = try Fixture(damage)
        if let backup { try Data(backup.utf8).write(to: fixture.backup) }
        #expect(fixture.store().load()?.sessions.isEmpty == true)
        #expect(try fixture.copyTexts() == [damage])
        #expect(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.url)) is [String: Any])
    }

    @Test("Only the unreadable values are lost, or filled in from the backup", arguments: [false, true])
    func partlyReadable(hasBackup: Bool) throws {
        let fixture = try Fixture(Self.json())
        if hasBackup { _ = fixture.store().load() }
        let damaged = """
        {"sessions":{"a":{"name":"a","status":"waiting","updated_at":9,"summary":5},"b":"x",
        "c":{"name":"c","status":"done","updated_at":3}},
        "settings":{"waiting_sound":7,"done_sound":"Tink","pinned_sessions":["c"]},"symbol_pool":{"assigned":{}}}
        """
        try fixture.write(damaged)
        let loaded = try #require(fixture.store().load())
        #expect(loaded.sessions["a"]?.status == "waiting")
        #expect(loaded.sessions["a"]?.summary == (hasBackup ? "Work" : nil))
        #expect(loaded.sessions["b"]?.status == (hasBackup ? "running" : nil))
        #expect(loaded.sessions["c"]?.name == "c")
        #expect(loaded.settings.doneSound == "Tink")
        #expect(loaded.settings.pinnedSessions == ["c"])
        #expect(loaded.settings.waitingSound == (hasBackup ? "Pop" : "Purr"))
        #expect(loaded.symbolPool.available.contains("●") == !hasBackup)
        #expect(try fixture.copyTexts() == [damaged])
    }

    @Test("A session with an unreadable required value keeps the rest")
    func requiredValue() throws {
        let fixture = try Fixture("""
        {"sessions":{"a":{"name":"a","status":"done","updated_at":"x","display_name":"Mine"},"b":{"status":5}},
        "settings":{"pinned_sessions":["a"]}}
        """)
        let loaded = try #require(fixture.store().load())
        #expect(loaded.sessions["a"]?.displayName == "Mine")
        #expect(loaded.sessions["a"]?.updatedAt == fixture.time.timeIntervalSince1970)
        #expect(loaded.sessions["b"] == nil)
        #expect(loaded.settings.pinnedSessions == ["a"])
    }

    @Test("A backup that can't be opened isn't overwritten: the repair waits")
    func backupCannotOpen() throws {
        let fixture = try Fixture(Self.json())
        _ = fixture.store().load()
        try fixture.write("{\"sess")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.backup.path)
        let store = fixture.store()
        #expect(store.load() == nil)
        #expect(!pinB(store))
        #expect(try fixture.text() == "{\"sess")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.backup.path)
        #expect(store.load()?.settings.pinnedSessions == ["a"])
    }

    @Test("A file that can't be opened is left alone")
    func cannotOpen() throws {
        let fixture = try Fixture(Self.json())
        let store = fixture.store()
        _ = store.load()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.url.path)
        #expect(store.load() == nil)
        #expect(!pinB(store))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.url.path)
        #expect(try fixture.text() == Self.json())
    }

    @Test("A damaged file that can't be copied is left alone, and repaired later")
    func cannotCopy() throws {
        let fixture = try Fixture(Self.json())
        let store = fixture.store()
        _ = store.load()
        try fixture.write("{\"sess")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.folder.path)
        #expect(store.load() == nil)
        #expect(!pinB(store))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.folder.path)
        #expect(try fixture.text() == "{\"sess")
        #expect(store.load()?.sessions.count == 2)
    }

    @Test("Without a copy the damaged file isn't overwritten, even if it could be")
    func noCopyNoOverwrite() throws {
        // Only the copy's name is too long for the disk
        let fixture = try Fixture(Self.json(), name: String(repeating: "x", count: 240))
        let store = fixture.store()
        #expect(pinB(store))
        try fixture.write("{\"sess")
        #expect(store.load() == nil)
        #expect(!pinB(store))
        #expect(try fixture.text() == "{\"sess")
        #expect(try fixture.copies().isEmpty)
    }

    @Test("A missing required value comes from the backup")
    func missingRequiredValue() throws {
        let fixture = try Fixture(Self.json())
        _ = fixture.store().load()
        try fixture.write(#"{"sessions":{"b":{"name":"b","updated_at":9,"symbol":"●"}},"settings":{}}"#)
        let loaded = try #require(fixture.store().load())
        #expect(loaded.sessions["b"]?.status == "running")
        #expect(loaded.sessions["b"]?.updatedAt == 9)
    }

    @Test("Copies don't pile up, and none is made twice")
    func copiesAreLimited() throws {
        let fixture = try Fixture(Self.json())
        let store = fixture.store()
        _ = store.load()
        for i in [0, 1, 2, 3, 4, 5, 5] {
            try fixture.write("{\"damage \(i)")
            #expect(store.load()?.sessions.count == 2)
            fixture.time += i.isMultiple(of: 2) ? 0 : 1  // some within the same second
        }
        #expect(try fixture.copyTexts() == ["{\"damage 3", "{\"damage 4", "{\"damage 5"])
    }

    // MARK: Backup

    @Test("The backup is private, prompt for settings and names, and otherwise at most once a minute")
    func backupTiming() throws {
        let fixture = try Fixture(Self.json())
        let store = fixture.store()
        _ = store.load()
        func backup() throws -> StatusFile { try JSONDecoder().decode(StatusFile.self, from: Data(contentsOf: fixture.backup)) }
        let mode = try FileManager.default.attributesOfItem(atPath: fixture.backup.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        store.update { $0.sessions["b"]?.summary = "One"; return true }
        #expect(try backup().sessions["b"]?.summary == nil)
        store.update { $0.sessions["b"]?.displayName = "Mine"; return true }
        #expect(try backup().sessions["b"]?.displayName == "Mine")
        #expect(pinB(store))
        #expect(try backup().settings.pinnedSessions == ["a", "b"])
        store.update { $0.sessions["b"]?.summary = "Two"; return true }
        #expect(try backup().sessions["b"]?.summary == "One")
        // The app only loads when the file changes, so a skipped backup must not wait for that
        store.flushBackup()
        #expect(try backup().sessions["b"]?.summary == "One")
        fixture.time += 61
        store.flushBackup()
        #expect(try backup().sessions["b"]?.summary == "Two")
        store.update { $0.sessions["b"]?.summary = "Three"; return true }
        store.flushBackup(now: true)
        #expect(try backup().sessions["b"]?.summary == "Three")
    }

    @Test("A damaged file never replaces a good backup")
    func backupSurvivesDamage() throws {
        let fixture = try Fixture(Self.json())
        _ = fixture.store().load()
        for _ in 0..<3 {
            try fixture.write("{\"sess")
            fixture.time += 100
            #expect(fixture.store().load()?.settings.pinnedSessions == ["a"])
        }
    }

    // MARK: Started afresh

    /// What the hook writes when there is no status file.
    private static let fromHook = #"{"sessions":{"c":{"name":"c","status":"done","updated_at":3}},"settings":{}}"#

    @Test("If the status file is deleted, the old backup is kept", arguments: [false, true], [false, true])
    func backupKeptAfterDeletion(hookWritesFirst: Bool, appKeptRunning: Bool) throws {
        let fixture = try Fixture(Self.json())
        var store = fixture.store()
        _ = store.load()
        try FileManager.default.removeItem(at: fixture.url)
        if !appKeptRunning { store = fixture.store() }
        if hookWritesFirst { try fixture.write(Self.fromHook) }
        _ = store.load()
        #expect(pinB(store))
        // Still a fresh start, not a restore
        #expect(store.load()?.settings.waitingSound == "Purr")
        #expect(store.load()?.sessions["a"] == nil)
        let kept = try fixture.keptBackups()
        #expect(kept.map(\.settings.waitingSound) == ["Pop"])
        #expect(kept.first?.sessions["a"]?.displayName == "Größe 😀")
        #expect(try fixture.readableByOthers().isEmpty)
    }

    @Test("Hooks that carry on with a fresh file don't push out the kept backup")
    func keptBackupIsNotPushedOut() throws {
        let fixture = try Fixture(Self.json())
        let store = fixture.store()
        _ = store.load()
        for i in 1...6 {  // the hook restores names, so these backups look worth keeping too
            try fixture.write(Self.fromHook.replacingOccurrences(of: #""name":"c""#, with: #""name":"c","display_name":"\#(i)""#))
            _ = store.load()
            fixture.time += 100
        }
        #expect(try fixture.keptBackups().map(\.settings.waitingSound) == ["Pop"])
    }

    @Test("Only the newest three are kept, and never one without the user's choices")
    func keptBackupsAreLimited() throws {
        let fixture = try Fixture()
        for sound in ["Tink", "Pop", nil, "Bottle", "Ping"] {
            let store = fixture.store()
            store.update { file in
                file.settings.firstRunComplete = true
                if let sound { file.settings.waitingSound = sound }
                return true
            }
            try FileManager.default.removeItem(at: fixture.url)
            fixture.time += 100
        }
        fixture.store().update { _ in true }
        #expect(try fixture.keptBackups().map(\.settings.waitingSound) == ["Pop", "Bottle", "Ping"])
    }

    @Test("A backup that can't be kept isn't overwritten")
    func backupThatCannotBeKept() throws {
        // Only the kept copy's name is too long for the disk
        let fixture = try Fixture(Self.json(), name: String(repeating: "x", count: 235))
        _ = fixture.store().load()
        try FileManager.default.removeItem(at: fixture.url)
        #expect(pinB(fixture.store()))
        let backup = try JSONDecoder().decode(StatusFile.self, from: Data(contentsOf: fixture.backup))
        #expect(backup.settings.waitingSound == "Pop")
    }

    @Test("A backup that can't be read is kept too, and outlives a restart", arguments: [nil, "{\"settings\":{\"waiting_sound\":7"])
    func unreadableBackupIsKept(damage: String?) throws {
        let fixture = try Fixture(Self.json())
        _ = fixture.store().load()
        if let damage { try Data(damage.utf8).write(to: fixture.backup) }
        let old = try Data(contentsOf: fixture.backup)
        try FileManager.default.removeItem(at: fixture.url)
        // Nil: it holds good settings, but can't be opened for now
        if damage == nil { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.backup.path) }
        for _ in 0..<2 {
            #expect(pinB(fixture.store()))
            fixture.time += 100
        }
        let kept = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path).filter { $0.contains(".before-reset-") }
        let path = fixture.folder.path + "/" + (try #require(kept.first))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(FileManager.default.contents(atPath: path) == old)
    }

    // MARK: Privacy

    @Test("Other accounts can't read the status file, its backup or its copies")
    func filesArePrivate() throws {
        let fixture = try Fixture("{\"sess")
        // Left by an interrupted write
        try Data().write(to: fixture.url.appendingPathExtension("tmp"))
        #expect(try fixture.readableByOthers().count == 2)
        #expect(pinB(fixture.store()))
        #expect(try fixture.copies().count == 1)
        #expect(try fixture.readableByOthers().isEmpty)
    }

    @Test("Files left readable by earlier versions are tightened, and nothing else is touched")
    func oldFilesAreTightened() throws {
        let fixture = try Fixture(Self.json())
        for name in ["session-status.json.damaged-1", "settings.json"] {
            try Data().write(to: fixture.folder.appendingPathComponent(name))
        }
        try FileManager.default.createSymbolicLink(
            atPath: fixture.url.path + ".link", withDestinationPath: fixture.folder.path + "/settings.json")
        makePrivate(filesNamedAfter: fixture.url.path)
        #expect(try fixture.readableByOthers() == ["session-status.json.link", "settings.json"])
        #expect(try fixture.text() == Self.json())
    }

    @Test("Replacing a file makes it private, and a failed write leaves the old one")
    func replacing() throws {
        let fixture = try Fixture("old", name: "agentpulse-workspaces.json")
        #expect(try fixture.readableByOthers() == ["agentpulse-workspaces.json"])
        // Something that can't be replaced is in the temporary file's place
        let blocker = fixture.url.appendingPathExtension("tmp")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        #expect(!replacePrivately(fixture.url.path, with: Data("new".utf8)))
        #expect(try fixture.text() == "old")
        try FileManager.default.removeItem(at: blocker)
        #expect(replacePrivately(fixture.url.path, with: Data("new".utf8)))
        #expect(try fixture.text() == "new")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path) == [fixture.name])
        #expect(try fixture.readableByOthers().isEmpty)
    }

    @Test("A partial copy is removed when the disk is full")
    func partialCopy() throws {
        let fixture = try Fixture("{\"sess")
        let copied = setAside(fixture.url.path, .damaged, now: fixture.time) { copy in
            _ = writePrivately(Data("{".utf8), to: copy)
            return false
        }
        #expect(!copied)
        #expect(try fixture.copies().isEmpty)
    }

    // MARK: When to load

    @Test("The app loads when the file changes, or is deleted before it could be read")
    func whenToLoad() {
        func needsLoad(_ modified: Double?, _ hasLoaded: Bool) -> Bool {
            StatusFileStore.needsLoad(modified: modified, lastLoaded: 5, hasLoaded: hasLoaded)
        }
        #expect(needsLoad(6, true))
        #expect(!needsLoad(5, true))
        #expect(needsLoad(nil, false))
        #expect(!needsLoad(nil, true))
    }

    // MARK: With the real hook

    /// Runs update_status.py with its home in the fixture's folder.
    private func runHook(home: URL, status: String, payload: String) throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let input = home.appendingPathComponent("payload")
        try Data(payload.utf8).write(to: input)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", repo.appendingPathComponent("update_status.py").path, status]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        process.standardInput = try FileHandle(forReadingFrom: input)
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test("The app reads what the hook writes, and the hook what the app writes")
    func hookAndAppAgree() throws {
        let fixture = try Fixture()
        let claude = fixture.folder.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        func path(_ name: String) -> String { claude.appendingPathComponent(name).path }
        let lock = path("session-status.json.lock")
        let store = StatusFileStore(path: path("session-status.json"), lockPath: lock)
        func hook(_ status: String, _ fields: String) throws {
            try runHook(home: fixture.folder, status: status, payload: #"{"session_id":"s","cwd":"/p/😀",\#(fields)}"#)
        }

        try hook("running", #""hook_event_name":"UserPromptSubmit","prompt":"Größe 😀 \ud83d parser""#)
        #expect(store.load()?.sessions["s"]?.summary == "Größe 😀 \u{FFFD} parser")
        #expect(ShadowFile(path: path("session-shadow.json"), lockPath: lock).endedSessions().count
                + ShadowFile(path: path("session-shadow.json"), lockPath: lock).runningPids().count == 1)

        store.update { $0.settings.pinnedSessions = ["s"]; $0.sessions["s"]?.displayName = "日本語 👩‍👩‍👧"; return true }
        try hook("done", #""hook_event_name":"Stop","last_assistant_message":"Done \ude00""#)
        #expect(store.load()?.sessions["s"]?.displayName == "日本語 👩‍👩‍👧")
        #expect(store.load()?.sessions["s"]?.lastMessage == "Done \u{FFFD}")
        #expect(store.load()?.settings.pinnedSessions == ["s"])

        // The hook leaves a broken file for the app, then carries on with the repaired one
        try Data("{\"sess".utf8).write(to: URL(fileURLWithPath: path("session-status.json")))
        try hook("running", #""hook_event_name":"UserPromptSubmit","prompt":"Refactor the parser""#)
        #expect(store.load()?.settings.pinnedSessions == ["s"])
        try hook("done", #""hook_event_name":"Stop""#)
        #expect(store.load()?.sessions["s"]?.status == "done")
        #expect(store.load()?.sessions["s"]?.displayName == "日本語 👩‍👩‍👧")

        // Swift accepts a trailing comma and Python doesn't, so the app saves the file once at startup
        let text = try String(contentsOfFile: path("session-status.json"), encoding: .utf8)
        try Data((text.trimmingCharacters(in: .whitespacesAndNewlines).dropLast() + ",}").utf8)
            .write(to: URL(fileURLWithPath: path("session-status.json")))
        #expect(store.update { _ in true })
        try hook("running", #""hook_event_name":"PreToolUse","tool_name":"Bash""#)
        #expect(store.load()?.sessions["s"]?.status == "running")

        try hook("closed", #""hook_event_name":"SessionEnd""#)
        let history = HistoryFile(path: path("session-history.json"), lockPath: lock).load()
        #expect(history.map(\.displayName) == ["日本語 👩‍👩‍👧"])
        #expect(store.load()?.sessions.isEmpty == true)
    }
}
