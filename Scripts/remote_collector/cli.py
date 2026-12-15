"""CLI entry point for the remote collector."""

import json
import os
import sys

from .additional import collect_gemini, collect_magpie, collect_opencode
from .claude import collect_claude
from .codex import collect_codex, missing_codex_rollouts
from .common import HOME, emit
from .devin import collect_devin
from .pi import collect_pi
from .sessions import (
    collect_antigravity,
    collect_t3_codex_cache,
    podman_t3_homes,
    t3_codex_homes,
    t3_data_home,
    t3_session_ids,
)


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
