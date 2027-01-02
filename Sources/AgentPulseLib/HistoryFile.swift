/// HistoryFile.swift
///
/// Reads and writes the session history shared with update_status.py. Both
/// sides hold the same lock and replace the file in one step, so neither can
/// see a half-written file or overwrite the other's entry.

import Foundation

/// Runs `body` while holding an exclusive lock on `path`, the lock file shared
/// with update_status.py. Not reentrant: nesting two calls deadlocks.
public func withFileLock<T>(_ path: String, _ body: () -> T) -> T {
    let fd = open(path, O_WRONLY | O_CREAT, 0o644)
    guard fd >= 0 else { return body() }
    defer { close(fd) }
    flock(fd, LOCK_EX)
    defer { flock(fd, LOCK_UN) }
    return body()
}

public struct HistoryFile: Sendable {
    private let path: String
    private let lockPath: String
    private let maxEntries: Int

    public init(path: String, lockPath: String, maxEntries: Int = 50) {
        self.path = path
        self.lockPath = lockPath
        self.maxEntries = maxEntries
    }

    /// Entries that can be read, newest first. A damaged entry is skipped
    /// without hiding the others.
    public func load() -> [HistoryEntry] {
        Array(((try? read())?.entries ?? []).prefix(maxEntries))
    }

    /// Adds or updates one session's entry.
    @discardableResult
    public func add(_ entry: HistoryEntry) -> Bool {
        update { applyHistoryEntry(entry, to: $0, maxEntries: maxEntries) }
    }

    @discardableResult
    public func remove(sessionId: String) -> Bool {
        update { $0.filter { $0.sessionId != sessionId } }
    }

    /// Empties the history and deletes the copies made of it (damaged files,
    /// backfill backups, interrupted writes): the user asked for it to be gone.
    @discardableResult
    public func clear() -> Bool {
        withFileLock(lockPath) {
            let url = URL(fileURLWithPath: path)
            let folder = url.deletingLastPathComponent()
            let copies = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { name in
                [".damaged-", ".pre-backfill-bak.", ".tmp"].contains { name.hasPrefix(url.lastPathComponent + $0) }
            }
            var removedAll = true
            for name in copies {
                do { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } catch { removedAll = false }
            }
            return write([]) && removedAll
        }
    }

    /// Applies `change` to the latest contents. Returns false, leaving the
    /// file alone, if it can't be read or a damaged file can't be copied first.
    private func update(_ change: ([HistoryEntry]) -> [HistoryEntry]) -> Bool {
        withFileLock(lockPath) {
            guard let current = try? read() else { return false }
            if current.isDamaged {
                let copy = "\(path).damaged-\(Int(Date().timeIntervalSince1970))"
                if !FileManager.default.fileExists(atPath: copy) {
                    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return false }
                    guard writePrivately(data, to: copy) else {
                        try? FileManager.default.removeItem(atPath: copy)  // a partial copy, if the disk is full
                        return false
                    }
                }
            }
            return write(change(current.entries))
        }
    }

    /// Decodes to nil instead of failing the whole array.
    private struct LenientEntry: Decodable {
        let entry: HistoryEntry?
        init(from decoder: Decoder) throws { entry = try? HistoryEntry(from: decoder) }
    }

    /// Throws only when the file exists but can't be opened.
    private func read() throws -> (entries: [HistoryEntry], isDamaged: Bool) {
        guard FileManager.default.fileExists(atPath: path) else { return ([], false) }
        let data = repairedJSON(try Data(contentsOf: URL(fileURLWithPath: path)))
        guard let items = try? JSONDecoder().decode([LenientEntry].self, from: data) else { return ([], true) }
        let entries = items.compactMap(\.entry)
        return (entries, entries.count != items.count)
    }

    private func write(_ entries: [HistoryEntry]) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(entries) else { return false }
        return replacePrivately(path, with: data)
    }
}
