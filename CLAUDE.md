# AgentPulse

Native macOS menubar app (Swift 6, macOS 15+) that monitors Claude Code sessions.
Read the relevant section of ARCHITECTURE.md before changing hooks, TTY capture,
AppleScript, session lifecycle or notifications. It records why things are the way they are.

## Checks

Run both before calling work done. CI runs them too.

    swift test
    /usr/bin/python3 -m unittest discover Tests

## Where code goes

- `Sources/AgentPulseLib`: pure logic, no AppKit. New logic goes here, with tests.
- `Sources/AgentPulse`: AppKit and side effects. Keep it thin.
- `update_status.py`, `run_update_status.sh`: the Claude Code hook. Never background it.
- Tests use Swift Testing (`@Test`, `#expect`), not XCTest.

## Running the real app

- `swift build` does not update the running app. It runs from a copy in `AgentPulse.app`,
  which `./install.sh` rebuilds.
- `./install.sh` restarts the app and edits `~/.claude/settings.json` and the LaunchAgent.
  Ask before running it.
- Never run `./install.sh` from a git worktree. It points the live hooks and LaunchAgent
  at that worktree, and they break when the worktree is removed.

## Finishing a change

- Add user-visible changes to `[Unreleased]` in CHANGELOG.md, in plain language.
- Update ARCHITECTURE.md or README.md when behavior they describe changes.
- One feature or fix per PR, following `.github/pull_request_template.md`.
- UI changes can't be unit tested here: list the manual steps to verify them.
- This repo is public: no personal paths or data in committed files.
