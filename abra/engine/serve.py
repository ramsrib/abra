"""abra-engine — the engine behind a newline-delimited JSON protocol on stdio.

This is the boundary native shells build against. Protocol (one JSON object
per line; stdout is protocol-only, diagnostics go to stderr):

  → {"id": 1, "cmd": "ping"}
  ← {"id": 1, "ok": true, "model": "..."}

  → {"id": 2, "cmd": "transcribe", "wav": "/abs/path.wav",
     "started": 1752901000.1, "ended": 1752901003.4}     # timestamps optional
  ← {"id": 2, "ok": true, "text": "...", "raw_text": "...",
     "stt_ms": 251.0, "repair_ms": 640.0, "duration_s": 3.3, "clip_id": 42}

  → {"id": 3, "cmd": "dictionary"}                        # list every rule
  → {"id": 3, "cmd": "dictionary_add", "from": "ctu", "to": "CPU"}
  → {"id": 3, "cmd": "dictionary_remove", "from": "ctu"}
  ← {"id": 3, "ok": true, "path": "~/.abra/vocab.local.toml",
     "rules": [{"from": "ctu", "to": "CPU", "builtin": false}, ...]}

  → {"id": 4, "cmd": "status"}                            # engine & learning stats
  ← {"id": 4, "ok": true, "stt_backend": "cohere", ...}

  ← {"event": "ready", "model": "..."}                    # once, at startup

Errors: {"id": N, "ok": false, "error": "..."}.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from dataclasses import replace
from pathlib import Path

import soundfile as sf

from .config import AbraConfig, load_config
from .core import DEFAULT_CLIPS_DIR, Engine
from .store import resolve_clips_dir
from .stt import SAMPLE_RATE


def handle_request(engine: Engine, req: dict) -> dict:
    """Process one parsed protocol request and return the response dict."""
    rid = req.get("id")
    cmd = req.get("cmd")
    if cmd == "ping":
        return {"id": rid, "ok": True, "model": engine.model_id}
    if cmd == "status":
        return {"id": rid, "ok": True, **engine.status_dict()}
    if cmd == "transcribe":
        audio, sr = sf.read(req["wav"], dtype="float32")
        if audio.ndim > 1:
            audio = audio[:, 0]
        if sr != SAMPLE_RATE:
            raise ValueError(f"expected {SAMPLE_RATE}Hz wav, got {sr}")
        now = time.time()
        result = engine.process_clip(
            audio, req.get("started", now), req.get("ended", now)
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

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req = None
        try:
            req = json.loads(line)
            resp = handle_request(engine, req)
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
