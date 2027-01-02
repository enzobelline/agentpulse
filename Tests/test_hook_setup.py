"""Which hooks install.sh and configure.sh register, and uninstall.sh removes.

Runs only the Python parts of those scripts, on a settings file in a temp folder.
"""
import json
import os
import re
import subprocess
import tempfile
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
EVENTS = {
    "SessionStart": "running --summary 'Session started'", "UserPromptSubmit": "running", "PreToolUse": "running",
    "PostToolUse": "running", "PostToolUseFailure": "running", "PermissionRequest": "waiting", "Stop": "done",
    "StopFailure": "failed", "SubagentStop": "running", "SessionEnd": "closed",
}


class HookSetupTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.settings = tmp.name + "/settings.json"

    def run_part(self, script, *args):
        """Run the Python program inside a shell script."""
        with open(os.path.join(ROOT, script)) as f:
            (program,) = re.findall(r"<<'(?:MERGE|CLEAN)_EOF'\n(.*?)\n(?:MERGE|CLEAN)_EOF\n", f.read(), re.S)
        subprocess.run(["/usr/bin/python3", "-", self.settings, *args], input=program.encode(),
                       stdout=subprocess.DEVNULL, check=True)
        with open(self.settings) as f:
            return json.load(f)

    def write(self, data):
        with open(self.settings, "w") as f:
            json.dump(data, f)

    def commands(self, data):
        return {event: [h["command"] for entry in entries for h in entry["hooks"]]
                for event, entries in data["hooks"].items()}

    def test_registers_every_event(self):
        for script in ("install.sh", "configure.sh"):
            self.write({})
            self.assertEqual(self.commands(self.run_part(script, "/app")),
                             {e: [f"/app/run_update_status.sh {s}"] for e, s in EVENTS.items()}, script)

    def test_updating_adds_only_what_is_missing(self):
        other = {"hooks": [{"type": "command", "command": "/other/hook"}]}
        for script in ("install.sh", "configure.sh"):
            self.write({"model": "x"})
            before = self.run_part(script, "/app")
            before["hooks"]["StopFailure"] = [other]  # an older version, and someone else's hook
            self.write(before)
            after = self.run_part(script, "/app")
            self.assertEqual(self.commands(after)["StopFailure"], ["/other/hook", "/app/run_update_status.sh failed"])
            self.assertEqual({**after["hooks"], "StopFailure": [other]}, before["hooks"])
            self.assertEqual(after["model"], "x")
            self.assertEqual(self.run_part(script, "/app"), after)

    def test_uninstalling_keeps_other_hooks(self):
        self.write({"hooks": {"StopFailure": [{"hooks": [{"type": "command", "command": "/other/hook"}]}]}})
        self.run_part("install.sh", "/app")
        self.assertEqual(self.commands(self.run_part("uninstall.sh")), {"StopFailure": ["/other/hook"]})


if __name__ == "__main__":
    unittest.main()
