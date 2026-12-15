"""Devin CLI SQLite session collector."""

import json
import os
import sqlite3

from .common import (
    _sqlite_read,
    apply_usage_metadata,
    as_int,
    day_hour_from_unix,
    local_day_hour,
)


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
