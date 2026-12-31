/// StatusFileStore.swift
///
/// Reads and writes session-status.json, shared with update_status.py. A file
/// that can't be read is never replaced by an empty one: it is repaired from
/// its own contents, then the last good version this app saw, then a backup.

import Foundation

public final class StatusFileStore {
    private let path: String
    private let lockPath: String
    private let backupPath: String
    private let now: () -> Date
    /// The last version read or written without damage.
    private var lastGood: StatusFile?
    private var lastBackup: (file: StatusFile, at: Date)?
    /// Whether `lastGood` is newer than the backup.
    private var backupIsStale = false

    public init(path: String, lockPath: String, now: @escaping () -> Date = Date.init) {
        self.path = path
        self.lockPath = lockPath
        self.backupPath = path + ".backup"
        self.now = now
    }

    /// The current contents, repairing a damaged file first. Nil if there is
    /// no file, or it can't be opened or repaired for now. Takes the lock only
    /// for repairs: files are replaced in one step, so reading needs none.
    public func load() -> StatusFile? {
        if let file = (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap(Self.decode) {
            remember(file)
            return file
        }
        return withFileLock(lockPath) {
            switch read() {
            case .file(let file): return file
            case .missing, .unavailable: return nil
            }
        }
    }

    /// Applies `change` to the latest contents and saves them if it returns
    /// true. Returns false, leaving the file alone, if it can't be read or
    /// saved. Takes the lock, so calls must not be nested.
    @discardableResult
    public func update(_ change: (inout StatusFile) -> Bool) -> Bool {
        withFileLock(lockPath) {
            var file: StatusFile
            switch read() {
            case .file(let current): file = current
            case .missing: file = StatusFile()
            case .unavailable: return false
            }
            return change(&file) ? write(file) : true
        }
    }

    /// Writes a backup that `remember` put off, once it is due or if forced.
    /// Call regularly and on quit: the file may not change again.
    public func flushBackup(now force: Bool = false) {
        if backupIsStale, force || !backedUpRecently, let lastGood { backUp(lastGood) }
    }

    // MARK: - Reading (with the lock held)

    private enum Contents {
        case missing, unavailable, file(StatusFile)
    }

    private func read() -> Contents {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            return .unavailable
        }
        if let file = Self.decode(data) {
            remember(file)
            return .file(file)
        }
        let fallback: StatusFile?
        do { fallback = try lastGood ?? readBackup() } catch { return .unavailable }
        // An empty file holds nothing worth a copy
        guard data.isEmpty || setAsideDamagedFile(path, now: now()) else { return .unavailable }
        let file = Self.salvage(data, fallback: fallback, now: now())
        return write(file) ? .file(file) : .unavailable
    }

    /// Nil if damaged. Broken text alone is repaired.
    private static func decode(_ data: Data) -> StatusFile? {
        let decoder = JSONDecoder()
        return (try? decoder.decode(StatusFile.self, from: data))
            ?? (try? decoder.decode(StatusFile.self, from: repairedJSON(data)))
    }

    /// Keeps every value that still reads and takes the rest from `fallback`.
    private static func salvage(_ data: Data, fallback: StatusFile?, now: Date) -> StatusFile {
        let fallback = fallback ?? StatusFile()
        guard let root = try? JSONSerialization.jsonObject(with: repairedJSON(data)) as? [String: Any] else {
            return fallback
        }
        var file = StatusFile()
        file.settings = salvage(root["settings"], fallback: fallback.settings, blank: [:]) ?? fallback.settings
        if let sessions = root["sessions"] as? [String: Any] {
            for (key, value) in sessions {
                file.sessions[key] = salvage(value, fallback: fallback.sessions[key],
                                             blank: ["name": "", "status": "done",
                                                     "updated_at": now.timeIntervalSince1970])
            }
        } else {
            file.sessions = fallback.sessions
        }
        // Everything in the pool follows from the sessions' symbols
        if let pool: SymbolPool = decode(root["symbol_pool"]) {
            file.symbolPool = pool
        } else {
            let assigned = file.sessions.compactMapValues(\.symbol).filter { $0.value != "?" }
            file.symbolPool = SymbolPool(
                available: SymbolPool.defaultSymbols.filter { !assigned.values.contains($0) }, assigned: assigned)
        }
        return file
    }

    /// One object, value by value. `blank` holds the least it needs to decode,
    /// so that each value can be tried alone; it also stands in for a required
    /// value that `fallback` lacks. Nil if nothing is left.
    private static func salvage<T: Codable>(_ value: Any?, fallback: T?, blank: [String: Any]) -> T? {
        guard let object = value as? [String: Any] else { return fallback }
        if let whole: T = decode(object) { return whole }
        let readable = object.filter { key, value in
            let alone: T? = decode(blank.merging([key: value]) { $1 })
            return alone != nil
        }
        let saved = fallback.flatMap { try? JSONEncoder().encode($0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        // Fill in only what was unreadable: a value that is absent was removed,
        // unless nothing decodes without it
        let gaps = saved.filter { key, _ in readable[key] == nil && (object[key] != nil || blank[key] != nil) }
        guard !readable.isEmpty else { return fallback }
        return decode(readable.merging(gaps) { old, _ in old }.merging(blank) { old, _ in old })
    }

    private static func decode<T: Decodable>(_ value: Any?) -> T? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Writing (with the lock held)

    private func write(_ file: StatusFile) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = path + ".tmp"
        guard let data = try? encoder.encode(file),
              (try? data.write(to: URL(fileURLWithPath: temporary))) != nil,
              rename(temporary, path) == 0 else { return false }
        remember(file)
        return true
    }

    // MARK: - Backup

    /// Nil if missing or damaged. Throws if it can't be opened: repairing
    /// without it would replace it with something worse.
    private func readBackup() throws -> StatusFile? {
        do {
            return Self.decode(try Data(contentsOf: URL(fileURLWithPath: backupPath)))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private var backedUpRecently: Bool {
        lastBackup.map { (0..<60).contains(now().timeIntervalSince($0.at)) } ?? false
    }

    /// Notes a good version, and backs it up for a restart: at once if the
    /// user's own choices changed, otherwise at most once a minute.
    private func remember(_ file: StatusFile) {
        lastGood = file
        backupIsStale = true
        if let last = lastBackup?.file, backedUpRecently, last.settings == file.settings,
           last.sessions.compactMapValues(\.displayName) == file.sessions.compactMapValues(\.displayName) { return }
        backUp(file)
    }

    private func backUp(_ file: StatusFile) {
        guard let data = try? JSONEncoder().encode(file) else { return }
        // Created private, because it holds prompts, then swapped in whole
        let temporary = backupPath + ".tmp"
        try? FileManager.default.removeItem(atPath: temporary)
        guard FileManager.default.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temporary, backupPath) == 0 else { return }
        lastBackup = (file, now())
        backupIsStale = false
    }
}
