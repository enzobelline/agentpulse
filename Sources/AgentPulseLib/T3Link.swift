/// T3Link.swift
///
/// Builds the link that opens one thread in the T3 desktop app.

import Foundation

/// `t3code://threads/<environment>/<thread>`, or nil if either ID is unusable.
/// `environment` is the contents of T3's own environment-id file.
public func t3ThreadLink(environment: String, thread: String) -> URL? {
    let environment = environment.trimmingCharacters(in: .whitespacesAndNewlines)
    // Thread IDs can contain ":", which T3's own links write as %3A.
    let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    guard isValidSessionId(environment), !thread.isEmpty,
          let thread = thread.addingPercentEncoding(withAllowedCharacters: plain) else { return nil }
    return URL(string: "t3code://threads/\(environment)/\(thread)")
}
