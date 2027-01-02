"""Event-sequence tests for update_status(): which status a session shows.

Every path is redirected to a temp folder; ~/.claude is never touched.

Run: python3 -m unittest discover Tests
"""
import glob
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import update_status as us

STATUS_FOR = {
    "SessionStart": "running", "UserPromptSubmit": "running", "PreToolUse": "running",
    "PostToolUse": "running", "PostToolUseFailure": "running",
    "PermissionRequest": "waiting", "Stop": "done", "StopFailure": "failed",
    "SubagentStop": "running", "SessionEnd": "closed",
}


class HookTestCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.now = 1000.0
        for name, value in {
            "STATUS_FILE": tmp.name + "/status.json", "HISTORY_FILE": tmp.name + "/history.json",
            "SHADOW_FILE": tmp.name + "/shadow.json", "PROJECTS_DIR": tmp.name + "/projects",
            "CONFIG_FILE": tmp.name + "/config.json", "_WINDOW_OVERRIDES": None,
        }.items():
            p = patch.object(us, name, value)
            p.start()
            self.addCleanup(p.stop)
        for p in (patch.object(us.time, "time", lambda: self.now),
                  patch.dict(os.environ, {"AGENTPULSE_TTY": ""})):
            p.start()
            self.addCleanup(p.stop)

    def fire(self, event, tool=None, cmd=None, id=None, agent=None, after=0.1, **extra):
        self.now += after
        payload = {"session_id": "s", "cwd": "/tmp/p", "hook_event_name": event, **extra}
        if tool:
            payload.update(tool_name=tool, tool_input={"command": cmd})
        if id:
            payload["tool_use_id"] = id
        if agent:
            payload["agent_id"] = agent
        summary = "Session started" if event == "SessionStart" else None  # as install.sh sets it
        us.update_status(STATUS_FOR[event], summary, payload)
        return self.session().get("status")

    def session(self):
        with open(us.STATUS_FILE) as f:
            return json.load(f)["sessions"].get("s", {})

    def edit_session(self, **fields):
        """Change the status file the way the app does. No fields removes the session."""
        with open(us.STATUS_FILE) as f:
            data = json.load(f)
        if fields:
            data["sessions"]["s"].update(fields)
        else:
            del data["sessions"]["s"]
        with open(us.STATUS_FILE, "w") as f:
            json.dump(data, f)


class StatusSequenceTests(HookTestCase):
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

    API_ERROR = {"error": "rate_limit", "last_assistant_message": "API Error: Rate limit reached"}

    def test_api_error_ends_the_turn(self):
        self.fire("UserPromptSubmit")
        self.fire("PreToolUse", "Bash", "make", "t1")
        self.assertEqual(self.fire("StopFailure", **self.API_ERROR), "failed")
        self.assertEqual(self.session()["last_message"], "API Error: Rate limit reached")
        self.assertEqual(self.session()["summary"], "Finished")
        self.assertNotIn("open_tools", self.session())
        self.assertEqual(self.fire("SubagentStop", agent="helper"), "failed")
        self.assertEqual(self.fire("UserPromptSubmit", prompt="Try that again please"), "running")

    def test_api_error_ends_waiting(self):
        self.ask()
        self.assertEqual(self.fire("StopFailure", **self.API_ERROR), "failed")
        self.assertNotIn("pending_permissions", self.session())

    def test_background_prompt_survives_an_api_error(self):
        self.ask(agent="sub1")
        self.assertEqual(self.fire("StopFailure", **self.API_ERROR), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t1", "sub1"), "failed")

    def test_background_agents_do_not_hide_an_api_error(self):
        self.ask(agent="sub1")
        self.fire("StopFailure", **self.API_ERROR)
        self.assertEqual(self.fire("SubagentStop", agent="sub1"), "failed")
        self.assertEqual(self.fire("PreToolUse", "Bash", "ls", "t2", "sub2"), "failed")
        self.assertEqual(self.fire("PermissionRequest", "Bash", "ls", agent="sub2"), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Bash", "ls", "t2", "sub2"), "failed")
        self.assertEqual(self.fire("PreToolUse", "Bash", "ls", "t3"), "running")  # Claude goes on by itself
        self.assertEqual(self.fire("PostToolUse", "Bash", "ls", "t4", "sub2"), "running")

    def test_a_new_turn_ends_failed(self):
        for event, status in (("UserPromptSubmit", "running"), ("Stop", "done")):
            self.fire("StopFailure", **self.API_ERROR)
            self.assertEqual(self.fire(event), status)
            self.assertNotIn("turn_failed", self.session())

    def test_a_subagents_api_error_does_not_end_the_turn(self):
        self.fire("UserPromptSubmit")
        self.assertEqual(self.fire("StopFailure", agent="sub1", **self.API_ERROR), "running")
        self.ask()
        self.assertEqual(self.fire("StopFailure", agent="sub1", **self.API_ERROR), "waiting")

    def test_denied_call_clears_when_the_agent_moves_on(self):
        self.ask()
        self.assertEqual(self.fire("PreToolUse", "Bash", "other", "t2", after=5), "running")

    def test_prompt_and_stop_clear_everything(self):
        for event, expected in (("Stop", "done"), ("UserPromptSubmit", "running"), ("SessionStart", "running")):
            self.ask()
            self.assertEqual(self.fire(event), expected)
            self.assertNotIn("pending_permissions", self.session())

    # What Stop reports while subagent "bg" works in the background
    BG = {"background_tasks": [{"id": "bg", "type": "subagent", "status": "running"}]}

    def test_background_prompt_outlives_the_main_turn(self):
        self.ask(agent="bg")
        self.assertEqual(self.fire("Stop", **self.BG), "waiting")
        self.assertEqual(self.fire("UserPromptSubmit", prompt="Do something else"), "waiting")
        self.assertEqual(self.fire("SessionStart", source="compact"), "waiting")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t1", "bg"), "running")

    def test_stop_clears_prompts_of_subagents_that_are_gone(self):
        self.ask(agent="sub1")
        self.assertEqual(self.fire("Stop", **self.BG), "done")
        self.assertNotIn("pending_permissions", self.session())
        self.ask(agent="sub1")
        self.assertEqual(self.fire("Stop"), "done")

    def test_refused_subagent_clears_when_it_ends(self):
        self.ask(agent="sub1")
        self.ask(id="t2", agent="sub2")
        self.assertEqual(self.fire("SubagentStop", agent="sub1"), "waiting")
        self.assertEqual(self.fire("SubagentStop", agent="sub2"), "running")
        self.assertNotIn("pending_permissions", self.session())

    def test_subagent_stop_leaves_a_finished_session_alone(self):
        self.fire("UserPromptSubmit", prompt="Refactor the parser module")
        self.fire("Stop", last_assistant_message="All done")
        before = self.session()
        self.assertEqual(self.fire("SubagentStop", agent="helper", last_assistant_message="x", after=30), "done")
        self.assertEqual(self.session(), before)
        self.edit_session()  # auto-cleared
        self.fire("SubagentStop", agent="helper")
        self.assertEqual(self.session(), {})

    def test_retrying_a_refused_command_matches_the_new_call(self):
        self.ask(id="t1")
        self.fire("PreToolUse", "Bash", "make", "t2", after=8)
        self.fire("PermissionRequest", "Bash", "make")
        self.assertEqual(self.fire("PostToolUse", "Bash", "make", "t2", after=60), "running")

    def test_app_marked_running_survives_other_tools(self):
        self.ask(agent="sub1")
        self.edit_session(status="running")  # the app saw the approval
        self.assertEqual(self.fire("PostToolUse", "Bash", "ls", "t2"), "running")

    def test_unrelated_events_do_not_reset_the_wait_time(self):
        self.ask(agent="sub1")
        asked_at = self.session()["updated_at"]
        self.fire("PreToolUse", "Bash", "ls", "t2", after=30)
        self.assertEqual(self.session()["updated_at"], asked_at)


class HistoryTests(HookTestCase):
    def shadow(self):
        with open(us.SHADOW_FILE) as f:
            return json.load(f)

    def prompt(self):
        self.fire("UserPromptSubmit", prompt="Refactor the parser module")

    def test_compacting_keeps_the_summary(self):
        self.prompt()
        self.fire("SessionStart", source="compact")
        self.fire("Stop")
        self.fire("SessionEnd")
        self.assertEqual(self.history()[0]["summary"], "Refactor the parser module")

    def test_session_dismissed_mid_turn_keeps_its_details(self):
        self.prompt()
        self.edit_session(display_name="My name")
        self.fire("Stop")
        summary = self.session()["summary"]
        self.edit_session()
        self.fire("PreToolUse", "Bash", "make", "t1")
        self.assertEqual(self.session()["display_name"], "My name")
        self.fire("Stop")
        self.fire("SessionEnd")
        entry = self.history()[0]
        self.assertEqual((entry["summary"], entry["display_name"]), (summary, "My name"))

    def test_compacting_after_auto_clear_keeps_the_summary(self):
        self.prompt()
        summary = self.session()["summary"]
        self.fire("Stop")
        self.edit_session()
        self.fire("SessionStart", source="compact")
        self.fire("SessionEnd")
        self.assertEqual([e["summary"] for e in self.history()], [summary])

    def test_failed_save_keeps_the_session_for_a_retry(self):
        self.prompt()
        with patch.object(us, "save_history", side_effect=OSError("disk full")), \
                patch.object(sys, "stderr", open(os.devnull, "w")) as err:
            self.fire("SessionEnd")
            err.close()
        self.assertEqual(self.session()["summary"], "Refactor the parser module")
        self.assertEqual(self.shadow()["s"]["pid"], os.getppid())
        self.fire("SessionEnd")
        self.assertEqual(len(self.history()), 1)
        self.assertEqual((self.session(), self.shadow()), ({}, {}))

    def test_cleared_session_is_recorded_however_long_it_idled(self):
        self.prompt()
        self.edit_session()
        us.update_shadow("other", {})  # any other session's event prunes old copies
        self.now += 90 * 86400
        us.update_shadow("other", {})
        self.fire("SessionEnd")
        self.assertEqual(self.history()[0]["session_id"], "s")

    def test_old_copies_of_dead_sessions_are_pruned(self):
        us.update_shadow("dead", {"pid": 99999999})
        self.now += 29 * 86400
        us.update_shadow("other", {})
        self.assertIn("dead", self.shadow())
        self.now += 2 * 86400
        us.update_shadow("other", {})
        self.assertNotIn("dead", self.shadow())

    def test_history_gets_the_latest_name(self):
        for name in ("Two", None):
            self.prompt()
            self.edit_session(display_name="One")
            self.fire("Stop")
            self.edit_session(display_name=name)
            self.fire("SessionEnd")
            self.assertEqual(self.history()[0].get("display_name"), name)
            os.remove(us.HISTORY_FILE)

    def test_name_and_cost_when_the_app_recorded_first(self):
        self.run_session([self.GOOD_LINE])
        entry = self.history()[0]
        for key in us.FINAL_KEYS:
            entry.pop(key, None)
        self.write_history(json.dumps([dict(entry, display_name="Mine")]))
        self.fire("SessionEnd")
        self.assertEqual((self.history()[0]["display_name"], self.history()[0]["turn_count"]), ("Mine", 1))
        self.run_session()  # resumed under the same ID, then closed again
        self.assertEqual(self.history()[0]["display_name"], "Mine")

    def test_files_with_prompts_are_private(self):
        self.write_history("[]")
        self.run_session()
        for path in (us.STATUS_FILE, us.HISTORY_FILE, us.SHADOW_FILE):
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600, path)

    def test_files_are_private_from_the_start(self):
        """Not tightened afterwards, when another account may have opened them."""
        created = []
        real = os.fdopen

        def spy(fd, *args):
            created.append(os.fstat(fd).st_mode & 0o777)
            return real(fd, *args)
        with open(us.STATUS_FILE + ".tmp", "w"):  # left by an interrupted write
            pass
        self.write_history("damaged")
        with patch.object(us.os, "fdopen", spy), patch.object(us.os, "fchmod", None), \
                patch.object(us.os, "chmod", None):
            self.run_session()
        self.assertGreaterEqual(len(created), 4)  # status, shadow, history and its copy
        self.assertEqual(set(created), {0o600})
        for path in [us.STATUS_FILE, us.HISTORY_FILE] + self.damaged_copies():
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600, path)

    def test_odd_transcript_lines_do_not_lose_the_event(self):
        good = json.loads(self.GOOD_LINE)
        usage = good["message"]["usage"]
        def line(**message):
            return dict(good, message=dict(good["message"], **message))
        odd = [5, None, [], "text", dict(good, message="text"), dict(good, message=[1]), line(usage=[1]),
               line(usage="text"), line(model=5), line(model=["x"])]
        odd += [line(usage=dict(usage, **{key: value}))
                for key in ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
                for value in (None, "5", [], {}, True, -1, float("nan"), float("inf"), 10 ** 400)]
        for item in odd:
            with self.subTest(str(item)[:200]):
                self.run_session([self.GOOD_LINE, json.dumps(item).encode(), b"\xff\xfe"])
                self.assertGreater(self.history()[0]["final_cost"], 0)
                self.assertEqual(self.fire("PreToolUse", "Bash", "ls"), "running")
                json.dumps([self.session(), self.history()], allow_nan=False)  # raises for NaN and Infinity
                self.assertIsNotNone(self.session()["context_pct"])

    def history(self):
        with open(us.HISTORY_FILE) as f:
            return json.load(f)

    def write_history(self, text):
        with open(us.HISTORY_FILE, "w") as f:
            f.write(text)

    def damaged_copies(self):
        return glob.glob(us.HISTORY_FILE + ".damaged-*")

    def run_session(self, transcript_lines=None):
        if transcript_lines is not None:
            os.makedirs(us.PROJECTS_DIR + "/p", exist_ok=True)
            with open(us.PROJECTS_DIR + "/p/s.jsonl", "wb") as f:
                f.write(b"\n".join(transcript_lines) + b"\n")
        base = {"session_id": "s", "cwd": "/tmp/p"}
        us.update_status("running", None, dict(
            base, hook_event_name="UserPromptSubmit", prompt="Refactor the parser module"))
        us.update_status("closed", None, dict(base, hook_event_name="SessionEnd"))

    GOOD_LINE = json.dumps({"type": "assistant", "message": {
        "model": "claude-opus-5", "usage": {"input_tokens": 1000, "output_tokens": 10}}}).encode()

    def test_closed_session_is_recorded_with_metrics(self):
        self.run_session([self.GOOD_LINE])
        entry = self.history()[0]
        self.assertEqual((entry["session_id"], entry["turn_count"]), ("s", 1))
        self.assertGreater(entry["final_cost"], 0)
        self.assertEqual(self.session(), {})

    def test_entry_is_saved_before_the_transcript_is_scanned(self):
        seen = []
        with patch.object(us, "compute_final_metrics", lambda key: seen.append(self.history())):
            self.run_session()
        self.assertEqual(seen[0][0]["session_id"], "s")

    def test_lock_is_free_during_the_scan(self):
        def scan(key):
            with open(us.STATUS_FILE + ".lock", "w") as f:
                us.fcntl.flock(f, us.fcntl.LOCK_EX | us.fcntl.LOCK_NB)  # raises if held
        with patch.object(us, "compute_final_metrics", scan):
            self.run_session()

    def test_odd_transcript_lines_do_not_lose_the_entry(self):
        with patch.object(us, "compute_context_pct", lambda *a: None):
            for bad in (self.GOOD_LINE.replace(b"1000", b"null"), b"\xff\xfe"):
                self.run_session([bad])
                self.assertEqual(self.history()[0]["session_id"], "s")
                os.remove(us.HISTORY_FILE)

    def test_damaged_file_is_copied_aside(self):
        for text in ('[{"session_id": "old"}, {"sess', '{"not": "a list"}', '[{"session_id": "old"}, 5]'):
            self.write_history(text)
            self.run_session()
            copies = self.damaged_copies()
            self.assertEqual(len(copies), 1, text)
            with open(copies[0]) as f:
                self.assertEqual(f.read(), text)
            os.remove(copies[0])
        self.assertEqual([h["session_id"] for h in self.history()], ["s", "old"])

    def test_unreadable_file_is_left_alone(self):
        self.write_history('[{"session_id": "old"}]')
        os.chmod(us.HISTORY_FILE, 0)
        with patch.object(sys, "stderr", open(os.devnull, "w")) as err:
            self.run_session()
            err.close()
        os.chmod(us.HISTORY_FILE, 0o600)
        self.assertEqual(self.history(), [{"session_id": "old"}])
        self.assertEqual(self.session()["summary"], "Refactor the parser module")

    def test_simultaneous_closes_all_recorded(self):
        script = (
            "import sys, json; sys.path.insert(0, sys.argv[1]); import update_status as u; d = sys.argv[2]\n"
            "u.STATUS_FILE, u.HISTORY_FILE = d + '/status.json', d + '/history.json'\n"
            "u.SHADOW_FILE, u.PROJECTS_DIR, u.CONFIG_FILE = d + '/shadow.json', d + '/projects', d + '/config.json'\n"
            "b = dict(session_id=sys.argv[3], cwd='/tmp/p')\n"
            "u.update_status('running', None, dict(b, hook_event_name='UserPromptSubmit', prompt='Refactor the parser module'))\n"
            "u.update_status('closed', None, dict(b, hook_event_name='SessionEnd'))\n")
        repo = os.path.dirname(os.path.abspath(us.__file__))
        tmp = os.path.dirname(us.STATUS_FILE)
        procs = [subprocess.Popen([sys.executable, "-B", "-c", script, repo, tmp, f"s{i}"]) for i in range(12)]
        self.assertEqual([p.wait(timeout=30) for p in procs], [0] * 12)
        self.assertEqual({h["session_id"] for h in self.history()}, {f"s{i}" for i in range(12)})



class T3ThreadTests(HookTestCase):
    """A session is a T3 thread only if the T3 app itself started Claude."""
    T3 = "/Applications/T3 Code (Beta).app/Contents/MacOS/T3 Code (Beta)"

    def fire_from(self, parent, event="UserPromptSubmit", thread="mcp:launch:1", tty="", **extra):
        env = {"T3CODE_THREAD_ID": thread, "CLAUDE_CODE_ENTRYPOINT": "t3-code", "AGENTPULSE_TTY": tty}
        with patch.dict(os.environ, env), \
             patch.object(us, "_ps", lambda field, pid: "42" if field == "ppid" else parent):
            self.fire(event, prompt="Refactor the parser module", **extra)
        return self.session().get("t3_thread")

    def shadow(self):
        with open(us.SHADOW_FILE) as f:
            return json.load(f)["s"]

    def test_started_by_t3(self):
        self.assertEqual(self.fire_from(self.T3), "mcp:launch:1")
        self.assertEqual(self.shadow()["t3_thread"], "mcp:launch:1")

    def test_other_parents_are_ordinary_sessions(self):
        for parent in ("/bin/zsh", "/usr/bin/python3", "claude", "",
                       "/Applications/Other.app/Contents/MacOS/T3 Code"):
            self.assertIsNone(self.fire_from(parent), parent)

    def test_no_thread_id_or_a_terminal_is_an_ordinary_session(self):
        self.assertIsNone(self.fire_from(self.T3, thread=""))
        self.assertIsNone(self.fire_from(self.T3, tty="ttys003"))

    def test_mark_survives_t3_quitting_first(self):
        self.fire_from(self.T3)
        self.assertEqual(self.fire_from("/sbin/launchd", "Stop"), "mcp:launch:1")

    def test_mark_goes_when_another_process_takes_over(self):
        self.fire_from(self.T3)
        self.edit_session(pid=1)
        self.assertIsNone(self.fire_from("/bin/zsh"))
        self.assertIsNone(self.shadow()["t3_thread"])

    def test_mark_survives_leaving_the_list(self):
        for parent in ("/sbin/launchd", ""):  # T3 has quit; ps failed
            self.fire_from(self.T3)
            self.edit_session()
            self.assertEqual(self.fire_from(parent, "Stop"), "mcp:launch:1")
            self.assertEqual(self.shadow()["t3_thread"], "mcp:launch:1")

    def test_mark_found_during_a_tool_reaches_history(self):
        self.fire_from("")
        self.fire_from(self.T3, "PreToolUse", tool="Bash", cmd="ls", id="t1")
        self.fire_from(self.T3, "SessionEnd")
        with open(us.HISTORY_FILE) as f:
            self.assertEqual(json.load(f)[0]["t3_thread"], "mcp:launch:1")

    def test_history_keeps_an_earlier_mark(self):
        with open(us.HISTORY_FILE, "w") as f:
            json.dump([{"session_id": "s", "t3_thread": "mcp:launch:1"}], f)
        self.fire_from("/bin/zsh")
        self.fire_from("/bin/zsh", "SessionEnd")
        with open(us.HISTORY_FILE) as f:
            self.assertEqual([h.get("t3_thread") for h in json.load(f)], ["mcp:launch:1"])

    def test_parent_is_checked_without_the_lock(self):
        def ps(field, pid):
            with open(us.STATUS_FILE + ".lock", "w") as f:
                us.fcntl.flock(f, us.fcntl.LOCK_EX | us.fcntl.LOCK_NB)  # raises if held
            return "42" if field == "ppid" else self.T3
        with patch.dict(os.environ, {"T3CODE_THREAD_ID": "t"}), patch.object(us, "_ps", ps):
            self.fire("UserPromptSubmit", prompt="Refactor the parser module")
        self.assertEqual(self.session()["t3_thread"], "t")

    def test_history_remembers_the_thread(self):
        for removed_first in (False, True):
            self.fire_from(self.T3)
            if removed_first:
                self.edit_session()
            self.fire_from("/sbin/launchd", "SessionEnd")
            with open(us.HISTORY_FILE) as f:
                history = json.load(f)
            self.assertEqual([h.get("t3_thread") for h in history], ["mcp:launch:1"])

    def test_real_process_lookup(self):
        self.assertEqual(us._ps("ppid", os.getpid()), str(os.getppid()))
        # This test's child has Python as its parent, even when run inside T3
        child = subprocess.Popen([sys.executable, "-c", "input()"], stdin=subprocess.PIPE)
        try:
            self.assertEqual(us._ps("ppid", child.pid), str(os.getpid()))
            self.assertFalse(us._started_by_t3(child.pid))
        finally:
            child.communicate(b"\n")


if __name__ == "__main__":
    unittest.main()
