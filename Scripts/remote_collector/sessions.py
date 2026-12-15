"""Antigravity and T3 Code session sources (with Podman container discovery on Linux)."""

from collections import defaultdict
from datetime import datetime
import glob
import itertools
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile

from .common import (
    HOME,
    _sqlite_read,
    additional_bucket,
    additional_dedup,
)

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
