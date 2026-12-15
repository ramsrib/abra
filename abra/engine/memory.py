"""Personal correction memory (`~/.abra/memory.db`).

Stores learned `(heard -> corrected)` phrase pairs discovered from:
- `user_edit`: real edits the user made after a paste in Temple (Signal A)
- `teacher_approved`: shadow-teacher diffs confirmed via `abra-review` (Signal B)
- `manual`: explicitly added corrections

Unlike regex dictionary rules, memory entries are retrieved dynamically as
context hints for the Repair Pass — so `"cloud" -> "Claude"` or `"D" -> "the"`
can be applied *in context* without corrupting legitimate uses of `"cloud"` or `"D"`.
"""

from __future__ import annotations

import difflib
import os
import re
import sqlite3
import threading
import time
from dataclasses import asdict, dataclass
from pathlib import Path

from .config import MemoryConfig

SCHEMA = """
CREATE TABLE IF NOT EXISTS corrections (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    heard        TEXT NOT NULL,
    corrected    TEXT NOT NULL,
    context_hint TEXT NOT NULL DEFAULT '',
    source       TEXT NOT NULL,
    count        INTEGER NOT NULL DEFAULT 1,
    created_at   TEXT NOT NULL,
    last_seen_at TEXT NOT NULL,
    UNIQUE(heard, corrected, context_hint)
);
CREATE INDEX IF NOT EXISTS idx_corrections_heard ON corrections(lower(heard));
CREATE TABLE IF NOT EXISTS contributions (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    decision_id   TEXT NOT NULL,
    correction_id INTEGER NOT NULL REFERENCES corrections(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_contributions_decision ON contributions(decision_id);
CREATE INDEX IF NOT EXISTS idx_contributions_correction ON contributions(correction_id);
"""

_WORD_RE = re.compile(r"[A-Za-z0-9_'-]+")
_FILLERS = {"um", "uh", "uhh", "umm", "like", "you", "know"}


def _iso_now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime())


@dataclass(frozen=True)
class Correction:
    id: int
    heard: str
    corrected: str
    context_hint: str
    source: str
    count: int
    last_seen_at: str

    def to_dict(self) -> dict:
        return asdict(self)


def normalize_words(text: str) -> list[str]:
    return [w.lower() for w in _WORD_RE.findall(text)]


def similarity_ratio(a: str, b: str) -> float:
    wa, wb = normalize_words(a), normalize_words(b)
    if not wa and not wb:
        return 1.0
    if not wa or not wb:
        return 0.0
    return difflib.SequenceMatcher(None, wa, wb).ratio()


def extract_diff_pairs(before: str, after: str, *, max_span_words: int = 4) -> list[tuple[str, str]]:
    """Extract clean `(heard, corrected)` phrase replacements from an edited transcript.

    Only keeps compact substitutions (`replace` opcodes up to `max_span_words`
    words each). Pure filler deletions or massive rewrites are ignored so the
    memory stays high-signal.
    """
    orig_tokens = _WORD_RE.findall(before)
    edit_tokens = _WORD_RE.findall(after)
    if not orig_tokens or not edit_tokens:
        return []

    sm = difflib.SequenceMatcher(
        None,
        [t.lower() for t in orig_tokens],
        [t.lower() for t in edit_tokens],
    )
    if sm.ratio() < 0.45:
        return []

    pairs: list[tuple[str, str]] = []
    seen: set[tuple[str, str]] = set()
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag != "replace":
            continue
        if (i2 - i1) > max_span_words or (j2 - j1) > max_span_words:
            continue
        heard = " ".join(orig_tokens[i1:i2]).strip()
        corrected = " ".join(edit_tokens[j1:j2]).strip()
        if not heard or not corrected:
            continue
        if heard.lower() == corrected.lower():
            # Keep capitalization fixes only if proper noun / acronym changed meaningfully
            if heard == corrected or (heard.islower() and corrected.istitle() and i1 == 0):
                continue
        if heard.lower() in _FILLERS and corrected.lower() in _FILLERS:
            continue
        key = (heard.lower(), corrected)
        if key not in seen:
            seen.add(key)
            pairs.append((heard, corrected))
    return pairs


class CorrectionMemory:
    """SQLite-backed personal correction memory."""

    def __init__(self, db_path: Path):
        self.db_path = db_path
        db_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        # Only tighten directory permissions on Abra's own ~/.abra home, never arbitrary user dirs.
        if db_path.parent.name == ".abra":
            try:
                os.chmod(db_path.parent, 0o700)
            except OSError:
                pass
        if not db_path.exists():
            fd = os.open(db_path, os.O_CREAT | os.O_RDWR, 0o600)
            os.close(fd)
        self._lock = threading.Lock()
        self._db = sqlite3.connect(db_path, check_same_thread=False)
        self._db.execute("PRAGMA foreign_keys=ON")
        self._db.execute("PRAGMA journal_mode=WAL")
        self._db.executescript(SCHEMA)
        self._db.commit()
        for suffix in ("", "-wal", "-shm"):
            p = Path(f"{db_path}{suffix}")
            if p.exists():
                try:
                    os.chmod(p, 0o600)
                except OSError:
                    pass

    def record(
        self,
        heard: str,
        corrected: str,
        *,
        context_hint: str = "",
        source: str = "user_edit",
        decision_id: str | None = None,
    ) -> None:
        heard = heard.strip()
        corrected = corrected.strip()
        context_hint = context_hint.strip()
        if not heard or not corrected or heard == corrected:
            return
        now = _iso_now()
        with self._lock:
            self._db.execute(
                """
                INSERT INTO corrections (heard, corrected, context_hint, source, count, created_at, last_seen_at)
                VALUES (?, ?, ?, ?, 1, ?, ?)
                ON CONFLICT(heard, corrected, context_hint) DO UPDATE SET
                    count = count + 1,
                    source = excluded.source,
                    last_seen_at = excluded.last_seen_at
                """,
                (heard, corrected, context_hint, source, now, now),
            )
            if decision_id:
                row = self._db.execute(
                    "SELECT id FROM corrections WHERE heard = ? AND corrected = ? AND context_hint = ?",
                    (heard, corrected, context_hint),
                ).fetchone()
                if row is not None:
                    self._db.execute(
                        "INSERT INTO contributions (decision_id, correction_id) VALUES (?, ?)",
                        (decision_id, int(row[0])),
                    )
            self._db.commit()

    def record_diff(
        self,
        before: str,
        after: str,
        *,
        context_hint: str = "",
        source: str = "user_edit",
        decision_id: str | None = None,
    ) -> list[tuple[str, str]]:
        pairs = extract_diff_pairs(before, after)
        for heard, corrected in pairs:
            self.record(
                heard,
                corrected,
                context_hint=context_hint,
                source=source,
                decision_id=decision_id,
            )
        return pairs

    def relevant(
        self,
        raw_text: str,
        *,
        project: str = "",
        limit: int = 12,
    ) -> list[Correction]:
        """Return the most relevant learned corrections for the current dictation."""
        rows = self.list_all()
        if not rows:
            return []

        raw_low = raw_text.lower()
        raw_tokens = set(normalize_words(raw_text))
        proj_low = Path(project).name.lower() if project else ""

        def score(c: Correction) -> tuple[int, int, int, str]:
            heard_low = c.heard.lower()
            exact_hit = 2 if heard_low in raw_low else 0
            tok_hit = 1 if (not exact_hit and bool(set(normalize_words(c.heard)) & raw_tokens)) else 0
            proj_hit = 1 if (proj_low and proj_low in c.context_hint.lower()) else 0
            return (exact_hit + tok_hit, proj_hit, c.count, c.last_seen_at)

        # Only include hints that match this utterance or active project (avoid sending
        # unrelated personal corrections to cloud repair).
        matched = [c for c in rows if (score(c)[0] > 0 or score(c)[1] > 0)]
        ranked = sorted(matched, key=score, reverse=True)
        return ranked[:limit]

    def list_all(self) -> list[Correction]:
        with self._lock:
            cur = self._db.execute(
                "SELECT id, heard, corrected, context_hint, source, count, last_seen_at"
                " FROM corrections ORDER BY count DESC, last_seen_at DESC"
            )
            return [Correction(*r) for r in cur.fetchall()]

    def count(self) -> int:
        with self._lock:
            row = self._db.execute("SELECT COUNT(*) FROM corrections").fetchone()
            return int(row[0]) if row else 0

    def unrecord(
        self,
        heard: str,
        corrected: str,
        *,
        context_hint: str = "",
    ) -> None:
        """Decrement (or delete when count reaches 0) a prior correction pair."""
        heard = heard.strip()
        corrected = corrected.strip()
        context_hint = context_hint.strip()
        if not heard or not corrected:
            return
        with self._lock:
            row = self._db.execute(
                "SELECT id, count FROM corrections WHERE heard = ? AND corrected = ? AND context_hint = ?",
                (heard, corrected, context_hint),
            ).fetchone()
            if row is None:
                return
            cid, cnt = int(row[0]), int(row[1])
            if cnt <= 1:
                self._db.execute("DELETE FROM corrections WHERE id = ?", (cid,))
            else:
                self._db.execute("UPDATE corrections SET count = count - 1 WHERE id = ?", (cid,))
            self._db.commit()

    def undo_decision(self, decision_id: str) -> int:
        """Reverse only the memory contributions recorded by `decision_id`.

        If a previously learned entry was manually deleted (forgotten) and later
        re-learned from another clip, its new row has no contribution tied to
        `decision_id` and survives intact.
        """
        did = (decision_id or "").strip()
        if not did:
            return 0
        with self._lock:
            rows = self._db.execute(
                """
                SELECT correction_id, COUNT(*)
                FROM contributions
                WHERE decision_id = ?
                GROUP BY correction_id
                """,
                (did,),
            ).fetchall()
            if not rows:
                return 0
            self._db.execute("DELETE FROM contributions WHERE decision_id = ?", (did,))
            undone = 0
            for corr_id, delta in rows:
                c_row = self._db.execute(
                    "SELECT count FROM corrections WHERE id = ?",
                    (int(corr_id),),
                ).fetchone()
                if c_row is None:
                    continue
                cnt = int(c_row[0])
                if cnt <= int(delta):
                    self._db.execute("DELETE FROM corrections WHERE id = ?", (int(corr_id),))
                else:
                    self._db.execute(
                        "UPDATE corrections SET count = count - ? WHERE id = ?",
                        (int(delta), int(corr_id)),
                    )
                undone += int(delta)
            self._db.commit()
            return undone

    def remove(self, correction_id: int) -> bool:
        with self._lock:
            self._db.execute("DELETE FROM contributions WHERE correction_id = ?", (correction_id,))
            cur = self._db.execute("DELETE FROM corrections WHERE id = ?", (correction_id,))
            self._db.commit()
            return cur.rowcount > 0

    def close(self) -> None:
        with self._lock:
            self._db.close()


def create_memory(config: MemoryConfig) -> CorrectionMemory | None:
    if not config.enabled:
        return None
    return CorrectionMemory(config.path)
