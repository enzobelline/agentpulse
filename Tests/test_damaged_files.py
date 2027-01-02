"""Broken text and damaged files: the hook must never write JSON the app can't
read, and never replace a file it couldn't read with an empty one.

Every path is redirected to a temp folder; ~/.claude is never touched.

Run: python3 -m unittest discover Tests
"""
import contextlib
import glob
import io
import json
import os
import re
import subprocess
import sys
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_update_status import HookTestCase, us  # noqa: E402

HALF = "\ud83d"  # the first half of an emoji, as left by cutting text
LOW_HALF = "\ude00"
WHOLE = "Größe 日本語 שלום 👩‍👩‍👧 🇰🇷 😀"
SCRIPT = os.path.abspath(us.__file__)


class DamagedFileCase(HookTestCase):
    def setUp(self):
        super().setUp()
        quiet = contextlib.redirect_stderr(io.StringIO())  # warnings these tests cause
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)

    def write(self, path, content):
        with open(path, "wb") as f:
            f.write(content if isinstance(content, bytes) else content.encode())

    def raw(self, path):
        with open(path, "rb") as f:
            return f.read()

    def load(self, path):
        return json.loads(self.raw(path))

    def copies(self, path):
        return sorted(glob.glob(path + ".damaged-*"))

    def assert_no_halves(self):
        for path in (us.STATUS_FILE, us.HISTORY_FILE, us.SHADOW_FILE):
            if os.path.exists(path):
                text = json.dumps(self.load(path), ensure_ascii=False)
                self.assertIsNone(re.search("[\ud800-\udfff]", text), os.path.basename(path))

    def run_script(self, payload, status="running", **env):
        """Run the hook as Claude does, with its home in the temp folder."""
        home = os.path.join(os.path.dirname(us.STATUS_FILE), "home")
        os.makedirs(home, exist_ok=True)
        result = subprocess.run([sys.executable, "-B", SCRIPT, status], input=payload, cwd=home,
                                env={"HOME": home, "PATH": "/usr/bin:/bin", **env},
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        path = os.path.join(home, ".claude/session-status.json")
        return result, (self.load(path) if os.path.exists(path) else None)


class HalfEmojiTests(DamagedFileCase):
    def test_every_input(self):
        tool = {"tool_name": "Bash"}
        cases = {
            "prompt": ("UserPromptSubmit", {"prompt": f"Refactor {HALF} parser"}),
            "second half": ("UserPromptSubmit", {"prompt": f"Refactor {LOW_HALF} parser"}),
            "command": ("PostToolUse", {**tool, "tool_input": {"command": f"echo{HALF} hi"}}),
            "file path": ("PostToolUse", {"tool_name": "Edit", "tool_input": {"file_path": f"/p/{HALF}.py"}}),
            "pattern": ("PostToolUse", {"tool_name": "Grep", "tool_input": {"pattern": f"parser{HALF}"}}),
            "description": ("PostToolUse", {"tool_name": "Task", "tool_input": {"description": HALF}}),
            "query": ("PostToolUse", {"tool_name": "WebSearch", "tool_input": {"query": HALF}}),
            "tool name": ("PreToolUse", {"tool_name": f"mcp{HALF}", "tool_input": {}}),
            "tool and agent IDs": ("PermissionRequest", {**tool, "tool_use_id": HALF, "agent_id": HALF}),
            "last message": ("Stop", {"last_assistant_message": f"Done {HALF}"}),
            "long last message": ("Stop", {"last_assistant_message": ("word " + HALF) * 200}),
            "folder": ("SessionStart", {"cwd": f"/p/{HALF}"}),
            "undecodable folder": ("SessionStart", {"cwd": "/p/\udcff"}),
            "session ID": ("SessionStart", {"session_id": f"s{HALF}"}),
        }
        for name, (event, fields) in cases.items():
            with self.subTest(name):
                self.fire(event, **fields)
                self.assertTrue(self.load(us.STATUS_FILE)["sessions"])
                self.assert_no_halves()

    def test_reaches_history_clean(self):
        self.fire("UserPromptSubmit", prompt=f"Refactor {HALF} parser")
        folder = os.path.join(us.PROJECTS_DIR, "p")
        os.makedirs(folder)
        line = {"type": "assistant", "message": {"model": f"claude-opus-4-8{HALF}", "usage": {"input_tokens": 5}}}
        self.write(os.path.join(folder, "s.jsonl"), json.dumps(line))
        self.fire("SessionEnd")
        entry, = self.load(us.HISTORY_FILE)
        self.assertEqual(entry["summary"], "Refactor \ufffd parser")
        self.assertEqual(entry["model"], "claude-opus-4-8\ufffd")
        self.assert_no_halves()

    def test_one_session_keeps_one_row(self):
        for event in ("SessionStart", "UserPromptSubmit", "Stop"):
            self.fire(event, session_id=f"x{HALF}", prompt="Refactor the parser")
        self.assertEqual(list(self.load(us.STATUS_FILE)["sessions"]), ["x\ufffd"])
        self.fire("SessionEnd", session_id=f"x{HALF}")
        self.assertEqual(self.load(us.STATUS_FILE)["sessions"], {})

    def test_whole_text_is_unchanged(self):
        # A literal backslash-u in the text is not an escape
        text = WHOLE + " \\ud83d"
        self.fire("SessionStart", cwd="/p/" + text)
        self.fire("Stop", cwd="/p/" + text, last_assistant_message=text)
        self.assertEqual(self.session()["last_message"], text)
        self.assertEqual(self.session()["directory"], "/p/" + text)
        self.fire("UserPromptSubmit", prompt="日本語 👩‍👩‍👧 parser")
        self.assertEqual(self.session()["summary"], "日本語 👩‍👩‍👧 parser")

    def test_as_claude_runs_it(self):
        payload = {"session_id": "s", "hook_event_name": "Stop", "last_assistant_message": f"{WHOLE} {HALF}"}
        for name, raw in {
            "escaped": json.dumps(payload).encode(),
            "raw bytes": json.dumps(payload, ensure_ascii=False).encode("utf-8", "surrogatepass"),
            "cut mid-character": json.dumps(payload, ensure_ascii=False).encode("utf-8", "surrogatepass")
                                     .replace(HALF.encode("utf-8", "surrogatepass"), "😀".encode()[:2]),
        }.items():
            for locale in ({}, {"LC_ALL": "C"}, {"LC_ALL": "en_US.ISO8859-1"}):
                with self.subTest(name, **locale):
                    result, data = self.run_script(raw, "done", **locale)
                    self.assertEqual((result.returncode, result.stderr), (0, b""))
                    message = data["sessions"]["s"]["last_message"]
                    self.assertTrue(message.startswith(WHOLE + " \ufffd"), message)

    def test_undecodable_environment(self):
        result, data = self.run_script(b"{}", TERM_SESSION_ID=os.fsdecode(b"tab\xff"))
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        self.assertEqual(list(data["sessions"]), ["tab\ufffd"])


class DamagedStatusFileTests(DamagedFileCase):
    # What the hook can't repair. The app does, from its memory or its backup.
    UNREADABLE = {
        "truncated": b'{"settings": {"pinned_sessions": ["old"]}, "sess',
        "empty": b"", "list": b"[]", "null": b"null",
        "sessions is a list": b'{"sessions": [], "settings": {}}',
        "session is text": b'{"sessions": {"old": "x"}, "settings": {}}',
        "settings is a list": b'{"sessions": {}, "settings": []}',
        "pool is incomplete": b'{"sessions": {}, "settings": {}, "symbol_pool": {}}',
        "nested too deep": b"[" * 100_000,
    }

    def test_half_emoji_already_in_the_file(self):
        old = {"name": "p", "status": "done", "updated_at": 1, "summary": f"Fix {HALF}", "display_name": WHOLE}
        settings = {"pinned_sessions": ["old"], "waiting_sound": "Pop"}
        self.write(us.STATUS_FILE, json.dumps({"sessions": {"old": old}, "settings": settings}))
        self.fire("SessionStart")
        data = self.load(us.STATUS_FILE)
        self.assertEqual(data["settings"], settings)
        self.assertEqual(data["sessions"]["old"], {**old, "summary": "Fix \ufffd"})
        self.assertIn("s", data["sessions"])
        self.assertEqual(self.copies(us.STATUS_FILE), [])

    def test_bad_utf8_already_in_the_file(self):
        self.write(us.STATUS_FILE, b'{"sessions": {}, "settings": {"waiting_sound": "Pop", "x": "\xf0\x9f"}}')
        self.fire("SessionStart")
        self.assertEqual(self.load(us.STATUS_FILE)["settings"]["waiting_sound"], "Pop")

    def test_unreadable_file_is_left_for_the_app(self):
        for name, content in self.UNREADABLE.items():
            with self.subTest(name):
                self.write(us.STATUS_FILE, content)
                for event in ("SessionStart", "UserPromptSubmit", "PreToolUse", "SubagentStop", "Stop"):
                    us.update_status("running", None, {
                        "session_id": "s", "cwd": "/p", "hook_event_name": event, "prompt": "Refactor the parser"})
                self.assertEqual(self.raw(us.STATUS_FILE), content)
                self.assertEqual(self.load(us.SHADOW_FILE)["s"]["summary"], "Refactor the parser")

    def test_session_still_reaches_history(self):
        self.fire("UserPromptSubmit", prompt="Refactor the parser")
        self.write(us.STATUS_FILE, b'{"sess')
        us.update_status("closed", None, {"session_id": "s", "cwd": "/p", "hook_event_name": "SessionEnd"})
        self.assertEqual([h["summary"] for h in self.load(us.HISTORY_FILE)], ["Refactor the parser"])
        self.assertEqual(self.raw(us.STATUS_FILE), b'{"sess')

    def test_shadow_keeps_its_symbol(self):
        self.fire("SessionStart")
        before = {**self.load(us.SHADOW_FILE)["s"], "symbol": "♫"}
        self.write(us.SHADOW_FILE, json.dumps({"s": before}))
        self.write(us.STATUS_FILE, b'{"sess')
        us.update_status("done", None, {"session_id": "s", "cwd": "/p", "hook_event_name": "Stop"})
        self.assertEqual(self.load(us.SHADOW_FILE)["s"]["symbol"], "♫")

    def test_file_that_cannot_be_opened_is_left_alone(self):
        content = b'{"sessions": {}, "settings": {"waiting_sound": "Pop"}}'
        self.write(us.STATUS_FILE, content)
        os.chmod(us.STATUS_FILE, 0)
        us.update_status("running", None, {"session_id": "s", "cwd": "/p"})
        os.chmod(us.STATUS_FILE, 0o600)
        self.assertEqual(self.raw(us.STATUS_FILE), content)

    def test_missing_file_starts_empty(self):
        self.assertEqual(self.fire("SessionStart"), "running")

    def test_t3_check_survives_a_damaged_file(self):
        self.write(us.STATUS_FILE, b"[]")
        self.write(us.SHADOW_FILE, b"[]")
        with patch.dict(os.environ, {"T3CODE_THREAD_ID": "t"}), patch.object(us, "_started_by_t3", lambda pid: True):
            us.update_status("running", None, {"session_id": "s", "cwd": "/p"})
        self.assertEqual(self.load(us.SHADOW_FILE)["s"]["t3_thread"], "t")


class DamagedShadowFileTests(DamagedFileCase):
    def test_half_emoji_already_in_the_file(self):
        self.write(us.SHADOW_FILE, json.dumps({"old": {"summary": HALF, "_updated": self.now}}))
        self.fire("SessionStart")
        self.assertEqual(self.load(us.SHADOW_FILE)["old"]["summary"], "\ufffd")
        self.assertEqual(self.copies(us.SHADOW_FILE), [])

    def test_damaged_file_is_copied_aside(self):
        self.write(us.SHADOW_FILE, b'{"old": {"summ')
        self.fire("SessionStart")
        self.fire("Stop")
        copy, = self.copies(us.SHADOW_FILE)
        self.assertEqual(self.raw(copy), b'{"old": {"summ')
        self.assertEqual(os.stat(copy).st_mode & 0o777, 0o600)
        self.assertEqual(list(self.load(us.SHADOW_FILE)), ["s"])

    def test_readable_entries_survive_a_damaged_one(self):
        self.write(us.SHADOW_FILE, json.dumps({"bad": 5, "old": {"summary": "Work", "_updated": self.now}}))
        self.fire("SessionStart")
        self.assertEqual(set(self.load(us.SHADOW_FILE)), {"old", "s"})
        self.assertEqual(len(self.copies(us.SHADOW_FILE)), 1)

    def test_copies_do_not_pile_up(self):
        for i in range(6):
            self.write(us.SHADOW_FILE, f'{{"damage {i}')
            self.fire("SessionStart", after=5)
        self.assertEqual([self.raw(c)[-1:] for c in self.copies(us.SHADOW_FILE)], [b"3", b"4", b"5"])
        self.write(us.SHADOW_FILE, '{"damage 5')
        self.fire("SessionStart", after=5)
        self.assertEqual(len(self.copies(us.SHADOW_FILE)), 3)
        self.assertEqual([self.raw(c)[-1:] for c in self.copies(us.SHADOW_FILE)], [b"3", b"4", b"5"])

    def test_two_kinds_of_damage_in_one_second_are_both_kept(self):
        for i in range(2):
            self.write(us.SHADOW_FILE, f'{{"damage {i}')
            self.fire("SessionStart", after=0)
        self.assertEqual({self.raw(c)[-1:] for c in self.copies(us.SHADOW_FILE)}, {b"0", b"1"})

    def test_file_that_cannot_be_opened_or_copied_is_left_alone(self):
        self.write(us.SHADOW_FILE, b"{}")
        os.chmod(us.SHADOW_FILE, 0)
        self.assertEqual(self.fire("SessionStart"), "running")
        os.chmod(us.SHADOW_FILE, 0o600)
        self.assertEqual(self.raw(us.SHADOW_FILE), b"{}")

        self.write(us.SHADOW_FILE, b'{"old')
        def disk_full(source, copy):
            copy.write(b"{")
            raise OSError("disk full")
        with patch.object(us.shutil, "copyfileobj", disk_full):
            self.assertEqual(self.fire("SessionStart"), "running")
        self.assertEqual(self.copies(us.SHADOW_FILE), [])  # no partial copy
        self.assertEqual(self.raw(us.SHADOW_FILE), b'{"old')


class DamagedHistoryFileTests(DamagedFileCase):
    def test_half_emoji_already_in_the_file(self):
        self.write(us.HISTORY_FILE, json.dumps([{"session_id": "old", "summary": HALF}]))
        self.fire("UserPromptSubmit", prompt="Refactor the parser")
        self.fire("SessionEnd")
        self.assertEqual([h["summary"] for h in self.load(us.HISTORY_FILE)], ["Refactor the parser", "\ufffd"])
        self.assertEqual(self.copies(us.HISTORY_FILE), [])
