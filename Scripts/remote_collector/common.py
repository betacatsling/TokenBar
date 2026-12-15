"""Shared date, filesystem, SQLite, metadata, and output helpers (Python 3.8+)."""

from contextlib import closing
from datetime import datetime, timezone
import glob
import json
import os
import re
import sqlite3
import sys
from urllib.parse import quote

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
