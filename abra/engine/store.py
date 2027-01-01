"""Clip + session persistence (SQLite). One db per corpus dir.

Design invariants:
- Additive migrations serialized under BEGIN IMMEDIATE so concurrent launches
  never race into duplicate-column errors.
- Owner-only permissions (0700 dir, 0600 db/WAL/SHM) because clips store
  transcripts and session context.
- State-guarded updates so async teacher / review jobs can never overwrite a
  newer human correction.
"""

from __future__ import annotations

import json
import os
import sqlite3
import threading
import time
import uuid
from dataclasses import asdict, dataclass
from pathlib import Path

import numpy as np
import soundfile as sf

from .stt import SAMPLE_RATE

SCHEMA = """
CREATE TABLE IF NOT EXISTS clips (
    id                INTEGER PRIMARY KEY,
    session_id        INTEGER,        -- row in sessions for the launch that made this
    file              TEXT NOT NULL,
    started_at        TEXT,           -- recording start, local ISO
    ended_at          TEXT,           -- recording end (key release)
    idle_s            REAL,           -- gap since previous clip ended; NULL for first of session
    duration_s        REAL,
    peak              REAL,
    rms               REAL,
    model             TEXT,
    stt_ms            REAL,
    words             INTEGER,
    transcript        TEXT,           -- raw STT output
    final_text        TEXT,           -- what got pasted (after dictionary + repair)
    corrected         TEXT,           -- verified ground truth; NULL = not reviewed yet
    temple_session_id TEXT,
    temple_host       TEXT,
    temple_cli        TEXT,
    temple_project    TEXT,
    context_json      TEXT,
    repaired_text     TEXT,
    repair_ms         REAL,
    repair_model      TEXT,
    teacher_text      TEXT,
    teacher_model     TEXT,
    status            TEXT DEFAULT 'pending',
    correction_source TEXT,
    reviewed_at       TEXT,
    review_learned_json TEXT,
    teacher_confidence REAL
);
CREATE TABLE IF NOT EXISTS sessions (
    id          INTEGER PRIMARY KEY,
    started_at  TEXT,
    model       TEXT,
    load_ms     REAL,           -- from_pretrained wall time
    warmup_ms   REAL            -- first (kernel-compiling) inference wall time
);
CREATE TABLE IF NOT EXISTS meta (
    key         TEXT PRIMARY KEY,
    value       TEXT NOT NULL
);
"""

_ADDITIVE_COLUMNS: tuple[tuple[str, str], ...] = (
    ("session_id", "INTEGER"),
    ("final_text", "TEXT"),
    ("temple_session_id", "TEXT"),
    ("temple_host", "TEXT"),
    ("temple_cli", "TEXT"),
    ("temple_project", "TEXT"),
    ("context_json", "TEXT"),
    ("repaired_text", "TEXT"),
    ("repair_ms", "REAL"),
    ("repair_model", "TEXT"),
    ("teacher_text", "TEXT"),
    ("teacher_model", "TEXT"),
    ("status", "TEXT DEFAULT 'pending'"),
    ("correction_source", "TEXT"),
    ("reviewed_at", "TEXT"),
    ("review_learned_json", "TEXT"),
    ("teacher_confidence", "REAL"),
)


def iso(ts: float | None) -> str | None:
    return time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(ts)) if ts else None


def resolve_clips_dir(explicit: Path | None, default_dir: Path) -> Path:
    """Shared corpus resolution across engine, teacher, and review CLIs.

    Priority: explicit CLI arg -> $ABRA_CLIPS_DIR -> $ABRA_ENGINE_DIR/clips ->
    `default_dir` (if it already has clips.db) -> `~/.abra/engine/clips` (if it
    has clips.db) -> `default_dir`.
    """
    if explicit is not None:
        return explicit.expanduser()
    env_clips = os.environ.get("ABRA_CLIPS_DIR", "").strip()
    if env_clips:
        return Path(env_clips).expanduser()
    env_engine = os.environ.get("ABRA_ENGINE_DIR", "").strip()
    if env_engine:
        return Path(env_engine).expanduser() / "clips"
    if (default_dir / "clips.db").exists():
        return default_dir
    installed = Path.home() / ".abra" / "engine" / "clips"
    if (installed / "clips.db").exists():
        return installed
    return default_dir


def _chmod_private_db(db_path: Path) -> None:
    if db_path.parent.name in ("clips", ".abra"):
        try:
            os.chmod(db_path.parent, 0o700)
        except OSError:
            pass
    for suffix in ("", "-wal", "-shm"):
        p = Path(f"{db_path}{suffix}")
        if p.exists():
            try:
                os.chmod(p, 0o600)
            except OSError:
                pass


@dataclass(frozen=True)
class ClipRow:
    id: int
    file: str
    started_at: str | None
    duration_s: float
    model: str | None
    transcript: str
    final_text: str
    corrected: str | None
    temple_project: str | None
    context_json: str | None
    teacher_text: str | None
    teacher_model: str | None
    status: str

    def to_dict(self) -> dict:
        return asdict(self)


class Store:
    def __init__(self, save_dir: Path):
        self.save_dir = save_dir
        save_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        self._lock = threading.Lock()
        db_path = save_dir / "clips.db"
        if not db_path.exists():
            fd = os.open(db_path, os.O_CREAT | os.O_RDWR, 0o600)
            os.close(fd)
        self.db = sqlite3.connect(db_path, check_same_thread=False, timeout=15.0)
        self.db.execute("PRAGMA journal_mode=WAL")
        self._migrate()
        _chmod_private_db(db_path)

    def _migrate(self) -> None:
        self.db.executescript(SCHEMA)
        self.db.execute("BEGIN IMMEDIATE")
        try:
            existing = {r[1] for r in self.db.execute("PRAGMA table_info(clips)")}
            for col, col_type in _ADDITIVE_COLUMNS:
                if col not in existing:
                    try:
                        self.db.execute(f"ALTER TABLE clips ADD COLUMN {col} {col_type}")
                    except sqlite3.OperationalError as e:
                        if "duplicate column name" not in str(e).lower():
                            raise
            self.db.execute(
                "INSERT OR IGNORE INTO meta (key, value) VALUES ('corpus_id', ?)",
                (uuid.uuid4().hex,),
            )
            row = self.db.execute("SELECT value FROM meta WHERE key = 'corpus_id'").fetchone()
            self.corpus_id: str = str(row[0]) if row else uuid.uuid4().hex
            self.db.commit()
        except Exception:
            self.db.rollback()
            raise

    def clip_contribution_id(self, clip_id: int) -> str:
        """Globally unique contribution key for `clip_id` in this corpus DB."""
        return f"clip:{self.corpus_id}:{int(clip_id)}"

    def get_reviewed_at(self, clip_id: int) -> str | None:
        with self._lock:
            row = self.db.execute(
                "SELECT reviewed_at FROM clips WHERE id = ?", (clip_id,)
            ).fetchone()
            if row is None or not row[0]:
                return None
            return str(row[0])

    def was_corrected_without_memory(self, clip_id: int) -> bool:
        with self._lock:
            row = self.db.execute(
                "SELECT review_learned_json FROM clips WHERE id = ?", (clip_id,)
            ).fetchone()
            return bool(row and row[0] == '{"memory_disabled":true}')

    def log_session(self, model: str, load_ms: float, warmup_ms: float) -> int:
        with self._lock:
            cur = self.db.execute(
                "INSERT INTO sessions (started_at, model, load_ms, warmup_ms)"
                " VALUES (?,?,?,?)",
                (iso(time.time()), model, load_ms, warmup_ms),
            )
            self.db.commit()
            return int(cur.lastrowid)

    def save_clip(
        self,
        audio: np.ndarray,
        *,
        raw_text: str,
        final_text: str,
        started: float,
        ended: float,
        idle_s: float | None,
        stt_ms: float,
        model_id: str,
        session_id: int | None,
        temple_session_id: str | None = None,
        temple_host: str | None = None,
        temple_cli: str | None = None,
        temple_project: str | None = None,
        context_dict: dict | None = None,
        repaired_text: str | None = None,
        repair_ms: float | None = None,
        repair_model: str | None = None,
    ) -> tuple[int, Path]:
        stamp = time.strftime("%Y%m%d-%H%M%S", time.localtime(started))
        wav_path = self.save_dir / f"{stamp}.wav"
        n = 1
        while wav_path.exists():
            n += 1
            wav_path = self.save_dir / f"{stamp}-{n}.wav"
        sf.write(wav_path, audio, SAMPLE_RATE)
        try:
            os.chmod(wav_path, 0o600)
        except OSError:
            pass
        peak = float(np.abs(audio).max()) if len(audio) else 0.0
        rms = float(np.sqrt((audio ** 2).mean())) if len(audio) else 0.0
        ctx_json = json.dumps(context_dict, ensure_ascii=False) if context_dict else None
        with self._lock:
            cur = self.db.execute(
                """
                INSERT INTO clips (
                    session_id, file, started_at, ended_at, idle_s,
                    duration_s, peak, rms, model, stt_ms, words,
                    transcript, final_text,
                    temple_session_id, temple_host, temple_cli, temple_project,
                    context_json, repaired_text, repair_ms, repair_model, status
                ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'pending')
                """,
                (
                    session_id, wav_path.name, iso(started), iso(ended), idle_s,
                    len(audio) / SAMPLE_RATE, peak, rms, model_id, stt_ms,
                    len(raw_text.split()), raw_text, final_text,
                    temple_session_id, temple_host, temple_cli, temple_project,
                    ctx_json, repaired_text, repair_ms, repair_model,
                ),
            )
            self.db.commit()
            return int(cur.lastrowid), wav_path

    # -- state-guarded learning loop updates -------------------------------

    def mark_user_edit(self, clip_id: int, corrected_text: str) -> bool:
        # Human edits always take precedence over pending, unedited_send, flagged,
        # or an earlier automated teacher_agreed.
        with self._lock:
            cur = self.db.execute(
                """
                UPDATE clips
                SET corrected = ?, status = 'user_edit',
                    correction_source = 'user_edit', reviewed_at = ?
                WHERE id = ? AND COALESCE(status, 'pending') IN ('pending', 'unedited_send', 'flagged', 'teacher_agreed', 'noise', 'low_quality')
                """,
                (corrected_text, iso(time.time()), clip_id),
            )
            self.db.commit()
            return cur.rowcount == 1

    def override_user_edit(self, clip_id: int, corrected_text: str, *, memory_enabled: bool = True) -> bool:
        """Record an explicit human correction from the UI (overrides automated/prior states)."""
        corrected_text = corrected_text.strip()
        if not corrected_text:
            return False
        learned_marker = None if memory_enabled else '{"memory_disabled":true}'
        with self._lock:
            cur = self.db.execute(
                """
                UPDATE clips
                SET corrected = ?, status = 'user_edit',
                    correction_source = 'user_edit', reviewed_at = ?,
                    review_learned_json = ?
                WHERE id = ?
                """,
                (corrected_text, f"{iso(time.time())}:{time.monotonic_ns()}", learned_marker, clip_id),
            )
            self.db.commit()
            return cur.rowcount == 1

    def mark_multi_edit(self, clip_id: int) -> bool:
        with self._lock:
            cur = self.db.execute(
                "UPDATE clips SET status = 'multi_edit' WHERE id = ? AND COALESCE(status, 'pending') = 'pending'",
                (clip_id,),
            )
            self.db.commit()
            return cur.rowcount == 1

    def mark_unedited_send(self, clip_id: int) -> bool:
        with self._lock:
            cur = self.db.execute(
                "UPDATE clips SET status = 'unedited_send' WHERE id = ? AND COALESCE(status, 'pending') = 'pending'",
                (clip_id,),
            )
            self.db.commit()
            return cur.rowcount == 1

    def mark_teacher_result(
        self,
        clip_id: int,
        *,
        teacher_text: str,
        teacher_model: str,
        agreed: bool,
        confidence: float | None = None,
        low_quality: bool = False,
    ) -> bool:
        """Record teacher output ONLY if no human correction has landed meanwhile."""
        if agreed:
            status = "low_quality" if low_quality else "teacher_agreed"
        else:
            status = "flagged"
        with self._lock:
            cur = self.db.execute(
                """
                UPDATE clips
                SET teacher_text = ?, teacher_model = ?, status = ?, teacher_confidence = ?
                WHERE id = ?
                  AND corrected IS NULL
                  AND COALESCE(status, 'pending') IN ('pending', 'unedited_send')
                """,
                (teacher_text, teacher_model, status, confidence, clip_id),
            )
            self.db.commit()
            return cur.rowcount == 1

    def mark_noise(
        self,
        clip_id: int,
        *,
        teacher_model: str,
        clean_prob: float | None = None,
    ) -> bool:
        """Mark an unreviewed clip as non-speech noise (excluded from LoRA training)."""
        with self._lock:
            cur = self.db.execute(
                """
                UPDATE clips
                SET teacher_model = ?, status = 'noise', teacher_confidence = ?
                WHERE id = ?
                  AND corrected IS NULL
                  AND COALESCE(status, 'pending') IN ('pending', 'unedited_send')
                """,
                (teacher_model, clean_prob, clip_id),
            )
            self.db.commit()
            return cur.rowcount == 1

    def resolve_flagged(
        self,
        clip_id: int,
        *,
        corrected_text: str | None,
        decision: str,
    ) -> str | None:
        """Resolve a flagged row ONLY if it is still flagged (prevents stale overwrites).

        Returns the `reviewed_at` revision token when applied (truthy), or `None`
        if the clip was already decided elsewhere.
        """
        if decision not in ("teacher_approved", "rejected", "user_edit"):
            raise ValueError(f"invalid decision: {decision!r}")
        rev = f"{iso(time.time())}:{time.monotonic_ns()}"
        with self._lock:
            cur = self.db.execute(
                """
                UPDATE clips
                SET corrected = CASE WHEN ? IS NOT NULL THEN ? ELSE corrected END,
                    status = ?,
                    correction_source = ?,
                    reviewed_at = ?,
                    review_learned_json = NULL
                WHERE id = ? AND status = 'flagged'
                """,
                (corrected_text, corrected_text, decision, decision, rev, clip_id),
            )
            self.db.commit()
            return rev if cur.rowcount == 1 else None

    def set_review_learned(
        self,
        clip_id: int,
        *,
        reviewed_at: str,
        entries: list[tuple[str, str, str]],
    ) -> bool:
        """Persist exact `(heard, corrected, context_hint)` memory entries recorded by this decision."""
        payload = json.dumps([[h, c, hint] for h, c, hint in entries], ensure_ascii=False)
        with self._lock:
            cur = self.db.execute(
                "UPDATE clips SET review_learned_json = ? WHERE id = ? AND reviewed_at = ?",
                (payload, clip_id, reviewed_at),
            )
            self.db.commit()
            return cur.rowcount == 1

    def reopen_review(
        self,
        clip_id: int,
        *,
        expected_reviewed_at: str,
    ) -> tuple[ClipRow, list[tuple[str, str, str]]] | None:
        """Undo a review decision atomically, returning `(pre_undo_row, learned_entries)`.

        Requires the exact `expected_reviewed_at` revision token returned by
        `resolve_flagged` so an old Undo action can never erase a newer History edit.
        """
        rev = (expected_reviewed_at or "").strip()
        if not rev:
            raise ValueError("expected_reviewed_at is required to undo a review decision")
        with self._lock:
            where = (
                "id = ? AND status IN ('teacher_approved', 'user_edit', 'rejected')"
                " AND teacher_text IS NOT NULL AND reviewed_at = ?"
            )
            params = (clip_id, rev)
            row_t = self.db.execute(
                f"""
                SELECT id, file, started_at, COALESCE(duration_s, 0.0), model,
                       COALESCE(transcript, ''), COALESCE(final_text, transcript, ''),
                       corrected, temple_project, context_json,
                       teacher_text, teacher_model, COALESCE(status, 'pending'),
                       review_learned_json
                FROM clips
                WHERE {where}
                """,
                params,
            ).fetchone()
            if row_t is None:
                return None
            prior = ClipRow(*row_t[:-1])
            learned_raw = row_t[-1]
            learned: list[tuple[str, str, str]] = []
            if learned_raw:
                try:
                    parsed = json.loads(learned_raw)
                    if isinstance(parsed, list):
                        for item in parsed:
                            if isinstance(item, list) and len(item) == 3:
                                learned.append((str(item[0]), str(item[1]), str(item[2])))
                except json.JSONDecodeError:
                    learned = []
            cur = self.db.execute(
                f"""
                UPDATE clips
                SET status = 'flagged',
                    corrected = NULL,
                    correction_source = NULL,
                    reviewed_at = NULL,
                    review_learned_json = NULL
                WHERE {where}
                """,
                params,
            )
            self.db.commit()
            return (prior, learned) if cur.rowcount == 1 else None

    # -- queries -----------------------------------------------------------

    def _select_rows(
        self,
        where: str,
        params: tuple = (),
        limit: int = 50,
        offset: int = 0,
    ) -> list[ClipRow]:
        with self._lock:
            cur = self.db.execute(
                f"""
                SELECT id, file, started_at, COALESCE(duration_s, 0.0), model,
                       COALESCE(transcript, ''), COALESCE(final_text, transcript, ''),
                       corrected, temple_project, context_json,
                       teacher_text, teacher_model, COALESCE(status, 'pending')
                FROM clips
                WHERE {where}
                ORDER BY id DESC
                LIMIT ? OFFSET ?
                """,
                (*params, limit, max(0, int(offset))),
            )
            return [ClipRow(*r) for r in cur.fetchall()]

    def audio_path_for(self, filename: str) -> str:
        """Return absolute path to clip WAV if present on disk, else empty string."""
        if not filename:
            return ""
        p = self.save_dir / filename
        return str(p) if p.exists() else ""

    def list_for_teacher(self, *, limit: int = 20, include_pending: bool = True) -> list[ClipRow]:
        statuses = "('unedited_send', 'pending')" if include_pending else "('unedited_send')"
        return self._select_rows(
            f"teacher_text IS NULL AND corrected IS NULL AND COALESCE(duration_s, 0) >= 1.0"
            f" AND COALESCE(status, 'pending') IN {statuses}",
            limit=limit,
        )

    def get_clip(self, clip_id: int) -> ClipRow | None:
        rows = self._select_rows("id = ?", (clip_id,), limit=1)
        return rows[0] if rows else None

    def list_recent(
        self,
        *,
        limit: int = 100,
        before_id: int | None = None,
        query: str = "",
    ) -> list[dict]:
        """Return recent non-empty clips as snake_case dicts for UI display."""
        # Allow 501 so callers requesting max page size 500 with +1 lookahead keep next_cursor.
        limit = max(1, min(int(limit), 501))
        clauses = ["trim(COALESCE(final_text, transcript, '')) != ''"]
        params: list[object] = []
        if before_id is not None:
            clauses.append("id < ?")
            params.append(int(before_id))
        q = query.strip().lower()
        if q:
            like = f"%{q}%"
            clauses.append(
                "(lower(COALESCE(final_text, '')) LIKE ? "
                "OR lower(COALESCE(transcript, '')) LIKE ? "
                "OR lower(COALESCE(corrected, '')) LIKE ?)"
            )
            params.extend([like, like, like])
        where = " AND ".join(clauses)
        with self._lock:
            rows = self.db.execute(
                f"""
                SELECT id, COALESCE(file, ''), started_at, COALESCE(duration_s, 0.0),
                       COALESCE(stt_ms, 0.0), COALESCE(repair_ms, 0.0), COALESCE(transcript, ''),
                       COALESCE(final_text, transcript, ''), corrected,
                       COALESCE(status, 'pending'), repaired_text, COALESCE(temple_project, '')
                FROM clips
                WHERE {where}
                ORDER BY id DESC
                LIMIT ?
                """,
                (*params, limit),
            ).fetchall()
        out: list[dict] = []
        for cid, fname, started_at, dur, stt_ms, rep_ms, raw_t, fin_t, corr, status, rep_t, proj in rows:
            item: dict[str, object] = {
                "clip_id": int(cid),
                "file": str(fname),
                "started_at": str(started_at or ""),
                "duration_s": round(float(dur), 2),
                "stt_ms": round(float(stt_ms), 1),
                "repair_ms": round(float(rep_ms), 1),
                "raw_text": str(raw_t),
                "final_text": str(fin_t),
                "corrected": str(corr) if corr is not None else "",
                "status": str(status),
                "repaired": bool(rep_t and rep_t != raw_t),
                "project": Path(proj).name if proj else "",
            }
            ap = self.audio_path_for(str(fname))
            if ap:
                item["audio_path"] = ap
            out.append(item)
        return out

    def count_recent(self, *, query: str = "") -> int:
        clauses = ["trim(COALESCE(final_text, transcript, '')) != ''"]
        params: list[object] = []
        q = query.strip().lower()
        if q:
            like = f"%{q}%"
            clauses.append(
                "(lower(COALESCE(final_text, '')) LIKE ? "
                "OR lower(COALESCE(transcript, '')) LIKE ? "
                "OR lower(COALESCE(corrected, '')) LIKE ?)"
            )
            params.extend([like, like, like])
        where = " AND ".join(clauses)
        with self._lock:
            row = self.db.execute(f"SELECT COUNT(*) FROM clips WHERE {where}", tuple(params)).fetchone()
        return int(row[0]) if row else 0

    def _flagged_where(
        self,
        *,
        before_id: int | None = None,
        project: str = "",
        query: str = "",
    ) -> tuple[str, tuple]:
        clauses = ["status = 'flagged'"]
        params: list[object] = []
        if before_id is not None:
            clauses.append("id < ?")
            params.append(int(before_id))
        proj = project.strip()
        if proj:
            clauses.append("(temple_project = ? OR temple_project LIKE ?)")
            params.extend([proj, f"%/{proj}"])
        q = query.strip().lower()
        if q:
            like = f"%{q}%"
            clauses.append(
                "(lower(COALESCE(final_text, '')) LIKE ? OR lower(COALESCE(teacher_text, '')) LIKE ?)"
            )
            params.extend([like, like])
        return " AND ".join(clauses), tuple(params)

    def list_flagged(
        self,
        *,
        limit: int = 500,
        before_id: int | None = None,
        offset: int = 0,
        project: str = "",
        query: str = "",
    ) -> list[ClipRow]:
        where, params = self._flagged_where(before_id=before_id, project=project, query=query)
        # Allow 1001 so callers requesting max page size 1000 with +1 lookahead keep next_cursor.
        return self._select_rows(where, params, limit=max(1, min(int(limit), 1001)), offset=offset)

    def count_flagged(self, *, project: str = "", query: str = "") -> int:
        where, params = self._flagged_where(project=project, query=query)
        with self._lock:
            row = self.db.execute(f"SELECT COUNT(*) FROM clips WHERE {where}", params).fetchone()
        return int(row[0]) if row else 0

    def list_flagged_project_counts(self) -> list[dict[str, object]]:
        with self._lock:
            rows = self.db.execute(
                "SELECT COALESCE(temple_project, ''), COUNT(*) FROM clips WHERE status = 'flagged' GROUP BY COALESCE(temple_project, '')"
            ).fetchall()
        counts: dict[str, int] = {}
        for raw_proj, cnt in rows:
            name = Path(raw_proj).name if raw_proj else ""
            counts[name] = counts.get(name, 0) + int(cnt)
        return [
            {"name": k, "count": v}
            for k, v in sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))
        ]

    def count_by_status(self) -> dict[str, int]:
        with self._lock:
            rows = self.db.execute(
                "SELECT COALESCE(status, 'pending'), COUNT(*) FROM clips GROUP BY COALESCE(status, 'pending')"
            ).fetchall()
        return {str(k): int(v) for k, v in rows}

    def close(self) -> None:
        with self._lock:
            self.db.close()
