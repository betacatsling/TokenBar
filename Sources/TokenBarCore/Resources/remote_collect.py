#!/usr/bin/env python3
"""
Remote token aggregation for TokenBar (GENERATED — DO NOT EDIT DIRECTLY).

Edit modules under `Scripts/remote_collector/` and run:
    python3 Scripts/bundle_remote.py

Piped to `python3 -` on the remote host over SSH. Emits a small JSON envelope of
pre-aggregated buckets so raw transcripts never cross the network.
Targets Python 3.8+ (stdlib only).
"""

from collections import defaultdict
from contextlib import closing
from datetime import datetime, timezone
import glob
import hashlib
import itertools
import json
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from urllib.parse import quote
import uuid

# ---------------------------------------------------------------------------
# Module: remote_collector/common.py
# ---------------------------------------------------------------------------

HOME = os.path.expanduser("~")

# Trims a sub-second field to 6 digits: Python 3.8's fromisoformat takes exactly
# 3 or 6, and some clients write 9.
_SUBSECOND_RE = re.compile(r"(\.\d{6})\d+")


def local_day_hour(iso_str):
    """ISO-8601 timestamp -> (local yyyy-MM-dd, local hour 0..23), or (None, None).

    Trim nanosecond timestamps for Python 3.8 compatibility.
    """
    if not isinstance(iso_str, str) or not iso_str:
        return None, None
    try:
        s = iso_str.replace("Z", "+00:00")
        s = _SUBSECOND_RE.sub(r"\1", s)
        dt = datetime.fromisoformat(s)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        local_dt = dt.astimezone()
        return local_dt.strftime("%Y-%m-%d"), local_dt.hour
    except (ValueError, AttributeError):
        return None, None


def local_day(iso_str):
    """ISO-8601 timestamp -> local yyyy-MM-dd, or None."""
    return local_day_hour(iso_str)[0]


def day_hour_from_unix(seconds):
    try:
        dt = datetime.fromtimestamp(float(seconds))
        return dt.strftime("%Y-%m-%d"), dt.hour
    except (ValueError, OSError, TypeError, OverflowError):
        now = datetime.now()
        return now.strftime("%Y-%m-%d"), now.hour


def day_from_unix(seconds):
    return day_hour_from_unix(seconds)[0]


def now_day_hour():
    now = datetime.now()
    return now.strftime("%Y-%m-%d"), now.hour


def today():
    return datetime.now().strftime("%Y-%m-%d")


def as_int(value):
    try:
        return int(value or 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def str_field(d, *keys):
    """First value among `keys` that is a string — Swift's `as? String` chain.

    An empty string counts as present (matching `as? String ??`), so callers
    that require non-empty must check the result themselves.
    """
    for key in keys:
        value = d.get(key)
        if isinstance(value, str):
            return value
    return None


def read_lines(path, start=0):
    """Yield decoded lines, tolerating malformed UTF-8."""
    try:
        with open(path, "rb") as handle:
            if start:
                handle.seek(start)
                handle.readline()  # discard the partial line
            for raw in handle:
                yield raw.decode("utf-8", "replace")
    except (OSError, IOError):
        return


def walk_jsonl(root):
    if not os.path.isdir(root):
        return []
    return glob.glob(os.path.join(glob.escape(root), "**", "*.jsonl"), recursive=True)


def _has_nonempty_wal(path):
    """True only when `<path>-wal` exists and contains uncommitted WAL frames."""
    try:
        return os.path.getsize(path + "-wal") > 0
    except OSError:
        return False


def _sqlite_read(path, reader, timeout=0.2):
    """Run `reader(conn)` read-only without dirtying `-shm` when no live WAL exists.

    Opening a WAL-mode SQLite DB with plain `?mode=ro` still maps/initializes the
    `-shm` file (`walIndexReadHdr`), dirtying file-backed memory on every scan.
    When `-wal` is absent or 0 bytes, `?mode=ro&immutable=1` reads directly with
    zero disk writes; if a non-empty WAL appears during the read, we retry via
    standard `?mode=ro`.
    """
    abs_path = os.path.abspath(path)
    base_uri = "file:" + quote(abs_path, safe="/") + "?mode=ro"

    def open_conn(immutable):
        uri = base_uri + ("&immutable=1" if immutable else "")
        return sqlite3.connect(uri, uri=True, timeout=timeout)

    def stamp():
        try:
            st = os.stat(abs_path)
            return st.st_ino, st.st_size, st.st_mtime_ns
        except OSError:
            return None

    before = stamp()

    def unchanged():
        return (before is not None and before == stamp() and not _has_nonempty_wal(abs_path)
                and not os.path.exists(abs_path + "-journal"))

    if unchanged():
        try:
            with closing(open_conn(immutable=True)) as conn:
                result = reader(conn)
            if unchanged():
                return result
        except sqlite3.Error:
            pass
    with closing(open_conn(immutable=False)) as conn:
        return reader(conn)


def apply_usage_metadata(bucket, *sources):
    """Mirror UsageEventRecord.applyMetadata using only transcript metadata.

    All reported amounts here are informational client estimates in USD.
    """
    sources = [source for source in sources if isinstance(source, dict)]

    def string(*keys):
        for source in sources:
            for key in keys:
                value = source.get(key)
                if isinstance(value, str) and value:
                    return value
        return None

    fields = {
        "provider": string("provider", "providerId", "provider_id"),
        "pricingTier": string("pricingTier", "pricing_tier"),
        "serviceTier": string("serviceTier", "service_tier"),
        "speed": string("speed"),
        "inferenceGeo": string("inferenceGeo", "inference_geo"),
        "costSource": string("costSource", "cost_source"),
    }
    if fields["pricingTier"] is None and "[1m]" in bucket["model"].lower():
        fields["pricingTier"] = "long-context"
    bucket.update({key: value for key, value in fields.items() if value is not None})
    currency = string("currency", "costCurrency", "cost_currency")
    if currency is not None and currency.upper() != "USD":
        return bucket
    for source in sources:
        value = source.get("reportedCostUSD", source.get("costUSD", source.get("cost_usd")))
        if isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value < float("inf"):
            bucket["reportedCostUSD"] = float(value)
            bucket["costSource"] = "client-reported-estimate"
            break
    return bucket


def additional_bucket(cli, model, day, counts, provider=None, cost=None, hour=None):
    bucket = dict(zip(("input", "output", "cacheRead", "cacheWrite", "cacheWrite1h"), counts))
    bucket.update(cli=cli, model=model, day=day, sidechain=False,
                  provider=provider, reportedCostUSD=cost,
                  costSource="reported" if cost is not None else None,
                  pricingTier=None, serviceTier=None, speed=None, inferenceGeo=None)
    if hour is not None:
        bucket["hour"] = hour
    return bucket


def additional_dedup(events):
    """Message IDs survive file copies and OpenCode's JSON -> SQLite migration."""
    best = {}
    for identity, bucket in events:
        if identity not in best:
            best[identity] = bucket
            continue
        previous = best[identity]
        for field in ("input", "output", "cacheRead", "cacheWrite", "cacheWrite1h"):
            previous[field] = max(previous.get(field, 0), bucket.get(field, 0))
        if bucket.get("reportedCostUSD") is not None:
            previous["reportedCostUSD"] = max(previous.get("reportedCostUSD") or 0, bucket["reportedCostUSD"])
            previous["costSource"] = bucket["costSource"]
    return list(best.values())


def emit(buckets, diagnostics=None):
    """Merge and write the envelope."""
    merged = {}
    for b in buckets:
        key = (b["cli"], b["model"], b["day"], b.get("hour"), b["sidechain"]) + tuple(
            b.get(field) for field in (
                "provider", "costSource", "pricingTier", "serviceTier", "speed", "inferenceGeo", "viaT3"))
        if key not in merged:
            merged[key] = b
        else:
            for field in ("input", "output", "cacheRead", "cacheWrite", "cacheWrite1h"):
                merged[key][field] = merged[key].get(field, 0) + b.get(field, 0)
            if b.get("reportedCostUSD") is not None:
                merged[key]["reportedCostUSD"] = (merged[key].get("reportedCostUSD") or 0) + b["reportedCostUSD"]
    rows = list(merged.values())
    json.dump(
        {
            "version": 5,
            "host": os.uname()[1],
            "buckets": rows,
            "diagnostics": list(diagnostics or ()),
        },
        sys.stdout,
    )

# ---------------------------------------------------------------------------
# Module: remote_collector/claude.py
# ---------------------------------------------------------------------------

def is_workflow_journal(path):
    """`.../<session>/subagents/**/journal.jsonl` — orchestration metadata,
    not a message transcript."""
    if os.path.basename(path) != "journal.jsonl":
        return False
    component = os.path.dirname(path)
    while len(component) > 1:
        if os.path.basename(component) == "subagents":
            return True
        parent = os.path.dirname(component)
        if parent == component:
            break
        component = parent
    return False


def collect_claude(root):
    """Claude Code transcripts, deduped per record across files.

    The transcript contains progressive streaming snapshots of the same
    assistant message, merged by per-field max under a composite key. The dedup
    map is global, not per file: `--resume` and `--fork-session` write a new
    transcript containing the parent's rows verbatim, and the copies carry
    identical composite keys, so the same merge collapses them rather than
    billing the replayed history again.
    """
    best = {}
    anon = itertools.count()
    for path in sorted(p for p in walk_jsonl(root) if not is_workflow_journal(p)):
        for line in read_lines(path):
            if '"usage"' not in line:
                continue
            try:
                obj = json.loads(line)
            except (ValueError, TypeError):
                continue
            if not isinstance(obj, dict):
                continue
            if obj.get("type") != "assistant":
                continue
            message = obj.get("message") or {}
            usage = message.get("usage") if isinstance(message, dict) else None
            if not isinstance(usage, dict):
                continue

            creation = usage.get("cache_creation")
            if not isinstance(creation, dict):
                creation = {}
            write1h = as_int(creation.get("ephemeral_1h_input_tokens",
                                          usage.get("cache_creation_1h_input_tokens")))
            counts = (
                as_int(usage.get("input_tokens")),
                as_int(usage.get("output_tokens")),
                as_int(usage.get("cache_read_input_tokens")),
                (as_int(creation.get("ephemeral_5m_input_tokens"))
                 if "ephemeral_5m_input_tokens" in creation
                 else max(0, as_int(usage.get("cache_creation_input_tokens")) - write1h)),
                write1h,
            )
            if sum(counts) <= 0:
                continue

            model = str_field(message, "model")
            if model is None:
                model = "unknown"
            if model == "<synthetic>":
                continue

            day, hour = local_day_hour(obj.get("timestamp"))
            if day is None:
                day, hour = now_day_hour()
            sidechain = bool(obj.get("isSidechain"))
            slot = (model, day, hour, sidechain)

            mid = message.get("id")
            if isinstance(mid, str):
                rid = obj.get("requestId")
                key = ("%s:%s" % (mid, rid)
                       if isinstance(rid, str) and rid
                       else "message:%s" % mid)
            else:
                uuid_val = obj.get("uuid")
                key = "uuid:%s" % (uuid_val if isinstance(uuid_val, str)
                                   else "anon-%d" % next(anon))

            metadata = apply_usage_metadata({"model": model}, usage, message, obj)
            metadata.pop("model")
            entry = best.get(key)
            if entry is None:
                best[key] = [slot, counts, metadata]
            else:
                entry[1] = tuple(max(a, b) for a, b in zip(entry[1], counts))
                reported = metadata.pop("reportedCostUSD", None)
                entry[2].update(metadata)
                if reported is not None:
                    entry[2]["reportedCostUSD"] = max(entry[2].get("reportedCostUSD", 0), reported)

    out = []
    for slot, counts, metadata in best.values():
        model, day, hour, sidechain = slot
        out.append(
            {
                "cli": "claude-code",
                "model": model,
                "day": day,
                "hour": hour,
                "input": counts[0],
                "output": counts[1],
                "cacheRead": counts[2],
                "cacheWrite": counts[3],
                "cacheWrite1h": counts[4],
                "sidechain": sidechain,
                **metadata,
            }
        )
    return out

# ---------------------------------------------------------------------------
# Module: remote_collector/codex.py
# ---------------------------------------------------------------------------

# The four cumulative counters Codex reports per `token_count` event, as a
# (input, cached, output, reasoning) tuple. `cached` is a subset of `input` and
# `reasoning` a subset of `output`, so the session-cumulative scalar is
# `input + output` — never the field sum.

ZERO_VEC = (0, 0, 0, 0)


def usage_vec(raw):
    """Decode a usage object into the 4-component cumulative vector."""
    if not isinstance(raw, dict):
        return None
    if "input_tokens" in raw or "output_tokens" in raw:
        return (
            as_int(raw.get("input_tokens")),
            max(as_int(raw.get("cached_input_tokens")),
                as_int(raw.get("cache_read_input_tokens"))),
            as_int(raw.get("output_tokens")),
            as_int(raw.get("reasoning_output_tokens")),
        )
    if "total_tokens" in raw:
        return (as_int(raw.get("total_tokens")), 0, 0, 0)
    return None


def vec_total(v):
    """Cumulative scalar: input + output. The subsets must not be added again."""
    return v[0] + v[2]


def vec_add(a, b):
    return (a[0] + b[0], a[1] + b[1], a[2] + b[2], a[3] + b[3])


def vec_sub(a, b):
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2], a[3] - b[3])


def vec_max(a, b):
    return (max(a[0], b[0]), max(a[1], b[1]), max(a[2], b[2]), max(a[3], b[3]))


def vec_clamped(v):
    i = max(0, v[0])
    o = max(0, v[2])
    return (i, min(max(0, v[1]), i), o, min(max(0, v[3]), o))


def vec_advanced(total, prior, usage):
    return (total is not None and prior is not None and prior != ZERO_VEC
            and prior == vec_clamped(prior) and total == vec_clamped(total)
            and vec_sub(total, prior) == usage)


def vec_bounded(v, cap):
    v = vec_clamped(v)
    cap = max(0, cap)
    if vec_total(v) <= cap:
        return v
    i, c, o, r = v
    excess = vec_total(v) - cap
    cut = min(excess, i)
    i -= cut
    c = min(c, i)
    excess -= cut
    if excess > 0:
        cut = min(excess, o)
        o -= cut
        r = min(r, o)
    return (i, c, o, r)


def codex_advance(state, total, last):
    """Fold one `token_count` snapshot into `state`."""
    if vec_total(total) <= 0:
        return None
    state["max_total"] = vec_max(state["max_total"], total)

    if last is None or vec_total(last) <= 0:
        state["peak"] = vec_max(state["peak"], total)
        state["peak_total"] = max(state["peak_total"], vec_total(total))
        state["prev_total"] = vec_total(total)
        return None

    prev = state["prev_total"]
    if prev is not None and vec_total(total) < prev:
        if vec_total(last) == vec_total(total):
            state["peak"] = ZERO_VEC
            state["peak_total"] = 0
        else:
            return None
    state["prev_total"] = vec_total(total)

    if vec_total(total) > state["peak_total"]:
        advance = vec_total(total) - state["peak_total"]
        if vec_total(last) <= advance:
            delta = last
        else:
            delta = vec_bounded(vec_clamped(vec_sub(total, state["peak"])), advance)
        delta = vec_bounded(vec_clamped(delta), advance)
        state["peak_total"] = vec_total(total)
        state["peak"] = vec_max(state["peak"], total)
        return delta if vec_total(delta) > 0 else None

    state["peak"] = vec_max(state["peak"], total)
    return None


def session_meta(payload):
    """Identity from a `session_meta` payload."""
    source = payload.get("source")
    subagent = source.get("subagent") if isinstance(source, dict) else None
    if not isinstance(subagent, dict):
        subagent = None
    spawn = subagent.get("thread_spawn") if subagent else None
    parent = spawn.get("parent_thread_id") if isinstance(spawn, dict) else None

    own = str_field(payload, "id", "session_id") or ""
    forked = payload.get("forked_from_id")
    if not isinstance(forked, str):
        forked = parent if isinstance(parent, str) else None
    thread_source = payload.get("thread_source")
    return {
        "own_id": own,
        "forked_from": forked,
        "is_subagent": (subagent is not None
                        or thread_source == "subagent"
                        or thread_source == "guardian_review"),
    }


def probe_meta(path):
    """Just enough of the head to find the file's own `session_meta`."""
    read = 0
    for line in read_lines(path):
        read += len(line.encode("utf-8", "replace")) + 1
        if '"session_meta"' in line:
            try:
                obj = json.loads(line)
            except ValueError:
                obj = None
            if isinstance(obj, dict) and obj.get("type") == "session_meta":
                payload = obj.get("payload")
                if isinstance(payload, dict):
                    return session_meta(payload)
        if read >= 256 * 1024:
            break
    return None


def rollout_files(roots):
    """`rollout-*.jsonl` under both roots, deduplicated by basename and sorted."""
    best = {}  # name -> (mtime, size, is_archived, path)
    for root in roots:
        for path in walk_jsonl(root):
            name = os.path.basename(path)
            if not name.startswith("rollout-"):
                continue
            try:
                st = os.stat(path)
                mtime, size = st.st_mtime, st.st_size
            except OSError:
                mtime, size = 0.0, 0
            is_archived = os.path.basename(root) == "archived_sessions"
            existing = best.get(name)
            if existing is not None:
                better = (mtime > existing[0]
                          or (mtime == existing[0]
                              and (size > existing[1]
                                   or (size == existing[1] and not is_archived))))
                if not better:
                    continue
            best[name] = (mtime, size, is_archived, path)
    return [best[name][3] for name in sorted(best)]


def codex_legacy_identity(obj, total, last):
    timestamp = obj.get("timestamp")
    if not isinstance(timestamp, str) or not timestamp:
        return None
    payload = obj.get("payload", {})
    info = payload.get("info", {})
    response = str_field(payload, "response_id") or str_field(info, "response_id") or ""
    return (timestamp, total, last, response)


def codex_event_time(obj):
    try:
        return datetime.fromisoformat(obj["timestamp"].replace("Z", "+00:00")).timestamp()
    except (KeyError, ValueError, TypeError, AttributeError):
        return None


def collect_codex(roots, t3_ids=(), native_ids=None):
    """Codex rollouts, as a lineage over cumulative `total_token_usage` snapshots."""
    out = []
    paths = rollout_files(roots)
    rollout_meta = {path: probe_meta(path) for path in paths}
    # A copied rollout can have a different filename but the same native ID.
    best = {}
    for path, meta in rollout_meta.items():
        key = meta["own_id"].lower() if meta and meta["own_id"] else path
        try:
            attrs = os.stat(path)
            quality = (attrs.st_mtime_ns, attrs.st_size, path)
        except OSError:
            continue
        if key not in best or quality > best[key][0]:
            best[key] = (quality, path)
    paths = sorted(path for _, path in best.values())
    parent_ids = {rollout_meta[path]["forked_from"] for path in paths
                  if rollout_meta[path] and not rollout_meta[path]["is_subagent"] and rollout_meta[path]["forked_from"]}
    histories = {}
    for path in paths:
        meta = rollout_meta[path]
        if not meta or meta["own_id"] not in parent_ids:
            continue
        identities = histories.setdefault(meta["own_id"], set())
        for line in read_lines(path):
            if '"token_count"' not in line and '"token_usage_record"' not in line:
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if not isinstance(obj, dict):
                continue
            payload = obj.get("payload")
            if not isinstance(payload, dict):
                continue
            if obj.get("type") == "token_usage_record":
                response = payload.get("response_id")
                if isinstance(response, str) and response:
                    identities.add(("response", response))
            elif payload.get("type") == "token_count":
                info = payload.get("info")
                if isinstance(info, dict):
                    response = str_field(payload, "response_id") or str_field(info, "response_id")
                    if response:
                        identities.add(("response", response))
                    total = usage_vec(info.get("total_token_usage"))
                    identity = codex_legacy_identity(obj, total, usage_vec(info.get("last_token_usage")))
                    if identity is not None:
                        identities.add(identity)

    for path in paths:
        meta = rollout_meta[path]
        session = meta["own_id"].lower() if meta and meta["own_id"] else ""
        start = len(out)
        replay = set()
        if meta is not None and not meta["is_subagent"] and meta["forked_from"]:
            replay = histories.get(meta["forked_from"], set())

        state = {
            "model": "",
            "saw_meta": False,
            "session_id": "",
            "is_subagent": False,
            "peak": ZERO_VEC,
            "peak_total": 0,
            "prev_total": None,
            "max_total": ZERO_VEC,
            "modern_response_ids": set(),
            "legacy_response_ids": set(),
            "modern_thread_total": None,
            "pending_modern_advance": False,
            "pending_modern_usage": None,
            "pending_modern_timestamp": None,
            "pending_modern_response_id": None,
            "legacy_identities": set(),
            "provider": None, "pricingTier": None, "serviceTier": None,
            "speed": None, "inferenceGeo": None,
        }

        acc = {}
        for line in read_lines(path):
            if ('"token_count"' not in line
                    and '"token_usage_record"' not in line
                    and '"turn_context"' not in line
                    and '"session_meta"' not in line):
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if not isinstance(obj, dict):
                continue
            payload = obj.get("payload")
            if not isinstance(payload, dict):
                continue

            kind = obj.get("type")
            if kind == "session_meta":
                if state["saw_meta"]:
                    continue
                state["saw_meta"] = True
                sm = session_meta(payload)
                state["session_id"] = sm["own_id"]
                state["is_subagent"] = sm["is_subagent"]
                for target, keys in (("provider", ("model_provider", "provider")),
                                     ("pricingTier", ("pricing_tier", "pricingTier")),
                                     ("serviceTier", ("service_tier", "serviceTier")),
                                     ("speed", ("speed",)),
                                     ("inferenceGeo", ("inference_geo", "inferenceGeo"))):
                    state[target] = str_field(payload, *keys) or state[target]
                continue

            if kind == "turn_context":
                state["pending_modern_usage"] = None
                state["pending_modern_timestamp"] = None
                state["pending_modern_response_id"] = None
                m = payload.get("model")
                if isinstance(m, str) and m:
                    state["model"] = m
                state["serviceTier"] = None
                state["speed"] = None
                for target, keys in (("provider", ("model_provider", "provider")),
                                     ("pricingTier", ("pricing_tier", "pricingTier")),
                                     ("serviceTier", ("service_tier", "serviceTier")),
                                     ("speed", ("speed",)),
                                     ("inferenceGeo", ("inference_geo", "inferenceGeo"))):
                    state[target] = str_field(payload, *keys) or state[target]
                continue

            if kind == "token_usage_record":
                thread = payload.get("thread_id")
                info = payload
                usage = usage_vec(payload.get("usage"))
                response_id = payload.get("response_id")
                if (usage is None or vec_total(usage) <= 0
                        or not isinstance(response_id, str) or not response_id):
                    continue
                if response_id in state["modern_response_ids"]:
                    continue
                state["modern_response_ids"].add(response_id)
                thread_total = usage_vec(payload.get("thread_token_usage"))
                state["pending_modern_advance"] = vec_advanced(thread_total, state["modern_thread_total"], usage)
                state["modern_thread_total"] = thread_total
                state["pending_modern_usage"] = usage
                state["pending_modern_timestamp"] = codex_event_time(obj)
                state["pending_modern_response_id"] = response_id
                if response_id in state["legacy_response_ids"]:
                    continue
                if (("response", response_id) in replay
                        or (isinstance(thread, str) and state["session_id"]
                            and thread != state["session_id"])):
                    continue
                delta = vec_clamped(usage)
            else:
                if payload.get("type") != "token_count":
                    continue
                info = payload.get("info")
                if not isinstance(info, dict):
                    continue
                reported_total = usage_vec(info.get("total_token_usage"))
                total = reported_total
                last = usage_vec(info.get("last_token_usage"))
                if total is None:
                    if last is None or vec_total(last) <= 0:
                        continue
                    total = vec_add(state["peak"], last)
                response = payload.get("response_id", info.get("response_id"))
                if isinstance(response, str) and response:
                    if response in state["legacy_response_ids"]:
                        continue
                    state["legacy_response_ids"].add(response)
                identity = codex_legacy_identity(obj, reported_total, last)
                if identity is not None:
                    if identity in state["legacy_identities"]:
                        continue
                    state["legacy_identities"].add(identity)
                prior_peak = state["peak"]
                delta = codex_advance(state, total, last)
                if isinstance(response, str) and response in state["modern_response_ids"]:
                    continue
                if isinstance(response, str) and ("response", response) in replay:
                    continue
                now, then = codex_event_time(obj), state["pending_modern_timestamp"]
                # A delayed mirror can have a different cumulative offset. Require
                # matching advances in both streams, never override a distinct ID.
                paired = state["pending_modern_advance"] and vec_advanced(reported_total, prior_peak, last)
                correlated = (response == state["pending_modern_response_id"] if response is not None
                              else paired or (now is not None and then is not None and 0 <= now - then <= 2))
                if (state["pending_modern_usage"] is not None
                        and last == state["pending_modern_usage"] and correlated):
                    state["pending_modern_usage"] = None
                    continue
                if last is not None and vec_total(last) > 0:
                    state["pending_modern_usage"] = None
                if identity is not None and identity in replay:
                    continue
            if delta is None:
                continue

            counts = (delta[0] - delta[1], delta[2], delta[1], 0)
            if sum(counts) <= 0:
                continue

            model = str_field(payload, "model")
            if model is None:
                model = str_field(info, "model", "model_name")
            if model is None:
                model = state["model"] or "unknown"

            day, hour = local_day_hour(obj.get("timestamp"))
            if day is None:
                day, hour = now_day_hour()
            metadata = []
            for target, keys in (("provider", ("model_provider", "provider")),
                                 ("pricingTier", ("pricing_tier", "pricingTier")),
                                 ("serviceTier", ("service_tier", "serviceTier")),
                                 ("speed", ("speed",)),
                                 ("inferenceGeo", ("inference_geo", "inferenceGeo"))):
                nested = payload.get("usage") if target == "serviceTier" else None
                metadata.append(str_field(payload, *keys) or str_field(info, *keys)
                                or (str_field(nested, *keys) if isinstance(nested, dict) else None)
                                or state[target])
            key = (model, day, hour, *metadata)
            if key in acc:
                acc[key] = tuple(a + b for a, b in zip(acc[key], counts))
            else:
                acc[key] = counts

        for (model, day, hour, provider, pricing_tier, service_tier, speed, inference_geo), counts in acc.items():
            out.append(
                {
                    "cli": "codex",
                    "model": model,
                    "day": day,
                    "hour": hour,
                    "input": counts[0],
                    "output": counts[1],
                    "cacheRead": counts[2],
                    "cacheWrite": counts[3],
                    "sidechain": False,
                    "provider": provider, "pricingTier": pricing_tier,
                    "serviceTier": service_tier, "speed": speed, "inferenceGeo": inference_geo,
                }
            )

        if native_ids is not None and session and len(out) > start:
            native_ids.add(session)
        if session in t3_ids:
            for bucket in out[start:]:
                bucket["viaT3"] = True
    return out


def missing_codex_rollouts(codex_home):
    """Count indexed logs no longer present, without modifying the state DB."""
    path = os.path.join(codex_home, "state_5.sqlite")
    if not os.path.isfile(path):
        return 0

    def read_paths(conn):
        return [row[0] for row in conn.execute("SELECT rollout_path FROM threads")
                if isinstance(row[0], str) and row[0]]

    try:
        paths = _sqlite_read(path, read_paths, timeout=0.5)
        return sum(1 for p in paths if not os.path.isfile(p))
    except sqlite3.Error:
        return 0

# ---------------------------------------------------------------------------
# Module: remote_collector/pi.py
# ---------------------------------------------------------------------------

def collect_pi(root):
    """pi transcripts, deduped per record across files."""
    seen = set()
    out = []
    for path in sorted(walk_jsonl(os.path.join(root, "sessions"))):
        session_model = None
        session_provider = None
        for line in read_lines(path):
            if '"usage"' in line:
                try:
                    obj = json.loads(line)
                except (ValueError, TypeError):
                    continue
                if not isinstance(obj, dict):
                    continue
                message = obj.get("message") or {}
                usage = message.get("usage") if isinstance(message, dict) else None
                if not isinstance(usage, dict):
                    continue
                counts = (
                    as_int(usage.get("input")),
                    as_int(usage.get("output")),
                    as_int(usage.get("cacheRead")),
                    as_int(usage.get("cacheWrite")),
                    as_int(usage.get("cacheWrite1h")),
                )
                if sum(counts) <= 0:
                    continue
                model = str_field(message, "responseModel", "modelId", "model")
                if model is None:
                    model = session_model or "unknown"
                day, hour = local_day_hour(obj.get("timestamp"))
                if day is None:
                    day, hour = now_day_hour()
                ts_str = obj.get("timestamp")
                if not isinstance(ts_str, str):
                    ts_str = ""

                sig = "/".join(str(c) for c in counts)
                response_id = message.get("responseId")
                entry_id = obj.get("id")
                if isinstance(response_id, str) and response_id:
                    rid = "r:%s" % response_id
                elif isinstance(entry_id, str) and entry_id:
                    rid = "e:%s:%s" % (entry_id, sig)
                else:
                    rid = "s:%s:%s:%s" % (model, ts_str, sig)
                if rid in seen:
                    continue
                seen.add(rid)

                bucket = dict(zip(("input", "output", "cacheRead", "cacheWrite", "cacheWrite1h"), counts))
                bucket.update(cli="pi", model=model, day=day, hour=hour, sidechain=False)
                apply_usage_metadata(bucket, message, usage, obj)
                if bucket.get("provider") is None and session_provider is not None:
                    bucket["provider"] = session_provider
                cost = usage.get("cost")
                if isinstance(cost, dict):
                    total = cost.get("total")
                    currencies = [source.get("currency") for source in (cost, usage, message, obj)]
                    if (isinstance(total, (int, float)) and not isinstance(total, bool)
                            and 0 < total < float("inf")
                            and all(value.upper() == "USD" for value in currencies if isinstance(value, str))):
                        bucket["reportedCostUSD"] = float(total)
                        bucket["costSource"] = "client-reported-estimate"
                out.append(bucket)
            elif '"model_change"' in line:
                try:
                    obj = json.loads(line)
                except (ValueError, TypeError):
                    continue
                if not isinstance(obj, dict):
                    continue
                m = obj.get("modelId")
                if isinstance(m, str) and m:
                    session_model = m
                    session_provider = obj.get("provider") if isinstance(obj.get("provider"), str) else None
    return out

# ---------------------------------------------------------------------------
# Module: remote_collector/devin.py
# ---------------------------------------------------------------------------

def collect_devin(db_path):
    """Devin CLI usage from its SQLite store, opened read-only."""
    if not os.path.exists(db_path):
        return []

    def read_rows(conn):
        out = []
        cursor = conn.execute(
            "SELECT s.model, m.chat_message, m.created_at, m.session_id "
            "FROM message_nodes m JOIN sessions s ON s.id = m.session_id "
            "ORDER BY m.row_id"
        )
        seen = set()
        for session_model, chat_message, created_at, session_id in cursor:
            if not chat_message:
                continue
            try:
                obj = json.loads(chat_message)
            except (ValueError, TypeError):
                continue
            if not isinstance(obj, dict):
                continue
            role = obj.get("role")
            if isinstance(role, str) and role != "assistant":
                continue
            metadata = obj.get("metadata")
            if not isinstance(metadata, dict):
                continue

            metrics = metadata.get("metrics")
            if isinstance(metrics, dict):
                counts = (
                    as_int(metrics.get("input_tokens")),
                    as_int(metrics.get("output_tokens")),
                    as_int(metrics.get("cache_read_tokens")),
                    as_int(metrics.get("cache_creation_tokens")),
                    as_int(metrics.get("cache_creation_1h_tokens")),
                )
            else:
                counts = (0, 0, 0, 0, 0)
            num_tokens = as_int(metadata.get("num_tokens"))
            if sum(counts) <= 0 and num_tokens > 0:
                counts = (0, num_tokens, 0, 0, 0)
            if sum(counts) <= 0:
                continue

            request_id = metadata.get("request_id")
            message_id = obj.get("message_id")
            dedup = None
            if isinstance(request_id, str) and request_id:
                dedup = request_id
            elif isinstance(message_id, str) and message_id:
                dedup = message_id
            if dedup is not None:
                key = (session_id or "", dedup)
                if key in seen:
                    continue
                seen.add(key)

            served = metadata.get("generation_model")
            if not (isinstance(served, str) and served):
                served = (session_model
                          if session_model and session_model != "adaptive"
                          else "unknown")
            if served.lower().startswith("swe-2-"):
                served = "swe-2"
            day, hour = local_day_hour(metadata.get("created_at"))
            if day is None:
                day, hour = day_hour_from_unix(created_at)
            bucket = dict(zip(("input", "output", "cacheRead", "cacheWrite", "cacheWrite1h"), counts))
            bucket.update(cli="devin", model=served, day=day, hour=hour, sidechain=False)
            apply_usage_metadata(bucket, metrics, metadata)
            out.append(bucket)
        return out

    try:
        return _sqlite_read(db_path, read_rows, timeout=1.0)
    except sqlite3.Error:
        return []

# ---------------------------------------------------------------------------
# Module: remote_collector/additional.py
# ---------------------------------------------------------------------------

def collect_gemini(root):
    events = []
    for path in sorted(glob.glob(os.path.join(root, "tmp", "*", "chats", "session-*.json"))):
        try:
            with open(path, encoding="utf-8") as handle:
                obj = json.load(handle)
        except (OSError, ValueError):
            continue
        if not isinstance(obj, dict) or not isinstance(obj.get("messages"), list):
            continue
        session = obj.get("sessionId") or os.path.basename(path)
        for index, message in enumerate(obj["messages"]):
            if not isinstance(message, dict) or message.get("type") != "gemini":
                continue
            usage = message.get("tokens")
            day, hour = local_day_hour(message.get("timestamp"))
            if not isinstance(usage, dict) or not day:
                continue
            total_input = max(0, as_int(usage.get("input")))
            read = min(total_input, max(0, as_int(usage.get("cached"))))
            counts = (total_input - read, max(0, as_int(usage.get("output")))
                      + max(0, as_int(usage.get("thoughts"))), read, 0, 0)
            if sum(counts) <= 0:
                continue
            identity = message.get("id")
            if isinstance(identity, str) and identity:
                try:
                    uuid.UUID(identity)
                    identity = "gemini:" + identity
                except ValueError:
                    identity = "gemini:%s:%s" % (session, identity)
            else:
                identity = "gemini:%s:%s:%s" % (session, index, message.get("timestamp"))
            events.append((identity, additional_bucket("gemini", message.get("model") or "unknown", day, counts, "google", hour=hour)))
    return additional_dedup(events)


def opencode_event(obj, fallback_id=None):
    if not isinstance(obj, dict) or obj.get("role") != "assistant":
        return None
    usage, stamp = obj.get("tokens"), obj.get("time")
    identity = obj.get("id") or fallback_id
    if not isinstance(usage, dict) or not isinstance(stamp, dict) or not identity:
        return None
    created = stamp.get("created")
    if not isinstance(created, (int, float)) or not math.isfinite(created) or created <= 0:
        return None
    model_obj = obj.get("model") if isinstance(obj.get("model"), dict) else {}
    model = obj.get("modelID") or model_obj.get("modelID") or "unknown"
    provider = obj.get("providerID") or model_obj.get("providerID")
    cache = usage.get("cache") if isinstance(usage.get("cache"), dict) else {}
    input_count = max(0, as_int(usage.get("input")))
    read, write, one_hour = (max(0, as_int(cache.get(k))) for k in ("read", "write", "write1h"))
    output = max(0, as_int(usage.get("output")))
    total = as_int(usage.get("total"))
    if total > 0:
        output = max(0, total - input_count - read - write - one_hour)
    elif "openai" not in (provider or "").lower():
        output += max(0, as_int(usage.get("reasoning")))
    counts = (input_count, output, read, write, one_hour)
    if sum(counts) <= 0:
        return None
    cost = obj.get("cost")
    if (not isinstance(cost, (int, float)) or isinstance(cost, bool) or not math.isfinite(cost)
            or cost < 0 or (cost == 0 and not model.lower().endswith(("-free", ":free")))):
        cost = None
    day, hour = day_hour_from_unix(created / 1000.0)
    return ("opencode:" + str(identity), additional_bucket(
        "opencode", model, day, counts, provider, cost, hour=hour))


def collect_opencode(root):
    events = []
    path = os.path.join(root, "opencode.db")
    if os.path.isfile(path):
        def read_opencode(conn):
            rows = []
            for identity, raw in conn.execute("SELECT id, data FROM message ORDER BY id"):
                try:
                    event = opencode_event(json.loads(raw), identity)
                except (ValueError, TypeError):
                    continue
                if event:
                    rows.append(event)
            return rows

        try:
            events.extend(_sqlite_read(path, read_opencode, timeout=1.0))
        except sqlite3.Error:
            pass
    for path in sorted(glob.glob(os.path.join(root, "storage", "message", "**", "*.json"), recursive=True)):
        try:
            with open(path, encoding="utf-8") as handle:
                event = opencode_event(json.load(handle), os.path.splitext(os.path.basename(path))[0])
        except (OSError, ValueError):
            continue
        if event:
            events.append(event)
    return additional_dedup(events)


def collect_magpie(root, excluding=None, diagnostics=None):
    """Only the documented agent=magpie own classifier calls are standalone."""
    excluding = set(excluding or ())
    events = []
    stats = {"ambiguous": 0, "joined": 0, "malformed": 0, "duplicates": 0, "standalone": 0}
    seen = set()
    for line in read_lines(os.path.join(root, "usage.jsonl")):
        try:
            obj = json.loads(line)
        except ValueError:
            stats["malformed"] += 1
            continue
        if not isinstance(obj, dict):
            stats["malformed"] += 1
            continue
        ids = [obj[k] for k in ("response_id", "responseId", "request_id", "requestId")
               if isinstance(obj.get(k), str) and obj[k]]
        if any(identity in excluding or any(prefix + identity in excluding
               for prefix in ("r:", "request:", "response:", "magpie:")) for identity in ids):
            stats["joined"] += 1
            continue
        day, hour = local_day_hour(obj.get("t"))
        model = obj.get("served") or obj.get("model")
        agent = str(obj.get("agent") or "").lower()
        provider = obj.get("provider")
        if agent != "magpie" or not day or not isinstance(model, str) or not model or not isinstance(provider, str) or not provider:
            stats["ambiguous"] += 1
            continue
        fingerprint = "fingerprint:" + hashlib.sha256(json.dumps(
            obj, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode("utf-8")).hexdigest()
        identity = ids[0] if ids else fingerprint
        if identity in seen:
            stats["duplicates"] += 1
            continue
        seen.add(identity)
        counts = tuple(max(0, as_int(obj.get(k))) for k in ("in", "out", "cache_read", "cache_write", "cache_write_1h"))
        if sum(counts) > 0:
            events.append(("magpie:" + identity, additional_bucket("magpie", model, day, counts, provider, hour=hour)))
            stats["standalone"] += 1
    if diagnostics is not None:
        diagnostics.update(stats)
    if stats["ambiguous"] or stats["joined"]:
        print("Magpie: excluded %d ambiguous or CLI gateway mirrors; %d joined mirrors" %
              (stats["ambiguous"], stats["joined"]), file=sys.stderr)
    return additional_dedup(events)

# ---------------------------------------------------------------------------
# Module: remote_collector/sessions.py
# ---------------------------------------------------------------------------

_T3_CACHE_RE = re.compile(r"^usage-scan-cache-v(\d+)\.json$")


def t3_data_home():
    return os.path.join(os.environ.get("T3_HOME") or os.path.join(HOME, ".t3"), "userdata")


def podman_t3_homes():
    """Find user-owned, persistent container homes with T3 session metadata."""
    if sys.platform != "linux" or os.environ.get("T3_HOME"):
        return []
    podman = shutil.which("podman")
    if not podman:
        return []
    try:
        containers = subprocess.check_output([podman, "ps", "-aq", "--no-trunc"],
                                             text=True, timeout=3, stderr=subprocess.DEVNULL)
        container_ids = [cid for cid in containers.split() if re.fullmatch(r"[0-9a-f]{64}", cid)]
        if not container_ids:
            return []
        output = subprocess.check_output([podman, "inspect", "--type", "container",
                                          "--format", "{{json .Mounts}}"] + container_ids,
                                         text=True, timeout=3, stderr=subprocess.DEVNULL)
        return t3_homes_from_mounts(json.loads(line) for line in output.splitlines() if line.strip())
    except (OSError, ValueError, subprocess.SubprocessError):
        return []


def t3_homes_from_mounts(mount_lists):
    homes = set()
    for mounts in mount_lists:
        for mount in mounts or ():
            destination, source = mount.get("Destination", ""), mount.get("Source", "")
            if destination != "/root" and not re.fullmatch(r"/home/[^/]+", destination):
                continue
            if not os.path.isabs(source):
                continue
            home = os.path.realpath(source)
            db = os.path.join(home, ".t3", "userdata", "statev2.sqlite")
            try:
                if os.stat(home).st_uid == os.getuid() and os.path.isfile(db) and os.access(db, os.R_OK):
                    homes.add(home)
            except OSError:
                continue
    return sorted(homes)


def t3_codex_homes(directory, container_home=None):
    """Discover configured CODEX_HOME paths, independent of T3's usage cache."""
    try:
        with open(os.path.join(directory, "settings.json"), encoding="utf-8") as f:
            settings = json.load(f)
    except (OSError, ValueError):
        return []
    instances = settings.get("providerInstances") if isinstance(settings, dict) else None
    if not isinstance(instances, dict):
        return []
    homes = []
    for key in sorted(instances):
        instance = instances[key]
        if not isinstance(instance, dict) or instance.get("driver") != "codex":
            continue
        config = instance.get("config")
        path = config.get("homePath") if isinstance(config, dict) else None
        if not isinstance(path, str) or "\0" in path:
            continue
        if container_home:
            # Only translate paths inside the persistent container home.
            match = re.fullmatch(r"(?:~|/root|/home/[^/]+)/(.+)", path)
            if not match:
                continue
            path = os.path.realpath(os.path.join(container_home, match.group(1)))
            if os.path.commonpath([container_home, path]) != container_home:
                continue
        elif path.startswith("~/"):
            path = os.path.expanduser(path)
        if os.path.isabs(path):
            homes.append(path)
    return homes


def t3_session_ids(data_homes=None):
    """T3 references a native session. Its context meter is not billable usage."""
    matches = defaultdict(set)
    for directory in data_homes or (t3_data_home(),):
        path = os.path.join(directory, "statev2.sqlite")
        if not os.path.isfile(path):
            continue

        def read_threads(db):
            return list(db.execute(
                "SELECT driver,payload_json FROM orchestration_v2_projection_provider_threads "
                "WHERE driver IN ('codex','antigravity')"
            ))

        try:
            for driver, payload in _sqlite_read(path, read_threads, timeout=0.2):
                try:
                    reference = json.loads(payload).get("nativeThreadRef")
                except (ValueError, TypeError, AttributeError):
                    continue
                if isinstance(reference, dict) and reference.get("strength") == "strong":
                    native_id = reference.get("nativeId")
                    if isinstance(native_id, str) and native_id:
                        matches[driver].add(native_id.lower())
        except (sqlite3.Error, OSError, ValueError):
            continue
    return matches


def t3_cache_data(directory):
    """Read the newest compatible `usage-scan-cache-v<N>.json` (v17+) in `directory`."""
    candidates = []
    try:
        for name in os.listdir(directory):
            match = _T3_CACHE_RE.match(name)
            if match:
                version = int(match.group(1))
                if version >= 17:
                    candidates.append((version, os.path.join(directory, name)))
    except OSError:
        return (), (), {}
    candidates.sort(key=lambda pair: pair[0], reverse=True)
    for expected_version, path in candidates:
        try:
            with open(path, encoding="utf-8") as f:
                cache = json.load(f)
            if (isinstance(cache, dict) and cache.get("version") == expected_version
                    and isinstance(cache.get("sessions"), list)
                    and isinstance(cache.get("models"), list)
                    and isinstance(cache.get("files"), dict)):
                return cache["sessions"], cache["models"], cache["files"]
        except (OSError, ValueError, KeyError, AttributeError):
            continue
    return (), (), {}


def collect_t3_codex_cache(t3_ids, native_ids, data_homes=None):
    """Use one saved transcript per T3 session, only if native accounting has none."""
    missing = t3_ids.get("codex", set()) - native_ids
    if not missing:
        return []
    best = {}
    covered_requests = set()
    for directory in data_homes or (t3_data_home(),):
        sessions, models, files = t3_cache_data(directory)
        for path in sorted(files):
            file = files[path]
            if not isinstance(file, dict) or file.get("p") != "codex":
                continue
            per_session = defaultdict(list)
            for row in itertools.chain.from_iterable(file[k] for k in ("r", "t") if isinstance(file.get(k), list)):
                if not isinstance(row, list) or len(row) < 12 or not all(
                        type(i) is int and i >= 0 for i in row[1:8]):
                    continue
                if row[2] >= len(sessions) or row[1] >= len(models):
                    continue
                if not isinstance(sessions[row[2]], str) or not isinstance(models[row[1]], str):
                    continue
                session = sessions[row[2]].lower()
                if session in native_ids and isinstance(row[8], str) and row[8]:
                    covered_requests.add(row[8])
                if session in missing and type(row[0]) in (int, float) and 0 < row[0] < 253402300800000:
                    per_session[session].append((models[row[1]], row))
            for session, rows in per_session.items():
                quality = (len(rows), file.get("s", 0), file.get("m", 0), path)
                if session not in best or quality > best[session][0]:
                    best[session] = (quality, rows)
    events = []
    for session in sorted(best):
        _, rows = best[session]
        for index, (model, row) in enumerate(rows):
            request = row[8] if isinstance(row[8], str) and row[8] else None
            if request in covered_requests:
                continue
            day, hour = session_day_hour(row[0] / 1000)
            if not day or not any(row[3:7]):
                continue
            bucket = additional_bucket("codex", model, day, (row[3], row[6], row[4], row[5], 0), hour=hour)
            bucket["viaT3"] = True
            events.append((request or (session, index), bucket))
    return additional_dedup(events)


def proto_fields(data):
    """Read only protobuf scalar fields and view slices of nested messages."""
    data = memoryview(data)
    offset = 0

    def varint():
        nonlocal offset
        value = 0
        for shift in range(0, 70, 7):
            if offset == len(data):
                break
            byte = data[offset]
            offset += 1
            if shift == 63 and byte > 1:
                break
            value |= (byte & 127) << shift
            if byte < 128:
                return value
        raise ValueError("invalid protobuf varint")

    fields = defaultdict(list)
    while offset < len(data):
        tag = varint()
        number, wire = divmod(tag, 8)
        if not number or wire not in (0, 1, 2, 5):
            raise ValueError("invalid protobuf field")
        if wire == 0:
            fields[number].append(varint())
        else:
            length = varint() if wire == 2 else (8 if wire == 1 else 4)
            end = offset + length
            if end > len(data):
                raise ValueError("truncated protobuf field")
            if wire == 2:
                fields[number].append(data[offset:end])
            offset = end
    return fields


def proto_get(fields, key, expected, default):
    return next((value for value in fields.get(key, ()) if isinstance(value, expected)), default)


def proto_nested(fields, key):
    return proto_fields(proto_get(fields, key, memoryview, b""))


def proto_text(fields, key):
    data = proto_get(fields, key, memoryview, b"")
    return bytes(data).decode("utf-8", "replace").strip() if len(data) <= 256 else ""


def proto_number(fields, key):
    return proto_get(fields, key, int, 0)


def session_day_hour(seconds):
    """Invalid native timestamps must not become today's usage."""
    try:
        if seconds > 0:
            dt = datetime.fromtimestamp(seconds)
            return dt.strftime("%Y-%m-%d"), dt.hour
        return None, None
    except (ValueError, OSError, TypeError, OverflowError):
        return None, None


def session_day(seconds):
    return session_day_hour(seconds)[0]


def agy_metadata(data, step):
    fields = proto_fields(data)
    if not step:
        fields = proto_nested(fields, 1)
    model = proto_nested(fields, 24) if step else fields
    names = [proto_text(model, n) for n in ((12, 8) if step else (19, 21))]
    name = next((n for n in names if re.match(r"(?i)(gemini|claude|gpt)[\s-]", n)), "")
    name = re.sub(r"[\s()]+", "-", name.lower()).strip("-")
    model_id = proto_number(model, 1 if step else 3)
    time_fields = proto_nested(fields, 8) if step else proto_nested(proto_nested(fields, 9), 4)
    seconds = proto_number(time_fields, 1) or (proto_number(proto_nested(fields, 1), 1) if step else 0)
    usages = [proto_nested(fields, 9 if step else 4)]
    for retry in fields.get(28 if step else 17, ()):
        if isinstance(retry, memoryview):
            usages.append(proto_nested(proto_fields(retry), 2))
    return seconds, name, model_id, usages


def agy_database(path, via_t3):
    """Read schema-v1 usage metadata, never the transcript payload."""
    def entries(db):
        if db.execute("PRAGMA user_version").fetchone()[0] != 1:
            raise ValueError("unknown session schema")
        db.execute("BEGIN")
        tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        base_seconds = 0
        if "trajectory_metadata_blob" in tables:
            row = db.execute("SELECT data FROM trajectory_metadata_blob LIMIT 1").fetchone()
            if row and row[0]:
                base_seconds = proto_number(proto_nested(proto_fields(row[0]), 2), 1)
        session = os.path.basename(path)[:-3].lower()
        records = []
        for table, column in (("gen_metadata", "data"), ("steps", "metadata")):
            if table not in tables:
                continue
            for idx, blob in db.execute("SELECT idx," + column + " FROM " + table + " WHERE " + column + " IS NOT NULL"):
                try:
                    seconds, name, model_id, usages = agy_metadata(blob, table == "steps")
                    unidentified = set()
                    for attempt, usage in enumerate(usages):
                        counts = (proto_number(usage, 2),
                                  max(proto_number(usage, 3), proto_number(usage, 9) + proto_number(usage, 10)),
                                  proto_number(usage, 5), proto_number(usage, 4), 0)
                        if not any(counts) or any(n > 10**10 for n in counts):
                            continue
                        usage_model = proto_number(usage, 1) or model_id
                        keys = tuple((key, proto_text(usage, key)) for key in (11, 12, 7)
                                     if proto_text(usage, key))
                        if not keys:
                            replica = (usage_model, counts)
                            if replica in unidentified:
                                continue
                            unidentified.add(replica)
                        keys += ((session, table, idx, attempt),)
                        records.append((keys, counts, seconds, base_seconds, usage_model,
                                        name if not model_id or model_id == usage_model else "", via_t3, table))
                except (TypeError, ValueError):
                    continue
        return records

    return _sqlite_read(path, entries, timeout=0.2)


def _agy_db_signature(path):
    try:
        st = os.stat(path)
        sig = [st.st_ino, st.st_size, st.st_mtime_ns]
    except OSError:
        return None
    wal = path + "-wal"
    try:
        wst = os.stat(wal)
        sig.extend([wst.st_ino, wst.st_size, wst.st_mtime_ns])
    except OSError:
        sig.extend([-1, -1, -1])
    return sig


def _serialize_agy_records(records):
    return [
        [keys, counts, seconds, base_seconds, model_id, name, table]
        for keys, counts, seconds, base_seconds, model_id, name, _via_t3, table in records
    ]


def _deserialize_agy_records(raw, via_t3):
    out = []
    for item in raw:
        keys = tuple(tuple(k) for k in item[0])
        counts = tuple(item[1])
        out.append((keys, counts, item[2], item[3], item[4], item[5], via_t3, item[6]))
    return out


def collect_antigravity(gemini_home, t3_ids, data_homes=None, container_homes=(), db_cache_path=None):
    roots = [(os.path.join(home, name, "conversations"), False)
             for home in [gemini_home] + [os.path.join(home, ".gemini") for home in container_homes]
             for name in ("antigravity", "antigravity-cli", "antigravity-ide")]
    for directory in data_homes or (t3_data_home(),):
        for child in ("antigravity-acp", "antigravity-cli", "antigravity"):
            roots += [(path, True) for path in glob.glob(os.path.join(
                directory, "providers", "antigravity", "*", child, "conversations"))]

    db_cache = {}
    cache_dirty = False
    if db_cache_path:
        try:
            with open(db_cache_path, "r", encoding="utf-8") as fh:
                loaded = json.load(fh)
            if isinstance(loaded, dict) and loaded.get("version") == 1 and isinstance(loaded.get("dbs"), dict):
                db_cache = loaded["dbs"]
        except (OSError, ValueError):
            db_cache = {}

    visited = set()
    identities = {}
    groups = []
    models = defaultdict(set)
    unreadable = 0
    t3_sessions = t3_ids.get("antigravity", set())
    for root, routed in reversed(roots):
        for path in sorted(glob.glob(os.path.join(root, "*.db"))):
            canonical = os.path.realpath(path)
            if canonical in visited:
                continue
            visited.add(canonical)
            via_t3 = routed or os.path.basename(path)[:-3].lower() in t3_sessions
            sig = _agy_db_signature(canonical) if db_cache_path else None
            cached_entry = db_cache.get(canonical) if (db_cache_path and sig is not None) else None
            if isinstance(cached_entry, dict) and cached_entry.get("sig") == sig:
                try:
                    events = _deserialize_agy_records(cached_entry["records"], via_t3)
                except (KeyError, IndexError, TypeError):
                    cached_entry = None
            else:
                cached_entry = None
            if cached_entry is None:
                try:
                    events = agy_database(path, via_t3)
                except (sqlite3.Error, OSError, ValueError):
                    unreadable += 1
                    continue
                # Never save a scan across a concurrent DB or WAL change.
                if sig is not None and sig == _agy_db_signature(canonical):
                    db_cache[canonical] = {"sig": sig, "records": _serialize_agy_records(events)}
                    cache_dirty = True
            has_steps = any(record[-1] == "steps" for record in events)
            for keys, counts, seconds, base, model_id, model, via_t3, table in events:
                if model and model_id:
                    models[model_id].add(model)
                if len(keys) == 1 and has_steps and table == "gen_metadata":
                    continue
                matched = {id(identities[key]): identities[key] for key in keys if key in identities}
                group = next(iter(matched.values()), None)
                if group is None:
                    group = {"keys": set(), "counts": counts, "seconds": seconds, "base": base,
                             "model": model, "model_id": model_id, "via_t3": via_t3, "active": True}
                    groups.append(group)
                for other in matched.values():
                    if other is group:
                        continue
                    group["keys"].update(other["keys"])
                    group["counts"] = tuple(map(max, zip(group["counts"], other["counts"])))
                    group["seconds"] = min(filter(None, (group["seconds"], other["seconds"])), default=0)
                    group["base"] = group["base"] or other["base"]
                    group["model"] = group["model"] or other["model"]
                    group["model_id"] = group["model_id"] or other["model_id"]
                    group["via_t3"] |= other["via_t3"]
                    other["active"] = False
                group["keys"].update(keys)
                group["counts"] = tuple(map(max, zip(group["counts"], counts)))
                group["seconds"] = min(filter(None, (group["seconds"], seconds)), default=0)
                group["base"] = group["base"] or base
                group["model"] = group["model"] or model
                group["model_id"] = group["model_id"] or model_id
                group["via_t3"] |= via_t3
                for key in group["keys"]:
                    identities[key] = group
    if db_cache_path:
        stale = [k for k in db_cache if k not in visited]
        if stale:
            for k in stale:
                del db_cache[k]
            cache_dirty = True
        if cache_dirty:
            tmp = None
            try:
                parent = os.path.dirname(db_cache_path) or "."
                os.makedirs(parent, mode=0o700, exist_ok=True)
                # Private file, atomic replacement. Encode in one pass on the fast JSON path.
                with tempfile.NamedTemporaryFile(dir=parent, mode="w", encoding="utf-8", delete=False) as fh:
                    tmp = fh.name
                    fh.write(json.dumps({"version": 1, "dbs": db_cache}, separators=(",", ":")))
                os.replace(tmp, db_cache_path)
            except OSError:
                if tmp:
                    try:
                        os.unlink(tmp)
                    except OSError:
                        pass
    buckets = []
    undated = 0
    for group in groups:
        if not group["active"]:
            continue
        if not group["seconds"]:
            undated += 1
        day, hour = session_day_hour(group["seconds"] or group["base"])
        if not day:
            continue
        observed = models[group["model_id"]]
        model = group["model"] or (next(iter(observed)) if len(observed) == 1 else
                                  "antigravity-model-" + str(group["model_id"]))
        bucket = additional_bucket("antigravity", model, day, group["counts"], hour=hour)
        if group["via_t3"]:
            bucket["viaT3"] = True
        buckets.append(bucket)
    diagnostics = []
    if unreadable:
        diagnostics.append("Antigravity 有 %d 个会话数据库无法读取" % unreadable)
    if undated:
        diagnostics.append("Antigravity 有 %d 笔用量缺少生成时间，可用时按会话开始日归类" % undated)
    return buckets, diagnostics

# ---------------------------------------------------------------------------
# Module: remote_collector/cli.py
# ---------------------------------------------------------------------------

def main():
    claude_config = os.environ.get("CLAUDE_CONFIG_DIR") \
        or os.path.join(HOME, ".claude")
    codex_home = os.environ.get("CODEX_HOME") or os.path.join(HOME, ".codex")
    pi_dir = os.environ.get("PI_CODING_AGENT_DIR") \
        or os.path.join(HOME, ".pi", "agent")
    xdg_data = os.environ.get("XDG_DATA_HOME") \
        or os.path.join(HOME, ".local", "share")
    gemini_home = os.environ.get("GEMINI_CLI_HOME") or os.path.join(HOME, ".gemini")
    magpie_config = os.environ.get("MAGPIE_CONFIG_DIR") or os.path.join(HOME, ".config", "magpie")

    argv = sys.argv[1:]
    sessions_only = "--sessions-only" in argv
    db_cache_path = None
    if "--db-cache" in argv:
        idx = argv.index("--db-cache")
        if idx + 1 < len(argv) and not argv[idx + 1].startswith("--"):
            db_cache_path = argv[idx + 1]
        else:
            cache_root = os.environ.get("XDG_CACHE_HOME") or os.path.join(HOME, ".cache")
            db_cache_path = os.path.join(cache_root, "tokenbar", "antigravity.json")
    container_homes = [] if sessions_only else podman_t3_homes()
    data_homes = list(dict.fromkeys([t3_data_home()] + [
        os.path.join(home, ".t3", "userdata") for home in container_homes]))
    t3_ids = t3_session_ids(data_homes)
    antigravity, session_diagnostics = collect_antigravity(
        gemini_home, t3_ids, data_homes, container_homes, db_cache_path=db_cache_path
    )
    if sessions_only:
        native_ids = set(json.load(sys.stdin))
        emit(antigravity + collect_t3_codex_cache(t3_ids, native_ids), diagnostics=session_diagnostics)
        return

    buckets = list(antigravity)
    native_ids = set()
    buckets += collect_claude(os.path.join(claude_config, "projects"))
    host_homes = [codex_home] + t3_codex_homes(t3_data_home())
    homes = list(host_homes)
    for home in container_homes:
        homes.append(os.path.join(home, ".codex"))
        homes.extend(t3_codex_homes(os.path.join(home, ".t3", "userdata"), home))
    # One pass across all homes keeps native ID and parent replay dedup global.
    buckets += collect_codex(
        [os.path.join(home, child)
         for home in dict.fromkeys(map(os.path.realpath, homes))
         for child in ("sessions", "archived_sessions")],
        t3_ids.get("codex", set()), native_ids
    )
    buckets += collect_t3_codex_cache(t3_ids, native_ids, data_homes)
    buckets += collect_pi(pi_dir)
    buckets += collect_devin(
        os.path.join(xdg_data, "devin", "cli", "sessions.db")
    )
    buckets += collect_gemini(gemini_home)
    buckets += collect_opencode(os.path.join(xdg_data, "opencode"))
    magpie_stats = {}
    buckets += collect_magpie(magpie_config, diagnostics=magpie_stats)
    diagnostics = session_diagnostics
    missing = sum(missing_codex_rollouts(home) for home in dict.fromkeys(map(os.path.realpath, host_homes)))
    if missing:
        diagnostics.append("Codex 有 %d 个历史会话缺少日志，历史总量不完整" % missing)
    if magpie_stats.get("ambiguous"):
        diagnostics.append("Magpie 已排除 %d 条无法安全独立计入的网关镜像记录" % magpie_stats["ambiguous"])
    if magpie_stats.get("malformed"):
        diagnostics.append("Magpie 有 %d 条无法解析的用量记录，未计入" % magpie_stats["malformed"])
    emit(buckets, diagnostics=diagnostics)

if __name__ == "__main__":
    main()
