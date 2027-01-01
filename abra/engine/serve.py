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
import atexit
import base64
import json
import signal
import sys
import threading
import time
import uuid
from dataclasses import replace
from pathlib import Path

import numpy as np
import soundfile as sf

from .config import (
    AbraConfig,
    _strict_bool,
    load_config,
    persisted_stt_model,
    sanitized_config_dict,
    save_config_updates,
    set_adapter_if_unset,
)
from .core import DEFAULT_CLIPS_DIR, Engine
from .memory_audit import create_memory_auditor
from .scheduler import LearningScheduler
from .store import resolve_clips_dir
from .stream import StreamSession
from .stt import SAMPLE_RATE


def _is_managed_active_adapter(configured_adapter: str) -> bool:
    """True only when `stt.adapter` points at the managed `~/.abra/adapters/active` link."""
    from .lora import DEFAULT_ADAPTERS_DIR

    cur = (configured_adapter or "").strip()
    if not cur:
        return False
    if cur == "~/.abra/adapters/active":
        return True
    try:
        return Path(cur).expanduser() == (DEFAULT_ADAPTERS_DIR / "active").expanduser()
    except OSError:
        return False


def handle_request(
    engine: Engine,
    req: dict,
    *,
    streams: dict[str, StreamSession] | None = None,
    config_path: Path | None = None,
    on_rollback_reload: object = None,
) -> dict:
    """Process one parsed protocol request and return the response dict."""
    rid = req.get("id")
    cmd = req.get("cmd")
    if cmd == "ping":
        return {"id": rid, "ok": True, "model": engine.model_id}
    if cmd == "status":
        return {"id": rid, "ok": True, **engine.status_dict()}
    if cmd == "recent_clips":
        limit = max(1, min(int(req.get("limit", 100)), 500))
        before_raw = req.get("before_id")
        before_id = int(before_raw) if before_raw is not None else None
        query = str(req.get("query") or "")
        if engine.store is None:
            return {"id": rid, "ok": True, "clips": [], "total": 0, "next_cursor": None}
        clips = engine.store.list_recent(limit=limit + 1, before_id=before_id, query=query)
        has_more = len(clips) > limit
        if has_more:
            clips = clips[:limit]
        next_cursor = clips[-1]["clip_id"] if has_more and clips else None
        total = engine.store.count_recent(query=query)
        return {
            "id": rid,
            "ok": True,
            "clips": clips,
            "total": total,
            "next_cursor": next_cursor,
        }
    if cmd == "correct_clip":
        if engine.store is None:
            raise ValueError("clip store is disabled")
        cid = int(req["clip_id"])
        corrected_text = str(req.get("corrected_text") or "").strip()
        if not corrected_text:
            raise ValueError("corrected_text must be non-empty")
        if engine.edit_watcher is not None:
            engine.edit_watcher.cancel_and_sync(cid)
        row = engine.store.get_clip(cid)
        if row is None:
            raise ValueError(f"clip #{cid} not found")
        before = row.final_text or row.transcript
        prior_corrected = (row.corrected or "").strip()
        prior_rev = engine.store.get_reviewed_at(cid)
        was_nomem = engine.store.was_corrected_without_memory(cid)
        did = engine.store.clip_contribution_id(cid)
        # Idempotent retry: identical correction does not double-count memory,
        # and safely promotes this clip's contribution (or an unowned pure-legacy
        # observation) to `manual` without stealing contributions owned by other clips.
        if row.corrected is not None and prior_corrected == corrected_text:
            if engine.memory is not None and not was_nomem:
                from .memory import extract_diff_pairs
                hint = Path(row.temple_project).name if row.temple_project else ""
                for h, c in extract_diff_pairs(before, corrected_text):
                    engine.memory.promote_to_manual(
                        h, c, context_hint=hint, decision_id=did, prior_decision_id=prior_rev
                    )
            return {
                "id": rid,
                "ok": True,
                "clip_id": cid,
                "learned": [],
                "memory_count": engine.memory.count() if engine.memory is not None else 0,
            }
        engine.store.override_user_edit(cid, corrected_text, memory_enabled=(engine.memory is not None))
        learned: list[dict] = []
        if engine.memory is not None:
            from .memory import extract_diff_pairs
            hint = Path(row.temple_project).name if row.temple_project else ""
            # Reverse contributions previously recorded by this exact clip across
            # passive edits, History edits, and superseded Review approvals/edits.
            _, reversed_pairs = engine.memory.undo_decision_with_pairs(did)
            if prior_rev and prior_rev != did:
                _, rev_pairs = engine.memory.undo_decision_with_pairs(prior_rev)
                reversed_pairs |= rev_pairs
            # Per-pair fallback for legacy v0.3.x observations lacking tracked
            # contributions: only decrements unowned legacy slots (`owned < count`),
            # never touching observations owned by other clips, Review rows, or
            # edits previously saved while memory was disabled.
            if prior_corrected and not was_nomem:
                for old_h, old_c in extract_diff_pairs(before, prior_corrected):
                    if (old_h.lower(), old_c) not in reversed_pairs:
                        engine.memory.unrecord_legacy(old_h, old_c, context_hint=hint)
            pairs = engine.memory.record_diff(
                before, corrected_text, context_hint=hint, source="manual", decision_id=did
            )
            learned = [{"heard": h, "corrected": c} for h, c in pairs]
        return {
            "id": rid,
            "ok": True,
            "clip_id": cid,
            "learned": learned,
            "memory_count": engine.memory.count() if engine.memory is not None else 0,
        }
    if cmd == "memory_list":
        entries = [c.to_dict() for c in engine.memory.list_all()] if engine.memory is not None else []
        return {"id": rid, "ok": True, "entries": entries}
    if cmd == "memory_delete":
        if engine.memory is None:
            raise ValueError("correction memory is disabled")
        mid = int(req["correction_id"])
        deleted = engine.memory.remove(mid)
        entries = [c.to_dict() for c in engine.memory.list_all()]
        return {"id": rid, "ok": True, "deleted": deleted, "entries": entries}
    if cmd == "memory_audit":
        if engine.config.minimal:
            raise ValueError("memory audit is disabled in minimal mode")
        if engine.memory is None:
            raise ValueError("correction memory is disabled")
        sched = getattr(engine, "scheduler", None)
        if sched is None:
            raise ValueError("background learning scheduler is not active")
        dry_run_raw = req.get("dry_run", False)
        dry_run = _strict_bool(dry_run_raw, field="dry_run")
        max_entries_raw = req.get("max_entries")
        if max_entries_raw is None:
            max_entries: int | None = None
        elif isinstance(max_entries_raw, bool):
            raise ValueError("invalid max_entries: expected integer")
        else:
            max_entries = max(1, min(int(max_entries_raw), 500))
        model_override = str(req.get("model") or "").strip() or None
        started = sched.trigger_memory_audit_now(
            dry_run=dry_run,
            max_entries=max_entries,
            model_override=model_override,
        )
        return {
            "id": rid,
            "ok": True,
            "started": started,
            "dry_run": dry_run,
            "learning": sched.snapshot(),
        }
    if cmd == "review_list":
        from ..cli.review import diff_segments, format_inline_diff
        limit = max(1, min(int(req.get("limit", 500)), 1000))
        before_raw = req.get("before_id")
        before_id = int(before_raw) if before_raw is not None else None
        project = str(req.get("project") or "")
        query = str(req.get("query") or "")
        if engine.store is None:
            return {
                "id": rid,
                "ok": True,
                "total": 0,
                "next_cursor": None,
                "projects": [],
                "items": [],
            }
        rows = engine.store.list_flagged(
            limit=limit + 1, before_id=before_id, project=project, query=query
        )
        has_more = len(rows) > limit
        if has_more:
            rows = rows[:limit]
        total = engine.store.count_flagged(project=project, query=query)
        projects = engine.store.list_flagged_project_counts()
        items: list[dict] = []
        for r in rows:
            teacher_t = r.teacher_text or ""
            segs, changed_words = diff_segments(r.final_text, teacher_t)
            item: dict = {
                "clip_id": r.id,
                "file": r.file,
                "started_at": r.started_at,
                "duration_s": round(r.duration_s, 2),
                "final_text": r.final_text,
                "teacher_text": teacher_t,
                "teacher_model": r.teacher_model or "",
                "project": Path(r.temple_project).name if r.temple_project else "",
                "diff": format_inline_diff(r.final_text, teacher_t),
                "segments": segs,
                "changed_words": changed_words,
            }
            ap = engine.store.audio_path_for(r.file)
            if ap:
                item["audio_path"] = ap
            items.append(item)
        next_cursor = items[-1]["clip_id"] if has_more and items else None
        return {
            "id": rid,
            "ok": True,
            "total": total,
            "next_cursor": next_cursor,
            "projects": projects,
            "items": items,
        }
    if cmd == "review_decide":
        from ..cli.review import apply_review_decision_with_revision
        if engine.store is None:
            raise ValueError("clip store is disabled")
        cid = int(req["clip_id"])
        decision = str(req.get("decision") or "").strip().lower()
        custom = req.get("corrected_text")
        row = engine.store.get_clip(cid)
        if row is None:
            raise ValueError(f"clip #{cid} not found")
        if row.status != "flagged":
            raise ValueError(f"clip #{cid} is not flagged (status={row.status})")
        rev, pairs = apply_review_decision_with_revision(
            engine.store,
            engine.memory,
            row,
            decision=decision,
            custom_text=str(custom) if custom is not None else None,
        )
        if not rev:
            raise ValueError(f"clip #{cid} could not be updated")
        remaining = engine.store.count_flagged()
        return {
            "id": rid,
            "ok": True,
            "clip_id": cid,
            "decision": decision,
            "reviewed_at": rev,
            "learned": [{"heard": h, "corrected": c} for h, c in pairs],
            "remaining_flagged": remaining,
            "memory_count": engine.memory.count() if engine.memory is not None else 0,
        }
    if cmd == "review_decide_batch":
        from ..cli.review import apply_review_decision_with_revision
        if engine.store is None:
            raise ValueError("clip store is disabled")
        raw_decisions = req.get("decisions")
        if not isinstance(raw_decisions, list) or not raw_decisions:
            raise ValueError("review_decide_batch requires a non-empty decisions list")
        if len(raw_decisions) > 100:
            raise ValueError("review_decide_batch supports at most 100 decisions per batch")
        results: list[dict] = []
        for entry in raw_decisions:
            if not isinstance(entry, dict) or "clip_id" not in entry:
                results.append({"clip_id": None, "ok": False, "error": "invalid decision entry"})
                continue
            try:
                cid = int(entry["clip_id"])
            except (TypeError, ValueError):
                results.append({"clip_id": None, "ok": False, "error": "invalid clip_id"})
                continue
            decision = str(entry.get("decision") or "").strip().lower()
            if decision not in ("approve", "reject"):
                results.append({
                    "clip_id": cid,
                    "ok": False,
                    "error": "batch decision must be 'approve' or 'reject'",
                })
                continue
            row = engine.store.get_clip(cid)
            if row is None:
                results.append({"clip_id": cid, "ok": False, "error": f"clip #{cid} not found"})
                continue
            if row.status != "flagged":
                results.append({
                    "clip_id": cid,
                    "ok": False,
                    "error": f"clip #{cid} is not flagged (status={row.status})",
                })
                continue
            rev, pairs = apply_review_decision_with_revision(
                engine.store, engine.memory, row, decision=decision
            )
            if not rev:
                results.append({
                    "clip_id": cid,
                    "ok": False,
                    "error": f"clip #{cid} was already updated",
                })
                continue
            results.append({
                "clip_id": cid,
                "ok": True,
                "decision": decision,
                "reviewed_at": rev,
                "learned": [{"heard": h, "corrected": c} for h, c in pairs],
            })
        remaining = engine.store.count_flagged()
        return {
            "id": rid,
            "ok": True,
            "results": results,
            "remaining_flagged": remaining,
            "memory_count": engine.memory.count() if engine.memory is not None else 0,
        }
    if cmd == "review_undo":
        if engine.store is None:
            raise ValueError("clip store is disabled")
        cid = int(req["clip_id"])
        expected_rev = str(req.get("expected_reviewed_at") or "").strip()
        if not expected_rev:
            raise ValueError("review_undo requires expected_reviewed_at from the review_decide response")
        reopened = engine.store.reopen_review(cid, expected_reviewed_at=expected_rev)
        if reopened is None:
            raise ValueError(f"clip #{cid} cannot be reopened")
        if engine.memory is not None:
            engine.memory.undo_decision(expected_rev)
        remaining = engine.store.count_flagged()
        return {
            "id": rid,
            "ok": True,
            "clip_id": cid,
            "status": "flagged",
            "remaining_flagged": remaining,
            "memory_count": engine.memory.count() if engine.memory is not None else 0,
        }
    if cmd == "config_get":
        fresh_cfg = load_config(config_path)
        return {
            "id": rid,
            "ok": True,
            "config": sanitized_config_dict(fresh_cfg, config_path=config_path),
        }
    if cmd == "config_set":
        updates = req.get("updates")
        if not isinstance(updates, dict) or not updates:
            raise ValueError("config_set requires a non-empty updates object")
        saved_path = save_config_updates(updates, path=config_path)
        fresh_cfg = load_config(saved_path)
        return {
            "id": rid,
            "ok": True,
            "saved": True,
            "restart_required": True,
            "config": sanitized_config_dict(fresh_cfg, config_path=saved_path),
        }
    if cmd == "adapter_rollback":
        from .lora import DEFAULT_ADAPTERS_DIR, rollback_adapter

        sched = getattr(engine, "scheduler", None)
        adapters_root = getattr(sched, "_adapters_dir", DEFAULT_ADAPTERS_DIR)
        expected_base = (
            engine.stt.model_id
            if getattr(engine.stt, "backend_name", "") == "cohere"
            else None
        )
        is_managed = _is_managed_active_adapter(engine.config.stt.adapter)
        if is_managed and streams:
            raise ValueError("cannot roll back voice model while dictation is active")

        prev_live_adapter = getattr(engine.stt, "adapter_path", "") or ""

        def _reload_before_commit(candidate: Path | None) -> None:
            if not is_managed:
                return
            reload_target = str(candidate) if candidate else ""
            if callable(on_rollback_reload):
                reload_ok = bool(on_rollback_reload(reload_target))
            else:
                reload_ok = bool(engine.reload_adapter(reload_target))
            if not reload_ok:
                raise RuntimeError("failed to load previous voice adapter; active adapter unchanged")

        def _restore_live_on_commit_error() -> None:
            if not is_managed:
                return
            if callable(on_rollback_reload):
                ok = bool(on_rollback_reload(prev_live_adapter))
            else:
                ok = bool(engine.reload_adapter(prev_live_adapter))
            if not ok:
                print(
                    "abra-engine: warning — failed to restore live adapter after rollback commit error",
                    file=sys.stderr,
                    flush=True,
                )

        # Validation, live reload, and symlink commit execute under one `_adapters_lock`.
        target = rollback_adapter(
            adapters_root,
            expected_base_model=expected_base,
            before_commit=_reload_before_commit,
            on_commit_error=_restore_live_on_commit_error,
            strict=True,
        )
        return {
            "id": rid,
            "ok": True,
            "active_adapter": str(target) if target else "",
            "reloaded": is_managed,
        }
    if cmd == "learning_status":
        sched = getattr(engine, "scheduler", None)
        if sched is not None:
            learning = sched.snapshot()
        else:
            tmp_sched = LearningScheduler(
                store=engine.store,
                learning_config=engine.config.learning,
                vocab_provider=engine._vocab_terms,
                last_activity_fn=lambda: engine._last_user_activity,
                config_path=config_path,
                model_id=engine.stt.model_id,
                backend_name=getattr(engine.stt, "backend_name", ""),
            )
            learning = tmp_sched.snapshot()
        learning["adapter_swap_seq"] = int(getattr(engine, "_adapter_swap_seq", 0))
        learning["adapter_swap_pending"] = bool(getattr(engine, "_adapter_swap_pending", False))
        return {"id": rid, "ok": True, "learning": learning}
    if cmd == "learning_run_teacher":
        if engine.config.minimal:
            raise ValueError("background learning is disabled in minimal mode")
        sched = getattr(engine, "scheduler", None)
        if sched is None:
            raise ValueError("background learning scheduler is not active")
        started = sched.trigger_teacher_now()
        return {"id": rid, "ok": True, "started": started, "learning": sched.snapshot()}
    if cmd == "learning_run_finetune":
        if engine.config.minimal:
            raise ValueError("background learning is disabled in minimal mode")
        sched = getattr(engine, "scheduler", None)
        if sched is None:
            raise ValueError("background learning scheduler is not active")
        started = sched.trigger_finetune_now()
        return {"id": rid, "ok": True, "started": started, "learning": sched.snapshot()}
    if cmd == "paste_confirmed":
        clip_id = req.get("clip_id")
        armed = bool(engine.confirm_paste(int(clip_id))) if clip_id is not None else False
        return {"id": rid, "ok": True, "clip_id": clip_id, "armed": armed}
    if cmd == "paste_cancel":
        clip_id = req.get("clip_id")
        cancelled = bool(engine.cancel_paste(int(clip_id))) if clip_id is not None else False
        return {"id": rid, "ok": True, "clip_id": clip_id, "cancelled": cancelled}
    if cmd == "refine_text":
        raw_text = str(req.get("text") or "").strip()
        if not raw_text:
            raise ValueError("refine_text requires non-empty text")
        if len(raw_text) > 8000:
            raise ValueError("refine_text input exceeds 8000 character limit")
        style = str(req.get("style") or "crisp").strip().lower()
        refined_text, repair_ms, repair_model = engine.refine_text(raw_text, style=style)
        return {
            "id": rid,
            "ok": True,
            "text": refined_text,
            "refined": refined_text != raw_text,
            "repair_ms": round(repair_ms, 1),
            "repair_model": repair_model,
            "style": style,
        }
    if cmd == "transcribe":
        audio, sr = sf.read(req["wav"], dtype="float32")
        if audio.ndim > 1:
            audio = audio[:, 0]
        if sr != SAMPLE_RATE:
            raise ValueError(f"expected {SAMPLE_RATE}Hz wav, got {sr}")
        now = time.time()
        sec_text = str(req.get("secondary_transcript") or "").strip() or None
        result = engine.process_clip(
            audio,
            req.get("started", now),
            req.get("ended", now),
            defer_watch=bool(req.get("confirm_paste", False)),
            secondary_transcript=sec_text,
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
        sec_text = str(req.get("secondary_transcript") or "").strip() or None
        result = engine.process_clip(
            sr_res.audio,
            sess.started,
            req.get("ended", now),
            defer_watch=bool(req.get("confirm_paste", False)),
            pre_transcribed_raw=sr_res.raw_text,
            pre_stt_ms=sr_res.tail_stt_ms,
            secondary_transcript=sec_text,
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
    # Catch BOTH `--model` CLI flags AND `ABRA_MODEL` env overrides so a temporary
    # model override can never promote or persist an adapter incompatible with config.toml.
    model_override_mismatch = engine.stt.model_id.strip() != persisted_stt_model(args.config).strip()

    stdout_lock = threading.Lock()
    streams: dict[str, StreamSession] = {}
    swap_lock = threading.Lock()
    active_utterances = 0
    pending_swap: list[tuple[str, bool]] = []  # (adapter_path, persist_active_if_unset)
    engine._adapter_swap_seq = 0
    engine._adapter_swap_pending = False

    def _emit(payload: dict) -> None:
        line = json.dumps(payload, allow_nan=False)
        with stdout_lock:
            print(line, flush=True)

    def _apply_swap_locked(target_path: str, *, persist_active_if_unset: bool) -> bool:
        """Execute an adapter swap while `swap_lock` guarantees no stream is active."""
        cur = (engine.config.stt.adapter or "").strip()
        if persist_active_if_unset:
            is_managed = _is_managed_active_adapter(cur)
            should_activate = is_managed or (cfg.learning.auto_finetune and not cur)
            if not should_activate:
                return False
            # Respect a pinned adapter or a different saved model written via config_set
            # since startup so persisting `~/.abra/adapters/active` never breaks next launch.
            try:
                persisted_cfg = load_config(args.config)
                persisted_adapter = (persisted_cfg.stt.adapter or "").strip()
                if persisted_adapter and not _is_managed_active_adapter(persisted_adapter):
                    return False
                saved_model_matches = persisted_stt_model(args.config).strip() == engine.stt.model_id.strip()
            except Exception:
                saved_model_matches = False
        else:
            saved_model_matches = False
        if not engine.reload_adapter(target_path):
            return False
        if persist_active_if_unset and cfg.learning.auto_finetune and not cur and saved_model_matches:
            try:
                updated, _ = set_adapter_if_unset(
                    "~/.abra/adapters/active",
                    path=args.config,
                    expected_model=engine.stt.model_id,
                )
                if updated:
                    engine.config = replace(
                        engine.config, stt=replace(engine.config.stt, adapter="~/.abra/adapters/active")
                    )
            except Exception:
                pass
        engine._adapter_swap_seq = int(getattr(engine, "_adapter_swap_seq", 0)) + 1
        return True

    def _request_adapter_swap(target_path: str, *, persist_active_if_unset: bool) -> bool:
        with swap_lock:
            if streams or active_utterances > 0:
                pending_swap[:] = [(target_path, persist_active_if_unset)]
                engine._adapter_swap_pending = True
                return False
            return _apply_swap_locked(target_path, persist_active_if_unset=persist_active_if_unset)

    def _flush_pending_swap() -> None:
        with swap_lock:
            if streams or active_utterances > 0 or not pending_swap:
                return
            target_path, persist = pending_swap.pop(0)
            engine._adapter_swap_pending = bool(pending_swap)
            _apply_swap_locked(target_path, persist_active_if_unset=persist)

    fb_gemini_key = cfg.repair.api_key if cfg.repair.provider == "gemini" else ""
    scheduler = LearningScheduler(
        store=engine.store,
        learning_config=cfg.learning,
        vocab_provider=engine._vocab_terms,
        last_activity_fn=lambda: engine._last_user_activity,
        is_busy_fn=lambda: engine.is_dictating() or bool(streams) or active_utterances > 0,
        config_path=args.config,
        model_id=engine.stt.model_id,
        backend_name=(
            "override"
            if model_override_mismatch
            else getattr(engine.stt, "backend_name", "")
        ),
        memory=engine.memory,
        memory_auditor_factory=lambda lcfg: create_memory_auditor(
            lcfg, fallback_gemini_key=fb_gemini_key
        ),
        on_adapter_promoted=lambda path: _request_adapter_swap(path, persist_active_if_unset=True),
    )
    engine.scheduler = scheduler
    scheduler.start()

    def _on_signal(signum: int, _frame: object) -> None:
        # Ignore repeat signals so `finally:` retains single uninterruptible ownership
        # of process-group termination and reaping.
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    _emit({"event": "ready", "model": engine.model_id})

    try:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            req = None
            in_utterance_cmd = False
            try:
                req = json.loads(line)
                cmd_name = req.get("cmd") if isinstance(req, dict) else None
                if cmd_name in ("stream_start", "stream_chunk", "stream_end", "stream_abort", "transcribe"):
                    if cmd_name in ("stream_start", "transcribe"):
                        engine.mark_user_activity()
                    with swap_lock:
                        active_utterances += 1
                    in_utterance_cmd = True
                resp = handle_request(
                    engine,
                    req,
                    streams=streams,
                    config_path=args.config,
                    on_rollback_reload=lambda p: _request_adapter_swap(p, persist_active_if_unset=False),
                )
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
            finally:
                if in_utterance_cmd:
                    with swap_lock:
                        active_utterances = max(0, active_utterances - 1)
                    _flush_pending_swap()
            _emit(resp)
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        scheduler.stop(timeout_s=6.0)


if __name__ == "__main__":
    main()
