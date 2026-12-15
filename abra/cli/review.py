"""`abra-review` — fast terminal queue for reviewing Shadow Teacher disagreements.

Only shows clips where the async Shadow Teacher disagreed with what Abra pasted
(`status = 'flagged'`). Approving a clip takes 1 keypress and immediately:
1. Saves verified `corrected` ground truth in `clips.db` (ready for LoRA training)
2. Records the extracted `(heard -> corrected)` pairs in `~/.abra/memory.db`
   so your very next dictation uses them.
"""

from __future__ import annotations

import argparse
import difflib
import json
from pathlib import Path

from abra.engine.config import load_config
from abra.engine.core import DEFAULT_CLIPS_DIR
from abra.engine.memory import CorrectionMemory, create_memory, extract_diff_pairs
from abra.engine.store import ClipRow, Store, resolve_clips_dir


def diff_segments(before: str, after: str) -> tuple[list[dict[str, str]], int]:
    """Return structured inline diff segments (`same` | `delete` | `insert`)
    plus a `changed_words` count. Safe for dictations containing brackets `[...]`.
    """
    bw = before.split()
    aw = after.split()
    sm = difflib.SequenceMatcher(None, [w.lower() for w in bw], [w.lower() for w in aw], autojunk=False)
    segs: list[dict[str, str]] = []
    changed = 0

    def _append(kind: str, text: str) -> None:
        if not text:
            return
        if segs and segs[-1]["kind"] == kind:
            segs[-1]["text"] += " " + text
        else:
            segs.append({"kind": kind, "text": text})

    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag == "equal":
            _append("same", " ".join(aw[j1:j2]))
        elif tag == "replace":
            del_words = bw[i1:i2]
            ins_words = aw[j1:j2]
            changed += max(len(del_words), len(ins_words))
            _append("delete", " ".join(del_words))
            _append("insert", " ".join(ins_words))
        elif tag == "delete":
            del_words = bw[i1:i2]
            changed += len(del_words)
            _append("delete", " ".join(del_words))
        elif tag == "insert":
            ins_words = aw[j1:j2]
            changed += len(ins_words)
            _append("insert", " ".join(ins_words))
    return segs, changed


def format_inline_diff(before: str, after: str) -> str:
    """Render a compact inline diff highlighting `[before -> after]` spans."""
    bw = before.split()
    aw = after.split()
    sm = difflib.SequenceMatcher(None, [w.lower() for w in bw], [w.lower() for w in aw])
    out: list[str] = []
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag == "equal":
            out.extend(aw[j1:j2])
        elif tag == "replace":
            out.append(f"[{' '.join(bw[i1:i2])} -> {' '.join(aw[j1:j2])}]")
        elif tag == "delete":
            out.append(f"[-{' '.join(bw[i1:i2])}]")
        elif tag == "insert":
            out.append(f"[+{' '.join(aw[j1:j2])}]")
    return " ".join(out)


def _resolve_clips_dir(explicit: Path | None) -> Path:
    return resolve_clips_dir(explicit, DEFAULT_CLIPS_DIR)


def _flagged_payload(row: ClipRow) -> dict:
    teacher_text = row.teacher_text or ""
    pairs = [[h, c] for h, c in extract_diff_pairs(row.final_text, teacher_text)]
    return {
        "clip_id": row.id,
        "started_at": row.started_at,
        "duration_s": round(row.duration_s, 2),
        "project": Path(row.temple_project).name if row.temple_project else "",
        "pasted_text": row.final_text,
        "teacher_text": teacher_text,
        "teacher_model": row.teacher_model or "",
        "diff_pairs": pairs,
    }


def apply_review_decision_with_revision(
    store: Store,
    memory: CorrectionMemory | None,
    row: ClipRow,
    *,
    decision: str,
    custom_text: str | None = None,
) -> tuple[str | None, list[tuple[str, str]]]:
    """Apply `approve` | `reject` | `edit` to a flagged clip and update memory.

    Returns `(reviewed_at, learned_pairs)` where `reviewed_at` is `None` if the
    clip lost a concurrent status race or had empty edit text.
    """
    proj_hint = Path(row.temple_project).name if row.temple_project else ""
    if decision == "approve":
        corrected = (row.teacher_text or "").strip()
        rev = store.resolve_flagged(row.id, corrected_text=corrected, decision="teacher_approved")
        if not rev:
            return None, []
        pairs: list[tuple[str, str]] = []
        if memory and corrected:
            pairs = memory.record_diff(
                row.final_text,
                corrected,
                context_hint=proj_hint,
                source="teacher_approved",
                decision_id=rev,
            )
        if pairs:
            store.set_review_learned(
                row.id, reviewed_at=rev, entries=[(h, c, proj_hint) for h, c in pairs]
            )
        return rev, pairs
    if decision == "edit":
        corrected = (custom_text or "").strip()
        if not corrected:
            return None, []
        rev = store.resolve_flagged(row.id, corrected_text=corrected, decision="user_edit")
        if not rev:
            return None, []
        pairs = (
            memory.record_diff(
                row.final_text,
                corrected,
                context_hint=proj_hint,
                source="user_edit",
                decision_id=rev,
            )
            if memory
            else []
        )
        if pairs:
            store.set_review_learned(
                row.id, reviewed_at=rev, entries=[(h, c, proj_hint) for h, c in pairs]
            )
        return rev, pairs
    if decision == "reject":
        # Never copy disputed pasted text into the verified `corrected` column.
        rev = store.resolve_flagged(row.id, corrected_text=None, decision="rejected")
        return rev, []
    raise ValueError(f"unknown review decision: {decision!r}")


def apply_review_decision(
    store: Store,
    memory: CorrectionMemory | None,
    row: ClipRow,
    *,
    decision: str,
    custom_text: str | None = None,
) -> list[tuple[str, str]]:
    """Apply `approve` | `reject` | `edit` to a flagged clip and update memory."""
    _, pairs = apply_review_decision_with_revision(
        store, memory, row, decision=decision, custom_text=custom_text
    )
    return pairs


def main() -> None:
    parser = argparse.ArgumentParser(description="Review flagged Abra shadow-teacher diffs.")
    parser.add_argument("--config", type=Path, default=None)
    parser.add_argument("--clips-dir", type=Path, default=None)
    parser.add_argument("--limit", type=int, default=25)
    parser.add_argument("--list", action="store_true", help="list flagged clips without prompting")
    parser.add_argument("--stats", action="store_true", help="show corpus & memory learning stats")
    parser.add_argument("--json", action="store_true", dest="as_json")
    args = parser.parse_args()

    cfg = load_config(args.config)
    clips_dir = _resolve_clips_dir(args.clips_dir)
    store = Store(clips_dir)
    memory = create_memory(cfg.memory)

    if args.stats:
        counts = store.count_by_status()
        verified = (
            counts.get("user_edit", 0)
            + counts.get("teacher_approved", 0)
            + counts.get("teacher_agreed", 0)
        )
        payload = {
            "clips_dir": str(clips_dir),
            "memory_enabled": memory is not None,
            "memory_path": str(memory.db_path) if memory is not None else "",
            "memory_rules": memory.count() if memory is not None else 0,
            "verified_clips": verified,
            "flagged_clips": counts.get("flagged", 0),
            "status_counts": counts,
        }
        if args.as_json:
            print(json.dumps(payload))
        else:
            print(f"clips: {clips_dir}")
            mem_desc = f"{memory.count()} learned rules ({memory.db_path})" if memory is not None else "disabled"
            print(f"memory: {mem_desc}")
            print(f"verified clips (LoRA-ready): {verified}")
            print(f"status breakdown: {counts}")
        return

    flagged = store.list_flagged(limit=args.limit)
    if args.list:
        items = [_flagged_payload(r) for r in flagged]
        if args.as_json:
            print(json.dumps({"clips_dir": str(clips_dir), "count": len(items), "items": items}))
        else:
            if not items:
                print("no flagged clips to review.")
            for it in items:
                print(f"#{it['clip_id']} ({it['duration_s']}s) {format_inline_diff(it['pasted_text'], it['teacher_text'])}")
        return

    if not flagged:
        print("nothing flagged to review.")
        return

    print(f"{len(flagged)} flagged clip(s) — [y] approve teacher  [n] keep pasted  [e] edit  [s] skip  [q] quit\n")
    for idx, row in enumerate(flagged, 1):
        proj = f" [{Path(row.temple_project).name}]" if row.temple_project else ""
        print(f"({idx}/{len(flagged)}) clip #{row.id}{proj} ({row.duration_s:.1f}s)")
        print(f"  diff:    {format_inline_diff(row.final_text, row.teacher_text or '')}")
        print(f"  pasted:  {row.final_text}")
        print(f"  teacher: {row.teacher_text}")
        while True:
            ans = input("  action [y/n/e/s/q]: ").strip().lower()
            if ans == "q":
                return
            if ans == "s" or ans == "":
                break
            if ans == "y":
                learned = apply_review_decision(store, memory, row, decision="approve")
                print(f"  ✔ approved{f' · learned {learned}' if learned else ''}\n")
                break
            if ans == "n":
                apply_review_decision(store, memory, row, decision="reject")
                print("  · kept pasted text\n")
                break
            if ans == "e":
                custom = input("  corrected text: ").strip()
                if custom:
                    learned = apply_review_decision(
                        store, memory, row, decision="edit", custom_text=custom
                    )
                    print(f"  ✔ saved edit{f' · learned {learned}' if learned else ''}\n")
                break


if __name__ == "__main__":
    main()
