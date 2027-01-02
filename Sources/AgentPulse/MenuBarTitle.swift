/// MenuBarTitle.swift
///
/// Draws the menu bar item: the sessions, how many more there are, and a badge
/// with how many T3 threads finished since the user last looked at the list.

import AppKit

struct MenuBarTitle: Equatable {
    /// Icon and symbol of each session, such as "⏸ ◆".
    var sessions: [String] = []
    var more = 0
    var finished = 0
    /// Leaves the badge's space empty. The item must not change its width while
    /// the popover is open, or the popover's arrow points beside it.
    var isBadgeHidden = false

    @MainActor var attributed: NSAttributedString {
        let font = NSFont.menuBarFont(ofSize: 0)
        let text = NSMutableAttributedString(
            string: sessions.isEmpty ? Constants.iconSleeping : sessions.joined(separator: "   "),
            attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        func add(_ string: String, _ color: NSColor) {
            text.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]))
        }
        if more > 0 { add("    +\(more)", .secondaryLabelColor) }
        if finished > 0 {
            add("    ", .labelColor)
            let badge = NSTextAttachment()
            let image = Self.badge(finished, isHidden: isBadgeHidden)
            badge.image = image
            badge.bounds = NSRect(x: 0, y: (font.capHeight - image.size.height) / 2, width: image.size.width, height: image.size.height)
            text.append(NSAttributedString(attachment: badge))
        }
        return text
    }

    /// For VoiceOver, which can't read the badge.
    var spoken: String {
        var parts = [sessions.isEmpty ? "AgentPulse" : "AgentPulse, \(sessions.joined(separator: ", "))"]
        if more > 0 { parts.append("\(more) more") }
        if finished > 0, !isBadgeHidden { parts.append("\(finished) just finished") }
        return parts.joined(separator: ", ")
    }

    private static func badge(_ count: Int, isHidden: Bool) -> NSImage {
        let text = NSAttributedString(string: "\(count)", attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .bold), .foregroundColor: NSColor.white,
        ])
        let size = text.size(), height: CGFloat = 15
        return NSImage(size: NSSize(width: max(height, ceil(size.width) + 9), height: height), flipped: false) { rect in
            guard !isHidden else { return true }
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2).fill()
            text.draw(at: NSPoint(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2))
            return true
        }
    }
}
