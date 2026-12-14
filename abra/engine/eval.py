"""Verified corpus export, Word Error Rate (WER), and LoRA promotion gate.

Invariants:
- Only verified clips (`user_edit`, `teacher_approved`, `teacher_agreed`) ever enter
  fine-tuning or evaluation. Unreviewed `pending`, `unedited_send`, `flagged`, and
  `rejected` clips are strictly excluded.
- Holdout membership is assigned by a stable per-clip hash (`seed:clip_id`), so a
  clip assigned to validation stays in validation as the corpus grows and earlier
  training clips never leak into later holdout evaluations.
- Promotion requires a strict held-out WER reduction over the current incumbent
  (base model or currently active adapter) with zero increase in empty predictions.
"""

from __future__ import annotations

import hashlib
import re
import sqlite3
import unicodedata
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Sequence

# Match Unicode words (letters/digits with optional internal apostrophe) OR single CJK ideographs/kana
_CJK_RANGE = r"\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff"
_WER_TOKEN_RE = re.compile(
    rf"[{_CJK_RANGE}]|[^\W_{_CJK_RANGE}]+(?:'[^\W_{_CJK_RANGE}]+)*",
    re.UNICODE,
)

CORRECTION_STATUSES = frozenset({"user_edit", "teacher_approved"})
VERIFIED_STATUSES = frozenset({"user_edit", "teacher_approved", "teacher_agreed"})


def normalize_for_wer(text: str) -> list[str]:
    """Normalize Unicode text (including curly apostrophes and CJK) into word/char tokens."""
    norm = unicodedata.normalize("NFKC", text or "")
    norm = norm.replace("\u2019", "'").replace("\u2018", "'").lower()
    return _WER_TOKEN_RE.findall(norm)


def word_edit_distance(ref: Sequence[str], hyp: Sequence[str]) -> int:
    """Compute word-level Levenshtein distance between `ref` and `hyp`."""
    m, n = len(ref), len(hyp)
    if m == 0:
        return n
    if n == 0:
        return m
    prev = list(range(n + 1))
    for i in range(1, m + 1):
        curr = [i] + [0] * n
        r_tok = ref[i - 1]
        for j in range(1, n + 1):
            cost = 0 if r_tok == hyp[j - 1] else 1
            curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
        prev = curr
    return prev[n]


@dataclass(frozen=True)
class WerMetrics:
    wer: float
    total_clips: int
    total_ref_words: int
    total_edits: int
    empty_hyps: int
    exact_matches: int

    def to_dict(self) -> dict:
        return {
            **asdict(self),
            "wer": round(self.wer, 5),
        }


def compute_wer(refs: Sequence[str], hyps: Sequence[str]) -> WerMetrics:
    """Compute corpus-level WER across aligned `(ref, hyp)` string pairs."""
    if len(refs) != len(hyps):
        raise ValueError(f"refs ({len(refs)}) and hyps ({len(hyps)}) must have the same length")
    total_ref_words = 0
    total_edits = 0
    empty_hyps = 0
    exact_matches = 0
    for r, h in zip(refs, hyps):
        r_toks = normalize_for_wer(r)
        h_toks = normalize_for_wer(h)
        if not h_toks and r_toks:
            empty_hyps += 1
        if r_toks == h_toks:
            exact_matches += 1
        total_ref_words += len(r_toks)
        total_edits += word_edit_distance(r_toks, h_toks)

    wer = (total_edits / total_ref_words) if total_ref_words > 0 else 1.0
    return WerMetrics(
        wer=wer,
        total_clips=len(refs),
        total_ref_words=total_ref_words,
        total_edits=total_edits,
        empty_hyps=empty_hyps,
        exact_matches=exact_matches,
    )


def should_promote(
    incumbent: WerMetrics,
    candidate: WerMetrics,
    *,
    min_relative_gain: float = 0.0,
    max_empty_increase: int = 0,
) -> tuple[bool, str]:
    """Decide whether `candidate` passes the held-out WER promotion gate vs `incumbent`."""
    if candidate.total_clips == 0 or candidate.total_ref_words == 0 or incumbent.total_ref_words == 0:
        return False, "unscorable validation set (zero reference tokens)"
    if candidate.empty_hyps > incumbent.empty_hyps + max_empty_increase:
        return (
            False,
            f"degenerate predictions increased (empty_hyps {incumbent.empty_hyps} -> {candidate.empty_hyps})",
        )
    if candidate.wer >= incumbent.wer:
        return (
            False,
            f"held-out WER did not improve ({incumbent.wer:.4f} -> {candidate.wer:.4f})",
        )
    if min_relative_gain > 0.0 and incumbent.wer > 0.0:
        rel_gain = (incumbent.wer - candidate.wer) / incumbent.wer
        if rel_gain < min_relative_gain:
            return (
                False,
                f"relative WER gain {rel_gain:.3f} below threshold {min_relative_gain:.3f}",
            )
    return True, f"held-out WER improved ({incumbent.wer:.4f} -> {candidate.wer:.4f})"


@dataclass(frozen=True)
class VerifiedClip:
    clip_id: int
    wav_path: Path
    target_text: str
    source_status: str
    duration_s: float
    weight: int


@dataclass(frozen=True)
class DatasetSplit:
    train: list[VerifiedClip]
    val: list[VerifiedClip]
    excluded_counts: dict[str, int]

    @property
    def total_verified(self) -> int:
        return len(self.train) + len(self.val)


def _clip_hash_unit(clip_id: int, seed: int) -> float:
    """Stable `[0.0, 1.0)` hash for `(seed, clip_id)` independent of corpus size."""
    digest = hashlib.sha256(f"{seed}:{clip_id}".encode("utf-8")).digest()
    val = int.from_bytes(digest[:8], "big")
    return val / float(1 << 64)


def _stable_hash_split(
    items: list[VerifiedClip], val_fraction: float, seed: int
) -> tuple[list[VerifiedClip], list[VerifiedClip]]:
    """Assign clips to persistent train/val sets via stable per-clip hashing.

    Because each clip's holdout membership depends ONLY on `(seed, clip_id)`, growing
    the corpus never moves previously trained clips into the validation set.
    """
    if not items:
        return [], []
    if len(items) == 1:
        return list(items), []

    train: list[VerifiedClip] = []
    val: list[VerifiedClip] = []
    for clip in items:
        if _clip_hash_unit(clip.clip_id, seed) < val_fraction:
            val.append(clip)
        else:
            train.append(clip)

    # For very small test corpora where hash landed everything on one side, pick deterministically
    # by lowest/highest hash so both train and val are non-empty.
    if not val and len(train) >= 2:
        train.sort(key=lambda c: _clip_hash_unit(c.clip_id, seed))
        val.append(train.pop(0))
    elif not train and len(val) >= 2:
        val.sort(key=lambda c: _clip_hash_unit(c.clip_id, seed))
        train.append(val.pop())

    return train, val


def export_verified_dataset(
    clips_dir: Path,
    *,
    val_fraction: float = 0.2,
    seed: int = 42,
    min_duration_s: float = 0.4,
    max_duration_s: float = 30.0,
    correction_weight: int = 2,
) -> DatasetSplit:
    """Read `clips.db` read-only and return persistent train/val splits of verified clips."""
    clips_dir = Path(clips_dir).expanduser()
    db_path = clips_dir / "clips.db"
    if not db_path.is_file():
        return DatasetSplit(train=[], val=[], excluded_counts={})

    con = sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True)
    try:
        cols = {r[1] for r in con.execute("PRAGMA table_info(clips)")}
        if "status" not in cols:
            return DatasetSplit(train=[], val=[], excluded_counts={})
        rows = con.execute(
            """
            SELECT id, file, duration_s, COALESCE(status, 'pending') AS status,
                   corrected, final_text, teacher_text
            FROM clips
            ORDER BY id ASC
            """
        ).fetchall()
    finally:
        con.close()

    verified: list[VerifiedClip] = []
    excluded: dict[str, int] = {}

    for cid, fname, dur, status, corrected, final_text, teacher_text in rows:
        if status not in VERIFIED_STATUSES:
            excluded[status] = excluded.get(status, 0) + 1
            continue

        if status in CORRECTION_STATUSES:
            target = (corrected or "").strip()
        else:
            # teacher_agreed: verified agreement between live output and Shadow Teacher
            target = (corrected or final_text or teacher_text or "").strip()

        if not target:
            excluded["empty_target"] = excluded.get("empty_target", 0) + 1
            continue

        dur_val = float(dur or 0.0)
        if dur_val < min_duration_s or dur_val > max_duration_s:
            excluded["duration_out_of_range"] = excluded.get("duration_out_of_range", 0) + 1
            continue

        wav_path = clips_dir / str(fname)
        if not wav_path.is_file():
            excluded["missing_wav"] = excluded.get("missing_wav", 0) + 1
            continue

        weight = max(1, int(correction_weight)) if status in CORRECTION_STATUSES else 1
        verified.append(
            VerifiedClip(
                clip_id=int(cid),
                wav_path=wav_path,
                target_text=target,
                source_status=str(status),
                duration_s=dur_val,
                weight=weight,
            )
        )

    train, val = _stable_hash_split(verified, val_fraction=val_fraction, seed=seed)
    return DatasetSplit(train=train, val=val, excluded_counts=excluded)
