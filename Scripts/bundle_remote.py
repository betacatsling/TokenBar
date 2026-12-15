#!/usr/bin/env python3
"""Assemble modular `Scripts/remote_collector/*.py` into a standalone script.

The assembled file (`Sources/TokenBarCore/Resources/remote_collect.py`) is piped
over SSH to `python3 -`, so it must remain a single self-contained Python 3.8+
file with zero third-party dependencies.

Usage:
    python3 Scripts/bundle_remote.py          # regenerate the bundled script
    python3 Scripts/bundle_remote.py --check  # fail if bundle is out of date
"""

import argparse
import ast
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
SRC_DIR = ROOT / "Scripts" / "remote_collector"
OUT_PATH = ROOT / "Sources" / "TokenBarCore" / "Resources" / "remote_collect.py"

MODULE_ORDER = (
    "common",
    "claude",
    "codex",
    "pi",
    "devin",
    "additional",
    "sessions",
    "cli",
)

HEADER = '''#!/usr/bin/env python3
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
'''


def extract_body(path: Path) -> str:
    """Strip module docstring and top-level import statements, keeping code and comments."""
    source = path.read_text(encoding="utf-8")
    tree = ast.parse(source, filename=str(path))
    lines = source.splitlines(keepends=True)

    skip_ranges = []
    for index, node in enumerate(tree.body):
        is_docstring = (
            index == 0
            and isinstance(node, ast.Expr)
            and isinstance(node.value, ast.Constant)
            and isinstance(node.value.value, str)
        )
        if is_docstring or isinstance(node, (ast.Import, ast.ImportFrom)):
            skip_ranges.append((node.lineno, node.end_lineno))

    skip_lines = set()
    for start, end in skip_ranges:
        for line_no in range(start, end + 1):
            skip_lines.add(line_no)

    kept = [line for idx, line in enumerate(lines, start=1) if idx not in skip_lines]
    return "".join(kept).strip()


def build_bundle() -> str:
    sections = [HEADER.rstrip()]
    for name in MODULE_ORDER:
        path = SRC_DIR / f"{name}.py"
        body = extract_body(path)
        banner = (
            f"# ---------------------------------------------------------------------------\n"
            f"# Module: remote_collector/{name}.py\n"
            f"# ---------------------------------------------------------------------------"
        )
        sections.append(f"\n\n{banner}\n\n{body}")
    sections.append('\n\nif __name__ == "__main__":\n    main()\n')
    result = "".join(sections)
    # Validate syntax of the generated bundle before returning it.
    ast.parse(result, filename=str(OUT_PATH), feature_version=8)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true",
                        help="Verify the bundled file matches the modular sources.")
    args = parser.parse_args()

    expected = build_bundle()
    if args.check:
        if not OUT_PATH.exists():
            print(f"MISSING: {OUT_PATH}", file=sys.stderr)
            return 1
        actual = OUT_PATH.read_text(encoding="utf-8")
        if actual != expected:
            print(f"OUT OF DATE: {OUT_PATH} — run `python3 Scripts/bundle_remote.py`", file=sys.stderr)
            return 1
        print(f"OK: {OUT_PATH} is up to date ({len(expected.splitlines())} lines)")
        return 0

    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUT_PATH.write_text(expected, encoding="utf-8")
    OUT_PATH.chmod(0o755)
    print(f"Wrote {OUT_PATH} ({len(expected.splitlines())} lines)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
