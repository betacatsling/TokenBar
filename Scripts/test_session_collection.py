"""Regression tests for Antigravity session copies and T3 cache fallback (Python + Swift parity)."""
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "Sources/TokenBarCore/Resources/remote_collect.py"
spec = importlib.util.spec_from_file_location("usage", SCRIPT)
usage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(usage)

_default_cli = ROOT / ".build/release/tokenbar-cli"
if not _default_cli.exists():
    _default_cli = ROOT / "dist/tokenbar-cli"
BINARY = Path(os.environ.get("TOKENBAR_BINARY", _default_cli))


def varint(value):
    data = bytearray()
    while value > 127:
        data.append((value & 127) | 128)
        value >>= 7
    return bytes(data) + bytes([value])


def field(number, value):
    if isinstance(value, int):
        return varint(number << 3) + varint(value)
    return varint((number << 3) | 2) + varint(len(value)) + value


def session_database(path, request, input_tokens, include_step=True, repeated_usage=False):
    path.parent.mkdir(parents=True, exist_ok=True)
    counts = b"".join(field(key, value) for key, value in
                      [(1, 1319), (2, input_tokens), (3, 30), (5, 90),
                       (9, 10), (10, 20)])
    if request:
        counts += field(11, request)
    timestamp = field(1, int(time.time()))
    meta = field(3, 1319) + field(4, counts) + field(9, field(4, timestamp)) + field(19, b"gemini-3.8-flash")
    if repeated_usage:
        meta += field(17, field(2, counts))
    with sqlite3.connect(path) as db:
        db.executescript("PRAGMA user_version=1; CREATE TABLE gen_metadata(idx INTEGER, data BLOB);"
                         "CREATE TABLE steps(idx INTEGER, metadata BLOB);")
        db.execute("INSERT INTO gen_metadata VALUES (0, ?)", (field(1, meta),))
        if include_step:
            db.execute("INSERT INTO steps VALUES (42, ?)", (field(1, timestamp) + field(9, counts),))


class SessionsTest(unittest.TestCase):
    def run_swift_sessions(self, gemini_home, t3_home, cache_path, covered=()):
        env = dict(os.environ, GEMINI_CLI_HOME=str(gemini_home), T3_HOME=str(t3_home))
        cmd = [str(BINARY), "--dump-sessions", "--cache", str(cache_path)]
        if covered:
            cmd += ["--covered", ",".join(covered)]
        res = subprocess.run(cmd, env=env, check=True, text=True, capture_output=True)
        return json.loads(res.stdout)

    def test_container_t3_uses_only_the_readable_mounted_home_once(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            home = root / "container home"
            data = home / ".t3" / "userdata"
            data.mkdir(parents=True)
            empty = root / "other"
            empty.mkdir()
            with sqlite3.connect(data / "statev2.sqlite") as db:
                db.execute("CREATE TABLE orchestration_v2_projection_provider_threads (driver, payload_json)")
                db.execute("INSERT INTO orchestration_v2_projection_provider_threads VALUES (?, ?)",
                           ("codex", json.dumps({"nativeThreadRef": {"nativeId": "matched", "strength": "strong"}})))
            mounts = [
                [{"Destination": "/root", "Source": str(home)}],
                [{"Destination": "/home/dev", "Source": str(home)},
                 {"Destination": "/root", "Source": str(empty)}],
            ]
            self.assertEqual(usage.t3_homes_from_mounts(mounts), [str(home.resolve())])
            self.assertEqual(usage.t3_session_ids([str(data)])["codex"], {"matched"})

    def test_t3_codex_home_paths_are_relative_to_their_host(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp).resolve()
            settings = home / "settings.json"
            settings.write_text("{")
            self.assertEqual(usage.t3_codex_homes(str(home)), [])
            paths = ["~/foo", "/root/bar", "/home/dev/baz", "/outside", "relative", "~/../escape"]
            settings.write_text(json.dumps({"providerInstances": {
                str(i): {"driver": "codex", "config": {"homePath": path}}
                for i, path in enumerate(paths)}}))
            self.assertEqual(usage.t3_codex_homes(str(home), str(home)),
                             [str(home / name) for name in ("foo", "bar", "baz")])
            self.assertEqual(usage.t3_codex_homes(str(home))[0], str(Path.home() / "foo"))

    def test_shared_codex_rollout_with_a_new_filename_is_counted_once(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            a, b = root / "host" / "sessions", root / "container" / "sessions"
            for directory in (a, b):
                directory.mkdir(parents=True)
            tokens = {"input_tokens": 100, "cached_input_tokens": 40, "output_tokens": 10}
            events = [{"type": "session_meta", "payload": {"id": "matched"}},
                      {"type": "turn_context", "payload": {"model": "gpt-5"}},
                      {"type": "event_msg", "payload": {"type": "token_count", "info": {
                          "total_token_usage": tokens, "last_token_usage": tokens}}}]
            data = "".join(json.dumps(dict(event, timestamp="2026-11-23T00:00:00Z")) + "\n"
                           for event in events)
            (a / "rollout-original.jsonl").write_text(data)
            (b / "rollout-copy.jsonl").write_text(data)
            (a / "rollout-second-session.jsonl").write_text(data.replace("matched", "another"))
            covered = set()
            rows = usage.collect_codex([str(a), str(b)], {"matched"}, covered)
            self.assertEqual(covered, {"matched", "another"})
            self.assertEqual(len(rows), 2)
            self.assertEqual(sum(row["input"] + row["output"] + row["cacheRead"] for row in rows), 220)
            self.assertEqual(sum(row.get("viaT3", False) for row in rows), 1)

    def test_generation_step_and_t3_copy_only_count_once_swift_and_python_parity(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            gemini = root / "gemini"
            t3 = root / "t3"
            session_database(gemini / "antigravity" / "conversations" / "native.db", b"one-call", 100)
            session_database(t3 / "userdata" / "providers" / "antigravity" / "account" /
                             "antigravity-acp" / "conversations" / "mirror.db", b"one-call", 100)
            session_database(gemini / "antigravity-cli" / "conversations" / "separate.db",
                             b"separate-call", 100, include_step=False)
            with patch.dict(os.environ, {"T3_HOME": str(t3)}):
                rows, issues = usage.collect_antigravity(str(gemini), {})
            self.assertEqual(issues, [])
            self.assertEqual(len(rows), 2)
            self.assertEqual(sum(r["input"] + r["cacheRead"] + r["output"] for r in rows), 440)
            self.assertEqual(sum(r.get("viaT3", False) for r in rows), 1)
            self.assertEqual({r["model"] for r in rows}, {"gemini-3.8-flash"})

            if BINARY.exists():
                swift = self.run_swift_sessions(gemini, t3, root / "cache.sqlite")
                self.assertEqual(swift["issues"], [])
                self.assertEqual(len(swift["buckets"]), 2)
                self.assertEqual(sum(b["tokens"]["input"] + b["tokens"]["cacheRead"] + b["tokens"]["output"]
                                     for b in swift["buckets"]), 440)
                self.assertEqual(sum(1 for b in swift["buckets"] if b.get("viaT3")), 1)
                self.assertEqual({b["model"] for b in swift["buckets"]}, {"gemini-3.8-flash"})

    def test_remote_cache_reuses_unchanged_db_and_follows_live_wal(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            path = root / "antigravity" / "conversations" / "native.db"
            session_database(path, b"request", 100)
            cache = root / "tokenbar" / "antigravity.json"

            def scan(ids=()):
                return usage.collect_antigravity(str(root), {"antigravity": set(ids)},
                                                 [str(root / "t3")], db_cache_path=str(cache))

            with sqlite3.connect(path) as writer:
                writer.execute("PRAGMA journal_mode=WAL")
                writer.execute("PRAGMA wal_autocheckpoint=0")
                baseline = usage.collect_antigravity(str(root), {}, [str(root / "t3")])
                self.assertEqual(scan(), baseline)
                self.assertEqual(cache.stat().st_mode & 0o777, 0o600)
                with patch.object(usage, "agy_database", side_effect=AssertionError("unexpected parse")):
                    self.assertEqual(scan(), baseline)
                    self.assertTrue(scan(["native"])[0][0]["viaT3"])
                before = path.stat().st_mtime_ns
                writer.executescript("DELETE FROM steps; DELETE FROM gen_metadata;")
                self.assertEqual(path.stat().st_mtime_ns, before)
                self.assertEqual(scan(), ([], []))
            path.unlink()
            self.assertEqual(scan(), ([], []))
            self.assertEqual(json.loads(cache.read_text())["dbs"], {})

    def test_remote_cache_recovery_and_default_location(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            path = root / "antigravity" / "conversations" / "native.db"
            session_database(path, b"req", 100)
            env = dict(os.environ, GEMINI_CLI_HOME=temp, T3_HOME=str(root / "t3"), XDG_CACHE_HOME=temp)
            cache = root / "tokenbar" / "antigravity.json"

            def scan(*args):
                return json.loads(subprocess.check_output(
                    [sys.executable, str(SCRIPT), "--sessions-only", *args], input=b"[]", env=env))

            expected = scan()
            self.assertFalse(cache.exists())
            self.assertEqual(scan("--db-cache"), expected)
            cache.write_text("{")
            self.assertEqual(scan("--db-cache"), expected)
            self.assertEqual(len(json.loads(cache.read_text())["dbs"]), 1)
            self.assertEqual(scan("--db-cache", str(cache / "not-a-directory")), expected)

    def test_legacy_acp_prefers_timed_steps_over_unidentified_generation_copies(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            path = root / "antigravity-cli" / "conversations" / "legacy.db"
            session_database(path, None, 100, repeated_usage=True)
            with patch.dict(os.environ, {"T3_HOME": str(root / "t3")}):
                rows, issues = usage.collect_antigravity(str(root), {})
            self.assertEqual(issues, [])
            self.assertEqual(len(rows), 1)
            self.assertEqual((rows[0]["input"], rows[0]["cacheRead"], rows[0]["output"]), (100, 90, 30))

            if BINARY.exists():
                swift = self.run_swift_sessions(root, root / "t3", root / "cache.sqlite")
                self.assertEqual(swift["issues"], [])
                self.assertEqual(len(swift["buckets"]), 1)
                t = swift["buckets"][0]["tokens"]
                self.assertEqual((t["input"], t["cacheRead"], t["output"]), (100, 90, 30))

    def test_sparse_t3_cache_matches_native_with_conflicting_request_metadata(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            data = root / "userdata"
            data.mkdir()
            with sqlite3.connect(data / "statev2.sqlite") as db:
                db.execute("CREATE TABLE orchestration_v2_projection_provider_threads(driver, payload_json)")
                for name in ["a", "b"]:
                    ref = {"nativeThreadRef": {"nativeId": name, "strength": "strong"}}
                    db.execute("INSERT INTO orchestration_v2_projection_provider_threads VALUES ('codex', ?)",
                               (json.dumps(ref),))
            day = 1763856000000
            def row(session, tokens):
                return [day, session, session, tokens, 5, 0, 3, 1, "same-request", None, 0, None]
            rows = {"b": {"p": "codex", "r": [row(1, 14)]},
                    "a": {"p": "codex", "r": [row(0, 10), row(0, 130.5)]},
                    "bad": None}
            (data / "usage-scan-cache-v18.json").write_text(json.dumps(
                {"version": 18, "sessions": ["a", "b", None], "models": ["first", "second", None], "files": rows}))
            swift = self.run_swift_sessions(root / "gemini", root, root / "cache.sqlite")
            raw = subprocess.check_output([sys.executable, str(SCRIPT), "--sessions-only"], input=b"[]",
                                          env=dict(os.environ, T3_HOME=temp, GEMINI_CLI_HOME=str(root / "gemini")))
            pyrows = json.loads(raw)["buckets"]
            self.assertEqual(len(pyrows), 1)
            self.assertEqual(len(swift["buckets"]), 1)
            native, remote = swift["buckets"][0], pyrows[0]
            self.assertEqual(native["tokens"]["input"], 14)
            self.assertEqual(native["model"], "first")
            self.assertEqual(native["tokens"], {key: remote.get(key, 0) for key in native["tokens"]})
            for key in ["day", "hour", "model", "cli", "viaT3"]:
                self.assertEqual(native[key], remote[key])

    def test_codex_cache_only_fills_uncovered_sessions_and_requests(self):
        rows = [[int(time.time() * 1000), 0, session, 5, 7, 0, 3, 2, key, None, 0, None]
                for session, key in [(0, "already-counted"), (1, "already-counted"), (1, "missing-call")]]
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp) / "userdata"
            folder.mkdir()
            (folder / "usage-scan-cache-v17.json").write_text(json.dumps({
                "version": 17, "models": ["gpt-5"], "sessions": ["native", "missing"],
                "files": {"first": {"p": "codex", "r": rows},
                          "copy": {"p": "codex", "r": rows[1:]}}
            }))
            with patch.dict(os.environ, {"T3_HOME": temp}):
                result = usage.collect_t3_codex_cache({"codex": {"native", "missing"}}, {"native"})
        self.assertEqual(len(result), 1)
        self.assertTrue(result[0]["viaT3"])
        self.assertEqual((result[0]["input"], result[0]["cacheRead"], result[0]["output"]), (5, 7, 3))


if __name__ == "__main__":
    unittest.main()
