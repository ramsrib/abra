"""`abra-memory-audit` — optional LLM drift audit for learned correction memory.

Inspects non-`manual` rows in `~/.abra/memory.db` and flags or prunes entries that
look like prose rewrites, typos, or noisy drift rather than speech-recognition fixes.
Explicit `manual` entries are never touched.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from abra.engine.config import load_config
from abra.engine.memory import CorrectionMemory
from abra.engine.memory_audit import (
    DEFAULT_MEMORY_AUDIT_LOG_PATH,
    MemoryAuditConfigError,
    create_memory_auditor,
    run_memory_audit,
)
from abra.engine.repair import safe_error_summary


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Audit non-manual correction memory entries for drift using Gemini."
    )
    parser.add_argument("--config", type=Path, default=None)
    parser.add_argument("--memory-db", type=Path, default=None)
    parser.add_argument("--audit-log", type=Path, default=None, help="JSONL log path for removed entries")
    parser.add_argument("--model", default=None, help="override Gemini audit model")
    parser.add_argument(
        "--max-entries",
        type=int,
        default=None,
        help="optional cap on non-manual entries audited (default: all)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="preview proposed drops without modifying memory.db",
    )
    parser.add_argument("--json", action="store_true", dest="as_json")
    args = parser.parse_args()

    cfg = load_config(args.config)
    if cfg.minimal:
        _log("abra-memory-audit: disabled in minimal mode")
        sys.exit(1)

    mem_path = (args.memory_db or cfg.memory.path).expanduser()
    if not mem_path.exists():
        _log(f"abra-memory-audit: memory database not found at {mem_path}")
        sys.exit(1)

    fallback_key = cfg.repair.api_key if cfg.repair.provider == "gemini" else ""
    try:
        auditor = create_memory_auditor(
            cfg.learning,
            model_override=args.model,
            fallback_gemini_key=fallback_key,
        )
    except MemoryAuditConfigError as e:
        _log(f"abra-memory-audit: {e}")
        sys.exit(1)

    audit_log_path = (args.audit_log or DEFAULT_MEMORY_AUDIT_LOG_PATH).expanduser()
    max_entries = max(1, min(1000, int(args.max_entries))) if args.max_entries is not None else None
    memory = CorrectionMemory(mem_path)
    try:
        report = run_memory_audit(
            memory,
            auditor,
            dry_run=bool(args.dry_run),
            max_entries=max_entries,
            audit_log_path=audit_log_path,
        )
    except Exception as e:
        _log(f"abra-memory-audit: {safe_error_summary(e)}")
        sys.exit(1)
    finally:
        memory.close()

    if args.as_json:
        print(json.dumps(report.to_dict(), allow_nan=False))
        return

    mode = "dry-run" if report.dry_run else "applied"
    print(
        f"memory audit ({report.model}, {mode}): "
        f"checked={report.checked} kept={report.kept} "
        f"dropped={report.dropped} skipped_manual={report.skipped_manual}"
    )
    for it in report.items:
        if it.verdict == "drop":
            tag = "would drop" if report.dry_run else "dropped"
            why = f" — {it.reason}" if it.reason else ""
            print(f"  [{tag} #{it.correction_id}] {it.heard!r} -> {it.corrected!r} ({it.source}){why}")


if __name__ == "__main__":
    main()
