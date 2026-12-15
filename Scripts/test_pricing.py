#!/usr/bin/env python3
"""Tests for `refresh_prices.py`, remote metadata, and Swift/Python collector parity.

Pure Swift pricing unit tests live in `Tests/TokenBarTests/PricingTests.swift` (`swift test`).
Run: python3 Scripts/test_pricing.py
"""
import contextlib
import importlib.util
import io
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
spec = importlib.util.spec_from_file_location("refresh_prices", ROOT / "Scripts/refresh_prices.py")
refresh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(refresh)

remote_spec = importlib.util.spec_from_file_location(
    "remote_collect", ROOT / "Sources/TokenBarCore/Resources/remote_collect.py"
)
remote = importlib.util.module_from_spec(remote_spec)
remote_spec.loader.exec_module(remote)

_default_cli = ROOT / ".build/release/tokenbar-cli"
if not _default_cli.exists():
    _default_cli = ROOT / "dist/tokenbar-cli"
BINARY = Path(os.environ.get("TOKENBAR_BINARY", _default_cli))


class RefreshAndParityTests(unittest.TestCase):
    def test_free_and_unknown(self):
        self.assertEqual(refresh.convert({"input_cost_per_token": 0, "output_cost_per_token": 0}), {"i": 0, "o": 0})
        for bad in [{}, {"input_cost_per_token": 1}, {"input_cost_per_token": -1, "output_cost_per_token": 1},
                    {"input_cost_per_token": float("nan"), "output_cost_per_token": 1}]:
            self.assertIsNone(refresh.convert(bad))

    def test_cache_and_tiers(self):
        raw = {"input_cost_per_token": 5e-6, "output_cost_per_token": 25e-6,
               "cache_read_input_token_cost": 0, "cache_creation_input_token_cost": 6.25e-6,
               "cache_creation_input_token_cost_above_1hr": 10e-6,
               "input_cost_per_token_priority": 10e-6, "output_cost_per_token_priority": 50e-6,
               "cache_read_input_token_cost_priority": 1e-6,
               "input_cost_per_token_above_200k_tokens": 8e-6, "output_cost_per_token_above_200k_tokens": 40e-6}
        entry = refresh.convert(raw)
        self.assertEqual(entry["w1h"], 10)
        self.assertEqual(entry["r"], 0)
        self.assertEqual(entry["v"][0]["serviceTier"], "priority")
        self.assertEqual(entry["v"][1]["pricingTier"], "long-context")

    def test_provider_alias_conflicts(self):
        one = {"input_cost_per_token": 1e-6, "output_cost_per_token": 2e-6}
        two = {"input_cost_per_token": 9e-6, "output_cost_per_token": 10e-6}
        table, _ = refresh.build({"a/conflict": one, "b/conflict": two, "a/same": one, "b/same": one, "standard": one, "gateway/standard": two})
        self.assertNotIn("conflict", table)
        self.assertEqual(table["same"]["i"], 1)
        self.assertEqual(table["standard"]["i"], 1)

    def test_swift_python_collector_metadata_parity(self):
        with tempfile.TemporaryDirectory(prefix="tokenbar-parity-test-") as tmp:
            base = Path(tmp)
            sessions = base / "sessions"
            projects = base / "projects"
            devin_dir = base / "xdg?#%" / "devin" / "cli"
            for d in (sessions, projects, devin_dir):
                d.mkdir(parents=True)

            messages = [{"type": "model_change", "modelId": "requested", "provider": "gateway"}]
            for currency in ["USD", "EUR"]:
                messages.append({"id": currency, "timestamp": "2026-10-01T00:00:00Z", "message": {
                    "model": "requested", "responseModel": "served", "usage": {
                        "input": 1, "output": 2, "cacheRead": 3, "cacheWrite": 4, "cacheWrite1h": 5,
                        "pricing_tier": "long-context", "serviceTier": "priority", "speed": "fast", "inference_geo": "us",
                        "cost": {"total": .25, "currency": currency}}}})
            pi_text = "\n".join(map(json.dumps, messages))
            for copy in ("a.jsonl", "b.jsonl"):
                (sessions / copy).write_text(pi_text)

            rows = []
            for output in [1, 2]:
                rows.append({"type": "assistant", "timestamp": "2026-10-01T00:00:00Z", "message": {
                    "id": "same", "model": "claude-opus-5[1m]", "usage": {"input_tokens": 1, "output_tokens": output,
                    "cache_creation_input_tokens": 30, "cache_creation": {"ephemeral_5m_input_tokens": 10,
                    "ephemeral_1h_input_tokens": 20}, "service_tier": "batch", "providerId": "anthropic",
                    "speed": "normal", "inference_geo": "us", "costUSD": output * .1}}})
            claude_text = "\n".join(map(json.dumps, rows))
            for copy in ("a.jsonl", "b.jsonl"):
                (projects / copy).write_text(claude_text)

            devin_db = devin_dir / "sessions.db"
            with sqlite3.connect(devin_db) as db:
                db.executescript(
                    "CREATE TABLE sessions(id TEXT, model TEXT); "
                    "CREATE TABLE message_nodes(row_id INTEGER, chat_message TEXT, created_at REAL, session_id TEXT); "
                    "INSERT INTO sessions VALUES ('s','swe-2');"
                )
                obj = {"role": "assistant", "message_id": "r", "metadata": {"generation_model": "swe-2-high", "provider": "gateway",
                    "pricingTier": "long-context", "service_tier": "priority", "speed": "fast", "inferenceGeo": "us", "cost_usd": .5,
                    "metrics": {"input_tokens": 1, "cache_creation_1h_tokens": 5}}}
                db.execute("INSERT INTO message_nodes VALUES (1, ?, 0, 's')", (json.dumps(obj),))

            env = dict(os.environ, PI_CODING_AGENT_DIR=str(base), CLAUDE_CONFIG_DIR=str(base),
                       XDG_DATA_HOME=str(base / "xdg?#%"))
            swift_out = subprocess.run(
                [str(BINARY), "--dump-parity", str(base / "cache.sqlite")],
                check=True, env=env, text=True, capture_output=True,
            )
            expected = json.loads(swift_out.stdout)

            buckets = (remote.collect_pi(str(base)) + remote.collect_claude(str(projects))
                       + remote.collect_devin(str(devin_db)))
            envelope = io.StringIO()
            with contextlib.redirect_stdout(envelope):
                remote.emit(buckets)
            actual = json.loads(envelope.getvalue())["buckets"]

            fields = ["cli", "model", "day", "provider", "pricingTier", "serviceTier", "speed", "inferenceGeo", "costSource", "reportedCostUSD"]
            counts = ["input", "output", "cacheRead", "cacheWrite", "cacheWrite1h"]

            def normalize(bucket):
                return tuple(bucket.get(k) for k in fields) + (bucket.get("sidechain", bucket.get("isSidechain", False)),) + tuple(
                    bucket.get("tokens", bucket).get(k, 0) for k in counts)

            self.assertEqual(set(map(normalize, actual)), set(map(normalize, expected)))

    def test_remote_metadata(self):
        b = remote.apply_usage_metadata({"model": "claude-opus-5[1m]"},
            {"provider": "", "provider_id": "gateway", "reportedCostUSD": 0, "currency": "USD"})
        self.assertEqual(b["provider"], "gateway")
        self.assertEqual(b["pricingTier"], "long-context")
        self.assertEqual(b["reportedCostUSD"], 0)
        self.assertEqual(b["costSource"], "client-reported-estimate")
        for value, currency in [(float("nan"), "USD"), (float("inf"), "USD"), (-1, "USD"), (1, "EUR")]:
            b = remote.apply_usage_metadata({"model": "m"}, {"costUSD": value, "currency": currency})
            self.assertNotIn("reportedCostUSD", b)


if __name__ == "__main__":
    unittest.main(verbosity=2)
