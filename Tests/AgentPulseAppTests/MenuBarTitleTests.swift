/// Tests for the menu bar item's title.

import AppKit
import Testing
@testable import AgentPulse

@MainActor
struct MenuBarTitleTests {
    @Test("Shows sessions, how many more, and a badge, and only what there is")
    func content() {
        #expect(MenuBarTitle().attributed.string == Constants.iconSleeping)
        #expect(MenuBarTitle(sessions: ["✓ ◆", "⏸ ▲"]).attributed.string == "✓ ◆   ⏸ ▲")
        #expect(MenuBarTitle(sessions: ["✓ ◆"], more: 5).attributed.string == "✓ ◆    +5")
        #expect(MenuBarTitle(sessions: ["✓ ◆"], more: 5, finished: 2).attributed.string == "✓ ◆    +5    \u{FFFC}")
        #expect(MenuBarTitle(finished: 2).spoken == "AgentPulse, 2 just finished")
    }

    @Test("Hiding the badge keeps the width, so the popover's arrow stays in place", arguments: [1, 12, 123])
    func hiddenBadge(count: Int) {
        let shown = MenuBarTitle(sessions: ["✓ ◆"], more: 5, finished: count)
        var hidden = shown
        hidden.isBadgeHidden = true
        #expect(hidden.attributed.size() == shown.attributed.size())
        #expect(hidden.spoken == "AgentPulse, ✓ ◆, 5 more")
    }
}
