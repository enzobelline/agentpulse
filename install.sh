#!/bin/bash
set -e

# What System Settings calls the permission to move windows. Keep in step
# with Sources/AgentPulseLib/PermissionNames.swift.
window_permission_name() {
    local major minor
    IFS=. read -r major minor _ <<< "${1:-$(sw_vers -productVersion)}"
    if [ "$major" -lt 27 ]; then
        echo "Accessibility"
    elif [ "$major" -eq 27 ] && [ "${minor:-0}" -lt 3 ]; then
        echo "Device Control and Data Access"
    else
        echo "System & App Protection Override"
    fi
}

echo "=== AgentPulse Installer ==="
echo

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/com.agentpulse.menubar.plist"
OLD_LAUNCH_AGENT="$HOME/Library/LaunchAgents/com.claude.menubar.plist"
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
BINARY="$SCRIPT_DIR/.build/release/AgentPulse"
APP_BUNDLE="$SCRIPT_DIR/AgentPulse.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/AgentPulse"

# ---------- 0. Prerequisites ----------
if ! command -v swift &>/dev/null; then
    echo "  ERROR: Swift not found. Install Xcode Command Line Tools:"
    echo "    xcode-select --install"
    exit 1
fi

# ---------- 1. Build ----------
echo "Building AgentPulse..."
cd "$SCRIPT_DIR"
swift build -c release 2>&1 | tail -1
if [ ! -f "$BINARY" ]; then
    echo "  ERROR: Build failed."
    exit 1
fi
echo "  ✓ Build succeeded."

# ---------- 1b. Create .app bundle ----------
echo "Creating app bundle..."
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
cp "$BINARY" "$APP_BINARY"
# Copy app icon if available
if [ -f "$SCRIPT_DIR/assets/AppIcon.icns" ]; then
    cp "$SCRIPT_DIR/assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
# Bundle hook scripts inside the .app so dev and distributed builds share
# the same path layout (Contents/Resources/run_update_status.sh).
cp "$SCRIPT_DIR/update_status.py"     "$APP_BUNDLE/Contents/Resources/"
cp "$SCRIPT_DIR/run_update_status.sh" "$APP_BUNDLE/Contents/Resources/"
cp "$SCRIPT_DIR/configure.sh"         "$APP_BUNDLE/Contents/Resources/" 2>/dev/null || true
chmod +x "$APP_BUNDLE/Contents/Resources/"*.sh "$APP_BUNDLE/Contents/Resources/"*.py
cat > "$APP_BUNDLE/Contents/Info.plist" <<INFOPLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.agentpulse.menubar</string>
    <key>CFBundleName</key>
    <string>AgentPulse</string>
    <key>CFBundleExecutable</key>
    <string>AgentPulse</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleVersion</key>
    <string>0.0.0-dev</string>
    <key>CFBundleShortVersionString</key>
    <string>0.0.0-dev</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
</dict>
</plist>
INFOPLIST_EOF
# Bind the bundle identifier into an ad-hoc signature. Without a real signing
# certificate the code hash still changes every build, and macOS ties TCC
# grants (Accessibility) to that hash — so a rebuilt binary silently loses its
# grant while the System Settings toggle still shows "on". Reset the stale
# entry so the next use re-prompts cleanly instead of failing silently.
codesign --force -s - --identifier com.agentpulse.menubar "$APP_BUNDLE" 2>/dev/null || true
if tccutil reset Accessibility com.agentpulse.menubar >/dev/null 2>&1; then
    echo "  ✓ App bundle created (window permission reset — re-allow on next use)."
else
    echo "  ✓ App bundle created."
fi

# ---------- 2. Stop old Python menubar if running ----------
if [ -f "$OLD_LAUNCH_AGENT" ]; then
    echo "Detected old Python menubar (com.claude.menubar)..."
    launchctl unload "$OLD_LAUNCH_AGENT" 2>/dev/null || true
    rm -f "$OLD_LAUNCH_AGENT"
    echo "  ✓ Stopped and removed old LaunchAgent."
fi

# ---------- 3. Stop existing AgentPulse if running ----------
if [ -f "$LAUNCH_AGENT" ]; then
    launchctl unload "$LAUNCH_AGENT" 2>/dev/null || true
    echo "  ✓ Stopped previous AgentPulse."
fi
# Also kill any manually-launched instance
pkill -f 'AgentPulse' 2>/dev/null || true

# ---------- 4. Make scripts executable ----------
chmod +x "$SCRIPT_DIR/update_status.py"
chmod +x "$SCRIPT_DIR/run_update_status.sh"
chmod +x "$SCRIPT_DIR/uninstall.sh"

# ---------- 5. Smart hook configuration ----------
echo "Configuring Claude Code hooks..."

/usr/bin/python3 - "$CLAUDE_SETTINGS" "$APP_BUNDLE/Contents/Resources" <<'MERGE_EOF'
import json, sys, os

settings_path = sys.argv[1]
script_dir = sys.argv[2]

# Load existing settings
data = {}
if os.path.exists(settings_path):
    try:
        with open(settings_path, "r") as f:
            data = json.load(f)
    except (json.JSONDecodeError, IOError):
        pass

# Desired hooks (keyed by event)
desired = {
    "SessionStart": f"{script_dir}/run_update_status.sh running --summary 'Session started'",
    "UserPromptSubmit": f"{script_dir}/run_update_status.sh running",
    "PreToolUse": f"{script_dir}/run_update_status.sh running",
    "PostToolUse": f"{script_dir}/run_update_status.sh running",
    "PostToolUseFailure": f"{script_dir}/run_update_status.sh running",
    "PermissionRequest": f"{script_dir}/run_update_status.sh waiting",
    "Stop": f"{script_dir}/run_update_status.sh done",
    "StopFailure": f"{script_dir}/run_update_status.sh failed",
    "SubagentStop":       f"{script_dir}/run_update_status.sh running",
    "SessionEnd": f"{script_dir}/run_update_status.sh closed",
}

existing_hooks = data.get("hooks", {})
changed = False

for event, cmd in desired.items():
    new_entry = {"hooks": [{"type": "command", "command": cmd}]}
    event_list = existing_hooks.get(event, [])

    # Check if our exact hook is already present
    already_present = False
    cleaned = []
    for entry in event_list:
        cmds = [h.get("command", "") for h in entry.get("hooks", [])]
        # Is this one of ours (old or new path)?
        is_ours = any("run_update_status.sh" in c for c in cmds)
        is_exact = any(c == cmd for c in cmds)

        if is_exact:
            already_present = True
            cleaned.append(entry)
        elif is_ours:
            # Old path (e.g. claude-notifications/) — replace with ours
            cleaned.append(new_entry)
            already_present = True
            changed = True
            print(f"  ↻ {event}: replaced old hook")
        else:
            # Someone else's hook — keep it
            cleaned.append(entry)

    if not already_present:
        cleaned.append(new_entry)
        changed = True
        print(f"  + {event}: added hook")

    existing_hooks[event] = cleaned

if not changed:
    print("  ✓ Hooks already up to date.")
else:
    data["hooks"] = existing_hooks
    # Back up only when we're actually changing something
    if os.path.exists(settings_path):
        import shutil, time
        backup = f"{settings_path}.bak.{int(time.time())}"
        shutil.copy2(settings_path, backup)
        print(f"  ✓ Backed up settings to {os.path.basename(backup)}")

    os.makedirs(os.path.dirname(settings_path), exist_ok=True)
    with open(settings_path, "w") as f:
        json.dump(data, f, indent=2)
    print("  ✓ Settings saved.")
MERGE_EOF

# ---------- 6. terminal-notifier (optional, enhances notifications) ----------
if command -v terminal-notifier &>/dev/null || [ -f /opt/homebrew/bin/terminal-notifier ]; then
    echo "  ✓ terminal-notifier found — rich notifications enabled."
else
    echo "  ⚠ terminal-notifier not found — notifications will use basic osascript fallback."
    echo "    With terminal-notifier you get: action buttons, click-to-open, notification grouping."
    if command -v brew &>/dev/null || [ -f /opt/homebrew/bin/brew ]; then
        read -p "  Install it via Homebrew? [Y/n] " yn
        case "${yn:-Y}" in
            [Yy]*) brew install terminal-notifier && echo "  ✓ Installed." ;;
            *) echo "  Skipped. You can install later: brew install terminal-notifier" ;;
        esac
    else
        echo "  Install manually: brew install terminal-notifier"
    fi
fi

# ---------- 7. LaunchAgent ----------
echo "Setting up LaunchAgent..."
mkdir -p "$HOME/Library/LaunchAgents"

cat > "$LAUNCH_AGENT" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.agentpulse.menubar</string>
    <key>ProgramArguments</key>
    <array>
        <string>$APP_BINARY</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/agentpulse.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/agentpulse.err</string>
</dict>
</plist>
PLIST_EOF

launchctl load "$LAUNCH_AGENT"
echo "  ✓ LaunchAgent started."

echo
echo "=== Installation Complete ==="
echo
echo "You should see ○ in your menubar."
echo
echo "Permissions (macOS will prompt on first use):"
echo "  • $(window_permission_name): Required for snapping/tiling Terminal windows"
echo "    System Settings → Privacy & Security → $(window_permission_name) → allow AgentPulse"
echo "  • Automation → Terminal: Required for 'Attach to Session', 'Open New Session' and snapping/tiling"
echo "    If not prompted, go to: System Settings → Privacy & Security → Automation"
echo "    and allow AgentPulse to control Terminal.app."
echo "  • Notifications: Allow when prompted for desktop notification banners."
echo
echo "Logs:   tail -f /tmp/agentpulse.log"
echo "Errors: tail -f /tmp/agentpulse.err"
echo
