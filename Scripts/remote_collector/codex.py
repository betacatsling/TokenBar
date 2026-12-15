"""Codex CLI cumulative-lineage collector."""

from datetime import datetime
import json
import os
import sqlite3

from .common import (
    _sqlite_read,
    as_int,
    local_day_hour,
    now_day_hour,
    read_lines,
    str_field,
    walk_jsonl,
)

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
