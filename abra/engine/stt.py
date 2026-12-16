"""Pluggable STT backends for abra.

Nothing outside this module knows which acoustic model is running underneath.
Each backend imports its own runtime lazily, so choosing `parakeet` never loads
`mlx-audio` and choosing `cohere` never loads `parakeet-mlx`.

Supported backends:
- `cohere`   — `mlx-community/cohere-transcribe-2.0-8bit` via `mlx-audio`
               (default: ~573ms on M2 Air, 2.46 GB RAM, native clean mode)
- `parakeet` — `mlx-community/parakeet-tdt-0.6b-v3` / `v2` via `parakeet-mlx`
               (low-RAM fallback: ~424ms on M2 Air, ~1.2 GB RAM)
- `http`     — optional remote STT endpoint (`POST <url>/transcribe` with WAV)
"""

from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import time
import urllib.request
from pathlib import Path
from typing import Protocol, runtime_checkable

import numpy as np
import soundfile as sf

from .config import DEFAULT_STT_MODEL, LEGACY_PARAKEET_MODEL, SttConfig

SAMPLE_RATE = 16_000


def _ensure_tool_path() -> None:
    """GUI-launched (launchd) processes get a bare PATH without homebrew —
    add the usual tool dirs so backends that invoke ffmpeg work identically
    from terminal, Finder, or launch-at-login."""
    extras = ["/opt/homebrew/bin", "/usr/local/bin",
              os.path.expanduser("~/.local/bin")]
    parts = os.environ.get("PATH", "").split(":")
    missing = [d for d in extras if d not in parts and os.path.isdir(d)]
    if missing:
        os.environ["PATH"] = ":".join(missing + parts)


def _log(msg: str) -> None:
    # Engine diagnostics go to stderr: in serve mode stdout is the protocol
    # channel and must stay clean.
    print(msg, file=sys.stderr, flush=True)


@runtime_checkable
class SttBackend(Protocol):
    model_id: str
    backend_name: str
    load_ms: float
    warmup_ms: float

    def transcribe(self, audio: np.ndarray) -> str: ...


def infer_backend_name(config: SttConfig) -> str:
    """Resolve `backend = 'auto'` to a concrete backend name from model/url."""
    explicit = (config.backend or "auto").strip().lower()
    if explicit != "auto":
        return explicit
    if config.url.strip():
        return "http"
    low = config.model.lower()
    if "parakeet" in low:
        return "parakeet"
    return "cohere"


class ParakeetBackend:
    """Low-RAM MLX STT via `parakeet-mlx` (backward-compatible default from 0.2)."""

    backend_name = "parakeet"

    def __init__(self, model_id: str):
        _ensure_tool_path()
        self.model_id = model_id
        _log(f"loading [parakeet] {model_id} …")
        t0 = time.perf_counter()
        import mlx.core as mx
        from parakeet_mlx import from_pretrained
        self._mx = mx
        self._model = from_pretrained(model_id)
        self.load_ms = (time.perf_counter() - t0) * 1000
        _log(f"model ready in {self.load_ms / 1000:.1f}s")

        # First inference compiles MLX kernels; warm up at startup.
        t0 = time.perf_counter()
        self.transcribe(np.zeros(SAMPLE_RATE // 2, dtype=np.float32))
        self.warmup_ms = (time.perf_counter() - t0) * 1000
        self.clear_cache()
        _log(f"warmed up in {self.warmup_ms / 1000:.1f}s")

    def transcribe(self, audio: np.ndarray) -> str:
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
            wav_path = Path(f.name)
        sf.write(wav_path, audio, SAMPLE_RATE)
        try:
            return self._model.transcribe(wav_path).text.strip()
        finally:
            wav_path.unlink(missing_ok=True)

    def clear_cache(self) -> None:
        # Clear MLX buffer cache after each clip so resident Metal memory
        # stays flat (~1.2 GB) instead of growing with varying clip lengths.
        self._mx.clear_cache()


class CohereBackend:
    """Local MLX STT via `mlx-audio` (default: `mlx-community/cohere-transcribe-2.0-8bit`).

    Passes 16kHz float32 numpy arrays directly (no temp file or ffmpeg spawn).
    """

    backend_name = "cohere"

    def __init__(
        self,
        model_id: str = DEFAULT_STT_MODEL,
        *,
        language: str = "en",
        transcript_mode: str = "clean",
        adapter_path: str = "",
    ):
        self.model_id = model_id
        self._language = language
        self._transcript_mode = transcript_mode
        self.adapter_path = ""
        _log(f"loading [cohere] {model_id} …")
        t0 = time.perf_counter()
        import mlx.core as mx
        from mlx_audio.stt.utils import load_model
        self._mx = mx
        self._model = load_model(model_id)
        if adapter_path.strip():
            cand = Path(adapter_path).expanduser()
            if cand.exists():
                from .lora import load_adapter
                try:
                    load_adapter(self._model, cand, expected_base_model=model_id)
                    self.adapter_path = str(cand.resolve())
                except (ValueError, FileNotFoundError) as e:
                    _log(f"lora: skipping incompatible adapter ({e}), using base model")
            else:
                _log(f"lora: adapter path not found ({cand}), using base model")
        self.load_ms = (time.perf_counter() - t0) * 1000
        _log(f"model ready in {self.load_ms / 1000:.1f}s")

        t0 = time.perf_counter()
        self.transcribe(np.zeros(SAMPLE_RATE // 2, dtype=np.float32))
        self.warmup_ms = (time.perf_counter() - t0) * 1000
        self.clear_cache()
        _log(f"warmed up in {self.warmup_ms / 1000:.1f}s")

    def transcribe(self, audio: np.ndarray) -> str:
        arr = np.asarray(audio, dtype=np.float32)
        if arr.ndim > 1:
            arr = arr[:, 0]
        res = self._model.generate(
            arr,
            language=self._language,
            transcript_mode=self._transcript_mode,
        )
        if isinstance(res, str):
            return res.strip()
        if hasattr(res, "text"):
            return (res.text or "").strip()
        if isinstance(res, dict):
            return (res.get("text") or "").strip()
        return str(res).strip()

    def clear_cache(self) -> None:
        self._mx.clear_cache()

    def reload_adapter(self, adapter_path: str) -> bool:
        """Hot-swap or unload the LoRA adapter in-place (caller must hold Engine._lock).

        Delegates pre-mutation validation to `lora.load_adapter(..., replace_existing=True)`
        so an invalid replacement leaves the currently active adapter untouched.
        """
        from .lora import load_adapter, remove_lora

        clean = (adapter_path or "").strip()
        if not clean:
            remove_lora(self._model)
            self.adapter_path = ""
            self.clear_cache()
            return True

        cand = Path(clean).expanduser()
        if not cand.exists():
            _log("lora: reload target not found, keeping current model")
            return False
        try:
            load_adapter(
                self._model,
                cand,
                expected_base_model=self.model_id,
                replace_existing=True,
            )
            self.adapter_path = str(cand.resolve())
            self.clear_cache()
            return True
        except Exception as e:
            _log(f"lora: adapter swap failed ({type(e).__name__}), keeping current model")
            self.clear_cache()
            return False


class HttpSttBackend:
    """Optional remote HTTP STT endpoint (e.g. an always-on Mac Mini on LAN/Tailnet).

    Posts raw 16kHz WAV bytes to `<url>/transcribe` and reads `{"text": "..."}`.
    """

    backend_name = "http"

    def __init__(self, url: str, model_id: str = "remote-http", timeout_s: float = 10.0):
        self._url = url.rstrip("/")
        self.model_id = f"{model_id}@{self._url}"
        self._timeout_s = timeout_s
        self.load_ms = 0.0
        self.warmup_ms = 0.0
        _log(f"using [http] remote STT at {self._url}")

    def transcribe(self, audio: np.ndarray) -> str:
        buf = io.BytesIO()
        sf.write(buf, np.asarray(audio, dtype=np.float32), SAMPLE_RATE, format="WAV")
        req = urllib.request.Request(
            f"{self._url}/transcribe",
            data=buf.getvalue(),
            headers={"Content-Type": "audio/wav"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=self._timeout_s) as resp:
            data = json.loads(resp.read().decode())
        return (data.get("text") or "").strip()


def create_stt(config: SttConfig) -> SttBackend:
    """Instantiate the configured STT backend cleanly without coupling callers."""
    name = infer_backend_name(config)
    if name == "parakeet":
        model = config.model
        # If user set backend="parakeet" without changing default Cohere model, use Parakeet default.
        if model == DEFAULT_STT_MODEL:
            model = LEGACY_PARAKEET_MODEL
        return ParakeetBackend(model)
    if name == "cohere":
        return CohereBackend(
            config.model,
            language=config.language,
            transcript_mode=config.transcript_mode,
            adapter_path=config.adapter,
        )
    if name == "http":
        if not config.url.strip():
            raise ValueError("stt.backend='http' requires stt.url")
        return HttpSttBackend(config.url, model_id=config.model)
    raise ValueError(f"unknown stt backend: {name!r} (expected auto, cohere, parakeet, http)")


def Stt(model_id: str = DEFAULT_STT_MODEL) -> SttBackend:
    """Backward-compatible constructor matching abra 0.2's `Stt(model_id)`."""
    return create_stt(SttConfig(model=model_id))
