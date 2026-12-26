"""Event-sequence tests for update_status(): which status a session shows.

Every path is redirected to a temp folder; ~/.claude is never touched.

Run: python3 -m unittest discover Tests
"""
import json
import os
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import update_status as us

STATUS_FOR = {
    "SessionStart": "running", "UserPromptSubmit": "running", "PreToolUse": "running",
    "PostToolUse": "running", "PostToolUseFailure": "running",
    "PermissionRequest": "waiting", "Stop": "done", "SessionEnd": "closed",
}


class StatusSequenceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.now = 1000.0
        for name, value in {
            "STATUS_FILE": tmp.name + "/status.json", "HISTORY_FILE": tmp.name + "/history.json",
            "SHADOW_FILE": tmp.name + "/shadow.json", "PROJECTS_DIR": tmp.name + "/projects",
            "CONFIG_FILE": tmp.name + "/config.json",
        }.items():
            p = patch.object(us, name, value)
            p.start()
            self.addCleanup(p.stop)
        for p in (patch.object(us.time, "time", lambda: self.now),
                  patch.dict(os.environ, {"AGENTPULSE_TTY": ""})):
            p.start()
            self.addCleanup(p.stop)

    def fire(self, event, tool=None, cmd=None, id=None, agent=None, after=0.1):
        self.now += after
        payload = {"session_id": "s", "cwd": "/tmp/p", "hook_event_name": event}
        if tool:
            payload.update(tool_name=tool, tool_input={"command": cmd})
        if id:
            payload["tool_use_id"] = id
        if agent:
            payload["agent_id"] = agent
        us.update_status(STATUS_FOR[event], None, payload)
        return self.session().get("status")

    def session(self):
        with open(us.STATUS_FILE) as f:
            return json.load(f)["sessions"].get("s", {})

    def ask(self, tool="Bash", cmd="make", id="t1", agent=None):
        self.fire("PreToolUse", tool, cmd, id, agent)
        return self.fire("PermissionRequest", tool, cmd, agent=agent)

    def test_approved_tool_finishing_ends_waiting(self):
        self.assertEqual(self.ask(), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t1", after=60), "running")
        self.assertNotIn("pending_permissions", self.session())
        self.assertNotIn("open_tools", self.session())

    def test_failed_tool_ends_waiting(self):
        self.ask()
        self.assertEqual(self.fire("PostToolUseFailure", "Bash", "make", "t1"), "running")

    def test_other_agents_tools_do_not_end_waiting(self):
        self.ask(agent="sub1")
        self.assertEqual(self.fire("PreToolUse", "Bash", "ls", "t2", after=30), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Bash", "ls", "t2"), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t1", "sub1"), "running")

    def test_parallel_call_in_same_step_does_not_end_waiting(self):
        self.ask(tool="WebFetch", cmd="x")
        self.assertEqual(self.fire("PreToolUse", "Read", "f", "t2"), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Read", "f", "t2", after=20), "waiting")

    def test_two_prompts_both_need_answers(self):
        self.ask(id="t1", agent="sub1")
        self.ask(id="t2", agent="sub2")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t1", "sub1"), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t2", "sub2"), "running")

    def test_identical_parallel_prompts_get_their_own_ids(self):
        self.fire("PreToolUse", "Bash", "make", "t1")
        self.fire("PreToolUse", "Bash", "make", "t2")
        self.fire("PermissionRequest", "Bash", "make")
        self.fire("PermissionRequest", "Bash", "make")
        self.assertEqual({p["id"] for p in self.session()["pending_permissions"]}, {"t1", "t2"})
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t2"), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t1"), "running")

    def test_input_changed_during_approval_still_matches_by_id(self):
        self.ask(tool="AskUserQuestion", cmd="question")
        self.assertEqual(self.fire("PostToolUse", "AskUserQuestion", "question+answers", "t1"), "running")

    def test_request_without_a_pretooluse_still_clears(self):
        self.fire("PermissionRequest", "Bash", "make")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t9"), "running")

    def test_denied_call_clears_when_the_agent_moves_on(self):
        self.ask()
        self.assertEqual(self.fire("PreToolUse", "Bash", "other", "t2", after=5), "running")

    def test_prompt_and_stop_clear_everything(self):
        for event, expected in (("Stop", "done"), ("UserPromptSubmit", "running"), ("SessionStart", "running")):
            self.ask()
            self.assertEqual(self.fire(event), expected)
            self.assertNotIn("pending_permissions", self.session())

    def test_app_marked_running_survives_other_tools(self):
        self.ask(agent="sub1")
        with open(us.STATUS_FILE) as f:
            data = json.load(f)
        data["sessions"]["s"]["status"] = "running"  # the app saw the approval
        with open(us.STATUS_FILE, "w") as f:
            json.dump(data, f)
        self.assertEqual(self.fire("PostToolUse", "Bash", "ls", "t2"), "running")

    def test_unrelated_events_do_not_reset_the_wait_time(self):
        self.ask(agent="sub1")
        asked_at = self.session()["updated_at"]
        self.fire("PreToolUse", "Bash", "ls", "t2", after=30)
        self.assertEqual(self.session()["updated_at"], asked_at)


if __name__ == "__main__":
    unittest.main()
