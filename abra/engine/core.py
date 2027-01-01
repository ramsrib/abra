"""The abra engine: Context → STT → Dictionary → Repair → Store → EditWatcher.

Every component behind the pipeline is pluggable and optional:
- STT backend can switch cleanly between `cohere-transcribe-2.0-8bit` (default),
  `parakeet-tdt-0.6b-v3` (low-RAM fallback), or a remote HTTP endpoint without
  affecting any other module.
- Repair LLM, Temple context, personal memory, and edit watching can each be
  disabled independently (or all at once via `AbraConfig.as_minimal()`).
"""

from __future__ import annotations

import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from .config import AbraConfig, DEFAULT_STT_MODEL, SttConfig, load_config
from .context import ContextProvider, ContextSnapshot, NullContextProvider, create_context_provider
from .dictionary import Dictionary
from .edit_watcher import EditWatcher
from .memory import CorrectionMemory, create_memory
from .repair import NoopRepairBackend, RepairBackend, create_repair
from .store import Store
from .stt import SAMPLE_RATE, SttBackend, create_stt

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CLIPS_DIR = REPO_ROOT / "clips"
SEED_VOCAB = REPO_ROOT / "vocab.toml"   # shipped rules; yours live in ~/.abra

# Latency data (clips.db, 2026-07-19): stt_ms rises monotonically with idle
# gap — 859ms avg under 30s idle, 1650ms avg (8.8s max) past 5m. The model
# gets paged out. A periodic tiny inference keeps its pages resident.
KEEP_WARM_AFTER_S = 60
KEEP_WARM_CHECK_S = 15


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


@dataclass
class ClipResult:
    raw_text: str
    text: str                         # final text the shell should paste
    stt_ms: float
    duration_s: float
    peak: float
    idle_s: float | None
    saved_path: Path | None
    clip_id: int | None = None
    repair_ms: float = 0.0
    repair_model: str = ""
    repaired: bool = False
    context_project: str = ""


_UNSET = object()


class Engine:
    def __init__(
        self,
        model_id: str | None = None,
        save_dir: Path | None = DEFAULT_CLIPS_DIR,
        seed_vocab: Path = SEED_VOCAB,
        keep_warm: bool | None = None,
        *,
        config: AbraConfig | None = None,
        stt: SttBackend | None = None,
        dictionary: Dictionary | None = None,
        context_provider: ContextProvider | None = None,
        memory: CorrectionMemory | None = None,
        repair: RepairBackend | None = None,
        store: Store | None | object = _UNSET,
        edit_watcher: EditWatcher | None = None,
    ):
        cfg = config or load_config()
        if model_id is not None:
            cfg = AbraConfig(
                stt=SttConfig(
                    backend="auto",
                    model=model_id,
                    adapter=cfg.stt.adapter,
                    transcript_mode=cfg.stt.transcript_mode,
                    language=cfg.stt.language,
                    url=cfg.stt.url,
                    keep_warm=cfg.stt.keep_warm,
                ),
                repair=cfg.repair,
                context=cfg.context,
                memory=cfg.memory,
                learning=cfg.learning,
            )
        self.config = cfg
        self.stt = stt if stt is not None else create_stt(cfg.stt)
        self.model_id = self.stt.model_id
        self.dictionary = dictionary if dictionary is not None else Dictionary(seed_vocab)
        self.context_provider = (
            context_provider if context_provider is not None else create_context_provider(cfg.context)
        )
        self.memory = memory if memory is not None else create_memory(cfg.memory)
        self.repair = repair if repair is not None else create_repair(cfg.repair)
        self.store = (
            (Store(save_dir) if save_dir else None)
            if store is _UNSET
            else store
        )
        self.edit_watcher = (
            edit_watcher
            if edit_watcher is not None
            else (
                EditWatcher(
                    self.store,
                    self.memory,
                    timeout_s=cfg.learning.edit_watch_timeout_s,
                )
                if cfg.learning.edit_watcher and self.store is not None
                else None
            )
        )

        self.session_id = (
            self.store.log_session(self.model_id, self.stt.load_ms, self.stt.warmup_ms)
            if self.store else None
        )
        self._lock = threading.Lock()          # MLX model is not reentrant
        self._last_inference = time.time()
        self._last_user_activity = time.time()
        self._prev_clip_ended: float | None = None
        self._pending_pastes: dict[int, tuple[str, ContextSnapshot | None, int | None]] = {}
        self.scheduler = None

        # Pre-warm the repair HTTPS TLS socket asynchronously so clip #1 skips handshake.
        prewarm_fn = getattr(self.repair, "prewarm", None)
        if callable(prewarm_fn):
            threading.Thread(
                target=prewarm_fn, daemon=True, name="abra-repair-prewarm"
            ).start()

        do_keep_warm = cfg.stt.keep_warm if keep_warm is None else keep_warm
        if do_keep_warm and getattr(self.stt, "backend_name", "") != "http":
            threading.Thread(
                target=self._keep_warm_loop, daemon=True, name="abra-keepwarm"
            ).start()

    @classmethod
    def from_config(
        cls,
        config: AbraConfig,
        *,
        save_dir: Path | None = DEFAULT_CLIPS_DIR,
        seed_vocab: Path = SEED_VOCAB,
    ) -> Engine:
        return cls(config=config, save_dir=save_dir, seed_vocab=seed_vocab)

    def _vocab_terms(self) -> list[str]:
        terms: list[str] = []
        for r in self.dictionary.rules():
            if r.replacement:
                terms.append(r.replacement)
        return terms

    def _capture_context(self) -> ContextSnapshot | None:
        try:
            return self.context_provider.capture()
        except Exception as e:
            _log(f"context: ignored error — {e}")
            return None

    def process_clip(
        self,
        audio: np.ndarray,
        started: float,
        ended: float,
        *,
        will_paste: bool = True,
        defer_watch: bool = False,
        pre_transcribed_raw: str | None = None,
        pre_stt_ms: float | None = None,
        secondary_transcript: str | None = None,
    ) -> ClipResult:
        idle_s = (
            round(started - self._prev_clip_ended, 1)
            if self._prev_clip_ended else None
        )
        self._prev_clip_ended = ended

        # Overlap Temple context lookup (~20ms) with STT inference (~300-600ms)
        # so context adds 0ms to the live critical path.
        ctx_box: list[ContextSnapshot | None] = [None]
        ctx_thread: threading.Thread | None = None
        if not isinstance(self.context_provider, NullContextProvider):
            def _fetch_ctx() -> None:
                ctx_box[0] = self._capture_context()
            ctx_thread = threading.Thread(target=_fetch_ctx, daemon=True, name="abra-ctx")
            ctx_thread.start()

        self._last_user_activity = time.time()
        if pre_transcribed_raw is not None:
            raw = pre_transcribed_raw
            stt_ms = float(pre_stt_ms or 0.0)
        else:
            t0 = time.perf_counter()
            clear_fn = getattr(self.stt, "clear_cache", None)
            try:
                with self._lock:
                    raw = self.stt.transcribe(audio)
                    self._last_inference = time.time()
                    self._last_user_activity = self._last_inference
            finally:
                # Always schedule deferred MLX buffer cache release (even on error)
                # under self._lock so MLX stays strictly non-reentrant.
                if callable(clear_fn):
                    def _deferred_clear() -> None:
                        with self._lock:
                            clear_fn()
                    threading.Thread(target=_deferred_clear, daemon=True, name="abra-mlx-clear").start()
            stt_ms = (time.perf_counter() - t0) * 1000

        if ctx_thread is not None:
            ctx_thread.join(timeout=0.3)
        ctx = ctx_box[0]

        after_dict = self.dictionary.apply(raw)
        final_text = after_dict
        repaired_text: str | None = None
        repair_ms = 0.0
        repair_model = ""

        if after_dict.strip() and not isinstance(self.repair, NoopRepairBackend):
            corrections = (
                self.memory.relevant(
                    after_dict,
                    project=ctx.project if ctx else "",
                    limit=self.config.memory.max_hints,
                )
                if self.memory is not None
                else []
            )
            sec_after_dict = (
                self.dictionary.apply(secondary_transcript.strip())
                if secondary_transcript and secondary_transcript.strip()
                else ""
            )
            rt0 = time.perf_counter()
            try:
                repair_kwargs: dict = {
                    "context": ctx,
                    "corrections": corrections,
                    "vocab_terms": self._vocab_terms(),
                    "max_context_chars": self.config.context.max_context_chars,
                }
                import inspect
                sig = inspect.signature(self.repair.repair)
                has_var_kw = any(
                    p.kind == inspect.Parameter.VAR_KEYWORD for p in sig.parameters.values()
                )
                if sec_after_dict:
                    from .memory import normalize_words
                    if normalize_words(sec_after_dict) != normalize_words(after_dict):
                        if "secondary_text" in sig.parameters or has_var_kw:
                            repair_kwargs["secondary_text"] = sec_after_dict
                if "style" in sig.parameters or has_var_kw:
                    repair_kwargs["style"] = self.config.repair.style
                candidate = self.repair.repair(after_dict, **repair_kwargs)
                repair_ms = (time.perf_counter() - rt0) * 1000
                if candidate and candidate.strip():
                    final_text = candidate.strip()
                    repaired_text = final_text
                    repair_model = getattr(
                        self.repair,
                        "last_used_model",
                        f"{self.repair.provider_name}:{self.repair.model}",
                    )
            except Exception as e:
                from .repair import safe_error_summary
                repair_ms = (time.perf_counter() - rt0) * 1000
                _log(f"repair: fallback to dictionary ({safe_error_summary(e)})")

        peak = float(np.abs(audio).max()) if len(audio) else 0.0

        clip_id: int | None = None
        saved: Path | None = None
        if self.store is not None:
            clip_id, saved = self.store.save_clip(
                audio,
                raw_text=raw,
                final_text=final_text,
                started=started,
                ended=ended,
                idle_s=idle_s,
                stt_ms=stt_ms,
                model_id=self.model_id,
                session_id=self.session_id,
                temple_session_id=ctx.session_id if ctx else None,
                temple_host=ctx.host if ctx else None,
                temple_cli=ctx.cli if ctx else None,
                temple_project=ctx.project if ctx else None,
                context_dict=ctx.to_persisted_dict() if ctx else None,
                repaired_text=repaired_text,
                repair_ms=repair_ms if repair_model else None,
                repair_model=repair_model or None,
            )

        # Snapshot offset right before returning to the shell (pre-paste), so even
        # an immediate Enter after Cmd-V falls strictly after `start_offset`.
        if will_paste and self.edit_watcher and clip_id is not None and final_text.strip():
            tx_offset = self.edit_watcher.snapshot_offset(ctx)
            if defer_watch:
                self._pending_pastes[clip_id] = (final_text, ctx, tx_offset)
                # Keep bounded in case a shell never confirms
                while len(self._pending_pastes) > 16:
                    self._pending_pastes.pop(next(iter(self._pending_pastes)))
            else:
                self.edit_watcher.watch(
                    clip_id=clip_id,
                    final_text=final_text,
                    context=ctx,
                    start_offset=tx_offset,
                )

        return ClipResult(
            raw_text=raw,
            text=final_text,
            stt_ms=stt_ms,
            duration_s=len(audio) / SAMPLE_RATE,
            peak=peak,
            idle_s=idle_s,
            saved_path=saved,
            clip_id=clip_id,
            repair_ms=repair_ms,
            repair_model=repair_model,
            repaired=bool(repaired_text and repaired_text != after_dict),
            context_project=ctx.project if ctx else "",
        )

    def confirm_paste(self, clip_id: int) -> bool:
        """Arm the edit watcher using the pre-paste offset after verifying target focus."""
        entry = self._pending_pastes.pop(clip_id, None)
        if entry is None or self.edit_watcher is None:
            return False
        final_text, orig_ctx, pre_paste_offset = entry
        if orig_ctx is None or not orig_ctx.session_id or pre_paste_offset is None:
            return False
        # Re-verify target context at paste time so focus changes during inference
        # never attach a watch to a different Temple tab or host.
        # Identity only: the screen, git files and transcript turns would be
        # read and thrown away.
        probe = getattr(self.context_provider, "focused_session", None)
        if isinstance(self.context_provider, NullContextProvider):
            live_ctx = orig_ctx
        elif callable(probe):
            try:
                live_ctx = probe()
            except Exception as e:
                _log(f"context: ignored error — {e}")
                live_ctx = None
        else:
            live_ctx = self._capture_context()
        if live_ctx is None:
            return False
        if live_ctx.session_id != orig_ctx.session_id or live_ctx.host != orig_ctx.host:
            return False
        return self.edit_watcher.watch(
            clip_id=clip_id,
            final_text=final_text,
            context=orig_ctx,
            start_offset=pre_paste_offset,
        )

    def cancel_paste(self, clip_id: int) -> bool:
        """Cancel a pending or armed edit watch (e.g. after voice undo / scratch)."""
        had_pending = self._pending_pastes.pop(clip_id, None) is not None
        unwatched = self.edit_watcher.unwatch(clip_id) if self.edit_watcher is not None else False
        return had_pending or unwatched

    def refine_text(
        self,
        text: str,
        *,
        style: str = "crisp",
        timeout_s: float = 4.0,
    ) -> tuple[str, float, str]:
        """Run an on-demand whole-thought refinement pass over `text` without touching clips.db."""
        from .config import VALID_REPAIR_STYLES
        from .repair import safe_error_summary

        if self.config.minimal:
            raise ValueError("transcript refinement is disabled in minimal mode")
        if isinstance(self.repair, NoopRepairBackend):
            raise ValueError("enable transcript refinement in Settings → Models first")
        eff_style = (style or "crisp").strip().lower()
        if eff_style not in VALID_REPAIR_STYLES:
            raise ValueError(f"unsupported refinement style: {eff_style!r}")

        after_dict = self.dictionary.apply(text.strip())
        if not after_dict:
            return "", 0.0, ""

        ctx = (
            self._capture_context()
            if not isinstance(self.context_provider, NullContextProvider)
            else None
        )
        corrections = (
            self.memory.relevant(
                after_dict,
                project=ctx.project if ctx else "",
                limit=self.config.memory.max_hints,
            )
            if self.memory is not None
            else []
        )

        import inspect
        sig = inspect.signature(self.repair.repair)
        has_var_kw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in sig.parameters.values())
        kw: dict = {
            "context": ctx,
            "corrections": corrections,
            "vocab_terms": self._vocab_terms(),
            "max_context_chars": self.config.context.max_context_chars,
        }
        if "style" in sig.parameters or has_var_kw:
            kw["style"] = eff_style
        if "timeout_s" in sig.parameters or has_var_kw:
            kw["timeout_s"] = max(1.0, float(timeout_s))

        rt0 = time.perf_counter()
        try:
            candidate = self.repair.repair(after_dict, **kw)
        except Exception as e:
            raise ValueError(f"Refinement failed ({safe_error_summary(e)})") from None
        repair_ms = (time.perf_counter() - rt0) * 1000.0
        final_text = candidate.strip() if candidate and candidate.strip() else after_dict
        repair_model = getattr(
            self.repair,
            "last_used_model",
            f"{self.repair.provider_name}:{self.repair.model}",
        )
        return final_text, repair_ms, repair_model

    def mark_user_activity(self) -> None:
        self._last_user_activity = time.time()

    def is_dictating(self) -> bool:
        """True while MLX inference currently holds the STT lock."""
        return self._lock.locked()

    def reload_adapter(self, adapter_path: str) -> bool:
        """Hot-reload a promoted LoRA adapter under the STT lock (safe while idle)."""
        fn = getattr(self.stt, "reload_adapter", None)
        if not callable(fn):
            return False
        with self._lock:
            return bool(fn(adapter_path))

    def _repair_is_local(self) -> bool:
        from urllib.parse import urlparse
        target = getattr(self.repair, "_primary", self.repair)
        if getattr(target, "provider_name", "") != "openai_compat":
            return False
        raw_url = getattr(target, "_url", "") or self.config.repair.base_url or ""
        host = (urlparse(raw_url).hostname or "").lower()
        return host in {"localhost", "127.0.0.1", "::1"}

    def _repair_fallback_provider(self) -> str:
        fb = getattr(self.repair, "_secondary", None)
        if fb is None:
            return ""
        prov = str(getattr(fb, "provider_name", "") or "").strip().lower()
        return "" if prov in ("", "none") else prov

    def status_dict(self) -> dict:
        """Machine-readable engine status (all snake_case keys)."""
        counts = self.store.count_by_status() if self.store else {}
        return {
            "minimal": bool(self.config.minimal),
            "stt_backend": getattr(self.stt, "backend_name", "unknown"),
            "stt_model": self.model_id,
            "stt_adapter": getattr(self.stt, "adapter_path", ""),
            "repair_provider": self.repair.provider_name,
            "repair_model": self.repair.model,
            "repair_style": self.config.repair.style,
            "repair_is_local": self._repair_is_local(),
            "repair_fallback_provider": self._repair_fallback_provider(),
            "context_enabled": not isinstance(self.context_provider, NullContextProvider),
            "memory_enabled": self.memory is not None,
            "memory_count": self.memory.count() if self.memory is not None else 0,
            "edit_watcher_enabled": self.edit_watcher is not None,
            "flagged_count": counts.get("flagged", 0),
            "clip_status_counts": counts,
        }

    def _keep_warm_loop(self) -> None:
        silence = np.zeros(SAMPLE_RATE // 2, dtype=np.float32)
        while True:
            time.sleep(KEEP_WARM_CHECK_S)
            if time.time() - self._last_inference < KEEP_WARM_AFTER_S:
                continue
            if self._lock.acquire(blocking=False):  # never delay a real clip
                try:
                    self.stt.transcribe(silence)
                    clear_fn = getattr(self.stt, "clear_cache", None)
                    if callable(clear_fn):
                        clear_fn()
                    self._last_inference = time.time()
                finally:
                    self._lock.release()
