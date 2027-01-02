"""Unit tests for the pure-logic pieces of update_status.py.

Covers:
    - _model_family / _model_version / _pricing_key: model-ID classification
    - _context_window_for: 1M for fable/mythos/opus and 4.6+, else 200k;
      config-file overrides win
    - _is_synthetic: '<synthetic>' placeholder detection
    - _cost_of_turn: pricing-table math against usage dicts
    - compute_context_pct: tail-read + pct extraction from a fake JSONL
    - compute_final_metrics: full-file scan finals

Run: python3 -m unittest discover tests
"""
import json
import os
import sys
import tempfile
import unittest
from unittest.mock import patch

# Make update_status importable from the repo root
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import update_status  # noqa: E402


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _assistant_line(model, input_t=0, out_t=0, cache_w=0, cache_r=0, ts="2026-04-22T10:00:00Z", **message):
    """Construct one JSONL line matching the transcript's assistant-message shape.

    Extra keywords, such as id, go into the message.
    """
    return json.dumps({
        "type": "assistant",
        "timestamp": ts,
        "message": {
            **message,
            "model": model,
            "usage": {
                "input_tokens": input_t,
                "output_tokens": out_t,
                "cache_creation_input_tokens": cache_w,
                "cache_read_input_tokens": cache_r,
            },
        },
    })


def _write_jsonl_for(session_id, lines, project_dir):
    """Write a fake transcript for the given session_id into project_dir."""
    path = os.path.join(project_dir, f"{session_id}.jsonl")
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")
    return path


# ---------------------------------------------------------------------------
# _model_family
# ---------------------------------------------------------------------------

class ModelFamilyTests(unittest.TestCase):
    def test_opus_variants(self):
        self.assertEqual(update_status._model_family("claude-opus-4-7"), "opus")
        self.assertEqual(update_status._model_family("claude-opus-4-6"), "opus")
        self.assertEqual(update_status._model_family("claude-opus-4-7[1m]"), "opus")

    def test_sonnet_variants(self):
        self.assertEqual(update_status._model_family("claude-sonnet-4-6"), "sonnet")
        self.assertEqual(update_status._model_family("claude-sonnet-5"), "sonnet")

    def test_haiku_variants(self):
        self.assertEqual(update_status._model_family("claude-haiku-4-5-20251001"), "haiku")

    def test_claude5_families(self):
        self.assertEqual(update_status._model_family("claude-fable-5"), "fable")
        self.assertEqual(update_status._model_family("claude-mythos-5"), "mythos")

    def test_unknown_falls_back_to_fable(self):
        self.assertEqual(update_status._model_family("claude-something-future"), "fable")
        self.assertEqual(update_status._model_family(""), "fable")
        self.assertEqual(update_status._model_family(None), "fable")


# ---------------------------------------------------------------------------
# _model_version / _pricing_key / _is_synthetic
# ---------------------------------------------------------------------------

class ModelVersionTests(unittest.TestCase):
    def test_major_minor(self):
        self.assertEqual(update_status._model_version("claude-opus-4-5-20251101"), 4.5)
        self.assertEqual(update_status._model_version("claude-haiku-4-5-20251001"), 4.5)
        self.assertEqual(update_status._model_version("claude-opus-4-1-20250805"), 4.1)

    def test_single_digit_major(self):
        self.assertEqual(update_status._model_version("claude-fable-5"), 5.0)
        self.assertEqual(update_status._model_version("claude-sonnet-5"), 5.0)

    def test_date_stamp_ignored(self):
        self.assertEqual(update_status._model_version("claude-3-5-haiku-20241022"), 3.5)

    def test_no_numbers(self):
        self.assertIsNone(update_status._model_version("claude-fable"))
        self.assertIsNone(update_status._model_version(""))
        self.assertIsNone(update_status._model_version(None))


class PricingKeyTests(unittest.TestCase):
    def test_current_generations(self):
        self.assertEqual(update_status._pricing_key("claude-fable-5"), "fable")
        self.assertEqual(update_status._pricing_key("claude-opus-5"), "opus")
        self.assertEqual(update_status._pricing_key("claude-opus-4-8"), "opus")
        self.assertEqual(update_status._pricing_key("claude-opus-4-5-20251101"), "opus")
        self.assertEqual(update_status._pricing_key("claude-sonnet-5"), "sonnet")
        self.assertEqual(update_status._pricing_key("claude-haiku-4-5-20251001"), "haiku")

    def test_legacy_generations(self):
        self.assertEqual(update_status._pricing_key("claude-opus-4-1-20250805"), "opus-legacy")
        self.assertEqual(update_status._pricing_key("claude-sonnet-4-6"), "sonnet-legacy")
        self.assertEqual(update_status._pricing_key("claude-3-5-haiku-20241022"), "haiku-legacy")

    def test_every_key_exists_in_pricing_table(self):
        for mid in ("claude-fable-5", "claude-mythos-5", "claude-opus-5",
                    "claude-opus-4-1-20250805", "claude-sonnet-5",
                    "claude-sonnet-4-6", "claude-haiku-4-5-20251001",
                    "claude-3-5-haiku-20241022", "unknown-model", "", None):
            self.assertIn(update_status._pricing_key(mid), update_status.MODEL_PRICING)


class SyntheticModelTests(unittest.TestCase):
    def test_synthetic_detected(self):
        self.assertTrue(update_status._is_synthetic("<synthetic>"))
        self.assertTrue(update_status._is_synthetic(""))
        self.assertTrue(update_status._is_synthetic(None))

    def test_real_models_pass(self):
        self.assertFalse(update_status._is_synthetic("claude-fable-5"))
        self.assertFalse(update_status._is_synthetic("claude-opus-4-7"))


# ---------------------------------------------------------------------------
# _context_window_for
# ---------------------------------------------------------------------------

class ContextWindowTests(unittest.TestCase):
    def setUp(self):
        # No config file → pure heuristics
        update_status._WINDOW_OVERRIDES = None
        self._patcher = patch.object(update_status, "CONFIG_FILE", "/nonexistent/agentpulse-config.json")
        self._patcher.start()

    def tearDown(self):
        self._patcher.stop()
        update_status._WINDOW_OVERRIDES = None

    def test_opus_maps_to_1m(self):
        self.assertEqual(update_status._context_window_for("claude-opus-4-7"), 1_000_000)
        self.assertEqual(update_status._context_window_for("claude-opus-5"), 1_000_000)

    def test_claude5_families_map_to_1m(self):
        self.assertEqual(update_status._context_window_for("claude-fable-5"), 1_000_000)
        self.assertEqual(update_status._context_window_for("claude-mythos-5"), 1_000_000)

    def test_46_and_later_map_to_1m(self):
        # Claude 4.6+ ship the full 1M window at standard rates
        self.assertEqual(update_status._context_window_for("claude-sonnet-4-6"), 1_000_000)
        self.assertEqual(update_status._context_window_for("claude-sonnet-5"), 1_000_000)

    def test_older_sonnet_haiku_map_to_200k(self):
        self.assertEqual(update_status._context_window_for("claude-sonnet-4-5"), 200_000)
        self.assertEqual(update_status._context_window_for("claude-haiku-4-5-20251001"), 200_000)

    def test_unknown_maps_to_200k(self):
        self.assertEqual(update_status._context_window_for(""), 200_000)
        self.assertEqual(update_status._context_window_for(None), 200_000)


class ContextWindowOverrideTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self._config = os.path.join(self._tmp.name, "agentpulse-config.json")
        self._patcher = patch.object(update_status, "CONFIG_FILE", self._config)
        self._patcher.start()
        update_status._WINDOW_OVERRIDES = None

    def tearDown(self):
        self._patcher.stop()
        update_status._WINDOW_OVERRIDES = None
        self._tmp.cleanup()

    def _write_config(self, obj):
        with open(self._config, "w") as f:
            json.dump(obj, f)

    def test_exact_model_override_wins(self):
        self._write_config({"context_windows": {"claude-fable-5": 200_000}})
        self.assertEqual(update_status._context_window_for("claude-fable-5"), 200_000)
        # Other models untouched
        self.assertEqual(update_status._context_window_for("claude-opus-5"), 1_000_000)

    def test_substring_match_and_longest_key_wins(self):
        self._write_config({"context_windows": {"sonnet": 500_000, "claude-sonnet-5": 750_000}})
        self.assertEqual(update_status._context_window_for("claude-sonnet-5"), 750_000)
        self.assertEqual(update_status._context_window_for("claude-sonnet-4-5"), 500_000)

    def test_malformed_config_falls_back_to_heuristics(self):
        with open(self._config, "w") as f:
            f.write("not json{")
        self.assertEqual(update_status._context_window_for("claude-fable-5"), 1_000_000)

    def test_nonpositive_values_ignored(self):
        self._write_config({"context_windows": {"fable": 0}})
        self.assertEqual(update_status._context_window_for("claude-fable-5"), 1_000_000)


# ---------------------------------------------------------------------------
# _cost_of_turn
# ---------------------------------------------------------------------------

class CostOfTurnTests(unittest.TestCase):
    def test_opus_pricing_math(self):
        # Opus 4.5+ rates: (5, 25, 6.25, 0.50) per 1M tokens
        usage = {
            "input_tokens": 1_000_000,
            "output_tokens": 0,
            "cache_creation_input_tokens": 0,
            "cache_read_input_tokens": 0,
        }
        self.assertAlmostEqual(update_status._cost_of_turn(usage, "claude-opus-4-7"), 5.0)

    def test_legacy_opus_pricing_math(self):
        # Opus 4.1 keeps the old (15, 75, 18.75, 1.50) rates
        usage = {"input_tokens": 1_000_000, "output_tokens": 0,
                 "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
        self.assertAlmostEqual(update_status._cost_of_turn(usage, "claude-opus-4-1-20250805"), 15.0)

    def test_fable_pricing_math(self):
        # Fable 5 rates: (10, 50, 12.50, 1.00)
        usage = {"input_tokens": 1_000_000, "output_tokens": 100_000,
                 "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
        # 1.0*10 + 0.1*50 = 15.0
        self.assertAlmostEqual(update_status._cost_of_turn(usage, "claude-fable-5"), 15.0)

    def test_opus_full_bundle(self):
        # 100k input + 200k output + 50k cache_write + 1M cache_read on Opus 4.7
        usage = {
            "input_tokens": 100_000,
            "output_tokens": 200_000,
            "cache_creation_input_tokens": 50_000,
            "cache_read_input_tokens": 1_000_000,
        }
        # 0.1*5 + 0.2*25 + 0.05*6.25 + 1.0*0.5 = 0.5 + 5 + 0.3125 + 0.5 = 6.3125
        self.assertAlmostEqual(
            update_status._cost_of_turn(usage, "claude-opus-4-7"),
            6.3125,
            places=4,
        )

    def test_sonnet_is_cheaper_than_opus(self):
        usage = {"input_tokens": 100_000, "output_tokens": 100_000,
                 "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
        opus = update_status._cost_of_turn(usage, "claude-opus-4-7")
        sonnet = update_status._cost_of_turn(usage, "claude-sonnet-4-6")
        self.assertGreater(opus, sonnet)

    def test_zero_tokens_zero_cost(self):
        usage = {"input_tokens": 0, "output_tokens": 0,
                 "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
        self.assertEqual(update_status._cost_of_turn(usage, "claude-opus-4-7"), 0.0)

    def test_missing_fields_default_to_zero(self):
        # Usage dict missing all token fields shouldn't crash
        self.assertEqual(update_status._cost_of_turn({}, "claude-opus-4-7"), 0.0)


# ---------------------------------------------------------------------------
# compute_context_pct
# ---------------------------------------------------------------------------

class ComputeContextPctTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self._project = os.path.join(self._tmp.name, "proj")
        os.makedirs(self._project)
        self._patcher = patch.object(update_status, "PROJECTS_DIR", self._tmp.name)
        self._patcher.start()
        # Isolate from any config file on the dev machine
        self._cfg_patcher = patch.object(update_status, "CONFIG_FILE", "/nonexistent/config.json")
        self._cfg_patcher.start()
        update_status._WINDOW_OVERRIDES = None

    def tearDown(self):
        self._patcher.stop()
        self._cfg_patcher.stop()
        update_status._WINDOW_OVERRIDES = None
        self._tmp.cleanup()

    def test_opus_latest_turn_uses_1m_window(self):
        sid = "sess-opus"
        _write_jsonl_for(sid, [
            _assistant_line("claude-opus-4-7", input_t=0, cache_w=0, cache_r=100_000),
            _assistant_line("claude-opus-4-7", input_t=0, cache_w=0, cache_r=200_000),
        ], self._project)
        session = {}
        pct = update_status.compute_context_pct(sid, session)
        # 200k / 1M = 20.0
        self.assertAlmostEqual(pct, 20.0, places=1)
        self.assertEqual(session["context_window_size"], 1_000_000)

    def test_sonnet45_latest_turn_uses_200k_window(self):
        sid = "sess-sonnet"
        _write_jsonl_for(sid, [
            _assistant_line("claude-sonnet-4-5", input_t=1000, cache_w=0, cache_r=50_000),
        ], self._project)
        session = {}
        pct = update_status.compute_context_pct(sid, session)
        # 51k / 200k = 25.5
        self.assertAlmostEqual(pct, 25.5, places=1)
        self.assertEqual(session["context_window_size"], 200_000)

    def test_latest_turn_wins_when_mixed(self):
        sid = "sess-mixed"
        _write_jsonl_for(sid, [
            _assistant_line("claude-sonnet-4-5", cache_r=80_000),
            _assistant_line("claude-opus-4-7", cache_r=300_000),  # latest → opus/1M
        ], self._project)
        session = {}
        pct = update_status.compute_context_pct(sid, session)
        # 300k / 1M = 30.0
        self.assertAlmostEqual(pct, 30.0, places=1)

    def test_synthetic_latest_line_is_skipped(self):
        # A trailing <synthetic> line (API placeholder) must not override the
        # real latest turn — this is the bug that produced >100% displays.
        sid = "sess-synth"
        _write_jsonl_for(sid, [
            _assistant_line("claude-fable-5", cache_r=500_000),
            _assistant_line("<synthetic>", cache_r=637_000),
        ], self._project)
        session = {}
        pct = update_status.compute_context_pct(sid, session)
        # 500k / 1M = 50.0 — from the fable line, not the synthetic one
        self.assertAlmostEqual(pct, 50.0, places=1)
        self.assertEqual(session["context_window_size"], 1_000_000)

    def test_empty_count_is_zero(self):
        _write_jsonl_for("sess-null", [
            _assistant_line("claude-fable-5", input_t=None, cache_r=500_000),
        ], self._project)
        self.assertEqual(update_status.compute_context_pct("sess-null", {}), 50.0)

    def test_only_synthetic_lines_returns_none(self):
        sid = "sess-only-synth"
        _write_jsonl_for(sid, [
            _assistant_line("<synthetic>", cache_r=100_000),
        ], self._project)
        self.assertIsNone(update_status.compute_context_pct(sid, {}))

    def test_missing_session_returns_none(self):
        session = {}
        pct = update_status.compute_context_pct("nope-not-here", session)
        self.assertIsNone(pct)

    def test_no_assistant_messages_returns_none(self):
        sid = "sess-empty"
        _write_jsonl_for(sid, [
            json.dumps({"type": "user", "content": "hi"}),
        ], self._project)
        self.assertIsNone(update_status.compute_context_pct(sid, {}))


# ---------------------------------------------------------------------------
# compute_final_metrics
# ---------------------------------------------------------------------------

class ComputeFinalMetricsTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self._project = os.path.join(self._tmp.name, "proj")
        os.makedirs(self._project)
        self._patcher = patch.object(update_status, "PROJECTS_DIR", self._tmp.name)
        self._patcher.start()
        # Isolate from any config file on the dev machine
        self._cfg_patcher = patch.object(update_status, "CONFIG_FILE", "/nonexistent/config.json")
        self._cfg_patcher.start()
        update_status._WINDOW_OVERRIDES = None

    def tearDown(self):
        self._patcher.stop()
        self._cfg_patcher.stop()
        update_status._WINDOW_OVERRIDES = None
        self._tmp.cleanup()

    def test_returns_expected_shape(self):
        sid = "sess-finals"
        _write_jsonl_for(sid, [
            _assistant_line("claude-opus-4-7", input_t=1000, out_t=500, cache_w=100, cache_r=50_000),
            _assistant_line("claude-opus-4-7", input_t=0, cache_r=80_000),
        ], self._project)
        result = update_status.compute_final_metrics(sid)
        self.assertIsNotNone(result)
        self.assertEqual(result["model"], "claude-opus-4-7")
        self.assertEqual(result["turn_count"], 2)
        self.assertGreater(result["final_cost"], 0)
        self.assertIsNotNone(result["final_context_pct"])

    def test_empty_count_keeps_the_rest(self):
        _write_jsonl_for("sess-null", [
            _assistant_line("claude-opus-4-7", input_t=1000),
            _assistant_line("claude-opus-4-7", input_t=None, out_t=None, cache_r=100_000),
        ], self._project)
        result = update_status.compute_final_metrics("sess-null")
        self.assertEqual((result["turn_count"], result["final_context_pct"]), (2, 10.0))
        self.assertGreater(result["final_cost"], 0)

    def test_turn_count_matches_assistant_lines(self):
        sid = "sess-count"
        lines = [_assistant_line("claude-opus-4-7", cache_r=i * 1000) for i in range(5)]
        _write_jsonl_for(sid, lines, self._project)
        result = update_status.compute_final_metrics(sid)
        self.assertEqual(result["turn_count"], 5)

    def _finals(self, *lines):
        _write_jsonl_for("sess-repeats", lines, self._project)
        result = update_status.compute_final_metrics("sess-repeats")
        return result["final_cost"], result["turn_count"]

    def test_message_over_several_lines_counts_once(self):
        # 1M Opus input tokens cost $5
        line = _assistant_line("claude-opus-4-7", input_t=1_000_000, id="msg_1")
        other = _assistant_line("claude-opus-4-7", input_t=1_000_000, id="msg_2")
        self.assertEqual(self._finals(line, line, line, other, other), (10.0, 2))

    def test_repeats_apart_from_each_other_count_once(self):
        first = _assistant_line("claude-opus-4-7", input_t=1_000_000, id="msg_1")
        second = _assistant_line("claude-opus-4-7", input_t=1_000_000, id="msg_2")
        tool_result = json.dumps({"type": "user", "content": "result"})
        self.assertEqual(self._finals(first, tool_result, second, first), (10.0, 2))

    def test_last_line_of_a_message_wins(self):
        self.assertEqual(self._finals(
            _assistant_line("claude-opus-4-7", input_t=1_000_000, id="msg_1"),
            _assistant_line("claude-opus-4-7", input_t=2_000_000, id="msg_1"),
        ), (10.0, 1))

    def test_model_and_context_come_from_the_last_line(self):
        opus = _assistant_line("claude-opus-4-7", input_t=1_000_000, id="msg_1")
        haiku = _assistant_line("claude-haiku-4-5", input_t=100_000, id="msg_2")
        _write_jsonl_for("sess-models", [opus, haiku, opus], self._project)
        result = update_status.compute_final_metrics("sess-models")
        self.assertEqual(result, {
            "final_cost": 5.1, "final_context_pct": 100.0, "model": "claude-opus-4-7", "turn_count": 2,
        })

    def test_lines_without_a_usable_id_each_count(self):
        for message in ({}, {"id": None}, {"id": ""}, {"id": 7}, {"id": ["msg_1"]}, {"id": {}}):
            with self.subTest(message=message):
                line = _assistant_line("claude-opus-4-7", input_t=1_000_000, **message)
                self.assertEqual(self._finals(line, line), (10.0, 2))

    def test_ignores_non_assistant_lines(self):
        sid = "sess-mixed-types"
        _write_jsonl_for(sid, [
            json.dumps({"type": "user", "content": "hi"}),
            _assistant_line("claude-opus-4-7", cache_r=10_000),
            json.dumps({"type": "system", "subtype": "meta"}),
            _assistant_line("claude-opus-4-7", cache_r=20_000),
        ], self._project)
        result = update_status.compute_final_metrics(sid)
        self.assertEqual(result["turn_count"], 2)

    def test_synthetic_lines_excluded_from_finals(self):
        sid = "sess-synth-finals"
        _write_jsonl_for(sid, [
            _assistant_line("claude-fable-5", input_t=1000, out_t=500, cache_r=400_000),
            _assistant_line("<synthetic>", cache_r=900_000),
        ], self._project)
        result = update_status.compute_final_metrics(sid)
        self.assertEqual(result["model"], "claude-fable-5")
        self.assertEqual(result["turn_count"], 1)
        # 401k / 1M = 40.1 — synthetic trailing line ignored
        self.assertAlmostEqual(result["final_context_pct"], 40.1, places=1)

    def test_missing_session_returns_none(self):
        self.assertIsNone(update_status.compute_final_metrics("does-not-exist"))


if __name__ == "__main__":
    unittest.main()
