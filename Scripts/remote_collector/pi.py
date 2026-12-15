"""pi CLI transcript collector."""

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
