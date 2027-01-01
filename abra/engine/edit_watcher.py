"""Signal A: Passive real-edit watcher for Temple sessions.

After Abra pastes `final_text` into a frontmost Temple session, this watcher
observes the session's transcript file (from the byte offset recorded right
before paste) for the next submitted user message.

Key invariants:
- Anti-poisoning: identical unedited sends are marked `unedited_send` and NEVER
  treated as verified ground truth.
- Real edits (substitutions, insertions like "not", deletions, or proper-noun
  case fixes) ALWAYS save `corrected`, even if no compact memory pair is extracted.
- Multiple dictations pasted into the same prompt (holding Fn twice before Enter)
  are combined and matched together instead of overwriting earlier pending clips.
- Privacy: stderr logs never print raw correction text.
"""

from __future__ import annotations

import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from .context import ContextSnapshot, read_transcript_turns_with_offsets
from .memory import (
    CorrectionMemory,
    extract_diff_pairs,
    is_plausible_asr_pair,
    normalize_words,
    similarity_ratio,
)
from .store import Store

_POLL_INTERVAL_S = 1.5


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


@dataclass
class PendingWatch:
    clip_id: int
    final_text: str
    cli: str
    project: str
    transcript_path: Path
    start_offset: int
    deadline: float


def classify_submission(pasted: str, submitted: str) -> tuple[str, list[tuple[str, str]]]:
    """Classify a submitted user message relative to what Abra pasted.

    Returns `(kind, diff_pairs)`:
    - `("unedited_send", [])` — identical words & casing; user hit Enter without editing
    - `("user_edit", pairs)`  — same message with real edits (`pairs` may be empty
                                for pure insertions/deletions like adding "not")
    - `("unrelated", [])`     — user typed a completely different message
    """
    pasted_words = normalize_words(pasted)
    sub_words = normalize_words(submitted)
    if not pasted_words or not sub_words:
        return ("unrelated", [])

    if pasted_words == sub_words:
        # Check for meaningful casing fixes (e.g. "temple" -> "Temple", "api" -> "API")
        if pasted.strip() != submitted.strip():
            pairs = extract_diff_pairs(pasted, submitted)
            if pairs:
                return ("user_edit", pairs)
        return ("unedited_send", [])

    # Single-word clips (e.g. "clot" -> "Claude"): word similarity is 0.0 even for a valid fix.
    if len(pasted_words) == 1 and len(sub_words) == 1:
        p, s = pasted_words[0], sub_words[0]
        pairs = extract_diff_pairs(pasted, submitted)
        if pairs:
            return ("user_edit", pairs)
        # Character similarity still detects a non-phonetic human edit for clip ground truth
        # without polluting personal memory with an implausible pair.
        char_sim = similarity_ratio(" ".join(p), " ".join(s))
        if char_sim >= 0.4:
            return ("user_edit", [])
        return ("unrelated", [])

    # If the user typed much more text around an unedited clip, don't misclassify it.
    if len(sub_words) > len(pasted_words) * 1.8:
        if " ".join(pasted_words) in " ".join(sub_words):
            return ("unedited_send", [])
        return ("unrelated", [])

    sim = similarity_ratio(pasted, submitted)
    if sim < 0.45:
        return ("unrelated", [])

    # Any real word difference above the similarity threshold (including inserting "not"
    # or deleting a misheard word) is a genuine human edit, even if pairs is empty.
    pairs = extract_diff_pairs(pasted, submitted)
    return ("user_edit", pairs)


class EditWatcher:
    """Watches pending pastes per Temple session transcript without busy-spinning."""

    def __init__(
        self,
        store: Store | None,
        memory: CorrectionMemory | None,
        *,
        timeout_s: int = 120,
        poll_interval_s: float = _POLL_INTERVAL_S,
        on_learned: Callable[[int, list[tuple[str, str]]], None] | None = None,
    ):
        self._store = store
        self._memory = memory
        self._timeout_s = timeout_s
        self._poll_interval_s = poll_interval_s
        self._on_learned = on_learned
        self._lock = threading.Lock()
        self._poll_lock = threading.Lock()
        self._watches: dict[Path, list[PendingWatch]] = {}
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def snapshot_offset(self, context: ContextSnapshot | None) -> int | None:
        """Record transcript byte size right before paste so we only inspect new turns."""
        if not context or not context.transcript_path:
            return None
        p = Path(context.transcript_path)
        try:
            return p.stat().st_size
        except OSError:
            return None

    def watch(
        self,
        *,
        clip_id: int,
        final_text: str,
        context: ContextSnapshot | None,
        start_offset: int | None,
    ) -> bool:
        """Register a pasted clip to watch against the next submitted user message."""
        if not self._store or not context or not context.transcript_path or start_offset is None:
            return False
        path = Path(context.transcript_path)
        if not path.exists():
            return False

        watch = PendingWatch(
            clip_id=clip_id,
            final_text=final_text,
            cli=context.cli,
            project=context.project,
            transcript_path=path,
            start_offset=start_offset,
            deadline=time.monotonic() + self._timeout_s,
        )
        with self._lock:
            self._watches.setdefault(path, []).append(watch)
            if self._thread is None or not self._thread.is_alive():
                self._thread = threading.Thread(
                    target=self._loop, daemon=True, name="abra-edit-watcher"
                )
                self._thread.start()
        return True

    def unwatch(self, clip_id: int) -> bool:
        """Cancel an active watch (e.g. when the user undoes a paste by voice)."""
        removed = False
        with self._lock:
            for path in list(self._watches.keys()):
                ws = self._watches[path]
                kept = [w for w in ws if w.clip_id != clip_id]
                if len(kept) != len(ws):
                    removed = True
                if kept:
                    self._watches[path] = kept
                else:
                    self._watches.pop(path, None)
        return removed

    def cancel_and_sync(self, clip_id: int) -> bool:
        """Unwatch `clip_id` and wait for any in-flight poll to finish writing.

        Guarantees an explicit History edit never races with an in-progress
        watcher poll committing a passive observation to store/memory.
        """
        removed = self.unwatch(clip_id)
        with self._poll_lock:
            pass
        return removed

    def poll_once(self) -> int:
        """Check all active watches once (also directly callable in tests). Returns resolved count."""
        with self._poll_lock:
            return self._poll_once_locked()

    def _poll_once_locked(self) -> int:
        now = time.monotonic()
        with self._lock:
            snapshot = {p: list(ws) for p, ws in self._watches.items()}

        resolved = 0
        consumed: dict[Path, set[int]] = {}
        for path, watches in snapshot.items():
            live = [w for w in watches if now <= w.deadline]
            expired_ids = {w.clip_id for w in watches if now > w.deadline}
            if expired_ids:
                consumed.setdefault(path, set()).update(expired_ids)
            if not live:
                continue

            try:
                size = path.stat().st_size
            except OSError:
                consumed.setdefault(path, set()).update(w.clip_id for w in live)
                continue

            min_offset = min(w.start_offset for w in live)
            if size <= min_offset:
                continue

            # Read ALL new turns with byte offsets so a clip pasted AFTER an earlier
            # submission is never matched against that older submission.
            turns = read_transcript_turns_with_offsets(
                path, live[0].cli, since_offset=min_offset
            )
            user_turns = [(txt, end_off) for role, txt, end_off in turns if role == "user"]
            if not user_turns:
                continue

            submitted, sub_end_off = user_turns[0]
            eligible = [w for w in live if w.start_offset < sub_end_off]
            if not eligible:
                continue
            consumed.setdefault(path, set()).update(w.clip_id for w in eligible)

            candidates: list[list[PendingWatch]] = [
                eligible[k:] for k in range(len(eligible) - 1, -1, -1)
            ]
            for w in reversed(eligible[:-1]):
                candidates.append([w])

            best: tuple[float, list[PendingWatch], str, list[tuple[str, str]]] | None = None
            for subset in candidates:
                combined = " ".join(w.final_text for w in subset)
                kind, pairs = classify_submission(combined, submitted)
                if kind == "unrelated":
                    continue
                sim = similarity_ratio(combined, submitted)
                # Prefer higher similarity; on ties prefer single-clip exact matches.
                if best is None or sim > best[0]:
                    best = (sim, subset, kind, pairs)

            if best is not None:
                _, subset, kind, pairs = best
                subset_ids = {w.clip_id for w in subset}
                # Atomically verify and claim the watched clips under lock so an
                # in-flight `unwatch()` (`paste_cancel`) can never race with store/memory writes.
                with self._lock:
                    cur_ws = self._watches.get(path, [])
                    live_ids = {w.clip_id for w in cur_ws}
                    if not subset_ids <= live_ids:
                        continue
                    remaining = [w for w in cur_ws if w.clip_id not in subset_ids]
                    if remaining:
                        self._watches[path] = remaining
                    else:
                        self._watches.pop(path, None)

                if len(subset) == 1:
                    w = subset[0]
                    if kind == "unedited_send" and self._store:
                        self._store.mark_unedited_send(w.clip_id)
                        resolved += 1
                    elif kind == "user_edit" and self._store:
                        if self._store.mark_user_edit(w.clip_id, submitted):
                            if self._memory and pairs:
                                proj_hint = Path(w.project).name if w.project else ""
                                did = self._store.clip_contribution_id(w.clip_id)
                                for heard, corrected in pairs:
                                    self._memory.record(
                                        heard,
                                        corrected,
                                        context_hint=proj_hint,
                                        source="user_edit",
                                        decision_id=did,
                                    )
                            _log(f"learned {len(pairs)} correction(s) from clip #{w.clip_id}")
                            if self._on_learned:
                                self._on_learned(w.clip_id, pairs)
                            resolved += 1
                else:
                    if kind == "unedited_send" and self._store:
                        for w in subset:
                            self._store.mark_multi_edit(w.clip_id)
                        resolved += len(subset)
                    elif kind == "user_edit" and self._store:
                        if self._memory and pairs:
                            proj_hint = Path(subset[0].project).name if subset[0].project else ""
                            multi_did = (
                                f"multi:{self._store.corpus_id}:"
                                + ",".join(str(w.clip_id) for w in subset)
                            )
                            for heard, corrected in pairs:
                                self._memory.record(
                                    heard,
                                    corrected,
                                    context_hint=proj_hint,
                                    source="user_edit",
                                    decision_id=multi_did,
                                )
                            _log(f"learned {len(pairs)} correction(s) from multi-clip submission")
                            if self._on_learned:
                                self._on_learned(subset[-1].clip_id, pairs)
                        for w in subset:
                            self._store.mark_multi_edit(w.clip_id)
                        resolved += len(subset)

        if consumed:
            with self._lock:
                for path, ids in consumed.items():
                    cur = self._watches.get(path)
                    if not cur:
                        continue
                    remaining = [w for w in cur if w.clip_id not in ids]
                    if remaining:
                        self._watches[path] = remaining
                    else:
                        self._watches.pop(path, None)
        return resolved

    def _loop(self) -> None:
        while not self._stop.is_set():
            with self._lock:
                has_work = bool(self._watches)
            if not has_work:
                return
            try:
                self.poll_once()
            except Exception as e:
                _log(f"edit_watcher error: {e}")
            self._stop.wait(self._poll_interval_s)

    def stop(self) -> None:
        self._stop.set()
