#!/usr/bin/env python3
"""Live dev monitor for abra: inspect running process, memory, recent clips,
and real-time Signal A / Repair transitions while dictating.

Usage:
  uv run python scripts/dev-monitor.py --clips-dir clips             # one-shot snapshot
  uv run python scripts/dev-monitor.py --clips-dir clips --json      # JSON snapshot (snake_case)
  uv run python scripts/dev-monitor.py --clips-dir clips --watch     # live stream new clips & status changes
"""

from __future__ import annotations

import argparse
import json
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

from abra.engine.config import load_config
from abra.engine.core import DEFAULT_CLIPS_DIR
from abra.engine.store import resolve_clips_dir

LOG_FILE = Path.home() / "Library" / "Logs" / "abra-shell.log"


def _running_engine_info() -> dict:
    try:
        out = subprocess.check_output(
            ["ps", "-axo", "pid,rss,command"], text=True, timeout=2.0
        )
    except (OSError, subprocess.SubprocessError):
        return {"running": False, "pid": None, "rss_mb": 0, "engine_path": ""}

    for line in out.splitlines():
        if "abra-engine" in line and "uv run" not in line and "grep" not in line:
            parts = line.strip().split(None, 2)
            if len(parts) == 3:
                pid, rss_kb, cmd = int(parts[0]), int(parts[1]), parts[2]
                return {
                    "running": True,
                    "pid": pid,
                    "rss_mb": round(rss_kb / 1024, 1),
                    "engine_path": cmd.split()[-1],
                }
    return {"running": False, "pid": None, "rss_mb": 0, "engine_path": ""}


def _fetch_recent_clips(db_path: Path, limit: int = 8) -> list[dict]:
    if not db_path.exists():
        return []
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5.0)
    try:
        cols = {r[1] for r in conn.execute("PRAGMA table_info(clips)")}
        has_new = "repair_ms" in cols
        if has_new:
            rows = conn.execute(
                """
                SELECT id, started_at, COALESCE(duration_s, 0.0), COALESCE(model, ''),
                       COALESCE(stt_ms, 0.0), COALESCE(repair_ms, 0.0),
                       COALESCE(repair_model, ''), COALESCE(temple_project, ''),
                       COALESCE(status, 'pending'), COALESCE(transcript, ''),
                       COALESCE(final_text, transcript, ''), corrected
                FROM clips ORDER BY id DESC LIMIT ?
                """,
                (limit,),
            ).fetchall()
        else:
            rows = conn.execute(
                """
                SELECT id, started_at, COALESCE(duration_s, 0.0), COALESCE(model, ''),
                       COALESCE(stt_ms, 0.0), 0.0, '', '', 'pending',
                       COALESCE(transcript, ''), COALESCE(final_text, transcript, ''), corrected
                FROM clips ORDER BY id DESC LIMIT ?
                """,
                (limit,),
            ).fetchall()
    finally:
        conn.close()

    return [
        {
            "clip_id": r[0],
            "started_at": r[1] or "",
            "duration_s": round(float(r[2]), 2),
            "stt_model": r[3],
            "stt_ms": round(float(r[4]), 1),
            "repair_ms": round(float(r[5]), 1),
            "repair_model": r[6],
            "project": Path(r[7]).name if r[7] else "",
            "status": r[8],
            "raw_text": r[9],
            "final_text": r[10],
            "corrected": r[11],
        }
        for r in rows
    ]


def _recent_log_errors(limit: int = 5) -> list[str]:
    if not LOG_FILE.exists():
        return []
    lines = LOG_FILE.read_text(errors="ignore").splitlines()[-100:]
    errs = [
        ln for ln in lines
        if any(tok in ln.lower() for tok in ("error", "fallback", "rejected", "failed", "exited", "giving up"))
    ]
    return errs[-limit:]


def _read_memory_count(db_path: Path) -> int:
    if not db_path.exists():
        return 0
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5.0)
    try:
        row = conn.execute("SELECT COUNT(*) FROM corrections").fetchone()
        return int(row[0]) if row else 0
    except sqlite3.Error:
        return 0
    finally:
        conn.close()


def build_snapshot(clips_dir: Path, limit: int) -> dict:
    cfg = load_config()
    mem_count = _read_memory_count(cfg.memory.path) if cfg.memory.enabled else 0

    db_path = clips_dir / "clips.db"
    clips = _fetch_recent_clips(db_path, limit=limit)
    status_counts: dict[str, int] = {}
    if db_path.exists():
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5.0)
        try:
            cols = {r[1] for r in conn.execute("PRAGMA table_info(clips)")}
            if "status" in cols:
                status_counts = {
                    str(k): int(v)
                    for k, v in conn.execute(
                        "SELECT COALESCE(status, 'pending'), COUNT(*) FROM clips GROUP BY COALESCE(status, 'pending')"
                    ).fetchall()
                }
        finally:
            conn.close()

    return {
        "engine": _running_engine_info(),
        "clips_dir": str(clips_dir),
        "config": {
            "stt_model": cfg.stt.model,
            "repair_provider": cfg.repair.provider if cfg.repair.enabled else "none",
            "repair_model": cfg.repair.model if cfg.repair.enabled else "",
            "context_enabled": cfg.context.enabled,
            "memory_enabled": cfg.memory.enabled,
            "edit_watcher_enabled": cfg.learning.edit_watcher,
        },
        "memory_rules": mem_count,
        "status_counts": status_counts,
        "recent_clips": clips,
        "recent_errors": _recent_log_errors(),
    }


def _fmt_clip(c: dict) -> str:
    timing = f"{c['stt_ms']:.0f}ms stt"
    if c["repair_ms"] > 0:
        timing += f" + {c['repair_ms']:.0f}ms rep"
    proj = f" [{c['project']}]" if c["project"] else ""
    line = f"  #{c['clip_id']} ({c['duration_s']:.1f}s · {timing}) [{c['status']}]{proj}"
    if c["raw_text"] != c["final_text"]:
        line += f"\n      raw:   {c['raw_text']}\n      final: {c['final_text']}"
    else:
        line += f"  {c['final_text']}"
    if c["corrected"] and c["corrected"] != c["final_text"]:
        line += f"\n      edit:  {c['corrected']}"
    return line


def print_snapshot(snap: dict) -> None:
    eng = snap["engine"]
    cfg = snap["config"]
    proc = (
        f"RUNNING pid={eng['pid']} rss={eng['rss_mb']}MB ({eng['engine_path']})"
        if eng["running"] else "NOT RUNNING"
    )
    print(f"engine: {proc}")
    print(
        f"config: stt={cfg['stt_model']} | repair={cfg['repair_provider']}:{cfg['repair_model'] or 'off'}"
        f" | ctx={cfg['context_enabled']} | mem={snap['memory_rules']} rules | watch={cfg['edit_watcher_enabled']}"
    )
    print(f"corpus: {snap['clips_dir']} | statuses={snap['status_counts']}")
    if snap["recent_clips"]:
        print("recent clips:")
        for c in snap["recent_clips"]:
            print(_fmt_clip(c))
    if snap["recent_errors"]:
        print("recent log notices:")
        for e in snap["recent_errors"]:
            print(f"  ! {e}")


def watch_loop(clips_dir: Path, interval_s: float) -> None:
    snap = build_snapshot(clips_dir, limit=5)
    print_snapshot(snap)
    print("\n--- watching for new clips & edit-watcher updates (Ctrl+C to stop) ---", flush=True)
    seen: dict[int, tuple[str, str | None]] = {
        c["clip_id"]: (c["status"], c["corrected"]) for c in snap["recent_clips"]
    }
    try:
        while True:
            time.sleep(interval_s)
            clips = _fetch_recent_clips(clips_dir / "clips.db", limit=10)
            for c in reversed(clips):
                cid = c["clip_id"]
                state = (c["status"], c["corrected"])
                if cid not in seen:
                    print(f"[NEW]\n{_fmt_clip(c)}", flush=True)
                    seen[cid] = state
                elif seen[cid] != state:
                    old_st = seen[cid][0]
                    print(f"[UPDATE] #{cid}: {old_st} -> {c['status']}", flush=True)
                    if c["corrected"]:
                        print(f"      edit:  {c['corrected']}", flush=True)
                    seen[cid] = state
    except KeyboardInterrupt:
        return


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clips-dir", type=Path, default=None)
    parser.add_argument("--limit", type=int, default=6)
    parser.add_argument("--watch", action="store_true", help="live-stream new clips & status transitions")
    parser.add_argument("--interval", type=float, default=1.0)
    parser.add_argument("--json", action="store_true", dest="as_json")
    args = parser.parse_args()

    clips_dir = resolve_clips_dir(args.clips_dir, DEFAULT_CLIPS_DIR)
    if args.watch:
        watch_loop(clips_dir, args.interval)
        return
    snap = build_snapshot(clips_dir, limit=args.limit)
    if args.as_json:
        print(json.dumps(snap))
    else:
        print_snapshot(snap)


if __name__ == "__main__":
    main()
