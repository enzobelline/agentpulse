#!/usr/bin/env python3
"""Hook helper - updates session status in ~/.claude/session-status.json."""

import fcntl
import filecmp
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from contextlib import contextmanager, suppress

STATUS_FILE = os.path.expanduser("~/.claude/session-status.json")
HISTORY_FILE = os.path.expanduser("~/.claude/session-history.json")
SHADOW_FILE = os.path.expanduser("~/.claude/session-shadow.json")
PROJECTS_DIR = os.path.expanduser("~/.claude/projects")
MAX_HISTORY = 50
SHADOW_MAX_AGE = 30 * 86400  # for entries whose process is gone or unknown
# Summaries that don't describe any work. Same list as placeholderSummaries in Swift.
PLACEHOLDER_SUMMARIES = {"Processing...", "Needs permission", "Session started", "Process ended", "Finished"}
CONTEXT_TAIL_BYTES = 65536  # 64KB tail read covers ~10 recent assistant turns

DEFAULT_SYMBOLS = [
    "◆", "●", "▲", "■", "★",
    "♠", "♣", "♥", "♦",
    "✚", "✦", "☀", "☽", "➤", "♪", "♫",
]


# In JSON text: half an emoji as an escape, with the second half if it follows.
# Matches nothing else, because tool results can hold megabytes of escapes.
_SURROGATE = re.compile(r"(?<!\\)(\\+)(u[dD][89a-fA-F][0-9a-fA-F]{2})(\\u[dD][c-fC-F][0-9a-fA-F]{2})?")


def _repair_match(match):
    slashes, first, second = match.groups()
    if len(slashes) % 2 == 0:  # escaped backslashes, then plain text
        return slashes + first + (r"\ufffd" if second else "")
    if first[2] in "89abAB" and second:
        return match.group()  # a whole emoji
    return slashes + "ufffd" + (r"\ufffd" if second else "")


def repair_json(text):
    """Replace half an emoji (a lone surrogate) in JSON text with U+FFFD.

    Text cut mid-emoji leaves one. Python accepts it, but Swift rejects the
    whole file. repairedJSON in AgentPulseLib does the same.
    """
    return _SURROGATE.sub(_repair_match, text)


def parse_json(raw):
    """Parse JSON bytes, repairing broken text. Raises ValueError if damaged."""
    try:
        return json.loads(repair_json(raw.decode("utf-8-sig", "replace")))
    except RecursionError:
        raise ValueError("nested too deep")


def clean_text(text):
    """Text that Swift can read. Whole emoji are unchanged."""
    return json.loads(repair_json(json.dumps(text)))


def read_stdin_json():
    """Read the JSON payload Claude Code passes via stdin to hooks."""
    try:
        if not sys.stdin.isatty():
            return parse_json(sys.stdin.buffer.read())
    except (ValueError, OSError):
        pass
    return {}


def next_sequence_num(sessions, directory):
    """Assign the next sequence number for sessions sharing a directory."""
    existing = [
        s.get("sequence_num", 0)
        for s in sessions.values()
        if s.get("directory") == directory
    ]
    return max(existing, default=-1) + 1


def _is_pid_alive(pid):
    """Check if a process is still running."""
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def assign_symbol(data, session_key):
    """Pop a symbol from the front of the available pool and assign it.

    Reclaims symbols from dead sessions first. Returns "?" if exhausted.
    """
    pool = data.setdefault("symbol_pool", {
        "available": list(DEFAULT_SYMBOLS),
        "assigned": {},
    })

    # Already assigned?
    if session_key in pool["assigned"]:
        return pool["assigned"][session_key]

    # Reclaim symbols from sessions that no longer exist or have dead PIDs
    sessions = data.get("sessions", {})
    stale_keys = []
    for key, sym in list(pool["assigned"].items()):
        if key not in sessions:
            stale_keys.append(key)
        elif key != session_key:
            pid = sessions[key].get("pid")
            if pid and not _is_pid_alive(pid):
                stale_keys.append(key)

    for key in stale_keys:
        sym = pool["assigned"].pop(key)
        if sym not in pool["available"]:
            pool["available"].append(sym)

    if not pool["available"]:
        return "?"

    symbol = pool["available"].pop(0)
    pool["assigned"][session_key] = symbol
    return symbol


def release_symbol(data, session_key):
    """Return a session's symbol to the back of the available pool."""
    pool = data.get("symbol_pool")
    if not pool:
        return
    sym = pool["assigned"].pop(session_key, None)
    if sym and sym not in pool["available"]:
        pool["available"].append(sym)


MAX_DAMAGED_COPIES = 3


def _create_private(path):
    """Open a new file that only the user can read, replacing any old one.

    Private from the start: tightened afterwards, someone could have opened it.
    """
    with suppress(FileNotFoundError):
        os.unlink(path)
    return os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb")


def _copy_private(path, copy):
    try:
        with open(path, "rb") as source, _create_private(copy) as target:
            shutil.copyfileobj(source, target)
    except OSError:
        if os.path.exists(copy):  # a partial copy, if the disk is full
            os.remove(copy)
        raise


def set_aside(path):
    """Copy a damaged file to `<path>.damaged-<time>` before it is replaced.

    Skips an identical copy and keeps only the newest few. Raises OSError if it
    can't be copied, so callers don't overwrite it.
    """
    prefix = path + ".damaged-"

    def age(copy):
        return [int(n) if n.isdigit() else 0 for n in copy[len(prefix):].split("-")]

    copies = sorted((c for c in glob.glob(glob.escape(prefix) + "*")), key=age)
    if not any(filecmp.cmp(path, c, shallow=False) for c in copies):
        copy = first = f"{prefix}{int(time.time())}"
        n = 1
        while os.path.exists(copy):
            copy = f"{first}-{n}"
            n += 1
        _copy_private(path, copy)
        for old in (copies + [copy])[:-MAX_DAMAGED_COPIES]:
            os.remove(old)


def _read_shadow():
    """Read the shadow file. Returns (session_key → fields, whether damaged).

    Raises OSError if it exists but can't be opened.
    """
    try:
        with open(SHADOW_FILE, "rb") as f:
            raw = f.read()
    except FileNotFoundError:
        return {}, False
    try:
        items = parse_json(raw)
    except ValueError:
        return {}, True
    if not isinstance(items, dict):
        return {}, True
    entries = {k: v for k, v in items.items() if isinstance(v, dict)}
    return entries, len(entries) != len(items)


def _load_shadow():
    """What can be read of the shadow file, for callers that won't write it."""
    try:
        return _read_shadow()[0]
    except OSError:
        return {}


def load_status():
    """Read the status file. Returns (data, whether it may be written back).

    A file that can't be read is left alone: the app repairs it from its memory
    or its backup (StatusFileStore in AgentPulseLib), which the hook can't.
    """
    empty = {"sessions": {}, "settings": {}}
    try:
        with open(STATUS_FILE, "rb") as f:
            data = parse_json(f.read())
    except FileNotFoundError:
        return empty, True
    except (OSError, ValueError):
        return empty, False
    if not isinstance(data, dict):
        return empty, False
    data = {**empty, **{k: v for k, v in data.items() if v is not None}}
    sessions, pool = data["sessions"], data.get("symbol_pool")
    readable = (isinstance(sessions, dict) and all(isinstance(s, dict) for s in sessions.values())
                and isinstance(data["settings"], dict)
                and (pool is None or (isinstance(pool, dict) and isinstance(pool.get("available"), list)
                                      and isinstance(pool.get("assigned"), dict))))
    return (data, True) if readable else (empty, False)


def _write_json(path, data, indent):
    """Replace a JSON file in one step. Only the user can read it."""
    text = repair_json(json.dumps(data, indent=indent))
    tmp = path + ".tmp"
    with _create_private(tmp) as f:
        f.write(text.encode())
    os.replace(tmp, path)


def _save_shadow(shadow, was_damaged):
    if was_damaged:
        set_aside(SHADOW_FILE)
    _write_json(SHADOW_FILE, shadow, 2)


def update_shadow(session_key, fields):
    """Merge fields into a session's shadow entry. Prunes stale entries.

    Once a session leaves the list, this is the only copy of it until it
    reaches history, so entries stay while their process is alive. The app
    records entries whose process has died (ShadowFile in AgentPulseLib).
    Raises OSError, leaving the file alone, if it can't be opened or saved.
    """
    shadow, damaged = _read_shadow()
    entry = shadow.get(session_key, {})
    entry.update(fields)
    entry["_updated"] = time.time()
    shadow[session_key] = entry
    now = time.time()
    shadow = {k: v for k, v in shadow.items()
              if now - v.get("_updated", 0) < SHADOW_MAX_AGE
              or (v.get("pid") and _is_pid_alive(v["pid"]))}
    _save_shadow(shadow, damaged)


def pop_shadow(session_key):
    """Remove a session's shadow entry."""
    shadow, damaged = _read_shadow()
    if shadow.pop(session_key, None) is not None:
        _save_shadow(shadow, damaged)


# What a session gets back if it left the list and then carried on. Not its
# symbol, which another session may have by now.
RESTORED_KEYS = ("directory", "name", "started_at", "display_name", "summary",
                 "last_message", "keywords", "prompt_timeline")


def session_from_shadow(session_key):
    """Rebuild a session that left the list from its shadow entry, if any."""
    entry = _load_shadow().get(session_key, {})
    return {k: entry[k] for k in RESTORED_KEYS if entry.get(k) is not None}


FINAL_KEYS = ("final_cost", "final_context_pct", "model", "turn_count")


@contextmanager
def shared_lock():
    """Hold the lock shared with the Swift app. Not reentrant."""
    os.makedirs(os.path.dirname(STATUS_FILE), exist_ok=True)
    with open(STATUS_FILE + ".lock", "w") as lock_file:
        fcntl.flock(lock_file, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock_file, fcntl.LOCK_UN)


def load_history():
    """Read the history file. Call with the lock held.

    A damaged file is copied aside first, because the next write replaces it.
    Raises OSError if it can't be read or copied, so callers don't overwrite it.
    """
    if not os.path.exists(HISTORY_FILE):
        return []
    with open(HISTORY_FILE, "rb") as f:
        raw = f.read()
    try:
        items = parse_json(raw)
    except ValueError:
        items = None
    entries = [e for e in items if isinstance(e, dict)] if isinstance(items, list) else []
    if not isinstance(items, list) or len(entries) != len(items):
        copy = f"{HISTORY_FILE}.damaged-{int(time.time())}"
        if not os.path.exists(copy):
            _copy_private(HISTORY_FILE, copy)
    return entries


def save_history(history):
    """Replace the history file in one step. Call with the lock held."""
    _write_json(HISTORY_FILE, history[:MAX_HISTORY], 4)


def record_to_history(session, session_key, now):
    """Write a session to the history file (dedup by session_id).

    Call with the lock held. Cost and model come later (see
    add_final_metrics), so a slow transcript can't cost us the entry.
    """
    entry = {
        "symbol": session.get("symbol", "?"),
        "directory": session.get("directory", ""),
        "summary": session.get("summary", ""),
        "session_id": session_key,
        "started_at": session.get("started_at", now),
        "ended_at": now,
    }
    for key in ("last_message", "display_name", "keywords", "prompt_timeline", "t3_thread"):
        if session.get(key):
            entry[key] = session[key]
    history = load_history()
    for old in history:
        if old.get("session_id") == session_key:
            for k in FINAL_KEYS + ("display_name", "t3_thread"):
                if old.get(k) is not None:
                    entry.setdefault(k, old[k])
    save_history([entry] + [h for h in history if h.get("session_id") != session_key])


def add_final_metrics(session_key):
    """Add cost, model, turns and context % to a recorded session.

    Scans the whole transcript, so call it without the lock.
    """
    try:
        finals = compute_final_metrics(session_key)
    except (TypeError, ValueError, AttributeError):
        return  # an odd transcript line; the entry itself is already saved
    finals = {k: v for k, v in (finals or {}).items() if v is not None}
    if not finals:
        return
    with shared_lock():
        history = load_history()
        for entry in history:
            if entry.get("session_id") == session_key:
                entry.update(finals)
                save_history(history)
                return


def extract_activity(stdin_data):
    """Extract activity description from a PostToolUse hook payload.

    Returns a short string like "Editing Models.swift…" or "Running bash…".
    """
    if stdin_data.get("hook_event_name") != "PostToolUse":
        return None

    tool_name = stdin_data.get("tool_name", "")
    tool_input = stdin_data.get("tool_input", {})

    if tool_name == "Bash":
        cmd = tool_input.get("command", "")
        short = cmd.split("\n")[0][:30] if cmd else "command"
        return f"Running: {short}…"
    elif tool_name == "Edit":
        path = tool_input.get("file_path", "")
        fname = os.path.basename(path) if path else "file"
        return f"Editing {fname}…"
    elif tool_name == "Write":
        path = tool_input.get("file_path", "")
        fname = os.path.basename(path) if path else "file"
        return f"Writing {fname}…"
    elif tool_name == "Read":
        path = tool_input.get("file_path", "")
        fname = os.path.basename(path) if path else "file"
        return f"Reading {fname}…"
    elif tool_name == "Glob":
        pattern = tool_input.get("pattern", "files")
        return f"Searching {pattern}…"
    elif tool_name == "Grep":
        pattern = tool_input.get("pattern", "")
        return f"Grepping {pattern[:20]}…"
    elif tool_name == "Task":
        desc = tool_input.get("description", "subtask")
        return f"Agent: {desc[:25]}…"
    elif tool_name == "WebSearch":
        query = tool_input.get("query", "")
        return f"Searching: {query[:20]}…"
    elif tool_name:
        return f"Using {tool_name}…"
    return None


_STOP_WORDS = frozenset(
    "a an the and or but in on at to for of is it be do we i my me you your "
    "this that with from by not so if can could would should have has had was "
    "were are been will shall may let its our us them they he she his her "
    "just also now then here there how what when where why which who all any "
    "some no yes up out into about over after before between through during "
    "please make sure check get set run use add update fix change create new "
    # Common filler / conversational words
    "like look looks looking need dont didnt does even still "
    "really want think know keep tell lets maybe something nothing "
    "good better more less back down again much many since "
    "show showing open opens close left right both being "
    "coming going find stuff things thing made point around "
    "help helpful actually also already another been could "
    "going take tell them then these those very well what "
    "will with would about after being come each give given "
    "however only other such than that their them most".split()
)


def extract_keywords(stdin_data, existing_keywords=None):
    """Extract keywords from hook payload data. Returns updated keyword list."""
    import re
    keywords = set(existing_keywords or [])
    hook_event = stdin_data.get("hook_event_name", "")

    # From PostToolUse: file names, search patterns, bash subjects
    if hook_event == "PostToolUse":
        tool_input = stdin_data.get("tool_input", {})

        # Extract file names from file paths
        for field in ("file_path", "path"):
            path = tool_input.get(field, "")
            if path:
                fname = os.path.basename(path)
                if fname:
                    keywords.add(fname)
                    # Also add name without extension
                    stem = os.path.splitext(fname)[0]
                    if stem and stem != fname:
                        keywords.add(stem)

        # Extract search patterns (what you grepped/globbed for)
        # Skip very short or pure-regex patterns
        pattern = tool_input.get("pattern", "")
        if pattern and 3 < len(pattern) < 40 and re.search(r'[a-zA-Z]{3,}', pattern):
            keywords.add(pattern)

        # Extract meaningful bash commands (skip generic ones)
        _SKIP_CMDS = frozenset("ls cd cat echo rm mkdir cp mv touch head tail wc".split())
        cmd = tool_input.get("command", "")
        if cmd:
            first_word = cmd.strip().split()[0] if cmd.strip() else ""
            if first_word and len(first_word) < 20 and first_word not in _SKIP_CMDS:
                keywords.add(first_word)

    # From UserPromptSubmit: key words from prompt (5+ chars, strict filtering)
    if hook_event == "UserPromptSubmit":
        prompt = stdin_data.get("prompt", "")
        if prompt:
            words = re.findall(r'[a-zA-Z_][a-zA-Z0-9_]*', prompt)
            for w in words:
                lower = w.lower()
                if len(lower) < 5 or lower in _STOP_WORDS:
                    continue
                # Skip session IDs (session_xxx) and hex-like strings
                if lower.startswith("session_") or re.match(r'^[0-9a-f]{6,}$', lower):
                    continue
                # Skip if it looks like a typo: all lowercase, no underscores,
                # and not a known code-like pattern (contains _ or has mixed case in original)
                # Keep: camelCase, snake_case, file-like words
                has_structure = '_' in w or any(c.isupper() for c in w[1:]) or '.' in w
                # Always keep words 7+ chars (likely intentional), structured words,
                # or words that appear code-like
                if not has_structure and len(lower) < 7:
                    continue
                keywords.add(lower)

    # Cap at 200 keywords
    return sorted(keywords)[:200]


def _strip_preamble(text):
    """Strip conversational preamble to get to the meaningful action.

    Sorted longest-first so "can you please" matches before "can you".
    Only strips one prefix (the first match). Case-insensitive.
    """
    prefixes = [
        # Multi-word polite/conversational
        "i would like you to ", "i would like to ",
        "would you please ", "could you please ", "can you please ",
        "i was wondering if you could ", "i was wondering if ",
        "let's go ahead and ", "go ahead and ",
        "i want you to ", "i need you to ",
        "i'd like you to ", "i'd like to ",
        "do you think you could ", "do you think we could ",
        "do you think you can ", "do you think we can ",
        "would you mind ", "could you also ",
        "i want to ", "i need to ",
        "would you ", "could you ", "can you ",
        "we should ", "we need to ", "we want to ",
        "let's also ", "let's just ", "let's ",
        "let us also ", "let us just ", "let us ",
        "please also ", "please just ", "please ",
        "also please ", "also can you ", "also ",
        "now let's ", "now can you ", "now please ", "now ",
        "next let's ", "next can you ", "next please ", "next ",
        "then let's ", "then can you ", "then please ", "then ",
        # Acknowledgements / transitions
        "sounds good ", "sounds good, ",
        "that sounds good ", "that sounds good, ",
        "that works ", "that works, ",
        "perfect ", "perfect, ",
        "great ", "great, ", "great! ",
        "awesome ", "awesome, ", "awesome! ",
        "nice ", "nice, ", "nice! ",
        "cool ", "cool, ", "cool! ",
        "alright ", "alright, ",
        "sure ", "sure, ", "sure! ",
        "thanks ", "thanks, ", "thanks! ",
        "thank you ", "thank you, ",
        "got it ", "got it, ",
        "understood ", "understood, ",
        # Short affirmations/negations
        "yeah ", "yeah, ", "yeah! ",
        "yes ", "yes, ", "yes! ",
        "yep ", "yep, ", "yep! ",
        "yup ", "yup, ", "yup! ",
        "no ", "no, ",
        "nah ", "nah, ",
        "nope ", "nope, ",
        "ok ", "ok, ", "ok! ",
        "okay ", "okay, ", "okay! ",
        "so ", "so, ",
        # Greetings / interjections
        "hey ", "hey, ",
        "hi ", "hi, ",
        "hmm ", "hmm, ",
        "well ", "well, ",
        "right ", "right, ",
        "actually ", "actually, ",
        "anyway ", "anyway, ",
        "basically ", "basically, ",
        # Filler starters
        "i think we should ", "i think you should ", "i think ",
        "i guess ", "i suppose ",
        "just ", "maybe ", "perhaps ",
        "help me ", "help us ",
    ]
    # Strip repeatedly (handles chained preamble like "yeah, let's go ahead and")
    changed = True
    while changed:
        changed = False
        lower = text.lower()
        for prefix in prefixes:
            if lower.startswith(prefix):
                text = text[len(prefix):]
                changed = True
                break
    return text


# $ per 1M tokens: (input, output, cache_creation, cache_read).
# Source: platform.claude.com/docs pricing table. Last verified: 2026-08-11.
# "-legacy" keys cover older generations that were priced differently.
MODEL_PRICING = {
    "fable":         (10.00, 50.00, 12.50, 1.00),
    "mythos":        (10.00, 50.00, 12.50, 1.00),
    "opus":          ( 5.00, 25.00,  6.25, 0.50),   # Opus 4.5+
    "opus-legacy":   (15.00, 75.00, 18.75, 1.50),   # Opus 4.1 and earlier
    "sonnet":        ( 2.00, 10.00,  2.50, 0.20),   # Sonnet 5+
    "sonnet-legacy": ( 3.00, 15.00,  3.75, 0.30),   # Sonnet 4.x
    "haiku":         ( 1.00,  5.00,  1.25, 0.10),   # Haiku 4.5+
    "haiku-legacy":  ( 0.80,  4.00,  1.00, 0.08),   # Haiku 3.5 and earlier
}


def _model_family(model_id):
    m = (model_id or "").lower()
    for fam in ("fable", "mythos", "opus", "sonnet", "haiku"):
        if fam in m:
            return fam
    return "fable"  # unknown → priciest current tier so cost isn't underestimated


def _model_version(model_id):
    """Best-effort numeric version from a model ID: 'claude-opus-4-5-20251101' → 4.5.

    Date stamps (>= 2000) are dropped; a second small number becomes the minor
    version, so 'claude-sonnet-5' → 5.0 and 'claude-haiku-4-5-...' → 4.5.
    """
    nums = [int(t) for t in re.split(r"[^0-9]+", model_id or "") if t]
    nums = [n for n in nums if n < 2000]
    if not nums:
        return None
    minor = nums[1] if len(nums) > 1 and nums[1] < 100 else 0
    return nums[0] + minor / 10.0


def _pricing_key(model_id):
    fam = _model_family(model_id)
    v = _model_version(model_id)
    if v is not None:
        if fam == "opus" and v < 4.5:
            return "opus-legacy"
        if fam == "sonnet" and v < 5:
            return "sonnet-legacy"
        if fam == "haiku" and v < 4.5:
            return "haiku-legacy"
    return fam


def _is_synthetic(model):
    """API-generated placeholder lines (model '<synthetic>') carry no real usage."""
    return not model or model.startswith("<")


def _count(usage, key):
    """A token count, or 0 if it is empty or not a sensible number."""
    value = usage.get(key)
    return value if type(value) is int and 0 <= value < 2 ** 63 else 0


def _context_tokens(usage):
    return sum(_count(usage, key) for key in
               ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))


def _real_turn(line):
    """(model, usage, message ID) from a transcript line, or None if it isn't a real turn.

    Claude Code owns the format, so any shape must be expected: an error here
    would lose the whole hook event.
    """
    try:
        item = json.loads(line)
    except (ValueError, RecursionError):
        return None
    message = item.get("message") if isinstance(item, dict) and item.get("type") == "assistant" else None
    if not isinstance(message, dict):
        return None
    model, usage = message.get("model"), message.get("usage")
    if not isinstance(model, str) or _is_synthetic(model) or not isinstance(usage, dict) or not usage:
        return None
    return model, usage, message.get("id")


def _cost_of_turn(usage, model_id):
    ip, op, cw, cr = MODEL_PRICING[_pricing_key(model_id)]
    return (
        _count(usage, "input_tokens") * ip
        + _count(usage, "output_tokens") * op
        + _count(usage, "cache_creation_input_tokens") * cw
        + _count(usage, "cache_read_input_tokens") * cr
    ) / 1_000_000


def compute_final_metrics(session_id):
    """Full-file scan over a session transcript. Returns totals for history.

    Called once at session close — the full-file read is fine here because it's
    a one-shot event, unlike compute_context_pct which fires on every hook.
    Claude Code writes one message over several lines and repeats its usage on
    each, so a message ID counts once. A line without one counts on its own.
    Returns None if the transcript has no usable assistant messages.
    """
    matches = glob.glob(os.path.join(PROJECTS_DIR, "*", f"{session_id}.jsonl"))
    if not matches:
        return None
    path = matches[0]
    costs = {}  # message ID, or line number without one -> cost
    latest_tokens = None
    latest_model = None
    try:
        with open(path, "rb") as f:
            for number, line in enumerate(f):
                turn = _real_turn(line)
                if turn is None:
                    continue
                latest_model, usage, message_id = turn
                key = message_id if isinstance(message_id, str) and message_id else number
                costs[key] = _cost_of_turn(usage, latest_model)
                latest_tokens = _context_tokens(usage)
    except OSError:
        return None
    if not costs:
        return None
    window = _context_window_for(latest_model)
    pct = round(100.0 * latest_tokens / window, 1) if window else None
    return {
        "final_cost": round(sum(costs.values()), 4),
        "final_context_pct": pct,
        "model": latest_model,
        "turn_count": len(costs),
    }


CONFIG_FILE = os.path.expanduser("~/.claude/agentpulse-config.json")
_WINDOW_OVERRIDES = None


def _window_overrides():
    """User overrides from ~/.claude/agentpulse-config.json, as a list of
    (lowercased substring, window) pairs sorted longest-substring first.

    Format: {"context_windows": {"claude-fable-5": 1000000}} — keys are matched
    as substrings of the model ID, so a bare family name like "sonnet" works too.
    """
    global _WINDOW_OVERRIDES
    if _WINDOW_OVERRIDES is None:
        overrides = {}
        try:
            with open(CONFIG_FILE) as f:
                raw = (json.load(f).get("context_windows") or {})
            overrides = {str(k).lower(): int(v) for k, v in raw.items() if int(v) > 0}
        except (OSError, ValueError, TypeError, AttributeError):
            overrides = {}
        _WINDOW_OVERRIDES = sorted(overrides.items(), key=lambda kv: -len(kv[0]))
    return _WINDOW_OVERRIDES


def _context_window_for(model):
    """Context window size for a given Claude model ID.

    Claude 4.6+ and the Claude 5 families (fable/mythos) ship the full 1M
    window at standard rates; Opus 4.x in Claude Code already defaulted to the
    1M variant (the [1m] flag isn't written into the transcript). Older Sonnet/
    Haiku and unknown IDs fall back to 200k. Config-file overrides win over
    all heuristics.
    """
    m = (model or "").lower()
    for pattern, window in _window_overrides():
        if pattern in m:
            return window
    if "fable" in m or "mythos" in m or "opus" in m:
        return 1_000_000
    v = _model_version(m)
    if v is not None and v >= 4.6:
        return 1_000_000
    return 200_000


def compute_context_pct(session_id, session_data):
    """Return context usage % from the latest assistant message in the session's JSONL.

    Reads the last ~64KB of the transcript so long sessions stay cheap. Window
    size is derived from the model family of the latest assistant message.
    """
    matches = glob.glob(os.path.join(PROJECTS_DIR, "*", f"{session_id}.jsonl"))
    if not matches:
        return None
    path = matches[0]
    try:
        size = os.path.getsize(path)
        read_size = min(size, CONTEXT_TAIL_BYTES)
        with open(path, "rb") as f:
            f.seek(size - read_size)
            data = f.read()
    except OSError:
        return None

    lines = data.split(b"\n")
    # Drop the first line if we seeked into the middle of the file — it's partial
    if size > read_size:
        lines = lines[1:]

    latest_tokens = None
    latest_model = None
    for raw in lines:
        turn = _real_turn(raw)
        if turn is not None:
            latest_model, usage, _ = turn
            latest_tokens = _context_tokens(usage)

    if latest_tokens is None:
        return None

    window = _context_window_for(latest_model)
    session_data["context_window_size"] = window
    return round(100.0 * latest_tokens / window, 1) if window else None


def extract_prompt_summary(stdin_data):
    """Extract a display summary from a UserPromptSubmit hook payload.

    Returns None if the prompt is too short (<10 chars) or not present.
    Strips conversational preamble, then truncates to ~40 chars on a word
    boundary with '…'.
    """
    if stdin_data.get("hook_event_name") != "UserPromptSubmit":
        return None

    prompt = stdin_data.get("prompt", "").strip()
    if not prompt:
        return None

    # Strip XML-like tags (sub-agent task metadata)
    prompt = re.sub(r'<[^>]+>', '', prompt).strip()

    # Strip task IDs, tool use IDs, and hex-like tokens left after tag removal
    prompt = re.sub(r'\b(toolu_|task-id|tool-use-id)\S*\b', '', prompt)
    prompt = re.sub(r'\b[a-f0-9]{12,}\b', '', prompt)
    prompt = re.sub(r'\s{2,}', ' ', prompt).strip()

    # Strip preamble to get to the action
    prompt = _strip_preamble(prompt)

    if not prompt:
        return None

    # Capitalize first letter
    prompt = prompt[0].upper() + prompt[1:]

    if len(prompt) <= 40:
        return prompt

    # Truncate on word boundary
    truncated = prompt[:40]
    last_space = truncated.rfind(" ")
    if last_space > 20:
        truncated = truncated[:last_space]
    return truncated + "…"


MAX_OPEN_TOOLS = 50
# Tool calls Claude makes together start within moments of each other. A later
# PreToolUse from the same agent means it has moved on to a new step.
SAME_BATCH_SECONDS = 2.0


def _tool_call(stdin_data, now):
    """Describe the tool call in a hook payload, for matching across events."""
    raw = json.dumps(stdin_data.get("tool_input"), sort_keys=True, default=str)
    return {
        "id": str(stdin_data.get("tool_use_id") or ""),
        "agent": str(stdin_data.get("agent_id") or ""),
        "tool": str(stdin_data.get("tool_name") or ""),
        "input": hashlib.sha1(raw.encode("utf-8", "replace")).hexdigest()[:12],
        "at": now,
    }


def _find_call(calls, call):
    """Find `call` in `calls`: by ID, else same input, else same agent and tool."""
    if call["id"]:
        for c in calls:
            if c.get("id") == call["id"]:
                return c
    same_tool = [c for c in calls
                 if (c.get("agent"), c.get("tool")) == (call["agent"], call["tool"])
                 and not (c.get("id") and call["id"])]
    # Newest first: a refused call never finishes, so an old one may linger
    for c in reversed(same_tool):
        if c.get("input") == call["input"]:
            return c
    return same_tool[-1] if same_tool else None


def _is_subagent_end(stdin_data):
    """Whether a subagent ended, which doesn't end the turn."""
    event = stdin_data.get("hook_event_name")
    return event == "SubagentStop" or event == "StopFailure" and bool(stdin_data.get("agent_id"))


def track_permissions(session, status, stdin_data, now):
    """Return the status to show, remembering which tool calls await approval.

    Claude can run tools side by side (subagents especially), so a tool event
    only ends "waiting" if it belongs to the call that asked. No hook fires on
    approval; the Swift app covers that by asking Claude (PermissionWatch).
    """
    event = stdin_data.get("hook_event_name")
    open_tools = session.get("open_tools") or []
    pending = session.get("pending_permissions") or []

    if event in ("PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure"):
        call = _tool_call(stdin_data, now)
        if event == "PreToolUse":
            open_tools = (open_tools + [call])[-MAX_OPEN_TOOLS:]
            pending = [p for p in pending
                       if p.get("agent") != call["agent"]
                       or now - p.get("at", 0) <= SAME_BATCH_SECONDS]
        elif event == "PermissionRequest":
            # This payload has no tool_use_id, so take it from the PreToolUse
            # that came just before, skipping calls already waiting.
            waiting_ids = {p.get("id") for p in pending}
            opened = _find_call([t for t in open_tools if t.get("id") not in waiting_ids], call)
            if opened:
                call["id"] = opened.get("id", "")
            pending = pending + [call]
        else:
            open_tools = [t for t in open_tools if t.get("id") != call["id"]]
            finished = _find_call(pending, call)
            pending = [p for p in pending if p is not finished]
        if event != "PermissionRequest" and pending and session.get("status") in ("waiting", "running"):
            status = session["status"]
    elif _is_subagent_end(stdin_data):
        # SubagentStop also fires for Claude's internal helpers, even after Stop, so it only
        # changes the status if this subagent held the last open prompt.
        agent = str(stdin_data.get("agent_id") or "")
        open_tools = [t for t in open_tools if t.get("agent") != agent]
        left = [p for p in pending if p.get("agent") != agent]
        answered = pending and not left and session.get("status") == "waiting"
        status = "running" if answered else session.get("status", status)
        pending = left
    else:
        # A turn started or ended. Only background subagents carry on across
        # that; Stop lists the ones still running, StopFailure doesn't.
        if event == "Stop":
            tasks = stdin_data.get("background_tasks") or []
            alive = {t.get("id") for t in tasks if isinstance(t, dict)}
        elif event in ("UserPromptSubmit", "StopFailure") or stdin_data.get("source") == "compact":
            alive = {c.get("agent") for c in open_tools + pending}
        else:
            alive = set()
        open_tools = [t for t in open_tools if t.get("agent") and t["agent"] in alive]
        pending = [p for p in pending if p.get("agent") and p["agent"] in alive]
        if session.get("status") == "waiting" and pending:
            status = "waiting"
        else:
            pending = []

    # Background subagents can work on after an error ended the turn. That
    # mustn't hide the failure: only a new turn, or Claude itself, ends it.
    if event == "StopFailure" and not _is_subagent_end(stdin_data):
        session["turn_failed"] = True
    elif not stdin_data.get("agent_id") and not _is_subagent_end(stdin_data):
        session.pop("turn_failed", None)
    if session.get("turn_failed") and status == "running":
        status = "failed"

    for key, calls in (("open_tools", open_tools), ("pending_permissions", pending)):
        if calls:
            session[key] = calls
        else:
            session.pop(key, None)
    return status


T3_EXECUTABLE = re.compile(r"/T3 Code[^/]*\.app/Contents/MacOS/")


def _ps(field, pid):
    """One field of a process from ps, or "" if it can't be read."""
    try:
        result = subprocess.run(["/bin/ps", "-o", f"{field}=", "-p", str(pid)],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=2)
        return result.stdout.decode("utf-8", "replace").strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def _started_by_t3(pid):
    """Whether the T3 app itself is the parent of process `pid`."""
    parent = _ps("ppid", pid)
    return parent.isdigit() and bool(T3_EXECUTABLE.search(_ps("comm", parent)))


def _last_seen_session(session_key):
    """The session as of its previous event, even if it has left the list."""
    session = load_status()[0]["sessions"].get(session_key)
    return session or _load_shadow().get(session_key, {})


def t3_thread_id(session_key, pid, tty_path):
    """The T3 thread this Claude process belongs to, or None if unsure.

    The variable alone proves nothing: a Claude started by a script inside a
    T3 thread inherits it. Call without the lock: ps could be slow, and the app
    waits for that lock.
    """
    thread = os.environ.get("T3CODE_THREAD_ID", "").strip()
    if not thread or tty_path:
        return None
    # Checked before. If T3 has quit since, its processes have a new parent.
    session = _last_seen_session(session_key)
    if session.get("t3_thread") == thread and session.get("pid") == pid:
        return thread
    return thread if _started_by_t3(pid) else None


def update_status(status, summary=None, stdin_data=None):
    """Update the status for the current session (keyed by session_id)."""
    if stdin_data is None:
        stdin_data = {}

    session_key = clean_text(stdin_data.get("session_id") or os.environ.get("TERM_SESSION_ID") or os.getcwd())
    # cwd is refreshed on every hook event — always the session's current working
    # directory, not necessarily where it was launched from. Drives: grouping headers,
    # fallback summary label, worktree lineage display, Open in Terminal, Click to Branch.
    cwd = clean_text(stdin_data.get("cwd") or os.getcwd())
    name = os.path.basename(cwd)
    pid = os.getppid()

    # Capture the TTY for session-attach. The shell wrapper passes it via env var
    # since hooks are backgrounded (&) which detaches from the process tree.
    tty_path = None
    tty_env = os.environ.get("AGENTPULSE_TTY", "").strip()
    if tty_env and tty_env not in ("??", "?", "not a tty", ""):
        tty_path = f"/dev/{tty_env}"

    t3_thread = t3_thread_id(session_key, pid, tty_path) if status != "closed" else None
    history_failed = False

    with shared_lock():
        # If it can't be read, carry on without it: history still needs this event
        data, can_save = load_status()
        sessions = data["sessions"]

        # Dedup by TTY: if another session owns this TTY, it's stale
        # (e.g. user exited and resumed in the same terminal tab)
        if tty_path and status != "closed":
            for key in list(sessions.keys()):
                if key != session_key and sessions[key].get("tty") == tty_path:
                    release_symbol(data, key)
                    sessions.pop(key)

        if status == "closed":
            # Read session data from shadow file — independent of
            # the status file which the Swift reaper may have already cleared.
            shadow_data = _load_shadow().get(session_key, {})
            shadow_data.pop("_updated", None)
            now = time.time()
            # Merge: shadow data is authoritative, fill gaps from status file
            file_session = sessions.get(session_key, {})
            session = {**file_session, **shadow_data}
            if file_session:  # the app renames sessions there
                session["display_name"] = file_session.get("display_name")
            # Backfill minimum fields
            if "directory" not in session:
                session["directory"] = cwd
            if "name" not in session:
                session["name"] = name
            if "started_at" not in session:
                session["started_at"] = now
            if "symbol" not in session:
                session["symbol"] = assign_symbol(data, session_key)
            # Write to history if session has a real summary
            summary_val = session.get("summary")
            if summary_val and summary_val not in PLACEHOLDER_SUMMARIES:
                try:
                    record_to_history(session, session_key, now)
                except OSError as e:
                    history_failed = True
                    print(f"AgentPulse: history not saved: {e}", file=sys.stderr)
            # If that failed, keep the session: the app retries once Claude exits
            if not history_failed:
                try:
                    pop_shadow(session_key)
                except OSError as e:  # the app drops the copy later
                    print(f"AgentPulse: session copy not removed: {e}", file=sys.stderr)
                sessions.pop(session_key, None)
                release_symbol(data, session_key)
        elif _is_subagent_end(stdin_data):
            session = sessions.get(session_key)
            if session is None:
                return
            now = time.time()
            status = track_permissions(session, status, stdin_data, now)
            if status != session.get("status"):
                session["status"] = status
                session["updated_at"] = now
        else:
            session = sessions.get(session_key)
            if session is None:
                session = session_from_shadow(session_key)
            # Don't let agent worktree paths overwrite the real directory
            # (Claude Code Agent tool shares session ID with parent)
            if "directory" not in session or "/.claude/worktrees/agent-" not in cwd:
                session["directory"] = cwd
                session["name"] = name
            now = time.time()
            status = track_permissions(session, status, stdin_data, now)
            still_waiting = (status == "waiting" and session.get("status") == "waiting"
                             and stdin_data.get("hook_event_name") != "PermissionRequest")
            session["status"] = status
            # Unrelated tool events don't reset how long a session has waited
            if not still_waiting or "updated_at" not in session:
                session["updated_at"] = now
            t3_mark_changed = t3_thread != session.get("t3_thread")
            if t3_thread:
                session["t3_thread"] = t3_thread
            else:
                session.pop("t3_thread", None)
            session["pid"] = pid
            if tty_path:
                session["tty"] = tty_path
            if "started_at" not in session:
                session["started_at"] = session["updated_at"]
            if "sequence_num" not in session:
                session["sequence_num"] = next_sequence_num(sessions, cwd)

            # Assign a symbol once per session
            if "symbol" not in session:
                session["symbol"] = assign_symbol(data, session_key)

            # Context window usage from the session transcript
            pct = compute_context_pct(session_key, session)
            if pct is not None:
                session["context_pct"] = pct

            # Keyword extraction
            session["keywords"] = extract_keywords(stdin_data, session.get("keywords"))

            # Activity capture from PostToolUse
            activity = extract_activity(stdin_data)
            if activity:
                session["activity"] = activity
            elif status != "running":
                session.pop("activity", None)

            # Last assistant message capture from Stop
            last_msg = stdin_data.get("last_assistant_message")
            if last_msg and isinstance(last_msg, str):
                # Truncate to ~500 chars for storage
                if len(last_msg) > 500:
                    last_msg = last_msg[:500].rsplit(" ", 1)[0] + "…"
                session["last_message"] = last_msg

            # Prompt capture from UserPromptSubmit
            prompt_summary = extract_prompt_summary(stdin_data)
            if prompt_summary:
                session["summary"] = prompt_summary
                session.pop("activity", None)  # Clear activity on new prompt
                # Accumulate prompt timeline (last 20 prompts)
                timeline = session.get("prompt_timeline", [])
                timeline.append(prompt_summary)
                session["prompt_timeline"] = timeline[-20:]
            elif summary and session.get("summary") in PLACEHOLDER_SUMMARIES | {None}:
                session["summary"] = summary
            elif "summary" not in session or session.get("summary") in (
                "Processing...", "Needs permission", None
            ):
                # Only set generic summaries if no meaningful one exists
                if status == "running":
                    session["summary"] = "Processing..."
                elif status == "waiting":
                    session["summary"] = "Needs permission"
                elif status in ("done", "failed") and session.get("summary") in (None, "Processing...", "Needs permission"):
                    session["summary"] = "Finished"

            sessions[session_key] = session

            # Update shadow file for history recording (skip high-frequency tool events — no history data)
            hook_event = stdin_data.get("hook_event_name", "")
            if t3_mark_changed or hook_event not in ("PostToolUse", "PreToolUse", "PostToolUseFailure"):
                shadow_fields = {
                    "directory": session.get("directory", cwd),
                    "name": session.get("name", name),
                    "started_at": session.get("started_at"),
                    "pid": pid,
                    "display_name": session.get("display_name"),
                    "t3_thread": t3_thread,
                }
                sym = session.get("symbol")
                if sym and can_save:  # without the file, it's only a guess
                    shadow_fields["symbol"] = sym
                s = session.get("summary")
                if s:
                    shadow_fields["summary"] = s
                lm = session.get("last_message")
                if lm:
                    shadow_fields["last_message"] = lm
                kw = session.get("keywords")
                if kw:
                    shadow_fields["keywords"] = kw
                pt = session.get("prompt_timeline")
                if pt:
                    shadow_fields["prompt_timeline"] = pt
                try:
                    update_shadow(session_key, shadow_fields)
                except OSError as e:
                    print(f"AgentPulse: session copy not saved: {e}", file=sys.stderr)

        data["sessions"] = sessions

        if can_save:
            _write_json(STATUS_FILE, data, 2)
        else:
            print("AgentPulse: status file can't be read, left for the app to repair", file=sys.stderr)

    # Also when the app recorded the session first: it can't work out the cost
    if status == "closed" and not history_failed:
        try:
            add_final_metrics(session_key)
        except OSError as e:
            print(f"AgentPulse: cost not saved: {e}", file=sys.stderr)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: update_status.py <status> [--summary <text>]", file=sys.stderr)
        sys.exit(1)

    # Read stdin JSON from Claude Code hooks
    stdin_data = read_stdin_json()

    status = sys.argv[1]
    summary = None

    if "--summary" in sys.argv:
        idx = sys.argv.index("--summary")
        if idx + 1 < len(sys.argv):
            summary = sys.argv[idx + 1]

    update_status(status, summary, stdin_data)
