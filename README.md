# AgentPulse

Real-time Claude Code session monitor for your macOS menubar.

![AgentPulse menubar dropdown](assets/screenshot.gif)

Zero dependencies — single compiled Swift binary. See every session's status at a glance, click to jump straight to its Terminal tab.

## Install

### Option A — Download the prebuilt `.app` (recommended)

1. Grab `AgentPulse-vX.Y.Z.zip` from the [latest release](https://github.com/enzobelline/agentpulse/releases/latest)
2. Unzip, drag `AgentPulse.app` to `/Applications`
3. One-time configure:

```bash
/Applications/AgentPulse.app/Contents/Resources/configure.sh
```

Add `--yes` to skip prompts.

### Option B — Build from source

```bash
git clone https://github.com/enzobelline/agentpulse.git
cd agentpulse
./install.sh
```

Requires Xcode Command Line Tools (`xcode-select --install`).

Both paths set up the same thing: Claude Code hooks, a LaunchAgent, and the optional `terminal-notifier` integration.

## Uninstall

```bash
./uninstall.sh
```

## What You Get

```
‖ ◆  ✓ ●  ⠋ ▲  ⠋ ■  …(1)
```

- `⠋` Spinner = running
- `‖` = waiting for permission
- `✓` = done
- `✗` = failed
- `⊘` = stopped, `◌` = starting (T3 threads only)
- Symbols (◆ ● ▲ ■ ★ etc.) = unique per-session identity
- `+N` = additional sessions beyond the visible limit
- Blue badge = T3 threads that finished since you last opened the dropdown

Sessions needing attention (waiting/done/failed) float to the top.

## Features

- **Global Hotkey** — `Ctrl+Option+A` toggles the dropdown from anywhere (no permission needed)
- **Click to Attach** — click any session to focus its Terminal tab (matches by TTY, works across Spaces), or its thread in T3
- **T3 Threads** — T3 threads stay in the list next to your Terminal sessions until you settle them in T3
- **New Label** — T3 threads that finished since you last looked show "New" or "Failed", and a badge in the menu bar counts them. Opening the dropdown clears both
- **Live Activity** — see what Claude is doing: "Editing Models.swift...", "Running: git status..."
- **Session Rename** — give sessions custom names; also updates the Terminal tab title
- **Smart Notifications** — desktop alerts when sessions need input or finish, with click-to-focus (needs `terminal-notifier`)
- **Project Grouping** — sessions grouped by directory when multiple projects are active
- **One-Click Worktree** — create a sibling git worktree from any Terminal session's menu
- **Worktree Lineage** — worktree sessions display as `falcon → myproject`
- **Pin Sessions** — pin important sessions so they always show
- **Focus Session** — right-click one session to rank it above everything else in the list and when tiling
- **Tile Windows** — arrange up to four session windows in a grid, in order of need: focused, waiting, done, then running
- **Snap Window** — right-click a session to move its Terminal window to a half of the screen, maximize it, or center it
- **Undo Tile / Undo Snap** — put every window AgentPulse moved back where it was; click again to redo. After Restore All it reads "Undo Restore" and undoes only that
- **Workspaces** — Save remembers your open sessions and where their Terminal windows are; Restore All in the Workspaces tab resumes the ones that ended and puts every window back. T3 threads aren't reopened; continue them in T3
- **Session History** — last 50 closed sessions with searchable history and one-click resume; T3 threads open in T3
- **Auto-Keywords** — extracts file names, tools, and prompt keywords for history search
- **Prompt Capture** — shows your actual prompt text as the session summary
- **Auto-Clear** — done sessions auto-remove after a configurable TTL; pinned, focused and renamed sessions stay until they exit
- **Configurable Sounds** — per-event sound picker (hover to preview)
- **Single Instance** — duplicate processes detected and prevented automatically
- **Report a Bug** — Settings tab links straight to the GitHub issue tracker

## How It Works

Claude Code hooks (configured in `~/.claude/settings.json`) call `update_status.py` on session lifecycle events. All sessions are written to `~/.claude/session-status.json`. AgentPulse watches this file and updates the menubar in real time.

The shell wrapper (`run_update_status.sh`) captures the TTY of the Claude CLI process, enabling click-to-attach — AgentPulse finds the exact Terminal tab by matching TTY devices.

## Configuration (optional)

Context percentages are computed against each model's context window, inferred from the model ID (Claude 4.6+ and the Claude 5 families use the 1M window; older Sonnet/Haiku use 200k). If a new model ships or your account uses a different window, override it in `~/.claude/agentpulse-config.json`:

```json
{
  "context_windows": {
    "claude-fable-5": 1000000,
    "sonnet": 200000
  }
}
```

Keys are matched as substrings of the model ID (longest match wins), so both exact IDs and family names work. Restart AgentPulse after editing.

## Troubleshooting

**Can't see the menubar icon:**
- On MacBooks with a notch, the icon may be hidden behind other menubar items
- Hold `Cmd` and drag it to a visible spot
- Or go to System Settings → Displays → "More Space" for extra menubar room

**No sessions appearing:**
- Check hooks: `cat ~/.claude/settings.json | grep run_update_status`
- Re-run `./install.sh` to reconfigure
- Logs: `tail -f /tmp/agentpulse.err`

**"Attach" opens new window instead of focusing existing tab:**
- System Settings -> Desktop & Dock -> Mission Control -> "When switching to an application, switch to a Space with open windows" must be ON

**Global hotkey not working:**
- Another app may already use `Ctrl+Option+A`. Change it there, then restart AgentPulse

**Tile or snap doesn't move windows:**
- Both need two permissions in System Settings -> Privacy & Security: Automation, and the one for controlling other apps. Its name depends on your macOS version:
  - macOS 26 and earlier: Accessibility
  - macOS 27.0 to 27.2: Device Control and Data Access
  - macOS 27.3 and later: System & App Protection Override
- From macOS 27.3 you can have macOS ask every time. If you say no partway through, some windows stay where they were; the Undo button still remembers their places
- Only windows on the current Space can be tiled; the footer shows how many were skipped
- Tiling stops at four windows; the footer shows how many were "beyond cap"

**Automation permission not granted:**
- System Settings -> Privacy & Security -> Automation -> Allow AgentPulse to control Terminal.app

## Requirements

- macOS 15+ (Sequoia)
- Swift 6.0+ (Xcode Command Line Tools)
- `terminal-notifier` (optional, for rich notifications) — `brew install terminal-notifier`

## License

[MIT](LICENSE)
