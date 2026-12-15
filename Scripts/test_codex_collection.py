#!/usr/bin/env python3
"""Synthetic accounting regressions, run against BOTH production collectors.

Build first with `swift build -c release`, then run this file. All logs and
collector roots are temporary; no real usage or app cache is modified.
"""
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location(
    "remote_collect", ROOT / "Sources/TokenBarCore/Resources/remote_collect.py")
remote = importlib.util.module_from_spec(spec)
spec.loader.exec_module(remote)
_default_cli = ROOT / ".build/release/tokenbar-cli"
if not _default_cli.exists():
    _default_cli = ROOT / "dist/tokenbar-cli"
BINARY = Path(os.environ.get("TOKENBAR_BINARY", _default_cli))


def row(kind, payload):
    return {"timestamp": "2026-09-27T08:00:00Z", "type": kind, "payload": payload}


def usage(i=100, o=10, c=40):
    return {"input_tokens": i, "output_tokens": o, "cached_input_tokens": c}


def modern(response, counts=None, total=None, thread="child"):
    return row("token_usage_record", {
        "thread_id": thread, "response_id": response,
        "usage": counts or usage(), "thread_token_usage": total or usage()})


def legacy(total=None, last=None):
    return row("event_msg", {"type": "token_count", "info": {
        "total_token_usage": total or usage(), "last_token_usage": last or usage()}})


class CodexCollectionTests(unittest.TestCase):
    def check_collectors(self, events, expected, subagent=False, parent=None, fork=False,
                         remove_after_cold=None, append_after_cold=None, warm_expected=None,
                         expected_metadata=None, renamed_copy=False):
        with tempfile.TemporaryDirectory(prefix="tokenbar-codex-test-") as tmp:
            base = Path(tmp)
            sessions = base / "sessions"
            sessions.mkdir()
            source = {"subagent": {"thread_spawn": {"parent_thread_id": "parent"}}} if subagent else "vscode"
            header = [row("session_meta", {"id": "child", "source": source,
                                           **({"forked_from_id": "parent"} if fork else {})}),
                      row("turn_context", {"model": "gpt-6-luna"})]
            if parent is not None:
                # Deliberately sort the parent AFTER its child.
                (sessions / "rollout-z-parent.jsonl").write_text("".join(
                    json.dumps(e) + "\n" for e in [row("session_meta", {"id": "parent"}),
                    row("turn_context", {"model": "gpt-6-luna"})] + parent))
            (sessions / "rollout-child.jsonl").write_text(
                "".join(json.dumps(e) + "\n" for e in header + events))
            if renamed_copy:
                (sessions / "rollout-copy.jsonl").write_bytes((sessions / "rollout-child.jsonl").read_bytes())
            buckets = remote.collect_codex([str(sessions), str(base / "archived_sessions")])
            actual = {}
            for b in buckets:
                actual[b["model"]] = actual.get(b["model"], 0) + sum(
                    b[k] for k in ("input", "output", "cacheRead", "cacheWrite"))
                self.assertFalse(b["sidechain"])
                self.assertGreaterEqual(b["input"], 0)
            self.assertEqual(actual, expected, "remote Python collector")
            if expected_metadata is not None:
                self.assertCountEqual([(b.get("provider"), b.get("serviceTier"), b.get("speed"))
                                       for b in buckets], expected_metadata)
            env = dict(os.environ, CODEX_HOME=tmp, CLAUDE_CONFIG_DIR=tmp + "/claude",
                       PI_CODING_AGENT_DIR=tmp + "/pi", XDG_DATA_HOME=tmp + "/xdg",
                       T3_HOME=tmp + "/t3", GEMINI_CLI_HOME=tmp + "/gemini", MAGPIE_CONFIG_DIR=tmp + "/magpie",
                       TOKENBAR_VERIFY_CACHE=tmp + "/cache.json", TOKENBAR_BILLING_FILE=tmp + "/billing.json")
            # A cold pass followed by a persisted-cache pass must agree.
            for flags in ([], ["--warm"]):
                result = subprocess.run([str(BINARY), "--verify", "--models"] + flags,
                                        env=env, text=True, capture_output=True, check=True)
                actual = {}
                for line in result.stdout.splitlines():
                    if line.startswith("model."):
                        name, value = line[6:].rsplit(": ", 1)
                        actual[name] = int(value)
                self.assertEqual(actual, expected, "Swift collector " + str(flags))
                if not flags:
                    if remove_after_cold == "parent":
                        (sessions / "rollout-z-parent.jsonl").unlink()
                    elif remove_after_cold == "all":
                        for path in sessions.glob("*.jsonl"):
                            path.unlink()
                    if append_after_cold:
                        with (sessions / "rollout-child.jsonl").open("a") as stream:
                            stream.write("".join(json.dumps(e) + "\n" for e in append_after_cold))
                    if warm_expected is not None:
                        expected = warm_expected

    def test_t3_provider_homes_and_stale_cache(self):
        with tempfile.TemporaryDirectory(prefix="tokenbar-t3-") as tmp:
            root = Path(tmp)
            data = root / "t3" / "userdata"
            data.mkdir(parents=True)
            normal, first, second = root / "cli", data / "account [A]", root / "other"
            alias = root / "alias"
            alias.symlink_to(first, target_is_directory=True)

            def provider(path, driver="codex"):
                return {"driver": driver, "config": {"homePath": str(path)}}

            (data / "settings.json").write_text(json.dumps({"providerInstances": {
                "a": provider(first), "b": provider(second), "alias": provider(alias),
                "shared": provider(normal), "ignored": provider(root / "ignored", "antigravity"),
                "invalid": {"driver": "codex", "config": None}, "bad": False,
            }}))
            with sqlite3.connect(data / "statev2.sqlite") as db:
                db.execute("CREATE TABLE orchestration_v2_projection_provider_threads(driver, payload_json)")
                for name in ("child", "archived", "only-cache"):
                    ref = {"nativeThreadRef": {"strength": "strong", "nativeId": name}}
                    db.execute("INSERT INTO orchestration_v2_projection_provider_threads VALUES ('codex', ?)",
                               (json.dumps(ref),))

            def write(home, name, archived=False):
                folder = home / ("archived_sessions" if archived else "sessions")
                folder.mkdir(parents=True, exist_ok=True)
                path = folder / ("rollout-" + name + ".jsonl")
                events = [row("session_meta", {"id": name}), row("turn_context", {"model": "gpt-6-luna"}),
                          modern(name, thread=name)]
                path.write_text("".join(json.dumps(e) + "\n" for e in events))
                return path

            live = write(first, "child")
            archived = write(second, "archived", True)
            write(normal, "standalone")
            write(root / "ignored", "ignored")
            with sqlite3.connect(second / "state_5.sqlite") as db:
                db.execute("CREATE TABLE threads(rollout_path)")
                db.execute("INSERT INTO threads VALUES (?)", (str(root / "missing"),))

            env = dict(os.environ, CODEX_HOME=str(normal), T3_HOME=str(root / "t3"),
                       CLAUDE_CONFIG_DIR=tmp + "/claude", PI_CODING_AGENT_DIR=tmp + "/pi",
                       GEMINI_CLI_HOME=tmp + "/gemini", XDG_DATA_HOME=tmp + "/xdg",
                       MAGPIE_CONFIG_DIR=tmp + "/magpie", TOKENBAR_VERIFY_CACHE=tmp + "/cache.sqlite",
                       TOKENBAR_BILLING_FILE=tmp + "/billing.json")

            def verify(expected_t3):
                output = subprocess.check_output([str(BINARY), "--verify", "--warm"], env=env, text=True)
                self.assertIn("total_tokens: %d\n" % (expected_t3 + 110), output)
                self.assertIn("t3_codex_tokens: %d\n" % expected_t3, output)
                self.assertIn("missing_codex_logs: 1\n", output)
                result = json.loads(subprocess.check_output([sys.executable, remote.__file__], env=env))
                self.assertEqual(result["version"], 5)
                self.assertTrue(any("Codex 有 1 " in issue for issue in result["diagnostics"]))
                totals = {True: 0, False: 0}
                for b in result["buckets"]:
                    totals[bool(b.get("viaT3"))] += sum(b[k] for k in ("input", "cacheRead", "output"))
                self.assertEqual(totals, {True: expected_t3, False: 110})

            verify(220)  # No T3 cache at all.
            (data / "usage-scan-cache-v19.json").write_text(json.dumps({
                "version": 19, "models": ["gpt-6-luna"], "sessions": ["child", "only-cache"],
                "files": {"file": {"p": "codex", "r": [
                    [1790500000000, 0, 0, 999, 0, 0, 0, 0, "stale", None, 0, None],
                    [1790500000000, 0, 1, 15, 0, 0, 0, 0, "fallback", None, 0, None]]}}}))
            with live.open("a") as stream:
                stream.write(json.dumps(modern("new")) + "\n")
            archived.rename(normal / "sessions" / "rollout-moved.jsonl")
            verify(345)  # Appended events, renamed retained copy, and cache-only usage.
            (normal / "sessions" / "rollout-copy.jsonl").write_bytes(live.read_bytes())
            verify(345)

    def test_renamed_copy_of_live_native_session(self):
        self.check_collectors([legacy()], {"gpt-6-luna": 110}, renamed_copy=True)

    def test_modern_only_subagent_and_replayed_response(self):
        self.check_collectors([modern("a"), modern("a"), modern("b")],
                              {"gpt-6-luna": 220}, subagent=True)

    def test_dual_write_with_different_cumulative_offsets(self):
        self.check_collectors([modern("a"), legacy(usage(5100, 510, 2040)),
                               legacy(usage(5100, 510, 2040)),
                               modern("b", total=usage(200, 20, 80)),
                               legacy(usage(5200, 520, 2080))], {"gpt-6-luna": 220})

    def test_legacy_restart_after_modern_record(self):
        self.check_collectors([legacy(usage(5000, 500, 0), usage(5000, 500, 0)),
                               modern("a"), legacy(),
                               legacy(usage(200, 20, 80))], {"gpt-6-luna": 5720})

    def test_legacy_before_migration_and_after_modern(self):
        self.check_collectors([legacy(), modern("a", total=usage(200, 20, 80)),
                               legacy(usage(200, 20, 80)),
                               legacy(usage(250, 25, 80), usage(50, 5, 0))],
                              {"gpt-6-luna": 275})

    def test_model_change_and_unknown_price(self):
        self.check_collectors([modern("a"), legacy(),
                               row("turn_context", {"model": "future-unpriced-model"}),
                               modern("b", total=usage(200, 20, 80))],
                              {"gpt-6-luna": 110, "future-unpriced-model": 110})

    def test_new_turn_legacy_response_is_not_previous_turn_mirror(self):
        self.check_collectors([modern("a"),
                               row("turn_context", {"model": "gpt-6-sol"}), legacy()],
                              {"gpt-6-luna": 110, "gpt-6-sol": 110})

    def test_copied_ancestor_record_not_billed_to_child(self):
        self.check_collectors([modern("parent-response", thread="parent"), modern("own")],
                              {"gpt-6-luna": 110})

    def test_missing_response_id_falls_back_to_legacy(self):
        self.check_collectors([modern(""), legacy()], {"gpt-6-luna": 110})

    def test_malformed_and_empty_records(self):
        self.check_collectors([row("token_usage_record", {}),
                               modern("zero", usage(0, 0, 0)), modern("real")],
                              {"gpt-6-luna": 110})

    def test_parent_continues_after_fork(self):
        copied = legacy(usage(100, 0, 0), usage(100, 0, 0))
        self.check_collectors([copied, legacy(usage(200, 0, 0), usage(100, 0, 0))],
                              {"gpt-6-luna": 1100}, fork=True,
                              parent=[copied, legacy(usage(1000, 0, 0), usage(900, 0, 0))])

    def test_fork_copies_counter_reset_history(self):
        history = [legacy(usage(1000, 0, 0), usage(1000, 0, 0)),
                   legacy(usage(100, 0, 0), usage(100, 0, 0)),
                   legacy(usage(200, 0, 0), usage(100, 0, 0))]
        self.check_collectors(history + [legacy(usage(300, 0, 0), usage(100, 0, 0))],
                              {"gpt-6-luna": 1300}, fork=True, parent=history)

    def test_replayed_reset_in_same_session_is_not_rebilled(self):
        history = [legacy(usage(1000, 0, 0), usage(1000, 0, 0)),
                   legacy(usage(100, 0, 0), usage(100, 0, 0)),
                   legacy(usage(200, 0, 0), usage(100, 0, 0))]
        self.check_collectors(history + history + [legacy(usage(300, 0, 0), usage(100, 0, 0))],
                              {"gpt-6-luna": 1300})

    def test_component_regression_clamped_before_cap(self):
        self.check_collectors([legacy(usage(1000, 0, 0), usage(1000, 0, 0)),
                               legacy(usage(100, 1000, 0), usage(200, 0, 0))],
                              {"gpt-6-luna": 1100})

    def test_negative_last_components_are_bounded_after_clamp(self):
        self.check_collectors([legacy(usage(100, 0, 0), usage(-900, 1000, 0))],
                              {"gpt-6-luna": 100})

    def test_delayed_mirror_with_different_cumulative_offsets(self):
        events = [modern("a"), legacy(usage(5100, 510, 2040)),
                  modern("b", total=usage(200, 20, 80))]
        delayed = legacy(usage(5200, 520, 2080))
        delayed["timestamp"] = "2026-09-27T08:00:24Z"
        self.check_collectors(events + [delayed], {"gpt-6-luna": 220})
        self.check_collectors(events, {"gpt-6-luna": 220}, append_after_cold=[delayed])
        delayed["payload"]["info"]["response_id"] = "unrelated"
        self.check_collectors(events + [delayed], {"gpt-6-luna": 330})
        independent = legacy(usage(5300, 530, 2120))
        independent["timestamp"] = delayed["timestamp"]
        self.check_collectors(events + [independent], {"gpt-6-luna": 330})

    def test_equal_usage_without_mirror_time_is_independent(self):
        independent = legacy()
        independent["timestamp"] = "2026-09-27T08:00:30Z"
        self.check_collectors([modern("a"), independent], {"gpt-6-luna": 220})

    def test_explicit_different_response_identity_is_independent(self):
        independent = legacy()
        independent["payload"]["info"]["response_id"] = "different"
        self.check_collectors([modern("a"), independent], {"gpt-6-luna": 220})

    def test_response_identity_dedups_independent_counter_offsets(self):
        first = legacy()
        first["payload"]["info"]["response_id"] = "same"
        second = legacy(usage(5000, 500, 0))
        second["payload"]["info"]["response_id"] = "same"
        self.check_collectors([first, second, modern("same")], {"gpt-6-luna": 110})

    def test_explicit_response_identity_mirrors_without_time_heuristic(self):
        mirror = legacy(usage(5000, 500, 0))
        mirror["timestamp"] = "2026-09-27T08:05:30Z"
        mirror["payload"]["info"]["response_id"] = "a"
        self.check_collectors([modern("a"), mirror], {"gpt-6-luna": 110})

    def test_modern_and_legacy_fork_copy(self):
        history = [modern("old", thread="parent"), legacy()]
        self.check_collectors(history + [modern("new", total=usage(200, 20, 80)),
                                        legacy(usage(200, 20, 80))],
                              {"gpt-6-luna": 220}, parent=history, fork=True)

    def test_missing_parent_does_not_zero_independent_usage(self):
        self.check_collectors([legacy()], {"gpt-6-luna": 110}, fork=True)

    def test_last_only_legacy_copy(self):
        copied = row("event_msg", {"type": "token_count", "info": {
            "last_token_usage": usage(100, 0, 0)}})
        own = row("event_msg", {"type": "token_count", "info": {
            "last_token_usage": usage(100, 0, 0)}})
        own["timestamp"] = "2026-09-27T08:01:00Z"
        self.check_collectors([copied, own], {"gpt-6-luna": 200}, parent=[copied], fork=True)

    def test_provider_and_modern_tier_metadata(self):
        priority = modern("priority")
        priority["payload"]["usage"]["service_tier"] = "priority"
        fast = modern("fast")
        fast["payload"]["speed"] = "fast"
        self.check_collectors([
            row("turn_context", {"model": "gpt-6-luna", "model_provider": "custom-gateway"}), priority,
            row("turn_context", {"model": "gpt-6-luna", "model_provider": "openai"}), fast],
            {"gpt-6-luna": 220},
            expected_metadata=[("custom-gateway", "priority", None), ("openai", None, "fast")])

    def test_retained_missing_parent_with_appended_child(self):
        history = [legacy(usage(1000, 0, 0), usage(1000, 0, 0)),
                   legacy(usage(100, 0, 0), usage(100, 0, 0)),
                   legacy(usage(200, 0, 0), usage(100, 0, 0))]
        self.check_collectors(history + [legacy(usage(300, 0, 0), usage(100, 0, 0))],
                              {"gpt-6-luna": 1300}, fork=True, parent=history,
                              remove_after_cold="parent",
                              append_after_cold=[legacy(usage(400, 0, 0), usage(100, 0, 0))],
                              warm_expected={"gpt-6-luna": 1400})

    def test_missing_fork_retains_corrected_buckets(self):
        copied = legacy(usage(100, 0, 0), usage(100, 0, 0))
        self.check_collectors([copied, legacy(usage(200, 0, 0), usage(100, 0, 0))],
                              {"gpt-6-luna": 1100}, fork=True,
                              parent=[copied, legacy(usage(1000, 0, 0), usage(900, 0, 0))],
                              remove_after_cold="all")


if __name__ == "__main__":
    unittest.main()
