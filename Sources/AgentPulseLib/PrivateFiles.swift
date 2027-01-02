/// PrivateFiles.swift
///
/// The files shared with update_status.py and the saved workspaces hold prompts,
/// so other accounts on the Mac must not be able to read them, their temporary
/// files or their copies.

import Foundation

/// Writes a new file that only the user can read, replacing any old one. It is
/// private from the start: tightened afterwards, someone could have opened it.
/// A failed write can leave part of the file behind.
func writePrivately(_ data: Data, to path: String) -> Bool {
    unlink(path)
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { return false }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    let written = (try? file.write(contentsOf: data)) != nil
    return close(fd) == 0 && written
}

/// Replaces a file in one step with one that only the user can read.
public func replacePrivately(_ path: String, with data: Data) -> Bool {
    let temporary = path + ".tmp"
    return writePrivately(data, to: temporary) && rename(temporary, path) == 0
}

/// Takes away other accounts' access to a file and everything named after it,
/// such as copies made by earlier versions.
public func makePrivate(filesNamedAfter path: String) {
    let files = FileManager.default
    let url = URL(fileURLWithPath: path)
    let folder = url.deletingLastPathComponent().path
    for name in (try? files.contentsOfDirectory(atPath: folder)) ?? [] where name.hasPrefix(url.lastPathComponent) {
        let file = "\(folder)/\(name)"
        guard let attributes = try? files.attributesOfItem(atPath: file),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let mode = attributes[.posixPermissions] as? Int, mode & 0o077 != 0 else { continue }
        try? files.setAttributes([.posixPermissions: mode & 0o700], ofItemAtPath: file)
    }
}
