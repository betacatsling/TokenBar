"""Claude Code transcript collector."""

import itertools
import json
import os

from .common import (
    apply_usage_metadata,
    as_int,
    local_day_hour,
    now_day_hour,
    read_lines,
    str_field,
    walk_jsonl,
)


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
