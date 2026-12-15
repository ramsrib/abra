"""Local pause-chunked streaming STT (`StreamSession`).

Cuts post-release latency on longer (10-30s) dictations from ~1-1.5s down to
~200-300ms while keeping STT 100% local on the user's Mac (so personal LoRA
adapters and local privacy still apply):

1. While the hotkey is held, the shell streams 16kHz mono float32 chunks via
   `feed(chunk)`. The full raw audio is preserved untouched for `clips.db`,
   Signal B Shadow Teacher, and LoRA fine-tuning.
2. A lightweight energy-based pause detector (pure numpy, ~0.1ms/chunk) watches
   for natural >=400ms pauses after >=2.0s of speech (or a 10s max segment cap)
   and dispatches finished segments to a single background MLX worker thread
   while the user keeps speaking.
3. On key release (`finish()`), only the short final tail needs transcribing;
   completed segments + tail are joined and passed into the normal Engine
   pipeline (Dictionary -> Repair -> Store -> EditWatcher).
"""

from __future__ import annotations

import queue
import sys
import threading
import time
from dataclasses import dataclass
from typing import Callable

import numpy as np

from .stt import SAMPLE_RATE

_FRAME_SAMPLES = int(SAMPLE_RATE * 0.05)  # 50 ms frames (800 samples)


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


@dataclass(frozen=True)
class StreamResult:
    audio: np.ndarray
    raw_text: str
    tail_stt_ms: float
    segments_count: int


class StreamSession:
    """Pause-chunked local streaming session over any `SttBackend`."""

    def __init__(
        self,
        transcribe_fn: Callable[[np.ndarray], str],
        *,
        started: float | None = None,
        min_segment_s: float = 2.0,
        pause_s: float = 0.40,
        max_segment_s: float = 10.0,
        speech_rms: float = 0.012,
        silence_rms: float = 0.008,
    ):
        self._transcribe_fn = transcribe_fn
        self.started = started if started is not None else time.time()
        self._min_segment_samples = int(min_segment_s * SAMPLE_RATE)
        self._pause_frames = max(1, int(round(pause_s / 0.05)))
        self._max_segment_samples = int(max_segment_s * SAMPLE_RATE)
        self._speech_rms = speech_rms
        self._silence_rms = silence_rms

        self._all_chunks: list[np.ndarray] = []
        self._total_samples = 0
        self._max_total_samples = 300 * SAMPLE_RATE  # 5 min safety cap
        self._pending: list[np.ndarray] = []
        self._pending_samples = 0
        self._rms_carry = np.zeros(0, dtype=np.float32)
        self._has_speech = False
        self._silence_run = 0
        self._segments_submitted = 0
        self._segment_texts: list[str] = []
        self._error: Exception | None = None
        self._closed = False
        self._aborted = threading.Event()

        self._q: queue.Queue[np.ndarray | None] = queue.Queue()
        self._worker = threading.Thread(
            target=self._run_worker, daemon=True, name="abra-stream-stt"
        )
        self._worker.start()

    @property
    def segments_done(self) -> int:
        return len(self._segment_texts)

    def _run_worker(self) -> None:
        while True:
            seg = self._q.get()
            if seg is None:
                return
            if self._aborted.is_set():
                continue
            try:
                txt = self._transcribe_fn(seg).strip()
                if txt:
                    self._segment_texts.append(txt)
            except Exception as e:
                self._error = e
                _log(f"stream: background segment error — {e}")

    def _flush_pending_segment(self) -> None:
        if not self._pending:
            return
        seg = np.concatenate(self._pending).astype(np.float32, copy=False)
        self._pending = []
        self._pending_samples = 0
        self._rms_carry = np.zeros(0, dtype=np.float32)
        self._has_speech = False
        self._silence_run = 0
        self._segments_submitted += 1
        self._q.put(seg)

    def feed(self, chunk: np.ndarray) -> int:
        """Append a 16kHz float32 audio chunk; returns count of completed segments."""
        if self._closed:
            return len(self._segment_texts)
        arr = np.asarray(chunk, dtype=np.float32)
        if arr.ndim > 1:
            arr = arr[:, 0]
        if len(arr) == 0:
            return len(self._segment_texts)
        if self._total_samples + len(arr) > self._max_total_samples:
            raise ValueError("stream audio exceeded 5-minute safety limit")

        self._all_chunks.append(arr)
        self._total_samples += len(arr)

        # Scan exact 50ms frames across chunk boundaries and split right at pause/cap
        carry_len = len(self._rms_carry)
        scan = np.concatenate((self._rms_carry, arr)) if carry_len else arr
        pending_before_arr = self._pending_samples
        arr_consumed = 0
        offset = 0
        n = len(scan)
        while offset + _FRAME_SAMPLES <= n:
            frame = scan[offset : offset + _FRAME_SAMPLES]
            rms = float(np.sqrt(np.mean(frame * frame)))
            if rms >= self._speech_rms:
                self._has_speech = True
                self._silence_run = 0
            elif rms < self._silence_rms and self._has_speech:
                self._silence_run += 1
            else:
                self._silence_run = 0
            offset += _FRAME_SAMPLES

            in_arr = offset - carry_len
            seg_samples = pending_before_arr + (in_arr - arr_consumed)
            hit_pause = (
                self._has_speech
                and seg_samples >= self._min_segment_samples
                and self._silence_run >= self._pause_frames
            )
            hit_cap = self._has_speech and seg_samples >= self._max_segment_samples
            if hit_pause or hit_cap:
                if in_arr > arr_consumed:
                    self._pending.append(arr[arr_consumed:in_arr])
                    self._pending_samples += in_arr - arr_consumed
                self._flush_pending_segment()
                arr_consumed = in_arr
                pending_before_arr = 0

        if arr_consumed < len(arr):
            rem = arr[arr_consumed:]
            self._pending.append(rem)
            self._pending_samples += len(rem)
        self._rms_carry = scan[offset:]

        return len(self._segment_texts)

    def finish(self) -> StreamResult:
        """Finalize stream: wait for pre-transcribed segments and transcribe only the tail."""
        self._closed = True
        full_audio = (
            np.concatenate(self._all_chunks).astype(np.float32, copy=False)
            if self._all_chunks
            else np.zeros(0, dtype=np.float32)
        )
        tail = (
            np.concatenate(self._pending).astype(np.float32, copy=False)
            if self._pending
            else np.zeros(0, dtype=np.float32)
        )
        self._pending = []
        self._pending_samples = 0
        self._rms_carry = np.zeros(0, dtype=np.float32)

        t0 = time.perf_counter()
        # Signal worker to finish queued segments and include any wait in tail_stt_ms
        self._q.put(None)
        self._worker.join(timeout=15.0)
        if self._worker.is_alive():
            self._aborted.set()
            while True:
                try:
                    self._q.get_nowait()
                except queue.Empty:
                    break
            # Restore exit sentinel so the worker thread terminates once inference finishes.
            self._q.put(None)
            raise TimeoutError("stream background STT timed out before finalization")

        # If a background segment failed, fall back to transcribing full audio once
        # rather than silently dropping part of the utterance.
        if self._error is not None:
            raw_full = self._transcribe_fn(full_audio).strip() if len(full_audio) else ""
            tail_ms = (time.perf_counter() - t0) * 1000
            return StreamResult(
                audio=full_audio,
                raw_text=raw_full,
                tail_stt_ms=tail_ms,
                segments_count=1 if raw_full else 0,
            )

        tail_txt = ""
        # Frame-level speech detection on the tail so a short voiced word after
        # several seconds of silence is never diluted and skipped.
        tail_has_speech = self._has_speech or self._contains_speech_frame(tail)
        min_tail = int(0.10 * SAMPLE_RATE) if tail_has_speech else int(0.15 * SAMPLE_RATE)
        need_tail = len(tail) >= min_tail and (tail_has_speech or self._segments_submitted == 0)
        if need_tail:
            tail_txt = self._transcribe_fn(tail).strip()
        tail_ms = (time.perf_counter() - t0) * 1000

        parts = list(self._segment_texts)
        if tail_txt:
            parts.append(tail_txt)

        total_segs = self._segments_submitted + (1 if need_tail else 0)
        return StreamResult(
            audio=full_audio,
            raw_text=" ".join(parts).strip(),
            tail_stt_ms=tail_ms,
            segments_count=total_segs,
        )

    def _contains_speech_frame(self, audio: np.ndarray) -> bool:
        n = len(audio)
        if n == 0:
            return False
        if n < _FRAME_SAMPLES:
            return float(np.sqrt(np.mean(audio * audio))) >= self._speech_rms
        for offset in range(0, n, _FRAME_SAMPLES):
            frame = audio[offset : offset + _FRAME_SAMPLES]
            if len(frame) >= _FRAME_SAMPLES // 2:
                if float(np.sqrt(np.mean(frame * frame))) >= self._speech_rms:
                    return True
        return False

    def abort(self) -> None:
        self._closed = True
        self._aborted.set()
        while True:
            try:
                self._q.get_nowait()
            except queue.Empty:
                break
        self._q.put(None)
        self._worker.join(timeout=2.0)
