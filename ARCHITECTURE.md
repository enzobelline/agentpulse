# AgentPulse — Technical Architecture

*Last updated: 2026-03-12*

This document covers the internal architecture decisions, data flows, and hard-won lessons from building AgentPulse. It exists to prevent re-learning the same things and to explain non-obvious design choices.

## Hook Execution Model

### How Claude Code hooks work

Claude Code fires hooks at lifecycle events (SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, PostToolUseFailure, PermissionRequest, Stop, StopFailure, SubagentStop, SessionEnd). Each hook is a shell command configured in `~/.claude/settings.json`. Claude passes a JSON payload via stdin containing fields like `session_id`, `cwd`, `hook_event_name`, `tool_name`, etc.

### The hook chain

```
Claude CLI process (connected to Terminal tab's TTY)
  └─ spawns hook command from settings.json
       └─ run_update_status.sh (bash wrapper)
            └─ python3 update_status.py (reads stdin JSON, writes session-status.json)
```

### Why hooks must NOT be backgrounded

**Rule: Never append `&` to hook commands in settings.json.**

When a hook command ends with `&`, the shell forks and the child process is detached from the process tree:

```
Claude CLI (pid=1234, tty=ttys003)
  └─ shell (forks, parent exits immediately)
       └─ backgrounded child (ppid=1 after reparenting, tty=??)
            └─ python3 (no access to original TTY)
```

This breaks:
1. **TTY capture** — `$PPID` in the wrapper points to PID 1, not Claude. `ps -p 1 -o tty=` returns `??`.
2. **PID tracking** — `os.getppid()` in Python returns 1, making the stored PID useless for process detection.

Without backgrounding, the chain stays connected:

```
Claude CLI (pid=1234, tty=ttys003)   ← $PPID in wrapper
  └─ run_update_status.sh
       └─ python3
```

Hook execution takes ~23ms. Claude does not noticeably pause.

### What data the hooks capture

| Field | Source | Written on | Purpose |
|-------|--------|-----------|---------|
| `session_id` | stdin JSON from Claude | Every event | Unique session key |
| `directory` | `stdin_data["cwd"]` or `os.getcwd()` | Every event | Grouping, display, terminal actions |
| `status` | CLI argument to update_status.py | Every event | running/waiting/done/closed |
| `pid` | `os.getppid()` | Every event | Dead PID detection (reaper) |
| `tty` | `AGENTPULSE_TTY` env var (from wrapper) | Every event | Session attach (Terminal window focus) |
| `t3_thread` | `T3CODE_THREAD_ID`, if T3 is the parent process | Every event | Opening the thread in T3 |
| `summary` | Extracted from UserPromptSubmit prompt | On prompt submit | Display label |
| `activity` | Extracted from PostToolUse tool_name/input | On tool use | Live activity label |
| `symbol` | Assigned from pool on first event | Once per session | Visual identity in menubar |

### TTY capture: the full story

**Goal:** When user clicks a session row, find and focus the Terminal.app window where that Claude session is running.

**Solution:** Match by TTY device path.

**Capture (hook time):**
1. `run_update_status.sh` runs `ps -p $PPID -o tty=` — returns e.g. `ttys003`
2. Exports as `AGENTPULSE_TTY=ttys003`
3. `update_status.py` reads env var, stores `session["tty"] = "/dev/ttys003"`

**Match (click time):**
1. Swift reads `session.tty` from JSON
2. AppleScript iterates `windows` → `tabs` of Terminal.app
3. Compares `tty of tab` to stored value
4. On match: selects tab, sets window index to 1 (brings to front), activates Terminal
5. No match: falls back to opening new terminal at session directory

**Why not other approaches:**

| Approach | Why it failed |
|----------|--------------|
| `os.getppid()` → PID | Returns 1 when hooks backgrounded via LaunchAgent |
| Process tree walk | Backgrounding (`&`) breaks the tree — parent exits, child reparented to PID 1 |
| `tty` command in wrapper | Hook's stdin is piped JSON, not a terminal. `tty` returns "not a tty" |
| `lsof -d cwd` on Claude PID | macOS reports home dir for all Claude processes regardless of actual working directory |
| Match `--resume <uuid>` args | Claude's resume UUID doesn't match the `session_id` from hooks — different ID spaces |
| Window title matching | Terminal window titles don't reliably contain the project directory name |
| `$PPID` with `&` | Backgrounded process's parent exits immediately, `$PPID` becomes 1 |
| `$PPID` without `&` | **This works.** Parent is Claude CLI, which has the TTY. |

**Edge cases:**
- Old sessions without `tty` field: falls back to opening new terminal
- Session's Terminal window closed: no matching TTY found, opens new terminal
- Multiple tabs on same window: finds and selects the correct tab

## Worktree Architecture

### Sibling layout (not nested)

```
/home/dev/
  myproject/              ← original repo
  myproject-falcon/       ← worktree (sibling, auto-named)
  myproject-otter/        ← another worktree
```

Previous design nested worktrees inside `.worktrees/` inside the repo, which required `.gitignore` management and was harder to discover.

### Auto-naming

~200 animal words in `worktreeWords` (in AgentPulseLib for testability). `pickUnusedWord()` checks existing directory names matching `<repo>-<word>` pattern and returns a random unused word. Returns nil when all exhausted.

### Branching from worktrees

`git worktree add` works from inside another worktree (git shares the object database). `git rev-parse --show-toplevel` from inside a worktree returns that worktree's root, which is used to determine the parent directory for sibling placement.

### Lineage detection

`worktreeLineage(directoryName:)` splits on the last hyphen and checks if the suffix is a known word. Handles hyphenated repo names: `my-cool-project-falcon` → `("falcon", "my-cool-project")`.

## Session Data Architecture

### Directory field

`session["directory"]` is overwritten on every hook event with the current `cwd` from Claude's stdin JSON. It's "latest cwd" not "launch directory." In practice these are the same because Claude doesn't change cwd mid-session, but the code doesn't assume that.

The directory drives:
- Group headers in the dropdown menu (basename)
- Fallback summary label when prompt is a placeholder
- Worktree lineage display (`word → repo`)
- "Open in Terminal" path
- "Create New Worktree" repo root detection

### PID field

`session["pid"]` is `os.getppid()` — the parent of the Python hook script. Without backgrounding, this is the Claude CLI process. Used only for dead PID detection (session reaper), not for TTY lookup (which uses the `tty` field instead).

### TTY field

`session["tty"]` is the Terminal tab's TTY device path (e.g. `/dev/ttys003`). Captured by the shell wrapper via `ps -p $PPID -o tty=`. Used exclusively for session-attach (finding and focusing the Terminal window on click).

### T3 threads

`session["t3_thread"]` marks a session as a T3 thread. `T3CODE_THREAD_ID` and `CLAUDE_CODE_ENTRYPOINT` aren't proof, because a Claude started by a script inside a thread inherits both. So the hook also requires that Claude has no terminal and that its parent process is the T3 app (`t3_thread_id`). If unsure, it is an ordinary session. Once confirmed, the mark is kept for as long as that process runs, even if the session leaves the list, because the parent changes if T3 quits first. The check runs before the hook takes the shared lock, so a slow `ps` can't hold up the app.

The mark is copied to the shadow file, history and saved workspaces, because T3 stops Claude while a thread is idle. A marked session is never resumed in Terminal: that would make a second copy. Clicking it opens `t3code://threads/<environment>/<thread>` (`t3ThreadLink`), with the environment ID read from `~/.t3/userdata/environment-id`. If that fails, an alert says so.

**Kept rows.** T3 ends an idle thread's Claude, and the reaper then removes the session. `T3ThreadStore` asks `t3 thread list --json` and `rowsWithT3Threads` adds a row for each unsettled thread without a session. `SessionStore.rows` is what the list shows; `sessions` is what can be acted on.

- Kept rows never enter `session-status.json`, so they can't add history entries or alerts. They are cached in `agentpulse-t3-threads.json`.
- "Needs you" is `waitingForInput`. During an approval prompt `status` stays "running", and it is "waiting" while T3 only watches a pull request.
- Kept rows show "failed", "stopped" (T3's cancelled and interrupted) and "starting" (preparing, queued and starting). A status AgentPulse doesn't know shows as none.
- Only `threadId` and `projectId` are required in T3's answer and the saved file. Other fields have defaults, and an entry that can't be read is skipped. If no entry can be read, the answer counts as failed, so rows don't vanish. It also does if no entry has `settled`, or every old settled thread would come back.
- A row goes when T3 reports its thread as settled or stops listing it. If T3 is closed or its answer can't be read, rows stay without a status.
- T3 can't list projects, so AgentPulse asks about folders where it has seen a T3 session, then remembers the project ID. The command runs from `/`, and every answer's project ID is checked: T3 treats an unknown ID as a path, which can match the project in the current folder.
- Each call costs about 0.5 s of CPU. It runs for every project in the list when the popover opens and every 30 seconds, and for one project 2 seconds after one of its sessions changes. Projects with nothing to show are asked about every 5 minutes. If T3 is closed, one call finds out for all of them.
- T3 leaves threads that work as another thread's subagent, and side chats, out of its list. They have a row only while their Claude runs.

**Live rows.** `rowsWithT3Threads` also gives each T3 session its thread's title, and corrects its status (`liveStatus`), because no hook reports that a turn was interrupted, and `StopFailure` covers only API errors. These changes exist only in `rows`: the status file and alerts keep the hook's status. Alerts use the title too (`alertBody`).

- T3 only overrides "running" and "done", and only with failed, stopped, done or starting. A hook's "waiting" always stays, and its "failed" only gives way to "starting". T3's own "running" and "waiting" are ignored, because the hook knows sooner.
- "Starting" never replaces "running": a message queued while Claude works gives T3's thread the status of the queued run.
- An answer counts only if T3 was asked at least 2 seconds after the session's last hook event. T3 updates its list a moment after the hook runs, so an earlier answer may describe the previous turn. If a check ran too early, `nextT3Check` repeats it once those 2 seconds are up.
- If T3 stops answering, live rows keep a failed, stopped or done status until the next hook event, but not "starting".

**"New" and "Failed" labels.** `ThreadLabels` keeps, by thread, which ones finished without the user opening them since. It is saved in `agentpulse-t3-labels.json`, with the time labels were first used: older finishes never get one. `rowLabels` puts labels on live and kept rows, except busy ones.

- T3's list doesn't say when a thread finished or was opened, so `readT3Activity` reads that every 3 seconds from T3's database, `~/.t3/userdata/statev2.sqlite`. It uses the system's SQLite, in the background, and only for the fields it needs. Its contents are never logged.
- The connection is read-only. Even so, SQLite would create the `-wal` and `-shm` files if they were missing, which they are while T3 is closed, so the database is then left alone.
- The format is private to T3. If anything is missing, locked or unreadable, `T3Thread.status` and `latestRunId` have to do: a label then needs the finish to be seen as it happens, and opening the thread in T3 isn't noticed. An answer from the list counts only if T3 was asked at least 2 seconds after the database was last read (`projectsToDistrust`), so one failed read can't bring back older news.
- The run that finished is the latest one with a finish time, not `latestRunId`, which can already be a queued message. Runs that were undone, or cancelled before they started, don't count.
- A thread counts as opened if `lastVisitedAt` is at or after the finish, or `opens.openedAt` is after it. `lastVisitedAt` holds the thread's last change as of the visit, so opening an unchanged thread doesn't move it. That is why only `openedAt` ends "Mark as New". Choosing "Mark as New" on a row with a label clears it, and counts as opening the thread from AgentPulse. T3 isn't told.
- Looking at the list clears labels too: when the popover closes, `markSeen` clears those it showed. It doesn't clear ones the user chose with "Mark as New", which is why the menu bar badge leaves those out (`justFinishedThreads`), nor ones still held back. While the popover is open, the badge is drawn empty but keeps its width, because a change of width would leave the popover's arrow beside the item.
- T3 notes up to 10 seconds late that the user is watching a thread, so a label appears 12 seconds after the finish. Until then the row keeps its place among the running ones (`rowsAwaitingLabel`). After that, a finished T3 row without a label sorts at the bottom, even while its Claude is open.
- Helper threads (`relationshipToParent` is "subagent") get no label. `createdBy` isn't used: threads Claude starts at the user's request also say "agent".

**Pin, focus, name and dismissal.** `ThreadChoices` keeps these by thread in `agentpulse-t3-choices.json`, because a thread's session comes and goes. `rowsAsChosen` applies them to live and kept rows. Terminal sessions still use `pinned_sessions` and `champion_session`.

- When the status file loads, `sync` moves a T3 session's pin and focus out of it, which also carries over choices from earlier versions. Names go both ways, so a thread's next session has the name too, and with it history and workspaces. An empty name means the user removed it.
- Only one row has the focus: focusing a Terminal session ends a thread's focus, and the other way round. If a thread's focus couldn't be cleared, the Terminal session's wins. Settling or dismissing a thread ends its focus. Its pin and name stay.
- Dismissing only hides the thread in AgentPulse, until a run that started after the dismissal (`startedAt` in T3's database, or in T3's list a new `latestRunId` that isn't about to start; a message already queued counts once it runs). Its session isn't touched. A thread that T3's list lacks can't be followed, so its session is removed instead, as for Terminal.
- Snoozed threads are hidden until `snoozedUntil`, unless they need the user.
- Alerts follow the list: `isHidden` decides for both, so a hidden thread sends none. T3 reports a dismissed thread's next run a few seconds late, so its alerts are held until then and sent if the status is still the same (`sendHeldAlerts`).
- If any part of the file can't be read, it is copied aside and the rest is kept. If it can't be opened or saved, a change is refused with an alert: a name written only to the session would be undone by the older one here. Deleting the status file doesn't reset these choices: delete this file too.

If T3 is uninstalled, its rows stay marked until `agentpulse-t3-threads.json` is deleted and the app restarted.

## AppleScript Usage

AgentPulse uses AppleScript (`NSAppleScript`) in four places:

1. **Attach to session** — iterates Terminal.app windows/tabs, matches TTY, brings window to front, and returns the window's `id` (Terminal's AppleScript window id is its CGWindowID, which the Accessibility layer uses to address that exact window)
2. **Open in Terminal** — `do script "cd /path"` opens a new Terminal window and returns its window id
3. **Worktree launch** — `do script "cd /path && claude"` opens Terminal and starts Claude
4. **Tile window query** — reports every tracked tab's TTY with its window's id and bounds, so the snap/tile feature (WindowControl.swift) can plan a deterministic grid and resolve windows by identity

The snap/tile features additionally require two TCC permissions: **Automation** (Apple Events to Terminal, like the uses above) and **Accessibility** (moving/resizing windows via the AX API). A denied Automation permission is surfaced in the tile summary rather than reported as "no windows". A snap that can't reach its window shows an alert and moves nothing.

System Settings calls the Accessibility permission "Device Control and Data Access" in macOS 27.0 to 27.2 and "System & App Protection Override" from 27.3 (`windowControlPermissionName`). From 27.3 users can choose to be asked every time, so access can be refused partway: `AccessFailure` tells a refusal apart from a closed window, the action stops and says why, and Restore keeps the frames of every window it couldn't move, including one left partway (resized but not yet repositioned).

The global hotkey needs no permission: `GlobalHotkey.swift` registers the one shortcut with Carbon's `RegisterEventHotKey` instead of watching every key press.

### Snap, tile and restore

- **Private API:** `WindowControl.swift` calls `_AXUIElementGetWindow` (HIServices, undocumented) to get an AX window's CGWindowID, the same technique Rectangle uses. When it returns no id, windows are matched by frame instead.
- **Tile order** (`tileSortKey`): focused session, waiting, finished in the last 30 seconds, older done, running. Pinned breaks ties within a tier.
- **Tile cap** (`defaultTileLimit`, 4): counts only windows that can be moved. Tabs sharing a window use one slot, and a window on another Space gives its slot to the next in order. A lone window stays where it is; Maximize is there for filling the screen.
- **Popover:** it is transient, so bringing Terminal forward closes it. `holdPopoverOpen` shows the message from Tile or Undo for two seconds and then closes it, whether or not Terminal came forward. A click inside keeps it open.
- **Restore** (`LayoutHistory` in AgentPulseLib): stores two frames per window, the user's own and the arranged one. A window still where the last action put it keeps its saved original; one the user has since moved gets a new original. Windows moved by earlier actions stay in the history too, unless the user has since moved them by hand. Restore switches between the two layouts, and finishes a partly failed Restore before switching back. Frames are read back after every move because Terminal rounds sizes to its character grid. The history is in memory only and is lost when the app quits.
- **Undo button:** the footer button that runs Restore is titled by `LayoutHistory.restoreTitle`: "Undo Tile", "Redo Snap", or "Undo Moves" when it covers more than one kind of action. Restoring a workspace starts a new history, and so does the first snap or tile after one, so "Undo Restore" returns to the layout just before it, even a tiled one. If no window had to move, there is nothing to undo and the button is hidden. Only windows left partway through a move are carried over.
- **Workspaces** (`WorkspaceManager`, planning in `WorkspaceRestore.swift`): Save writes the sessions at once, then adds each window's frame from Terminal's own bounds, which needs only Automation and sees every Space. Restore All asks `claude agents --json` which sessions still run, so none is opened twice, even one that has left the list. If Claude can't answer, the process IDs in `session-shadow.json` do instead. Claude lists a session only once it has started, so ones resumed in the last 30 seconds count as running (`RecentlyOpened`). Ended sessions are resumed in new windows, except T3 threads (`t3Thread`) and others that ran without a terminal when saved (`ranWithoutTerminal`): T3 stops Claude while a thread is idle, so resuming it in Terminal would make a second copy. If that isn't certain, the session is resumed. Windows of running ones are moved, which the Undo button can reverse. Frames whose title bar would be off every screen move to the nearest one. Only Terminal windows have positions; windows on another Space can't be moved, and are reported only if Terminal says they are out of place.
- **Focus Session** (`champion_session` in settings; "champion" in code): at most one session. It ranks first in the list and when tiling, and ends when cleared, replaced, dismissed, or the session exits. A T3 thread's focus is kept by thread instead and outlasts its sessions (see T3 threads).

These are distinct from **terminal-notifier** which handles desktop notifications (banners). terminal-notifier and AppleScript serve completely different purposes:
- terminal-notifier → push notification banners to Notification Center
- AppleScript → control Terminal.app windows programmatically

## Testing Architecture

### Unit tests (pure logic, no I/O)

In `AgentPulseLib` target — testable without AppKit:
- `pickUnusedWord` — word selection with various taken/available states
- `worktreeLineage` — directory name pattern matching
- Sort order, display labels, session reaper

### Integration tests (real git repos)

In `WorktreeHelpersTests` — create actual git repos in temp directories:
- Each test creates a unique temp dir: `FileManager.default.temporaryDirectory` + UUID
- All git operations use `Process` with `/usr/bin/git`
- Cleanup via `defer { try? FileManager.default.removeItem(at: tmp) }`
- Tests verify: worktree creation, porcelain parsing, dirty-commit-branch flow, worktree-from-worktree

No test artifacts persist on disk. The OS temp directory provides additional cleanup as a safety net.

## Session Lifecycle

### Hook event → status mapping

```
SessionStart      → "running"     (session appears in menubar)
UserPromptSubmit  → "running"     (captures user prompt as summary)
PreToolUse        → "running"     (fires before any permission prompt)
PostToolUse       → "running"     (captures tool activity)
PostToolUseFailure→ "running"     (ends "waiting" if this tool asked)
PermissionRequest → "waiting"     (notification sent)
Stop              → "done"        (notification sent, session still alive in terminal)
StopFailure       → "failed"      (notification sent; fires instead of Stop when an API error, such as a usage limit, ends the turn)
SubagentStop      → unchanged     (ends "waiting" if that subagent held the last open prompt)
  ↕ user types another prompt → back to "running"
SessionEnd       → "closed"      (recorded to history, then removed from active sessions)
```

**Critical distinction:** "done" = Claude finished its current turn, waiting for user input. "Failed" = an error ended the turn; otherwise it is treated like "done" (`isFinished`): cleared, tiled and removed the same way. "Closed" = session truly exited (`/exit`, Ctrl+C, terminal closed). History only records on "closed", not "done".

### Session history and resume

History lives in `~/.claude/session-history.json`, newest first, up to 50 entries. Sessions without a real prompt are skipped. Two writers share it:

- **`update_status.py`, on SessionEnd:** saves the entry, then scans the transcript and adds cost, model, turns and context %. The entry goes first because SessionEnd hooks get about 1.5 seconds in total and a long transcript could use that up. Claude Code writes one reply over several transcript lines and repeats the same usage on each, so cost and turns count each `message.id` once. Turns are therefore Claude's replies, including those between tool calls, not prompts.
- **The Swift app, when the reaper finds a dead process:** covers exits where SessionEnd never fired. It keeps any cost, model and custom name already stored for that session.

`session-shadow.json` is the safety net. The hook keeps a copy of each session there, with its process ID, and removes it only once the history entry is saved. A session can leave the list first (auto-clear, dismissal), so the app checks every 10 seconds for copies whose process has died and records them (`ShadowFile`, `recordLeftovers`). Copies stay while the process is alive, and for 30 days otherwise.

Rules both follow (`HistoryFile` in AgentPulseLib; `load_history` and `save_history` in Python):

1. Hold `session-status.json.lock` for the whole read, change and write. Neither helper is reentrant.
2. Replace the file in one step, so nobody reads a half-written one.
3. Copy a damaged file to `session-history.json.damaged-<time>` before replacing it, and keep every entry that still reads.
4. Leave the file alone if it can't be opened.
5. If saving fails, keep the session and its shadow copy, so the app can retry.

**Clear** also deletes damaged copies of the history and shadow files, backfill backups, and shadow copies of sessions that have ended.

Double-clicking a history entry opens its T3 thread if it has one. Otherwise it runs `cd <directory> && claude --resume <sessionId>` in a new Terminal window. The `sessionId` from hooks IS the same UUID used by `claude --resume`.

### Broken text and damaged files

Text cut in the middle of an emoji leaves half a character (a lone surrogate, such as `\ud83d`). Python's `json` accepts it; Swift then rejects the status and shadow files whole, and drops the history entry. Both sides therefore replace it, and bytes that aren't UTF-8, with U+FFFD: `repair_json` in Python on the hook's input, on every file it reads and on everything it writes, and `repairedJSON` in AgentPulseLib on every one of these files it reads. Keep the two in step. They work on JSON text, not parsed values, so no field can be missed.

Neither side replaces a file it couldn't read with an empty one. A missing file is different: starting empty is right, because deleting the status file is how to reset AgentPulse.

| `session-status.json` | App (`StatusFileStore`) | Hook (`load_status`) |
|---|---|---|
| Only broken text | Repairs the text, keeps everything | Same |
| Damaged | Copies it aside, keeps each value that reads, fills the rest from the last good version in memory, else from the backup | Leaves it for the app, but still updates shadow and history |
| Can't be opened, copied or saved | Leaves it alone and tries again every second | Leaves it alone |

- **Only the app repairs a damaged status file**, because the hook has no memory of the settings. If the app isn't running, the file waits until it starts. The app also saves the file once at startup, because Swift accepts some JSON that Python rejects, such as a trailing comma left by a hand edit.
- **Backup:** `session-status.json.backup` is written only by the app, and only from a version it read or saved without damage: at once when settings, pins or names change, otherwise at most once a minute, and on quit. If it exists but can't be opened, the repair waits, so it is never replaced by something worse. It holds sessions as well as settings, because loading drops pins whose session isn't listed. Restored sessions that have since ended are removed by the reaper.
- **Deleted status file:** before the app replaces the backup, it renames the old one to `session-status.json.backup.before-reset-<time>`. Usually a hook recreates the file first, so the app also treats a file without settings as a fresh start: only the hook leaves them out. A backup without any choices by the user isn't kept, so it can't push out a good one. The newest three are kept, and `uninstall.sh` deletes them. Renaming works even when the disk is full or the backup can't be read.
- **Private files:** these files hold prompts, so both sides create them, their temporary files and their copies with mode 0600 (`writePrivately` in AgentPulseLib, `_create_private` in Python), rather than tightening them afterwards. At startup the app tightens status and history files left by earlier versions. `agentpulse-workspaces.json` holds prompts too and is treated the same way.
- **Copies** are named `<file>.damaged-<time>`. For the status and shadow files, an identical copy is never made twice and only the newest three are kept.
- **Shadow file:** the hook copies a damaged one aside, then starts again with the entries that read. The app never writes one it can't read.

### History management

Each history entry in the dropdown has a submenu with:
- **Resume** — opens Terminal with `cd <dir> && claude --resume <id>`
- **Delete** — removes just that entry from history

A **Clear History** button at the bottom of the history submenu prompts "Are you sure?" before wiping all entries.

NSMenu items with submenus cannot fire their own action on click — the submenu opens on hover instead. So history entries are non-actionable parents; Resume and Delete are in the submenu.

### Reaper vs SessionEnd race condition

**Problem:** The dead PID reaper runs every 1 second. When Claude exits (`/exit`), the Stop hook fires (status → "done"), then the process dies. The reaper may detect the dead PID and remove the "done" session before the SessionEnd hook fires. When SessionEnd arrives with status "closed", `update_status.py` looks up the session — it's gone, so nothing happens. History never records.

```
Stop hook → status "done" → PID dies → reaper removes session → SessionEnd hook → session not found → no history
```

**Fix (Python side):** When "closed" arrives and the session doesn't exist, `update_status.py` creates a minimal entry with backfilled fields (`directory`, `name`, `symbol`, `started_at`) so the Swift app can still pick it up for history.

**Fix (Swift side):** The "closed" transition handler was inside `postNotificationIfNeeded`, gated behind `guard wantsNotification || wantsSound`. Moved the "closed" check before this guard so history always records.

### Ghost session filtering

Ghost sessions are sessions that were started but never received a real user prompt. These come from briefly launching `claude` and immediately exiting — NOT from subagents (Task tool subagents run inside the same CLI process and don't fire separate hooks).

Detection: check if the session summary is a placeholder value ("Session started", "Process ended", "Processing...", "Needs permission", "Finished"). If so, skip recording to history.

### Stop hook fields

The Stop hook provides: `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `stop_hook_active`, `last_assistant_message`. It does **NOT** provide `total_cost_usd`, `total_input_tokens`, or `total_output_tokens`.

## Session Cleanup

### TTY-based deduplication

When `claude --resume <id>` is used, Claude generates a **new** `session_id` in hook payloads — it does not reuse the original. This means the old session lingers in `session-status.json` while a new one appears.

**Fix:** In `update_status.py`, before creating/updating a session, scan all existing sessions. If another session owns the same TTY, remove it and release its symbol. This works because only one Claude process can run in a terminal tab at a time.

```python
if tty_path and status != "closed":
    for key in list(sessions.keys()):
        if key != session_key and sessions[key].get("tty") == tty_path:
            release_symbol(data, key)
            sessions.pop(key)
```

### Dead PID reaper (enhanced)

The Swift app's reaper runs every 1 second and checks `kill(pid, 0)`. A process that started after the session was last seen has reused the ID and counts as dead (`isProcessAlive`):

| Session Status | PID Alive | Action |
|---|---|---|
| running/waiting | Dead | Mark as "done" (summary: "Process ended") |
| done | Dead | **Remove entirely** + release symbol (a T3 thread gets a kept row) |
| done | Alive | Keep |
| any | No PID | Skip |

Previously, "done" sessions with dead PIDs were kept indefinitely, requiring manual dismiss or TTL expiry. Now they auto-vanish.

**Caveat:** `os.getppid()` captures the Claude CLI's PID, but after Claude exits, the parent shell process may keep the same PID alive. In practice, PID recycling and shell exit cause the reaper to eventually clean up, but some sessions may persist slightly longer than expected.

### Auto-clear

`expiredSessionKeys` removes "done" sessions older than the auto-clear TTL (5 minutes by default), even if Claude is still open; the row returns on the next prompt. Pinned, focused and renamed sessions are exempt, because removing the row would discard those choices. The dead PID reaper still removes them when Claude exits. It needs a process ID for that, so sessions without one do expire.

### Worktree session grouping

Sessions in worktree directories (e.g. `/home/dev/myproject-falcon`) are grouped with their parent repo (`/home/dev/myproject`) in the dropdown menu via `groupKey(forDirectory:)`. This function uses `worktreeLineage()` to detect the `<repo>-<word>` pattern and maps back to the parent path.

The group header shows the parent repo's basename. Worktree sessions display both their unique symbol and lineage: `⠋ ♪ falcon → myproject · Fixing auth - running`.

## Common Pitfalls

1. **Don't background hooks** — `&` at the end of hook commands breaks TTY capture and PID tracking
2. **Don't use `tty` command in hooks** — hook stdin is piped JSON, not a terminal device
3. **Don't trust `os.getppid()` from LaunchAgent hooks** — returns 1 (launchd) when backgrounded
4. **Don't match Terminal windows by title** — titles are unreliable and user-configurable
5. **Don't use `lsof -d cwd`** — macOS often reports home directory for all processes regardless of actual cwd
6. **Hook `session_id` IS the `--resume` UUID** — they're the same ID space. `claude --resume <session_id>` works. However, `claude --resume` creates a NEW `session_id` for hook payloads, so TTY dedup is needed to clean up the old entry.
7. **`ps -o tty=` returns `ttys003` not `/dev/ttys003`** — prepend `/dev/` not `/dev/tty`
8. **`Result<Bool, String>` doesn't compile in Swift** — `String` doesn't conform to `Error`, use a tuple instead
9. **Session reaper overwrites simulated test sessions** — `os.getppid()` in hook scripts returns the parent PID. When simulating hooks from the command line, the parent exits immediately, so the reaper marks the session as "done" within 1 second. Real Claude CLI sessions stay alive so this isn't a problem in practice.
10. **Claude Code terminal title is not accessible from hooks** — The smart title shown in Terminal.app (e.g. "Terminal Header Differences") is generated internally by the Claude CLI and written via ANSI escape sequences (`\033]0;Title\007`). It is not stored in the transcript JSONL, not passed via hook stdin, and not persisted anywhere on disk. The only summary we can build is from the raw `prompt` field in `UserPromptSubmit`.
11. **NSMenuDelegate `willHighlight` enables hover-to-preview** — `menu(_:willHighlight:)` fires when a menu item is highlighted (hovered), enabling live sound preview in submenus without clicking.
12. **Don't use `lockFocus`/`unlockFocus` for SF Symbol tinting** — SF Symbols are vector-based; the old bitmap `lockFocus` approach produces empty/invisible images. Use `NSImage.SymbolConfiguration(hierarchicalColor:)` instead.
13. **`claude --resume` generates a new `session_id` in hooks** — even though the resume UUID and hook `session_id` are the same ID space, resuming creates a NEW session_id for hook events. TTY dedup handles this by cleaning up old sessions on the same terminal tab.
14. **"Done" sessions with dead PIDs should be removed, not kept** — previously the reaper only transitioned running/waiting → done. Dead "done" sessions piled up indefinitely. Now they're auto-removed.
15. **Reaper can remove sessions before SessionEnd fires** — Stop → PID dies → reaper removes "done" session → SessionEnd finds nothing → history skipped. Fix: `update_status.py` backfills a minimal "closed" entry when the session is already gone.
16. **"Closed" handler must not be gated behind notification settings** — history recording was inside `postNotificationIfNeeded`, guarded by `guard wantsNotification || wantsSound`. If both disabled, history never recorded. Moved "closed" handling before the guard.
17. **NSMenuItem with submenu can't fire its own action** — clicking opens the submenu, not the action. History entries must use submenu items for Resume/Delete rather than click-to-resume + hover-for-submenu.

## Notification Architecture

### Clicking a banner

terminal-notifier runs a shell command when its banner is clicked. That command is `AgentPulse --attach <session key>`: `main.swift` sees the flag, sends the key to the running app as a distributed notification and exits. The app then follows the same path as a click on the session's row, using its existing Automation permission. A session that has since left the list is opened from the copy kept when its banner was posted; that copy is lost when the app restarts, after which only T3 threads found in history still open. If the session's tab has been closed and Claude has exited, a new window runs `claude --resume` (`reopenCommand`); if Claude still runs somewhere else, the window only goes to the folder, so there are never two copies. Banners from the osascript fallback can't be handled, because macOS credits them to Script Editor.

### Untrusted text

Folder names, prompts and summaries can contain anything. `ShellCommands.swift` builds every command that includes them: `shellQuote` for shells, and `on run argv` values for AppleScript. Never put such text inside a script.

### Four-state notification model

Two independent toggles (`notificationsEnabled` + `soundEnabled`) produce four behaviors:

| Notifications | Sound | Result |
|---|---|---|
| On | On | Banner + sound (via terminal-notifier or osascript) |
| On | Off | Silent banner (notification with no sound) |
| Off | On | Sound only (`NSSound.play()`, no banner) |
| Off | Off | Nothing |

### Per-event sounds

Each event type has its own configurable sound stored in settings:

| Event | Setting | Default | Purpose |
|---|---|---|---|
| Waiting (needs permission) | `waiting_sound` | Purr | Gentle attention nudge |
| Done (finished or failed) | `done_sound` | Glass | Satisfying completion chime |

Sounds are played via:
- **With banner**: terminal-notifier `-sound` flag or osascript `sound name` parameter
- **Without banner**: `NSSound(named:)?.play()` directly

### Sound picker UI

Three-level nested menu: `Sound: On ▸ Turn Off | Waiting: Purr ▸ [sounds] | Done: Glass ▸ [sounds]`

`SoundPickerMenu` is an `NSMenu` subclass that implements `NSMenuDelegate`. The `willHighlight` delegate method plays the sound when the user hovers over an option, providing live preview before selection.

## Prompt Summary Architecture

### Preamble stripping

`_strip_preamble()` in `update_status.py` removes conversational prefixes from user prompts to extract the meaningful action. The function:

1. Maintains a static list of ~70 prefix patterns, ordered longest-first within categories
2. Loops until no more prefixes match (handles chained preamble like "Yeah, let's go ahead and")
3. Is case-insensitive but preserves the original casing of the remaining text
4. After stripping, the first letter is auto-capitalized

**Important:** Only one prefix is stripped per loop iteration (`break` after match), but the outer loop continues. This prevents accidentally stripping content that happens to start with a prefix word after the first strip.

### Why not use Claude's terminal title

The terminal title (e.g. "Terminal Header Differences") would be ideal as a session summary, but it's inaccessible:
- Not in hook stdin JSON (`prompt`, `session_id`, `cwd`, `hook_event_name` only)
- Not in transcript JSONL (messages, progress, system events — no title field)
- Not in any metadata file on disk
- Generated internally by Claude CLI, written directly to terminal via ANSI OSC escape sequences
- The `transcript_path` field is available but contains the full conversation JSONL, not a summary

## Testability Pattern

### Extracting pure functions for testability

AppKit code (StatusBarController, SessionStore) can't be easily unit tested. The pattern used throughout:

1. Extract pure logic into `AgentPulseLib` (no AppKit dependency)
2. AppKit code calls the pure function
3. Tests import `AgentPulseLib` only

Examples:
- `expiredSessionKeys()` — extracted from `SessionStore.clearExpiredSessions()`
- `autoClearLabel()` — extracted from `StatusBarController.autoClearLabel()`
- `reapStaleSessions()` — extracted from `SessionStore.reapStaleSessions()`
- `resolveAttachAction()` — decides between TTY-based window focus vs new terminal
- `isValidTTY()` — validates `/dev/ttysNNN` format
- `detectStatusTransitions()` — compares old/new session snapshots for notification triggers
- `pickUnusedWord()`, `worktreeLineage()`, `groupKey()` — pure from the start

**End-to-end checks.** `Tests/AgentPulseAppTests` runs the app's own `SessionStore` and the real hook script, with a stand-in for the `t3` command and a made-up database like T3's. `World` puts all of it in a temporary home folder (`CFFIXED_USER_HOME`) and stops if the app would use the real one. The tests call `everySecond()` in place of the timer. They cover what happens between files, hook, T3 and list, but not how rows look, clicks, or T3 itself: list those as manual steps.

## Cross-Space Window Attach

### Problem

Clicking a session row sometimes brought the Terminal window to the current Space instead of switching to the window's Space. Inconsistent behavior.

### Root cause

AppleScript's `activate` command is less reliable for cross-Space switching than Cocoa's native `NSRunningApplication.activate()`. The old code did everything in one AppleScript block.

### Fix

Split into two steps:
1. **AppleScript** — finds matching TTY tab, selects it, sets `index of w to 1` (frontmost within Terminal)
2. **Swift `NSRunningApplication.activate()`** — handles activation through Cocoa's window server, which respects the "switch to Space with open windows" Mission Control setting

### Requirement

macOS setting must be ON: System Settings -> Desktop & Dock -> Mission Control -> "When switching to an application, switch to a Space with open windows"

## When "Waiting" Ends

Claude Code fires hooks in this order (observed on 2.1.356):

```
PreToolUse → PermissionRequest → [user answers: no hook] → [tool runs] → PostToolUse
```

`PreToolUse` fires *before* the prompt, so it can't signal approval. Two mechanisms cover the gap:

1. **Matching (`track_permissions` in update_status.py).** Tools can run side by side, especially in subagents, so a tool event only ends "waiting" if it belongs to the call that asked. `open_tools` and `pending_permissions` in each session record this. `PermissionRequest` carries no `tool_use_id`, so it is taken from the matching `PreToolUse`. Background subagents outlive the turn, so their prompts survive a new prompt or a compaction, and also `Stop` if its `background_tasks` still lists them. `StopFailure` has no such list, so they survive that too. `turn_failed` then remembers the failure: once the prompt is answered, or while such an agent works on, the session shows "failed" until the next turn or an event from Claude itself. Everything else is cleared when a turn starts or ends. `SubagentStop` clears that subagent's prompts; it also fires for Claude's internal helpers, even after `Stop`, so it changes nothing else. A call is also cleared by the same agent starting another tool more than 2 seconds later (the earlier call was denied).
2. **Asking Claude (`PermissionWatch` and `ClaudeStatusPoller`).** While a prompt is outstanding, the app runs `claude agents --json` (about 40 ms) every second, or every 3 seconds once approved. After Claude has reported "waiting", "busy" means approved and "idle" means dismissed. "Busy" is ignored until then, because some hosts may not report prompts.

If `claude` isn't in a standard install location, or the command fails, the app relies on the hooks alone: an approved tool then shows "waiting" until it finishes.

Shadow file writes skip tool events (no history data to record).

## Menu Animation While Open

### Problem

Spinner animation froze when the dropdown menu was open.

### Root cause

The 1-second store timer called `refresh()` which sometimes triggered `buildMenu()`. This created a new `NSMenu` and set `statusItem.menu = newMenu`, but the *old* menu was still being displayed. `sessionMenuItems` then pointed to the invisible new menu, so title updates had no effect.

### Fix

1. Track `menuIsOpen` via `NSMenuDelegate` (`menuWillOpen` / `menuDidClose`)
2. While menu is open, defer `buildMenu()` — only update titles in-place
3. Dedicated animation timer drives spinner frame advancement during menu tracking
4. Deferred rebuild applies in `menuDidClose`

## Single-Instance Guard

### Problem

`pkill` + manual restart created duplicates because the LaunchAgent (`KeepAlive: true`) auto-restarted immediately.

### Fix

On launch, check for existing AgentPulse processes via `NSWorkspace.shared.runningApplications`. If another instance is found, quit immediately. This prevents duplicates regardless of how the app is launched.

## CI / Release Pipeline

### GitHub Actions workflows

| Workflow | Trigger | What it does |
|---|---|---|
| **CI** (`ci.yml`) | Push/PR to main | Build, test, install smoke test |
| **Release** (`release.yml`) | Push `v*` tag | Test, build universal binary, create GitHub Release |

### CI details

Two jobs run in sequence:

1. **build-and-test** — `swift build -c release` + `swift test` (145 tests, 7 suites)
2. **install-smoke-test** — runs `./install.sh` end-to-end on a clean macOS runner, then verifies:
   - Binary exists at `.build/release/AgentPulse`
   - LaunchAgent plist was created
   - Hooks were written to `~/.claude/settings.json`
   - AgentPulse process is running

Both jobs use `.build/` caching keyed on `Package.swift`, `Package.resolved`, and source file hashes. Cache hits skip the ~30s dependency resolution and compilation.

### Release process

1. Merge changes to main (CI must pass)
2. `git tag -a v0.1.x -m "release notes" && git push origin v0.1.x`
3. Release workflow builds a universal binary (arm64 + x86_64), assembles `AgentPulse.app`, zips it with `ditto`, and creates a GitHub Release with auto-generated notes

Artifacts attached to each release:
- `AgentPulse-v0.1.x.zip` — the `.app` bundle (recommended path for users)
- `agentpulse-v0.1.x-macos-universal.tar.gz` — raw binary + install scripts (for contributors who prefer source-style install)
