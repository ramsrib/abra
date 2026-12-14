"""abra-engine — the engine behind a newline-delimited JSON protocol on stdio.

This is the boundary native shells build against. Protocol (one JSON object
per line; stdout is protocol-only, diagnostics go to stderr):

  → {"id": 1, "cmd": "ping"}
  ← {"id": 1, "ok": true, "model": "..."}

  → {"id": 2, "cmd": "transcribe", "wav": "/abs/path.wav",
     "started": 1752901000.1, "ended": 1752901003.4, "confirm_paste": true}
  ← {"id": 2, "ok": true, "text": "...", "raw_text": "...",
     "stt_ms": 251.0, "repair_ms": 640.0, "duration_s": 3.3, "clip_id": 42}

  → {"id": 3, "cmd": "paste_confirmed", "clip_id": 42}     # arm Signal A at paste time
  ← {"id": 3, "ok": true, "clip_id": 42, "armed": true}

  → {"id": 4, "cmd": "stream_start", "stream_id": "s1", "started": 1752901000.1}
  ← {"id": 4, "ok": true, "stream_id": "s1"}
  → {"id": 5, "cmd": "stream_chunk", "stream_id": "s1", "format": "f32", "pcm_b64": "..."}
  ← {"id": 5, "ok": true, "stream_id": "s1", "segments_done": 1}
  → {"id": 6, "cmd": "stream_end", "stream_id": "s1", "ended": 1752901008.4, "confirm_paste": true}
  ← {"id": 6, "ok": true, "text": "...", "raw_text": "...", "stt_ms": 182.0,
     "repair_ms": 210.0, "duration_s": 8.3, "clip_id": 43, "streamed_segments": 2}
  → {"id": 7, "cmd": "stream_abort", "stream_id": "s1"}
  ← {"id": 7, "ok": true, "stream_id": "s1", "aborted": true}

  → {"id": 8, "cmd": "dictionary"}                        # list every rule
  → {"id": 8, "cmd": "dictionary_add", "from": "ctu", "to": "CPU"}
  → {"id": 8, "cmd": "dictionary_remove", "from": "ctu"}
  ← {"id": 8, "ok": true, "path": "~/.abra/vocab.local.toml",
     "rules": [{"from": "ctu", "to": "CPU", "builtin": false}, ...]}

  → {"id": 9, "cmd": "status"}                            # engine & learning stats
  ← {"id": 9, "ok": true, "stt_backend": "cohere", ...}

  ← {"event": "ready", "model": "..."}                    # once, at startup

Errors: {"id": N, "ok": false, "error": "..."}.
"""

from __future__ import annotations

import argparse
import base64
import json
import sys
import time
import uuid
from dataclasses import replace
from pathlib import Path

import numpy as np
import soundfile as sf

from .config import AbraConfig, load_config
from .core import DEFAULT_CLIPS_DIR, Engine
from .store import resolve_clips_dir
from .stream import StreamSession
from .stt import SAMPLE_RATE


def handle_request(
    engine: Engine,
    req: dict,
    *,
    streams: dict[str, StreamSession] | None = None,
) -> dict:
    """Process one parsed protocol request and return the response dict."""
    rid = req.get("id")
    cmd = req.get("cmd")
    if cmd == "ping":
        return {"id": rid, "ok": True, "model": engine.model_id}
    if cmd == "status":
        return {"id": rid, "ok": True, **engine.status_dict()}
    if cmd == "paste_confirmed":
        clip_id = req.get("clip_id")
        armed = bool(engine.confirm_paste(int(clip_id))) if clip_id is not None else False
        return {"id": rid, "ok": True, "clip_id": clip_id, "armed": armed}
    if cmd == "transcribe":
        audio, sr = sf.read(req["wav"], dtype="float32")
        if audio.ndim > 1:
            audio = audio[:, 0]
        if sr != SAMPLE_RATE:
            raise ValueError(f"expected {SAMPLE_RATE}Hz wav, got {sr}")
        now = time.time()
        result = engine.process_clip(
            audio,
            req.get("started", now),
            req.get("ended", now),
            defer_watch=bool(req.get("confirm_paste", False)),
        )
        return {
            "id": rid,
            "ok": True,
            "text": result.text,
            "raw_text": result.raw_text,
            "stt_ms": round(result.stt_ms, 1),
            "repair_ms": round(result.repair_ms, 1),
            "duration_s": round(result.duration_s, 3),
            "clip_id": result.clip_id,
        }
    if cmd == "stream_start":
        if streams is None:
            raise ValueError("streaming not enabled on this handler")
        if getattr(engine.stt, "backend_name", "") == "http":
            raise ValueError("streaming is only enabled for local STT backends")
        sid = str(req.get("stream_id") or uuid.uuid4().hex[:12])
        # Abort any stale abandoned streams so memory stays bounded
        for old in list(streams.values()):
            old.abort()
        streams.clear()

        def _locked_transcribe(seg: np.ndarray) -> str:
            clear_fn = getattr(engine.stt, "clear_cache", None)
            with engine._lock:
                try:
                    txt = engine.stt.transcribe(seg)
                    engine._last_inference = time.time()
                    return txt
                finally:
                    if callable(clear_fn):
                        clear_fn()

        streams[sid] = StreamSession(_locked_transcribe, started=req.get("started"))
        return {"id": rid, "ok": True, "stream_id": sid}
    if cmd == "stream_chunk":
        if streams is None:
            raise ValueError("streaming not enabled on this handler")
        sid = str(req.get("stream_id") or "")
        sess = streams.get(sid)
        if sess is None:
            raise ValueError(f"unknown stream_id: {sid!r}")
        raw_bytes = base64.b64decode(req["pcm_b64"])
        fmt = str(req.get("format") or "f32").lower()
        if fmt == "i16":
            if len(raw_bytes) % 2 != 0:
                raise ValueError("i16 pcm_b64 byte length must be even")
            arr = np.frombuffer(raw_bytes, dtype="<i2").astype(np.float32) / 32768.0
        elif fmt == "f32":
            if len(raw_bytes) % 4 != 0:
                raise ValueError("f32 pcm_b64 byte length must be a multiple of 4")
            arr = np.frombuffer(raw_bytes, dtype="<f4")
        else:
            raise ValueError(f"unsupported stream_chunk format: {fmt!r}")
        done = sess.feed(arr)
        return {"id": rid, "ok": True, "stream_id": sid, "segments_done": done}
    if cmd == "stream_abort":
        if streams is None:
            raise ValueError("streaming not enabled on this handler")
        sid = str(req.get("stream_id") or "")
        sess = streams.pop(sid, None)
        if sess is not None:
            sess.abort()
        return {"id": rid, "ok": True, "stream_id": sid, "aborted": sess is not None}
    if cmd == "stream_end":
        if streams is None:
            raise ValueError("streaming not enabled on this handler")
        sid = str(req.get("stream_id") or "")
        sess = streams.pop(sid, None)
        if sess is None:
            raise ValueError(f"unknown stream_id: {sid!r}")
        now = time.time()
        sr_res = sess.finish()
        result = engine.process_clip(
            sr_res.audio,
            sess.started,
            req.get("ended", now),
            defer_watch=bool(req.get("confirm_paste", False)),
            pre_transcribed_raw=sr_res.raw_text,
            pre_stt_ms=sr_res.tail_stt_ms,
        )
        return {
            "id": rid,
            "ok": True,
            "text": result.text,
            "raw_text": result.raw_text,
            "stt_ms": round(result.stt_ms, 1),
            "repair_ms": round(result.repair_ms, 1),
            "duration_s": round(result.duration_s, 3),
            "clip_id": result.clip_id,
            "streamed_segments": sr_res.segments_count,
        }
    if cmd in ("dictionary", "dictionary_add", "dictionary_remove"):
        if cmd == "dictionary_add":
            engine.dictionary.add(req["from"], req["to"])
        elif cmd == "dictionary_remove":
            engine.dictionary.remove(req["from"])
        return {
            "id": rid,
            "ok": True,
            "path": str(engine.dictionary.user_path),
            "rules": [
                {"from": r.heard, "to": r.replacement, "builtin": r.builtin}
                for r in engine.dictionary.rules()
            ],
        }
    return {"id": rid, "ok": False, "error": f"unknown cmd: {cmd}"}


def _apply_cli_overrides(cfg: AbraConfig, args: argparse.Namespace) -> AbraConfig:
    if args.minimal:
        cfg = cfg.as_minimal(use_parakeet=args.parakeet)
    elif args.parakeet:
        cfg = replace(
            cfg,
            stt=replace(cfg.stt, backend="parakeet", model="mlx-community/parakeet-tdt-0.6b-v3", url=""),
        )
    if args.model:
        cfg = replace(cfg, stt=replace(cfg.stt, backend="auto", model=args.model, url=""))
    if args.no_repair:
        cfg = replace(cfg, repair=replace(cfg.repair, enabled=False, provider="none"))
    if args.no_context:
        cfg = replace(cfg, context=replace(cfg.context, enabled=False))
    return cfg


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=None,
                        help="path to config.toml (default: ~/.abra/config.toml)")
    parser.add_argument("--model", default=None,
                        help="override STT model id (cohere or parakeet)")
    parser.add_argument("--parakeet", action="store_true",
                        help="use low-RAM parakeet-tdt-0.6b-v3 backend")
    parser.add_argument("--minimal", action="store_true",
                        help="bare-minimum local mode: disable repair, context, memory, edit watcher")
    parser.add_argument("--no-repair", action="store_true",
                        help="disable the live repair LLM pass")
    parser.add_argument("--no-context", action="store_true",
                        help="disable Temple context lookup")
    parser.add_argument("--save-clips", type=Path, default=None,
                        help="corpus dir for wav + clips.db")
    parser.add_argument("--no-save", action="store_true",
                        help="don't store clips in the corpus")
    args = parser.parse_args()

    cfg = _apply_cli_overrides(load_config(args.config), args)
    clips_dir = None if args.no_save else resolve_clips_dir(args.save_clips, DEFAULT_CLIPS_DIR)
    engine = Engine.from_config(cfg, save_dir=clips_dir)
    print(json.dumps({"event": "ready", "model": engine.model_id}), flush=True)

    streams: dict[str, StreamSession] = {}
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req = None
        try:
            req = json.loads(line)
            resp = handle_request(engine, req, streams=streams)
        except json.JSONDecodeError as e:
            resp = {"id": None, "ok": False, "error": f"bad request line: {e}"}
        except ValueError as e:
            resp = {
                "id": req.get("id") if isinstance(req, dict) else None,
                "ok": False,
                "error": str(e),
            }
        except Exception as e:
            resp = {
                "id": req.get("id") if isinstance(req, dict) else None,
                "ok": False,
                "error": f"{type(e).__name__}: {e}",
            }
        print(json.dumps(resp), flush=True)


if __name__ == "__main__":
    main()
