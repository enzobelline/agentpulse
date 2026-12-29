/// ShellCommands.swift
///
/// Builds everything AgentPulse hands to a shell, to osascript or to
/// terminal-notifier. Folder names, prompts and summaries are untrusted: a
/// folder can legally be called `$(rm -rf ~)`. Shell values go through
/// `shellQuote`; AppleScript receives values as arguments, never as source.

import Foundation

/// Quotes a value so an interactive shell reads it as one literal word.
///
/// Backslashes and single quotes are placed outside the quotes because fish
/// treats `\'` inside single quotes as an escape. Control characters are
/// spelled out: Terminal's `do script` types the text, so a raw Ctrl-C in a
/// folder name would cancel the line and run whatever follows it.
public func shellQuote(_ value: String) -> String {
    // Scalars, not Characters: a quote followed by a combining mark is a
    // single Character that doesn't compare equal to a quote.
    let scalars = value.unicodeScalars
    if scalars.contains(where: isControl) {
        var out = "$'"
        for scalar in scalars {
            if isControl(scalar) {
                out += String(format: "\\%03o", scalar.value)
            } else {
                if scalar == "'" || scalar == "\\" { out += "\\" }
                out.unicodeScalars.append(scalar)
            }
        }
        return out + "'"
    }
    var out = "'"
    for scalar in scalars {
        switch scalar {
        case "'": out += "'\\''"
        case "\\": out += "'\\\\'"
        default: out.unicodeScalars.append(scalar)
        }
    }
    return out + "'"
}

private func isControl(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value < 0x20 || scalar.value == 0x7F
}

/// `cd <directory>`, optionally followed by a command to run there.
/// `command` is inserted as is, so it must not contain untrusted text.
public func terminalCommand(directory: String, then command: String? = nil) -> String {
    let cd = "cd \(shellQuote(directory))"
    guard let command, !command.isEmpty else { return cd }
    return "\(cd) && \(command)"
}

public func isValidSessionId(_ id: String) -> Bool {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    return !id.isEmpty && id.unicodeScalars.allSatisfy { allowed.contains($0) }
}

/// What to run in a new window when a session's Terminal tab is gone: pick
/// the session up again if Claude has exited, otherwise only go to its
/// folder. Resuming one that still runs elsewhere would make a second copy,
/// and so would resuming a T3 thread, which T3 continues itself.
public func reopenCommand(session: Session?, sessionKey: String) -> String {
    let directory = session?.directory ?? sessionKey
    guard let session, session.t3Thread == nil, session.directory != nil, isValidSessionId(sessionKey),
          let pid = session.pid, !isProcessAlive(pid, lastSeen: session.updatedAt) else {
        return terminalCommand(directory: directory)
    }
    return terminalCommand(directory: directory, then: "claude --resume \(sessionKey)")
}

// MARK: - osascript

/// Arguments for /usr/bin/osascript. `values` reach the script's
/// `on run argv` handler as plain text.
public func osascriptArguments(script: String, values: [String] = []) -> [String] {
    ["-e", script, "--"] + values
}

/// Runs argument 1 in a new Terminal window and returns that window's id.
public let openTerminalScript = """
    on run argv
        set shellCommand to item 1 of argv
        tell application "Terminal"
            activate
            do script shellCommand
            return id of front window
        end tell
    end run
    """

/// Arguments: title, body and, optionally, a sound name.
public let displayNotificationScript = """
    on run argv
        if (count of argv) > 2 then
            display notification (item 2 of argv) with title (item 1 of argv) sound name (item 3 of argv)
        else
            display notification (item 2 of argv) with title (item 1 of argv)
        end if
    end run
    """

// MARK: - terminal-notifier

private let attachFlag = "--attach"

/// The command a clicked banner runs: AgentPulse itself, with the session to
/// open. Nil for an id with control characters, which no real session has.
public func attachCommand(executable: String, sessionKey: String) -> String? {
    guard !sessionKey.isEmpty, !sessionKey.unicodeScalars.contains(where: isControl) else { return nil }
    return "\(shellQuote(executable)) \(attachFlag) \(shellQuote(sessionKey))"
}

/// The session key when this process was started by `attachCommand`.
public func attachRequest(in arguments: [String]) -> String? {
    guard arguments.count == 3, arguments[1] == attachFlag, !arguments[2].isEmpty else { return nil }
    return arguments[2]
}

public func terminalNotifierArguments(
    title: String, body: String, group: String?, soundName: String?, clickCommand: String?
) -> [String] {
    var options = [("-title", title), ("-message", body)]
    if let soundName { options.append(("-sound", soundName)) }
    if let group { options.append(("-group", group)) }
    if let clickCommand { options.append(("-execute", clickCommand)) }
    // terminal-notifier drops values starting with "[", "{" or "-", and
    // strips one leading backslash, so give every value one.
    return options.flatMap { [$0.0, "\\" + $0.1] }
}
