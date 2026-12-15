"""Additional CLI sources: Gemini CLI, OpenCode, and Magpie gateway."""

import glob
import hashlib
import json
import math
import os
import sqlite3
import sys
import uuid

from .common import (
    _sqlite_read,
    additional_bucket,
    additional_dedup,
    as_int,
    day_hour_from_unix,
    local_day_hour,
    read_lines,
)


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
