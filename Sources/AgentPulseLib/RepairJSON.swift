/// RepairJSON.swift
///
/// Text cut in the middle of an emoji leaves half a character (a lone
/// surrogate). Python writes it as an escape such as \ud83d, and Swift then
/// rejects the whole file. Also keeps copies of files about to be replaced.

import Foundation

/// JSON with half emoji and bytes that aren't UTF-8 replaced by U+FFFD.
/// Everything else is unchanged. `repair_json` in update_status.py does the same.
public func repairedJSON(_ data: Data) -> Data {
    let old = Array(String(decoding: data, as: UTF8.self).utf8)
    var new: [UInt8] = []
    new.reserveCapacity(old.count)

    /// The value of a \uXXXX escape starting at `i`, if there is one.
    func escape(at i: Int) -> Int? {
        guard i + 6 <= old.count, old[i] == UInt8(ascii: "\\"), old[i + 1] == UInt8(ascii: "u") else { return nil }
        let digits = old[(i + 2)..<(i + 6)].compactMap { Character(UnicodeScalar($0)).hexDigitValue }
        return digits.count == 4 ? digits.reduce(0) { $0 * 16 + $1 } : nil
    }

    var i = 0
    while i < old.count {
        guard old[i] == UInt8(ascii: "\\") else {
            new.append(old[i])
            i += 1
            continue
        }
        var length = 2  // any other escape, such as \\ or \n
        if let value = escape(at: i) {
            length = 6
            if (0xD800...0xDFFF).contains(value) {
                if value < 0xDC00, let next = escape(at: i + 6), (0xDC00...0xDFFF).contains(next) {
                    length = 12  // a whole emoji
                } else {
                    new += Array(#"\ufffd"#.utf8)
                    i += 6
                    continue
                }
            }
        }
        new += old[i..<min(i + length, old.count)]
        i += length
    }
    return Data(new)
}

/// Why a file was copied aside. Used in the copy's name.
enum CopyReason: String {
    case damaged, beforeReset = "before-reset"
}

/// Copies `<path>.<reason>-<time>` of a file, oldest first.
func copies(of path: String, _ reason: CopyReason) -> [String] {
    let url = URL(fileURLWithPath: path)
    let prefix = "\(url.lastPathComponent).\(reason.rawValue)-"
    let folder = url.deletingLastPathComponent().path
    return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
        .filter { $0.hasPrefix(prefix) }
        .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        .map { "\(folder)/\($0)" }
}

/// Keeps a file about to be replaced. Skips an identical copy and keeps only
/// the newest three. False if that failed. `place` puts the file at the name
/// it is given; by default it copies it there.
func setAside(_ path: String, _ reason: CopyReason, now: Date, place: ((String) -> Bool)? = nil) -> Bool {
    let files = FileManager.default
    let old = copies(of: path, reason)
    if old.contains(where: { files.contentsEqual(atPath: path, andPath: $0) }) { return true }
    let place = place ?? { copy in
        (try? Data(contentsOf: URL(fileURLWithPath: path))).map { writePrivately($0, to: copy) } ?? false
    }
    let first = "\(path).\(reason.rawValue)-\(Int(now.timeIntervalSince1970))"
    var copy = first
    var n = 1
    while files.fileExists(atPath: copy) {
        copy = "\(first)-\(n)"
        n += 1
    }
    guard place(copy) else {
        try? files.removeItem(atPath: copy)  // a partial copy, if the disk is full
        return false
    }
    for extra in (old + [copy]).dropLast(3) { try? files.removeItem(atPath: extra) }
    return true
}
