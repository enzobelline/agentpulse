# Changelog

All notable changes to AgentPulse are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this project
adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- T3 threads that finished and that you haven't opened since show a blue "New"
  label, or a red "Failed" one. They sort below threads that need you and above
  running ones, and a blue badge in the menu bar counts them. Opening
  AgentPulse clears the badge, and the labels go when you close it. Opening the
  thread in T3 or AgentPulse, running it again or settling it clears the label.
  Right-click and choose "Mark as New" to bring it back, or to clear it without
  opening the thread: it is ticked while there is a label. Only threads that
  finish after this update get a label. Finished threads without one sort at
  the bottom, even while their Claude is still open.
- Pins, the focus and names of T3 threads now stay when T3 stops and restarts
  Claude. Threads whose Claude has stopped can be pinned, focused, renamed and
  dismissed too.
- Dismissing a T3 thread hides it until its next run. It used to come right
  back. Nothing changes in T3.
- Threads you snoozed in T3 are hidden until the snooze ends, unless they need
  you.
- Hidden T3 threads send no alerts. A snoozed one still does when it needs you.

### Changed
- T3 threads no longer offer "Open New Session" and "Create New Worktree", which
  opened Terminal.

### Security
- A folder name containing shell syntax, such as `$(command)`, could run that
  command when AgentPulse opened a Terminal there. Folder names are now always
  treated as plain text, including in resume commands and new worktrees.
- Session summaries can no longer run AppleScript through the basic
  notifications used when `terminal-notifier` isn't installed.
- Other accounts on the same Mac could read `~/.claude/session-status.json` and
  your saved workspaces, which contain parts of your prompts. They are now
  private to you, like their copies and the history file. Files that already
  exist are made private when AgentPulse starts.

### Fixed
- A session whose turn ends in an API error, such as a usage limit, now shows
  "failed" and sends a "Claude Failed" alert. It used to keep showing "running".
  Run `./install.sh` (or the app bundle's `configure.sh`) again to add the new
  `StopFailure` hook.
- Text cut in the middle of an emoji could freeze the session list, then wipe
  it along with your pins, names and settings. Now only the broken character is
  replaced, by "�", and files already damaged this way recover by themselves.
- A damaged status file is repaired instead of replaced with an empty one.
  AgentPulse keeps what it can still read and restores the rest from memory, or
  after a restart from a backup it now keeps
  (`~/.claude/session-status.json.backup`). The damaged file is copied aside.
- Deleting the status file still resets AgentPulse, but no longer loses the
  backup of your old settings, pins and names. It is kept as
  `~/.claude/session-status.json.backup.before-reset-<time>`. To go back, quit
  AgentPulse and copy that file over `session-status.json`.
- If the status file couldn't be read when AgentPulse started and was then
  deleted, settings you changed weren't saved.
- Session costs and turn counts in History were too high, often more than
  double. Claude Code can write one reply over several transcript lines, and
  each line was counted. Each reply now counts once. Sessions already in
  History keep their old numbers unless they are resumed and closed again.
- An unexpected token count in Claude's transcript, such as an empty one, no
  longer stops the session from updating or loses its cost in History.
- T3 threads stay in the list until you settle them in T3. They used to
  disappear when T3 stopped an idle thread. A project's threads appear once
  AgentPulse has seen one of them run. Threads in T3's own worktrees are now
  grouped under their project.
- T3 threads show their T3 title while Claude runs and in notifications, not
  just after it stops. A name you set in AgentPulse still comes first.
- T3 threads that failed, or that you stopped, say so instead of "done" or
  "running", and ones about to run say "starting". While Claude is open this
  can take about half a minute. The footer counts them too.
- Opening Rename and leaving the suggested text unchanged no longer saves it as
  the session's name.
- One T3 thread that AgentPulse can't read no longer stops the whole list from
  updating.
- Clicking a T3 thread, or its notification, opens that thread in T3. It used
  to open an unrelated Terminal window. T3 threads show "Open in T3" instead of
  the Terminal and snap actions, and in History and Workspaces instead of the
  resume actions. Threads saved there before this update keep the old actions.
- Clicking a notification opens the session's Terminal tab. It did nothing
  before. Requires `terminal-notifier`. If you closed that tab, a new window
  resumes the session.
- Notifications whose text starts with `[`, `{` or `-` no longer lose it.
- If macOS refuses access partway through, Snap, Tile and Undo say so, and
  Undo no longer forgets where the windows were.
- Snap shows an alert when AgentPulse isn't allowed to control windows. It did
  nothing before.
- Snapping a session whose window can't be found shows an alert instead of
  moving a different Terminal window.
- Tile Windows fills its four slots with windows it can move. Tabs sharing a
  window use one slot, and windows on other Spaces no longer use any.
- Resuming a session that had ended no longer makes it the Focus Session again.
- Session history could lose entries, or be replaced by a single one, when
  sessions closed while the app was saving. A damaged history file is now copied
  aside instead of overwritten.
- Closing a session with a long transcript could leave it out of history. The
  entry is now saved before its cost and model are worked out.
- Sessions that were compacted and then closed never reached history.
- Sessions that left the list before Claude exited could be missing from
  history if the exit hook was interrupted or ran more than a day later.
- A session that you dismissed, or that auto-clear removed, keeps its name and
  summary if it carries on, and still reaches history when it closes.
- Renaming or un-naming a session is no longer undone when it closes.
- Clear History also deletes backup copies of the history, and the history file
  stays readable only by you.
- Starting the app no longer repeats alerts for sessions that had already
  finished, or alerts when notifications are off.
- A background subagent's permission prompt stays visible after the main turn
  ends. Run `./install.sh` (or the app bundle's `configure.sh`) again to add
  the new `SubagentStop` hook.
- "Waiting" now ends as soon as you answer a permission prompt, instead of when
  the approved tool finishes. Dismissing a prompt with Esc no longer leaves the
  session stuck on "waiting".
- A session keeps showing "waiting" while a prompt is open, even if other tools
  or subagents in the same session finish in the meantime.
- Auto-clear no longer removes pinned or renamed sessions that are still open.
  Clearing them discarded the pin and the custom name.
- Context % could display impossible values (>100%) for Claude 5-era sessions:
  the model-to-window mapping predated the Claude 5 family, and API-generated
  `<synthetic>` transcript lines were counted as real turns. Windows are now
  version-aware (Claude 4.6+ and the Fable/Mythos/Opus families → 1M, older
  Sonnet/Haiku → 200k) and synthetic lines are skipped by both the Python and
  Swift transcript parsers.
- Restoring a workspace could overwrite one session's resume script with the
  next one's before Terminal executed it; each resume now uses its own
  per-session temp file.
- History model names like `claude-fable-5` displayed as raw IDs instead of
  "Fable 5".

### Changed
- Restore All no longer opens a second copy of a session that is still running.
- The `Ctrl+Option+A` hotkey no longer needs the Accessibility permission, so
  AgentPulse doesn't ask for it at launch. Only snapping and tiling do.
- Messages and the installers use the permission's name in your macOS version:
  "Device Control and Data Access" in 27.0 to 27.2, and "System & App Protection
  Override" from 27.3.
- You now have 60 seconds instead of 30 to grant that permission before a snap,
  tile or restore is dropped.
- Refreshed `MODEL_PRICING` against Anthropic's published rates (2026-08-11):
  Fable/Mythos $10/$50, Opus 4.5+ $5/$25, Sonnet 5 $2/$10, Haiku 4.5 $1/$5 per
  1M input/output tokens, with legacy tiers for older generations. Cost totals
  for recent sessions were previously computed at outdated Opus rates.

### Added
- Snap a session's Terminal window to a half of the screen, maximize it or
  center it, from the session's right-click menu.
- Tile Windows arranges up to four session windows in a grid, in order of need:
  focused, waiting, done, then running.
- Undo Tile or Undo Snap puts every window AgentPulse moved back where it was,
  and redoes the move when clicked again.
- Saving a workspace remembers where its Terminal windows are, and Restore All
  puts them back. Workspaces saved earlier have no positions; save them again.
  Sessions in other apps are marked "not in Terminal". Ones without a
  terminal, such as T3 threads, aren't reopened: continue them in their app.
- Focus Session ranks one session above all others in the list and when tiling.
- Snapping and tiling need the Accessibility permission (named differently in
  macOS 27) and Automation access to Terminal.
- Optional `~/.claude/agentpulse-config.json` for overriding context-window
  sizes per model (substring-matched, longest key wins), honored by both the
  hook script and the live transcript watcher. Documented in the README.

## [0.1.2] — 2026-04-23

### Added
- Real-time context-window usage (%) on every running session row, colour-coded
  green / yellow / red, tailed directly from the session transcript with
  sub-second updates.
- Session history now records cost, model, turn count, and final context % when
  a session closes.
- Workspaces tab showing per-project context / turns / duration strips,
  resolved against live state first and history finals second.
- Inline two-click confirmation for destructive actions (Clear All, Clear
  History) in place of modal dialogs.

### Changed
- Session row label now budgets space for name (up to 25 chars) plus summary
  (remaining budget, up to 65 total) so long names can no longer hide the
  summary text.
- Menu bar title is frozen while the popover is open so the popover's arrow
  stays aligned with the status item; the title refreshes immediately on
  popover close.
- Popover auto-closes on click-away in `.accessory` apps — the app is
  activated before `.show()` so `.transient` behaviour can detect outside
  clicks reliably.
- Inline rename replaces the previous NSAlert dialog for both session and
  workspace renames.
- Context-window size is now derived deterministically from the model family
  (Opus → 1M tokens, Sonnet / Haiku → 200k).
- README demo replaced with a short animated recording.

### Fixed
- Rename TextField no longer collects stray keystrokes after focus shifts
  elsewhere; input is capped at 40 characters during typing and on commit.
- "Go to Terminal" no longer aborts and falls back to a new window when a
  minimised or utility Terminal window is encountered during tab iteration.
- Session rows and the footer summary can no longer disagree on running /
  waiting / done counts; the sessions dictionary is snapshotted once per
  render and every view reads from the snapshot.

### Internal
- `composedRowLabel(displayName:summary:)` extracted to `AgentPulseLib` as a
  pure function with full unit coverage.
- 145 Swift tests and 22 Python tests passing. CI runs the full Swift suite
  plus an end-to-end install smoke test on every push.

## [0.1.1] — 2026-04-22

### Added
- Downloadable `AgentPulse.app` bundle attached to GitHub releases, built as a
  universal binary (arm64 + x86_64) and packaged with `ditto` to preserve
  macOS metadata and executable permissions.
- `configure.sh` post-install script for users of the prebuilt bundle; wires
  up Claude Code hooks and the LaunchAgent. Supports `--yes` for
  non-interactive installs.

## [0.1.0] — 2026-04-22

Initial public release.

### Added
- Menu bar status icon with a unique symbol per active session and
  spinner-animated "running" state.
- Click-to-attach: clicking a session row finds the exact Terminal tab
  running that Claude session (matched by TTY device) and brings it to the
  front across Spaces.
- Sibling-layout git worktree creation with animal-word auto-naming,
  accessible from each session's submenu.
- Session grouping by project directory; worktree sessions group with their
  parent repo and display as `word → repo`.
- Persistent session history (last 50 closed sessions) with one-click resume
  via `claude --resume`.
- Smart desktop notifications: prefers `terminal-notifier` when installed,
  falls back to `osascript`. Independent notification and sound toggles plus
  per-event sound picker with hover-to-preview.
- Global hotkey `Ctrl+Option+A` to toggle the dropdown from anywhere
  (requires Accessibility permission).
- Auto-clear TTL for done sessions (off / 5m / 15m / 30m / 1h / 3h / 1d).
- Pin sessions so they remain visible regardless of the visible-session
  limit.
- Conversational-preamble stripping on prompt summaries (e.g. "can you
  please fix the bug" → "Fix the bug").
- Multi-machine sync via `remote_status_paths` setting.
- `install.sh` with smart hook-merge (safe to re-run), and `uninstall.sh`
  that cleans up hooks and the LaunchAgent.

[0.1.2]: https://github.com/enzobelline/agentpulse/releases/tag/v0.1.2
[0.1.1]: https://github.com/enzobelline/agentpulse/releases/tag/v0.1.1
[0.1.0]: https://github.com/enzobelline/agentpulse/releases/tag/v0.1.0
