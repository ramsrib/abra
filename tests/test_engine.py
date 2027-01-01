"""Unit tests for abra's modular engine, self-improving loop, and snake_case schemas.

Runs fast and completely offline (no MLX weights, no network calls).
"""

from __future__ import annotations

import base64
import json
import os
import re
import socket
import sqlite3
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
import soundfile as sf

from abra.cli.finetune import _CachedExample, run_finetune, train_lora_on_model
from abra.cli.review import _flagged_payload, apply_review_decision, format_inline_diff
from abra.engine.config import (
    DEFAULT_STT_MODEL,
    LEGACY_PARAKEET_MODEL,
    AbraConfig,
    RepairConfig,
    SttConfig,
    load_config,
    resolve_api_key,
)
from abra.engine.context import (
    ContextSnapshot,
    NullContextProvider,
    TempleContextProvider,
    read_transcript_turns,
    resolve_transcript_path,
)
from abra.engine.core import Engine
from abra.engine.dictionary import Dictionary
from abra.engine.edit_watcher import EditWatcher, classify_submission
from abra.engine.eval import compute_wer, export_verified_dataset, should_promote
from abra.engine.lora import (
    AdapterConfig,
    LoRALinear,
    apply_lora,
    count_trainable_params,
    load_adapter,
    promote_adapter,
    remove_lora,
    rollback_adapter,
    save_adapter,
)
from abra.engine.memory import (
    Correction,
    CorrectionMemory,
    extract_diff_pairs,
    is_plausible_asr_pair,
    phonetic_similarity,
)
from abra.engine.repair import (
    AnthropicRepairBackend,
    FallbackRepairBackend,
    GeminiRepairBackend,
    NoopRepairBackend,
    OpenAICompatRepairBackend,
    build_repair_prompt,
    create_repair,
    validate_repair_output,
)
from abra.engine.serve import handle_request
from abra.engine.store import Store
from abra.engine.stream import StreamSession
from abra.engine.stt import SAMPLE_RATE, infer_backend_name
from abra.engine.teacher import run_teacher_batch, texts_substantively_agree

SNAKE_RE = re.compile(r"^[a-z][a-z0-9_]*$")


def assert_all_snake_case_keys(tc: unittest.TestCase, obj, path: str = "root") -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            tc.assertRegex(str(k), SNAKE_RE, f"non-snake_case key at {path}.{k}")
            assert_all_snake_case_keys(tc, v, f"{path}.{k}")
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            assert_all_snake_case_keys(tc, item, f"{path}[{idx}]")


class FakeStt:
    backend_name = "fake"
    load_ms = 12.0
    warmup_ms = 5.0

    def __init__(self, text: str, model_id: str = "fake-stt"):
        self.text = text
        self.model_id = model_id
        self.calls = 0

    def transcribe(self, audio: np.ndarray) -> str:
        self.calls += 1
        return self.text


class FakeRepair:
    provider_name = "fake_llm"
    model = "fake-fast"

    def __init__(self, fn):
        self._fn = fn
        self.last_kwargs: dict = {}

    def repair(self, raw_text, *, context=None, corrections=None, vocab_terms=None, max_context_chars=1200) -> str:
        self.last_kwargs = {
            "raw_text": raw_text,
            "context": context,
            "corrections": corrections or [],
            "vocab_terms": vocab_terms or [],
            "max_context_chars": max_context_chars,
        }
        return self._fn(raw_text)


class FakeTeacher:
    def __init__(self, mapping: dict[str, str], model: str = "fake-teacher"):
        self._mapping = mapping
        self.model = model

    def transcribe_audio(self, wav_path: Path, *, context_summary: str = "", vocab_terms=None) -> str:
        return self._mapping.get(wav_path.name, "")


class ConfigAndBackendSelectionTests(unittest.TestCase):
    def test_defaults_and_minimal_mode(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = load_config(Path(tmp) / "missing.toml")
            self.assertEqual(cfg.stt.model, DEFAULT_STT_MODEL)
            self.assertEqual(infer_backend_name(cfg.stt), "cohere")
            # Cloud AI cleanup is strictly opt-in so ambient API keys never enable it silently.
            self.assertFalse(cfg.repair.enabled)
            self.assertEqual(cfg.repair.provider, "none")
            self.assertTrue(cfg.context.enabled)

            minimal = cfg.as_minimal(use_parakeet=True)
            self.assertEqual(minimal.stt.model, LEGACY_PARAKEET_MODEL)
            self.assertEqual(infer_backend_name(minimal.stt), "parakeet")
            self.assertFalse(minimal.repair.enabled)
            self.assertEqual(minimal.repair.provider, "none")
            self.assertFalse(minimal.context.enabled)
            self.assertFalse(minimal.memory.enabled)
            self.assertFalse(minimal.learning.edit_watcher)

    def test_toml_and_env_overrides(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "config.toml"
            p.write_text(
                '[stt]\nmodel = "mlx-community/parakeet-tdt-0.6b-v3"\n'
                '[repair]\nenabled = true\nprovider = "anthropic"\nmodel = "claude-haiku-4-5-20251001"\n'
                '[context]\nenabled = false\n'
            )
            cfg = load_config(p)
            self.assertEqual(infer_backend_name(cfg.stt), "parakeet")
            self.assertEqual(cfg.repair.provider, "anthropic")
            self.assertFalse(cfg.context.enabled)

            with mock.patch.dict(os.environ, {"ABRA_MINIMAL": "1"}):
                cfg2 = load_config(p)
                self.assertFalse(cfg2.repair.enabled)
                self.assertFalse(cfg2.memory.enabled)

    def test_http_backend_inference(self):
        self.assertEqual(infer_backend_name(SttConfig(url="http://stt-host.local:8765")), "http")
        self.assertEqual(infer_backend_name(SttConfig(model="mlx-community/parakeet-tdt-0.6b-v2")), "parakeet")
        self.assertEqual(infer_backend_name(SttConfig(model="mlx-community/cohere-transcribe-2.0-8bit")), "cohere")


class MemoryTests(unittest.TestCase):
    def test_extract_diff_pairs_and_ranking(self):
        pairs = extract_diff_pairs(
            "Take a look at this clot session on tempo",
            "Take a look at this Claude session on Temple",
        )
        self.assertEqual(pairs, [("clot", "Claude"), ("tempo", "Temple")])

        # Unrelated completely different prompt yields no pairs
        self.assertEqual(extract_diff_pairs("hello world", "completely different sentence here"), [])

        # Plausible ASR phonetic mishears vs human prose rewrites / stopword swaps / edit typos
        for heard, corrected in [
            ("clot", "Claude"),
            ("tempo", "Temple"),
            ("aux length", "oxlint"),
            ("socks", "docs"),
            ("wise", "voice"),
            ("mission", "machine"),
            ("connect", "collect"),
            ("pool", "pull"),
            ("Abroad", "Abra"),
            ("Tool", "2"),
            ("US", "ios"),
            ("class", "sightglass"),
            ("Have a good", "how about"),
            ("temple", "Temple"),
        ]:
            self.assertTrue(
                is_plausible_asr_pair(heard, corrected),
                f"expected plausible: {heard!r} -> {corrected!r} (sim={phonetic_similarity(heard, corrected):.2f})",
            )

        for heard, corrected in [
            ("hand", "fingure"),
            ("suits", "works"),
            ("pushed", "move"),
            ("is", "before was"),
            ("transcript", "audio but"),
            ("the audio file", "both"),
            ("chose me with", "says"),
            ("man skin", "men"),
            ("them", "that"),
            ("from", "as"),
            ("and", "send"),
            ("Thank you", "if its extendable"),
            ("a HTTP serving", "live"),
            ("like when you actually", "the design"),
        ]:
            self.assertFalse(
                is_plausible_asr_pair(heard, corrected),
                f"expected noisy: {heard!r} -> {corrected!r} (sim={phonetic_similarity(heard, corrected):.2f})",
            )

        # Prose rewrites and stopword swaps inside an otherwise similar sentence are ignored
        self.assertEqual(
            extract_diff_pairs(
                "This suits the audio file from the transcript.",
                "This works both as the audio but.",
            ),
            [],
        )

        with tempfile.TemporaryDirectory() as tmp:
            mem = CorrectionMemory(Path(tmp) / "memory.db")
            # Passive user_edit stays staged at count=1 and activates at count>=2
            mem.record("clot", "Claude", context_hint="abra", source="user_edit")
            self.assertEqual(mem.relevant("check this clot session", project="/Users/s/abra", limit=5), [])
            mem.record("clot", "Claude", context_hint="abra", source="user_edit")
            # teacher_approved and manual activate immediately on count=1
            mem.record("aux length", "oxlint", context_hint="web-app", source="teacher_approved")
            mem.record("socks", "docs", context_hint="abra", source="manual")
            # Legacy noisy non-manual rows are hidden from relevant() and removed by prune_noisy()
            mem.record("suits", "works", context_hint="abra", source="user_edit")
            mem.record("suits", "works", context_hint="abra", source="user_edit")
            mem.record("from", "as", context_hint="abra", source="user_edit")
            mem.record("from", "as", context_hint="abra", source="user_edit")
            # Explicit manual entries are never pruned even if non-phonetic
            mem.record("foo", "bar_baz", context_hint="abra", source="manual")
            self.assertEqual(mem.count(), 6)

            top = mem.relevant("check this clot suits from socks", project="/Users/s/abra", limit=10)
            returned = {(c.heard, c.corrected) for c in top}
            self.assertIn(("clot", "Claude"), returned)
            self.assertIn(("socks", "docs"), returned)
            self.assertIn(("foo", "bar_baz"), returned)
            self.assertNotIn(("suits", "works"), returned)
            self.assertNotIn(("from", "as"), returned)
            self.assertEqual(top[0].heard, "clot")
            self.assertEqual(top[0].corrected, "Claude")
            self.assertEqual(top[0].count, 2)
            assert_all_snake_case_keys(self, top[0].to_dict())

            pruned = mem.prune_noisy()
            self.assertEqual({(c.heard, c.corrected) for c in pruned}, {("suits", "works"), ("from", "as")})
            self.assertEqual(mem.count(), 4)
            mem.close()

    def test_memory_edge_cases_unicode_polarity_acronyms_undo_and_cancel_race(self):
        # Polarity/negation flips and ordinary Title-Case stopword swaps are rejected
        for heard, corrected in [
            ("good", "bad"),
            ("don't", "do"),
            ("enable", "disable"),
            ("unsafe", "safe"),
            ("and", "Send"),
            ("can", "Cancel"),
            ("Tool", "2 отправь личное сообщение"),
        ]:
            self.assertFalse(is_plausible_asr_pair(heard, corrected), f"should reject {heard!r}->{corrected!r}")

        # Passive single-word Cyrillic/unrelated and polarity swaps must NOT learn or mark user_edit
        self.assertEqual(classify_submission("Tool", "2 отправь личное сообщение"), ("unrelated", []))
        self.assertEqual(classify_submission("good", "bad"), ("unrelated", []))

        # Single-word extract_diff_pairs works identically across passive, History, and Review
        for h, c in [("Tool", "2"), ("US", "ios"), ("class", "sightglass"), ("clot", "Claude")]:
            self.assertEqual(extract_diff_pairs(h, c), [(h, c)])

        # Meaningful capitalization fixes are reachable; ordinary sentence-initial casing is ignored
        self.assertEqual(extract_diff_pairs("check api today", "check API today"), [("api", "API")])
        self.assertEqual(extract_diff_pairs("hello world", "Hello world"), [])
        self.assertEqual(classify_submission("check api today", "check API today"), ("user_edit", [("api", "API")]))

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            mem = CorrectionMemory(tmp_path / "memory.db")
            store = Store(tmp_path / "clips")

            # Acronym hints ("US" -> "ios") match case-sensitively on whole tokens only
            mem.record("US", "ios", context_hint="abra", source="user_edit")
            mem.record("US", "ios", context_hint="abra", source="user_edit")
            self.assertEqual(mem.relevant("please help us", project="/tmp/abra"), [])
            self.assertEqual(mem.relevant("business as usual", project="/tmp/abra"), [])
            self.assertEqual(mem.relevant("music", project="/tmp/abra"), [])
            self.assertEqual(mem.relevant("unrelated sentence", project="/tmp/abra"), [])
            hit = mem.relevant("check US build", project="/tmp/other")
            self.assertEqual([(c.heard, c.corrected) for c in hit], [("US", "ios")])

            # Review undo MUST restore source back to `user_edit` (inactive at count=1)
            mem.record("clot", "Claude", context_hint="abra", source="user_edit")
            self.assertEqual(mem.relevant("open clot", project="/tmp/abra"), [])
            mem.record("clot", "Claude", context_hint="abra", source="teacher_approved", decision_id="rev-1")
            self.assertEqual(len(mem.relevant("open clot", project="/tmp/abra")), 1)
            mem.undo_decision("rev-1")
            row = [c for c in mem.list_all() if c.heard == "clot"][0]
            self.assertEqual((row.count, row.source), (1, "user_edit"))
            self.assertEqual(mem.relevant("open clot", project="/tmp/abra"), [])

            # Same for manual Review edit undo
            mem.record("clot", "Claude", context_hint="abra", source="manual", decision_id="rev-2")
            self.assertEqual(len(mem.relevant("open clot", project="/tmp/abra")), 1)
            mem.undo_decision("rev-2")
            row2 = [c for c in mem.list_all() if c.heard == "clot"][0]
            self.assertEqual((row2.count, row2.source), (1, "user_edit"))
            self.assertEqual(mem.relevant("open clot", project="/tmp/abra"), [])

            # History re-edit isolation: reverting clip A MUST NOT delete clip B's correction
            seed = tmp_path / "vocab.toml"
            seed.write_text("[replace]\n")
            engine = Engine(
                stt=FakeStt("clot"),
                dictionary=Dictionary(seed, tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                memory=mem,
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            audio = np.zeros(SAMPLE_RATE, dtype=np.float32)
            clip_a, _ = store.save_clip(
                audio, raw_text="clot", final_text="clot",
                started=time.time(), ended=time.time() + 1, idle_s=None,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            clip_b, _ = store.save_clip(
                audio, raw_text="clot", final_text="clot",
                started=time.time() + 2, ended=time.time() + 3, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            # Clear earlier staged clot row first
            for e in mem.list_all():
                if e.heard == "clot":
                    mem.remove(e.id)
            r1 = handle_request(engine, {"id": 1, "cmd": "correct_clip", "clip_id": clip_a, "corrected_text": "Claude"})
            self.assertEqual(r1["learned"], [{"heard": "clot", "corrected": "Claude"}])
            # Forget learned correction, then teach via clip B
            clot_id = [e.id for e in mem.list_all() if e.heard == "clot"][0]
            mem.remove(clot_id)
            r2 = handle_request(engine, {"id": 2, "cmd": "correct_clip", "clip_id": clip_b, "corrected_text": "Claude"})
            self.assertEqual(r2["learned"], [{"heard": "clot", "corrected": "Claude"}])
            # Reverting clip A must NOT touch clip B's correction
            handle_request(engine, {"id": 3, "cmd": "correct_clip", "clip_id": clip_a, "corrected_text": "clot"})
            self.assertEqual([(e.heard, e.corrected) for e in mem.list_all() if e.heard == "clot"], [("clot", "Claude")])

            # Re-confirming a legacy v0.3.4 count=1 `user_edit` promotes it to `manual` without double-counting
            clip_legacy, _ = store.save_clip(
                audio, raw_text="socks", final_text="socks",
                started=time.time() + 4, ended=time.time() + 5, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            store.override_user_edit(clip_legacy, "docs")
            mem.record("socks", "docs", context_hint="abra", source="user_edit")
            self.assertFalse(any(e.heard == "socks" for e in mem.relevant("read socks", project="/tmp/abra")))
            r_prom = handle_request(engine, {"id": 4, "cmd": "correct_clip", "clip_id": clip_legacy, "corrected_text": "docs"})
            self.assertTrue(r_prom["ok"])
            socks_row = [e for e in mem.list_all() if e.heard == "socks"][0]
            self.assertEqual((socks_row.count, socks_row.source), (1, "manual"))
            self.assertTrue(any(e.heard == "socks" for e in mem.relevant("read socks", project="/tmp/abra")))

            # Deterministic cancellation-during-poll race test for EditWatcher.unwatch()
            tx = tmp_path / "race.jsonl"
            tx.write_text("")
            clip_race, _ = store.save_clip(
                audio, raw_text="check tempo logs", final_text="check tempo logs",
                started=time.time() + 6, ended=time.time() + 7, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            ctx = ContextSnapshot(session_id="s-race", cli="claude", project="/tmp/abra", transcript_path=str(tx))
            watcher = EditWatcher(store, mem, timeout_s=30)
            off = watcher.snapshot_offset(ctx)
            watcher.watch(clip_id=clip_race, final_text="check tempo logs", context=ctx, start_offset=off)
            with tx.open("a") as f:
                f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "check Temple logs"}}) + "\n")

            from abra.engine import edit_watcher as ew_mod
            real_read = ew_mod.read_transcript_turns_with_offsets

            def read_and_cancel(*args, **kwargs):
                res = real_read(*args, **kwargs)
                self.assertTrue(watcher.unwatch(clip_race))
                return res

            with mock.patch.object(ew_mod, "read_transcript_turns_with_offsets", side_effect=read_and_cancel):
                self.assertEqual(watcher.poll_once(), 0)
            race_row = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (clip_race,)).fetchone()
            self.assertEqual(race_row, ("pending", None))
            self.assertFalse(any(e.heard == "tempo" for e in mem.list_all()))

            # Polarity/negation flips, curly apostrophes, multi-word flips, and sentence-boundary casing
            self.assertEqual(
                extract_diff_pairs("please enable logging for me", "please disable logs for me"),
                [],
            )
            self.assertEqual(extract_diff_pairs("we don\u2019t go", "we do go"), [])
            self.assertEqual(extract_diff_pairs("we cannot go", "we can go"), [])
            self.assertEqual(extract_diff_pairs("Please do it", "please do it"), [])
            self.assertEqual(extract_diff_pairs("check this. please go", "check this. Please go"), [])

            # Non-loopback URL containing "localhost" in path must NOT initialize keyless openai_compat
            with mock.patch.dict(os.environ, {}, clear=True):
                self.assertIsInstance(
                    create_repair(
                        RepairConfig(
                            enabled=True,
                            provider="openai_compat",
                            base_url="https://evil.example/localhost/v1",
                            model="qwen",
                        )
                    ),
                    NoopRepairBackend,
                )

            # 5-step History forget/reteach/unchanged-resave/revert isolation: Clip B survives
            for e in mem.list_all():
                if e.heard == "clot":
                    mem.remove(e.id)
            clip_a2, _ = store.save_clip(
                audio, raw_text="clot", final_text="clot",
                started=time.time() + 7, ended=time.time() + 8, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            clip_b2, _ = store.save_clip(
                audio, raw_text="clot", final_text="clot",
                started=time.time() + 8, ended=time.time() + 9, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            handle_request(engine, {"id": 50, "cmd": "correct_clip", "clip_id": clip_a2, "corrected_text": "Claude"})
            for e in mem.list_all():
                if e.heard == "clot":
                    mem.remove(e.id)
            handle_request(engine, {"id": 51, "cmd": "correct_clip", "clip_id": clip_b2, "corrected_text": "Claude"})
            # Unchanged re-save on clip A must NOT steal clip B's ownership
            handle_request(engine, {"id": 52, "cmd": "correct_clip", "clip_id": clip_a2, "corrected_text": "Claude"})
            handle_request(engine, {"id": 53, "cmd": "correct_clip", "clip_id": clip_a2, "corrected_text": "clot"})
            clot_rows = [e for e in mem.list_all() if e.heard == "clot"]
            self.assertEqual(len(clot_rows), 1)
            self.assertEqual((clot_rows[0].count, clot_rows[0].source), (1, "manual"))

            # 2 passive observations -> promote A -> revert A -> B stays inactive user_edit at count=1
            mem.remove(clot_rows[0].id)
            store.override_user_edit(clip_a2, "Claude")
            store.override_user_edit(clip_b2, "Claude")
            mem.record("clot", "Claude", context_hint="abra", source="user_edit", decision_id=store.clip_contribution_id(clip_a2))
            mem.record("clot", "Claude", context_hint="abra", source="user_edit", decision_id=store.clip_contribution_id(clip_b2))
            handle_request(engine, {"id": 54, "cmd": "correct_clip", "clip_id": clip_a2, "corrected_text": "Claude"})
            handle_request(engine, {"id": 55, "cmd": "correct_clip", "clip_id": clip_a2, "corrected_text": "clot"})
            rem_clot = [e for e in mem.list_all() if e.heard == "clot"]
            self.assertEqual(len(rem_clot), 1)
            self.assertEqual((rem_clot[0].count, rem_clot[0].source), (1, "user_edit"))
            self.assertFalse(any(e.heard == "clot" for e in mem.relevant("open clot", project="/tmp/abra")))

            # Review approve -> History revert AND Review edit -> History revert remove superseded Review memory
            for dec_kind, extra in (("approve", {}), ("edit", {"corrected_text": "open Claude now"})):
                for e in mem.list_all():
                    if e.heard == "clot":
                        mem.remove(e.id)
                c_rev, _ = store.save_clip(
                    audio, raw_text="open clot now", final_text="open clot now",
                    started=time.time() + 10, ended=time.time() + 11, idle_s=1.0,
                    stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
                )
                store.mark_teacher_result(c_rev, teacher_text="open Claude now", teacher_model="g4", agreed=False)
                handle_request(engine, {"id": 60, "cmd": "review_decide", "clip_id": c_rev, "decision": dec_kind, **extra})
                self.assertTrue(any(e.heard == "clot" for e in mem.list_all()))
                handle_request(engine, {"id": 61, "cmd": "correct_clip", "clip_id": c_rev, "corrected_text": "open clot now"})
                self.assertFalse(any(e.heard == "clot" for e in mem.list_all()))

            # Corpus UUID isolation: two fresh Stores sharing one memory.db with IDENTICAL clip_id=1 never collide
            store_x = Store(tmp_path / "clips_x")
            store_y = Store(tmp_path / "clips_y")
            self.assertNotEqual(store_x.corpus_id, store_y.corpus_id)
            eng_x = Engine(
                stt=FakeStt("socks"),
                dictionary=Dictionary(seed, tmp_path / "user_x.toml"),
                context_provider=NullContextProvider(),
                memory=mem,
                repair=NoopRepairBackend(),
                store=store_x,
                keep_warm=False,
            )
            eng_y = Engine(
                stt=FakeStt("socks"),
                dictionary=Dictionary(seed, tmp_path / "user_y.toml"),
                context_provider=NullContextProvider(),
                memory=mem,
                repair=NoopRepairBackend(),
                store=store_y,
                keep_warm=False,
            )
            c_s1, _ = store_x.save_clip(
                audio, raw_text="socks", final_text="socks",
                started=time.time() + 20, ended=time.time() + 21, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            c_s2, _ = store_y.save_clip(
                audio, raw_text="socks", final_text="socks",
                started=time.time() + 22, ended=time.time() + 23, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            self.assertEqual(c_s1, c_s2)
            for e in mem.list_all():
                if e.heard == "socks":
                    mem.remove(e.id)
            handle_request(eng_x, {"id": 70, "cmd": "correct_clip", "clip_id": c_s1, "corrected_text": "docs"})
            handle_request(eng_y, {"id": 71, "cmd": "correct_clip", "clip_id": c_s2, "corrected_text": "docs"})
            handle_request(eng_y, {"id": 72, "cmd": "correct_clip", "clip_id": c_s2, "corrected_text": "socks"})
            socks_left = [e for e in mem.list_all() if e.heard == "socks"]
            self.assertEqual(len(socks_left), 1)
            self.assertEqual((socks_left[0].count, socks_left[0].source), (1, "manual"))

            # Multi-clip watcher contribution isolation: clip A forget -> multi-clip learns -> resave A -> revert A
            for e in mem.list_all():
                if e.heard == "tempo":
                    mem.remove(e.id)
            c_m0, _ = store_x.save_clip(
                audio, raw_text="check tempo logs", final_text="check tempo logs",
                started=time.time() + 24, ended=time.time() + 25, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            handle_request(eng_x, {"id": 73, "cmd": "correct_clip", "clip_id": c_m0, "corrected_text": "check Temple logs"})
            for e in mem.list_all():
                if e.heard == "tempo":
                    mem.remove(e.id)
            tx_multi = tmp_path / "multi.jsonl"
            tx_multi.write_text("")
            c_m1, _ = store_x.save_clip(
                audio, raw_text="check tempo", final_text="check tempo",
                started=time.time() + 26, ended=time.time() + 27, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            c_m2, _ = store_x.save_clip(
                audio, raw_text="logs today", final_text="logs today",
                started=time.time() + 28, ended=time.time() + 29, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            ctx_m = ContextSnapshot(session_id="sm", cli="claude", project="/tmp/abra", transcript_path=str(tx_multi))
            w_m = EditWatcher(store_x, mem, timeout_s=30)
            off_m = w_m.snapshot_offset(ctx_m)
            w_m.watch(clip_id=c_m1, final_text="check tempo", context=ctx_m, start_offset=off_m)
            w_m.watch(clip_id=c_m2, final_text="logs today", context=ctx_m, start_offset=off_m)
            with tx_multi.open("a") as f:
                f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "check Temple logs today"}}) + "\n")
            self.assertEqual(w_m.poll_once(), 2)
            w_m.stop()
            handle_request(eng_x, {"id": 74, "cmd": "correct_clip", "clip_id": c_m0, "corrected_text": "check Temple logs"})
            handle_request(eng_x, {"id": 75, "cmd": "correct_clip", "clip_id": c_m0, "corrected_text": "check tempo logs"})
            tempo_left = [e for e in mem.list_all() if e.heard == "tempo"]
            self.assertEqual(len(tempo_left), 1)
            self.assertEqual((tempo_left[0].count, tempo_left[0].source), (1, "user_edit"))
            store_x.close()
            store_y.close()

            # Legacy v0.3.4 schema migration:
            # (a) 1 passive + 1 teacher approval -> undo restores inactive user_edit
            # (b) 1 passive + 1 teacher approval -> unchanged resave + revert leaves passive intact & inactive
            # (c) 2 legacy passive observations -> reverting both clips removes correction completely
            legacy_db = tmp_path / "legacy_memory.db"
            con = sqlite3.connect(legacy_db)
            con.executescript(
                """
                CREATE TABLE corrections (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    heard TEXT NOT NULL, corrected TEXT NOT NULL,
                    context_hint TEXT NOT NULL DEFAULT '', source TEXT NOT NULL,
                    count INTEGER NOT NULL DEFAULT 1,
                    created_at TEXT NOT NULL, last_seen_at TEXT NOT NULL,
                    UNIQUE(heard, corrected, context_hint)
                );
                CREATE TABLE contributions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    decision_id TEXT NOT NULL,
                    correction_id INTEGER NOT NULL REFERENCES corrections(id) ON DELETE CASCADE
                );
                INSERT INTO corrections (id, heard, corrected, context_hint, source, count, created_at, last_seen_at)
                VALUES (1, 'clot', 'Claude', 'abra', 'teacher_approved', 2, '2026-12-01', '2026-12-02');
                INSERT INTO contributions (decision_id, correction_id) VALUES ('rev-legacy', 1);
                INSERT INTO corrections (id, heard, corrected, context_hint, source, count, created_at, last_seen_at)
                VALUES (2, 'wise', 'voice', 'abra', 'user_edit', 2, '2026-12-01', '2026-12-02');
                """
            )
            con.commit()
            con.close()
            leg_mem = CorrectionMemory(legacy_db)
            leg_store = Store(tmp_path / "legacy_clips")
            leg_eng = Engine(
                stt=FakeStt("clot"),
                dictionary=Dictionary(seed, tmp_path / "leg_user.toml"),
                context_provider=NullContextProvider(),
                memory=leg_mem,
                repair=NoopRepairBackend(),
                store=leg_store,
                keep_warm=False,
            )
            # (b) Migrated teacher approval + passive -> unchanged resave + revert leaves passive intact & inactive
            c_leg_rev, _ = leg_store.save_clip(
                audio, raw_text="open clot", final_text="open clot",
                started=time.time() + 30, ended=time.time() + 31, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            leg_store.db.execute(
                "UPDATE clips SET corrected='open Claude', status='teacher_approved', reviewed_at='rev-legacy' WHERE id=?",
                (c_leg_rev,),
            )
            leg_store.db.commit()
            handle_request(leg_eng, {"id": 80, "cmd": "correct_clip", "clip_id": c_leg_rev, "corrected_text": "open Claude"})
            handle_request(leg_eng, {"id": 81, "cmd": "correct_clip", "clip_id": c_leg_rev, "corrected_text": "open clot"})
            clot_leg = [e for e in leg_mem.list_all() if e.heard == "clot"]
            self.assertEqual(len(clot_leg), 1)
            self.assertEqual((clot_leg[0].count, clot_leg[0].source), (1, "user_edit"))
            self.assertFalse(any(e.heard == "clot" for e in leg_mem.relevant("open clot", project="/tmp/abra")))

            # (c) 2 legacy passive clips -> revert both -> removed completely
            c_lp1, _ = leg_store.save_clip(
                audio, raw_text="use wise", final_text="use wise",
                started=time.time() + 32, ended=time.time() + 33, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            c_lp2, _ = leg_store.save_clip(
                audio, raw_text="use wise", final_text="use wise",
                started=time.time() + 34, ended=time.time() + 35, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            leg_store.override_user_edit(c_lp1, "use voice")
            leg_store.override_user_edit(c_lp2, "use voice")
            handle_request(leg_eng, {"id": 82, "cmd": "correct_clip", "clip_id": c_lp1, "corrected_text": "use wise"})
            wise_mid = [e for e in leg_mem.list_all() if e.heard == "wise"]
            self.assertEqual((wise_mid[0].count, wise_mid[0].source), (1, "user_edit"))
            self.assertEqual(leg_mem.relevant("use wise", project="/tmp/abra"), [])
            handle_request(leg_eng, {"id": 83, "cmd": "correct_clip", "clip_id": c_lp2, "corrected_text": "use wise"})
            self.assertFalse(any(e.heard == "wise" for e in leg_mem.list_all()))

            # (d) New clip edited while memory is disabled MUST NOT decrement an existing legacy observation
            leg_mem.record("pool", "pull", context_hint="abra", source="user_edit")
            leg_mem.record("pool", "pull", context_hint="abra", source="user_edit")
            c_nomem, _ = leg_store.save_clip(
                audio, raw_text="git pool", final_text="git pool",
                started=time.time() + 36, ended=time.time() + 37, idle_s=1.0,
                stt_ms=50, model_id="fake", session_id=1, temple_project="/tmp/abra",
            )
            from abra.engine.config import MemoryConfig
            leg_eng_nomem = Engine(
                config=AbraConfig(memory=MemoryConfig(enabled=False)),
                stt=FakeStt("git pool"),
                dictionary=Dictionary(seed, tmp_path / "leg_nomem.toml"),
                context_provider=NullContextProvider(),
                memory=None,
                repair=NoopRepairBackend(),
                store=leg_store,
                keep_warm=False,
            )
            handle_request(leg_eng_nomem, {"id": 84, "cmd": "correct_clip", "clip_id": c_nomem, "corrected_text": "git pull"})
            handle_request(leg_eng, {"id": 85, "cmd": "correct_clip", "clip_id": c_nomem, "corrected_text": "git pool"})
            pool_rows = [e for e in leg_mem.list_all() if e.heard == "pool"]
            self.assertEqual(len(pool_rows), 1)
            self.assertEqual((pool_rows[0].count, pool_rows[0].source), (2, "user_edit"))

            # Runtime status_dict exposes effective `minimal`, `repair_is_local`, and `repair_fallback_provider`
            # without touching default ~/.abra/memory.db or spawning any network prewarm threads.
            remote_rep = OpenAICompatRepairBackend("k", "qwen", base_url="https://api.example.com/v1")
            remote_rep.prewarm = lambda: None
            st_remote = Engine(
                config=AbraConfig(
                    minimal=False,
                    memory=MemoryConfig(enabled=False),
                    repair=RepairConfig(enabled=True, provider="openai_compat", base_url="https://api.example.com/v1", model="qwen"),
                ),
                stt=FakeStt("hi"),
                dictionary=Dictionary(seed, tmp_path / "r1.toml"),
                context_provider=NullContextProvider(),
                memory=None,
                repair=remote_rep,
                store=None,
                keep_warm=False,
            ).status_dict()
            self.assertFalse(st_remote["minimal"])
            self.assertFalse(st_remote["repair_is_local"])
            self.assertEqual(st_remote["repair_fallback_provider"], "")

            local_primary = OpenAICompatRepairBackend("", "qwen", base_url="http://127.0.0.1:11434/v1")
            local_primary.prewarm = lambda: None
            local_fb = FallbackRepairBackend(local_primary, FakeRepair(lambda s: s))
            local_fb.prewarm = lambda: None
            st_local_fb = Engine(
                config=AbraConfig(
                    minimal=False,
                    memory=MemoryConfig(enabled=False),
                    repair=RepairConfig(enabled=True, provider="openai_compat", base_url="http://127.0.0.1:11434/v1", model="qwen"),
                ),
                stt=FakeStt("hi"),
                dictionary=Dictionary(seed, tmp_path / "r2.toml"),
                context_provider=NullContextProvider(),
                memory=None,
                repair=local_fb,
                store=None,
                keep_warm=False,
            ).status_dict()
            self.assertTrue(st_local_fb["repair_is_local"])
            self.assertEqual(st_local_fb["repair_fallback_provider"], "fake_llm")
            assert_all_snake_case_keys(self, st_local_fb)

            leg_store.close()
            leg_mem.close()

            watcher.stop()
            store.close()
            mem.close()


class RepairTests(unittest.TestCase):
    def test_noop_when_disabled_or_no_key(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertIsInstance(create_repair(RepairConfig(enabled=False)), NoopRepairBackend)
            self.assertIsInstance(create_repair(RepairConfig(enabled=True, provider="gemini")), NoopRepairBackend)

    def test_provider_selection_and_guardrails(self):
        gem = create_repair(RepairConfig(enabled=True, provider="gemini", api_key="k"))
        self.assertIsInstance(gem, GeminiRepairBackend)
        # API key MUST go via x-goog-api-key header, never in the URL query string.
        self.assertNotIn("key=", gem._url)
        with self.assertRaises(ValueError):
            GeminiRepairBackend("k", model="gemini bad space")

        self.assertIsInstance(
            create_repair(RepairConfig(enabled=True, provider="anthropic", api_key="k")),
            AnthropicRepairBackend,
        )
        self.assertIsInstance(
            create_repair(
                RepairConfig(enabled=True, provider="openai_compat", base_url="http://127.0.0.1:11434/v1", model="qwen")
            ),
            OpenAICompatRepairBackend,
        )

        # Guardrails reject empty, runaway hallucinations, and severe truncations
        self.assertEqual(validate_repair_output("hello world", ""), "hello world")
        self.assertEqual(validate_repair_output("hello world", "x" * 200), "hello world")
        long_raw = "This is a fairly long dictation sentence with plenty of words so truncation is obvious."
        self.assertEqual(validate_repair_output(long_raw, "Short."), long_raw)
        self.assertEqual(validate_repair_output("this clot session", "this Claude session"), "this Claude session")

    def test_prompt_includes_context_and_memory(self):
        ctx = ContextSnapshot(
            session_id="s1", cli="claude", project="/tmp/abra", title="dictation", recent_files=["core.py"]
        )
        corr = Correction(1, "clot", "Claude", "abra", "user_edit", 3, "2026-12-14T12:00:00-0800")
        prompt = build_repair_prompt("check clot", context=ctx, corrections=[corr], vocab_terms=["oxlint"])
        self.assertIn("oxlint", prompt)
        self.assertIn('"clot" -> "Claude"', prompt)
        self.assertIn("core.py", prompt)
        self.assertIn("Raw:\ncheck clot", prompt)

    def test_groq_primary_with_gemini_fallback(self):
        rep = create_repair(
            RepairConfig(
                enabled=True,
                provider="groq",
                model="qwen/qwen3.8-27b",
                api_key="gsk-test",
                fallback_provider="gemini",
                fallback_model="gemini-3.5-flash-lite",
                fallback_api_key="gem-test",
            )
        )
        self.assertIsInstance(rep, FallbackRepairBackend)
        self.assertEqual(rep.provider_name, "groq")

        # When primary raises (e.g. 429 rate limit), secondary transparently handles it
        fb = FallbackRepairBackend(
            FakeRepair(lambda _: (_ for _ in ()).throw(RuntimeError("HTTP 429"))),
            FakeRepair(lambda s: s.replace("clot", "Claude")),
        )
        self.assertEqual(fb.repair("check clot session"), "check Claude session")
        self.assertEqual(fb.last_used_model, "fake_llm:fake-fast")


class ContextAndEditWatcherTests(unittest.TestCase):
    def test_temple_socket_context_and_transcript_tail(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sock_path = tmp_path / "control.sock"
            tx_path = tmp_path / "sess-1.jsonl"
            tx_path.write_text(
                json.dumps({"type": "user", "message": {"role": "user", "content": "fix oxlint"}}) + "\n"
                + json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "Checking oxlint config."}]}}) + "\n"
            )

            # Spin up a tiny mock Temple control socket (simulating an older Temple
            # on protocol 4 that refuses sessions.focused, so abra asks for its
            # session list in the version it speaks).
            seen_legacy: list[dict] = []
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.listen(4)

            def serve_legacy():
                for _ in range(2):
                    conn, _ = srv.accept()
                    req = json.loads(conn.recv(4096).decode().strip())
                    seen_legacy.append(req)
                    if req.get("command") == "sessions.focused":
                        resp = {"version": 4, "error": {"code": "invalid", "message": "This temple command speaks protocol 5 and Temple speaks 4."}}
                    else:
                        resp = {
                            "version": 4,
                            "sessions": [
                                {"id": "other", "focused": False, "cli": "claude", "project": str(tmp_path), "title": "other", "host": ""},
                                {"id": "sess-1", "focused": True, "cli": "claude", "project": str(tmp_path), "title": "abra work", "host": ""},
                            ]
                        }
                    conn.sendall((json.dumps(resp) + "\n").encode())
                    conn.close()
                srv.close()

            t = threading.Thread(target=serve_legacy, daemon=True)
            t.start()

            with mock.patch("abra.engine.context.resolve_transcript_path", return_value=tx_path):
                prov = TempleContextProvider(
                    socket_path=sock_path,
                    include_git_files=False,
                    frontmost_checker=lambda: True,
                )
                snap = prov.capture()

            t.join(timeout=2)
            self.assertEqual([r["command"] for r in seen_legacy], ["sessions.focused", "sessions.ls"])
            self.assertEqual(seen_legacy[1]["version"], 4)
            self.assertIsNotNone(snap)
            self.assertEqual(snap.session_id, "sess-1")
            self.assertEqual(snap.title, "abra work")
            self.assertEqual(len(snap.recent_turns), 2)
            assert_all_snake_case_keys(self, snap.to_dict())

            # When another app is frontmost, Temple context MUST NOT be captured
            prov_bg = TempleContextProvider(
                socket_path=sock_path,
                include_git_files=False,
                frontmost_checker=lambda: False,
            )
            self.assertIsNone(prov_bg.capture())

            # When Temple isn't installed (no control.sock), capture short-circuits without spawning lsappinfo
            checker_called = [False]
            prov_missing = TempleContextProvider(
                socket_path=tmp_path / "nonexistent.sock",
                include_git_files=False,
                frontmost_checker=lambda: (checker_called.__setitem__(0, True) or True),
            )
            self.assertIsNone(prov_missing.capture())
            self.assertFalse(checker_called[0])

    def test_edit_watcher_distinguishes_unedited_send_vs_real_edit(self):
        self.assertEqual(classify_submission("check clot session", "check clot session")[0], "unedited_send")
        kind, pairs = classify_submission("check clot session", "check Claude session")
        self.assertEqual(kind, "user_edit")
        self.assertEqual(pairs, [("clot", "Claude")])

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = Store(tmp_path / "clips")
            mem = CorrectionMemory(tmp_path / "memory.db")
            tx = tmp_path / "sess.jsonl"
            tx.write_text("")
            audio = np.zeros(SAMPLE_RATE, dtype=np.float32)

            # Case 1: unedited send -> NEVER treated as ground truth
            cid1, _ = store.save_clip(
                audio, raw_text="we want temple", final_text="we want temple",
                started=time.time(), ended=time.time(), idle_s=None,
                stt_ms=100, model_id="fake", session_id=1,
            )
            ctx = ContextSnapshot(session_id="s", cli="claude", project="/tmp/abra", transcript_path=str(tx))
            watcher = EditWatcher(store, mem, timeout_s=30)
            off1 = watcher.snapshot_offset(ctx)
            watcher.watch(clip_id=cid1, final_text="we want temple", context=ctx, start_offset=off1)
            with tx.open("a") as f:
                f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "we want temple"}}) + "\n")
            watcher.poll_once()
            row1 = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid1,)).fetchone()
            self.assertEqual(row1, ("unedited_send", None))
            self.assertEqual(mem.count(), 0)

            # Case 2: real human edit -> saved as ground truth + immediately added to memory.db
            cid2, _ = store.save_clip(
                audio, raw_text="check tempo logs", final_text="check tempo logs",
                started=time.time(), ended=time.time(), idle_s=None,
                stt_ms=100, model_id="fake", session_id=1,
            )
            off2 = watcher.snapshot_offset(ctx)
            watcher.watch(clip_id=cid2, final_text="check tempo logs", context=ctx, start_offset=off2)
            with tx.open("a") as f:
                f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "check Temple logs"}}) + "\n")
            watcher.poll_once()
            row2 = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid2,)).fetchone()
            self.assertEqual(row2, ("user_edit", "check Temple logs"))
            self.assertEqual(mem.count(), 1)
            self.assertEqual(mem.list_all()[0].heard, "tempo")
            self.assertEqual(mem.list_all()[0].corrected, "Temple")
            watcher.stop()
            store.close()
            mem.close()


class EngineStoreTeacherReviewTests(unittest.TestCase):
    def test_additive_migration_on_legacy_clips_db(self):
        with tempfile.TemporaryDirectory() as tmp:
            clips_dir = Path(tmp) / "clips"
            clips_dir.mkdir()
            # Simulate an old 0.2 clips.db with minimal columns
            db = sqlite3.connect(clips_dir / "clips.db")
            db.execute("CREATE TABLE clips (id INTEGER PRIMARY KEY, file TEXT NOT NULL, transcript TEXT)")
            db.execute("INSERT INTO clips (file, transcript) VALUES ('old.wav', 'hello')")
            db.commit()
            db.close()

            store = Store(clips_dir)
            cols = {r[1] for r in store.db.execute("PRAGMA table_info(clips)")}
            self.assertTrue({"final_text", "temple_session_id", "teacher_text", "status", "correction_source"} <= cols)
            row = store.db.execute("SELECT transcript FROM clips WHERE file='old.wav'").fetchone()
            self.assertEqual(row[0], "hello")
            store.close()

    def test_engine_pipeline_and_protocol_snake_case(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            seed = tmp_path / "vocab.toml"
            seed.write_text('[replace]\n"a bra" = "abra"\n')
            user_vocab = tmp_path / "vocab.local.toml"
            mem = CorrectionMemory(tmp_path / "memory.db")
            mem.record("clot", "Claude", context_hint="abra", source="manual")
            store = Store(tmp_path / "clips")

            fake_stt = FakeStt("check this clot session in a bra")
            fake_repair = FakeRepair(lambda s: s.replace("clot", "Claude"))
            ctx = ContextSnapshot(session_id="s1", cli="claude", project="/tmp/abra", title="test")

            class FixedCtx:
                def capture(self): return ctx

            engine = Engine(
                stt=fake_stt,
                dictionary=Dictionary(seed, user_vocab),
                context_provider=FixedCtx(),
                memory=mem,
                repair=fake_repair,
                store=store,
                keep_warm=False,
            )

            wav_path = tmp_path / "in.wav"
            sf.write(wav_path, np.zeros(SAMPLE_RATE, dtype=np.float32), SAMPLE_RATE)

            resp_tx = handle_request(engine, {"id": 1, "cmd": "transcribe", "wav": str(wav_path)})
            self.assertTrue(resp_tx["ok"])
            self.assertEqual(resp_tx["text"], "check this Claude session in abra")
            self.assertEqual(resp_tx["raw_text"], "check this clot session in a bra")
            self.assertEqual(len(fake_repair.last_kwargs["corrections"]), 1)
            assert_all_snake_case_keys(self, resp_tx)

            resp_status = handle_request(engine, {"id": 2, "cmd": "status"})
            self.assertTrue(resp_status["ok"])
            self.assertEqual(resp_status["stt_backend"], "fake")
            self.assertEqual(resp_status["memory_count"], 1)
            assert_all_snake_case_keys(self, resp_status)

            # Repair failure must degrade cleanly to dictionary output
            failing_repair = FakeRepair(lambda _: (_ for _ in ()).throw(TimeoutError("slow")))
            engine2 = Engine(
                stt=FakeStt("run a bra"),
                dictionary=Dictionary(seed, user_vocab),
                context_provider=NullContextProvider(),
                memory=None,
                repair=failing_repair,
                store=None,
                keep_warm=False,
            )
            res2 = engine2.process_clip(np.zeros(SAMPLE_RATE, dtype=np.float32), time.time(), time.time())
            self.assertEqual(res2.text, "run abra")
            store.close()
            mem.close()

    def test_shadow_teacher_and_review_flow(self):
        self.assertTrue(texts_substantively_agree("Hello world.", "hello world"))
        self.assertFalse(texts_substantively_agree("No, more changes.", "No more changes."))
        self.assertFalse(texts_substantively_agree("we want temple", "we own Temple"))

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = Store(tmp_path / "clips")
            mem = CorrectionMemory(tmp_path / "memory.db")
            audio = np.zeros(SAMPLE_RATE * 2, dtype=np.float32)

            cid_ok, wav_ok = store.save_clip(
                audio, raw_text="looks great", final_text="looks great",
                started=time.time(), ended=time.time(), idle_s=None,
                stt_ms=100, model_id="cohere", session_id=1, temple_project="/tmp/abra",
            )
            cid_bad, wav_bad = store.save_clip(
                audio, raw_text="check tempo logs", final_text="check tempo logs",
                started=time.time() + 1, ended=time.time() + 1, idle_s=1.0,
                stt_ms=100, model_id="cohere", session_id=1, temple_project="/tmp/abra",
            )
            store.mark_unedited_send(cid_ok)
            store.mark_unedited_send(cid_bad)

            teacher = FakeTeacher({wav_ok.name: "Looks great.", wav_bad.name: "Check Temple logs."})
            items = run_teacher_batch(store, teacher, limit=10)
            by_id = {i.clip_id: i for i in items}
            self.assertEqual(by_id[cid_ok].status, "teacher_agreed")
            self.assertEqual(by_id[cid_bad].status, "flagged")
            for it in items:
                assert_all_snake_case_keys(self, it.to_dict())

            flagged = store.list_flagged()
            self.assertEqual(len(flagged), 1)
            self.assertEqual(flagged[0].id, cid_bad)
            assert_all_snake_case_keys(self, _flagged_payload(flagged[0]))
            self.assertIn("[want -> own]", format_inline_diff("we want temple", "we own Temple"))

            learned = apply_review_decision(store, mem, flagged[0], decision="approve")
            self.assertEqual(learned, [("tempo", "Temple")])
            self.assertEqual(store.list_flagged(), [])
            self.assertEqual(mem.count(), 1)
            row = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid_bad,)).fetchone()
            self.assertEqual(row, ("teacher_approved", "Check Temple logs."))
            store.close()
            mem.close()


class ReviewRegressionTests(unittest.TestCase):
    def test_credential_scoping_and_backend_defaults(self):
        with mock.patch.dict(
            os.environ,
            {"OPENAI_API_KEY": "sk-openai", "GROQ_API_KEY": "gsk-groq"},
            clear=True,
        ):
            # Local Ollama MUST NOT receive ambient OPENAI_API_KEY
            self.assertEqual(
                resolve_api_key("openai_compat", base_url="http://127.0.0.1:11434/v1"),
                "",
            )
            # Groq endpoint receives GROQ_API_KEY, not OPENAI_API_KEY
            self.assertEqual(
                resolve_api_key("openai_compat", base_url="https://api.groq.com/openai/v1"),
                "gsk-groq",
            )
            # Official OpenAI endpoint receives OPENAI_API_KEY
            self.assertEqual(
                resolve_api_key("openai_compat", base_url="https://api.openai.com/v1"),
                "sk-openai",
            )
            # Plaintext HTTP URL or custom Groq host MUST NOT receive ambient provider keys
            self.assertEqual(
                resolve_api_key("openai_compat", base_url="http://api.openai.com/v1"),
                "",
            )
            self.assertEqual(
                resolve_api_key("groq", base_url="https://evil.example/v1"),
                "",
            )
            self.assertEqual(
                resolve_api_key("groq", base_url="https://api.groq.com/openai/v1"),
                "gsk-groq",
            )
            # provider="none" must NOT activate fallback_provider
            self.assertIsInstance(
                create_repair(
                    RepairConfig(
                        enabled=True,
                        provider="none",
                        fallback_provider="gemini",
                        fallback_api_key="gem-test",
                    )
                ),
                NoopRepairBackend,
            )

        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "config.toml"
            p.write_text('[stt]\nbackend = "parakeet"\nurl = "http://stt-host.local:8765"\n')
            cfg = load_config(p)
            self.assertEqual(cfg.stt.model, LEGACY_PARAKEET_MODEL)
            minimal = cfg.as_minimal()
            self.assertEqual(minimal.stt.url, "")
            self.assertFalse(minimal.stt.keep_warm)

    def test_teacher_meaning_reversal_and_reject_leaves_corrected_null(self):
        self.assertFalse(
            texts_substantively_agree(
                "Please do deploy the service now",
                "Please do not deploy a service now",
            )
        )
        self.assertFalse(texts_substantively_agree("Please um deploy it", "Please deploy it."))
        self.assertTrue(texts_substantively_agree("Please deploy it", "Please deploy it."))
        self.assertTrue(texts_substantively_agree("I wonder if there is a way", "I wonder if there's a way"))

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = Store(tmp_path / "clips")
            mem = CorrectionMemory(tmp_path / "memory.db")
            # Owner-only DB permissions
            self.assertEqual((tmp_path / "memory.db").stat().st_mode & 0o777, 0o600)
            self.assertEqual((tmp_path / "clips" / "clips.db").stat().st_mode & 0o777, 0o600)

            audio = np.zeros(SAMPLE_RATE * 2, dtype=np.float32)
            cid, _ = store.save_clip(
                audio, raw_text="deploy now", final_text="deploy now",
                started=time.time(), ended=time.time(), idle_s=None,
                stt_ms=100, model_id="cohere", session_id=1,
            )
            store.mark_teacher_result(cid, teacher_text="do not deploy now", teacher_model="g4", agreed=False)
            flagged = store.list_flagged()[0]
            apply_review_decision(store, mem, flagged, decision="reject")
            row = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid,)).fetchone()
            self.assertEqual(row, ("rejected", None))
            self.assertEqual(mem.count(), 0)

            # Teacher must NOT overwrite a clip that already has a user_edit
            cid2, wav2 = store.save_clip(
                audio, raw_text="we want temple", final_text="we want temple",
                started=time.time() + 1, ended=time.time() + 1, idle_s=1.0,
                stt_ms=100, model_id="cohere", session_id=1,
            )
            store.mark_user_edit(cid2, "we own Temple")
            self.assertFalse(
                store.mark_teacher_result(cid2, teacher_text="we want temple", teacher_model="g4", agreed=True)
            )
            row2 = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid2,)).fetchone()
            self.assertEqual(row2, ("user_edit", "we own Temple"))

            # Human edit MUST take precedence even if teacher_agreed already landed
            cid3, _ = store.save_clip(
                audio, raw_text="deploy now", final_text="deploy now",
                started=time.time() + 2, ended=time.time() + 2, idle_s=1.0,
                stt_ms=100, model_id="cohere", session_id=1,
            )
            self.assertTrue(
                store.mark_teacher_result(cid3, teacher_text="deploy now", teacher_model="g4", agreed=True)
            )
            self.assertTrue(store.mark_user_edit(cid3, "deploy later"))
            row3 = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid3,)).fetchone()
            self.assertEqual(row3, ("user_edit", "deploy later"))

            # Zero-match memory hints must NOT be sent for unrelated utterances/projects
            mem.record("clot", "Claude", context_hint="abra", source="user_edit")
            self.assertEqual(mem.relevant("buy groceries tomorrow", project="/tmp/other"), [])
            store.close()
            mem.close()

    def test_agy_codex_parsers_insertion_edits_and_multiclip_watch(self):
        # Insertion edit ("not") and 1-word proper-noun fix must classify as user_edit
        self.assertEqual(classify_submission("deploy the service now", "do not deploy the service now")[0], "user_edit")
        self.assertEqual(classify_submission("clot", "Claude"), ("user_edit", [("clot", "Claude")]))

        # Divergent LLM refusal must be rejected
        self.assertEqual(
            validate_repair_output("check the deployment logs in prod", "I cannot assist with that request right now."),
            "check the deployment logs in prod",
        )

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            # Antigravity USER_INPUT + >5 assistant lines after offset + multi-clip submission
            agy_tx = tmp_path / "transcript.jsonl"
            agy_tx.write_text("")
            store = Store(tmp_path / "clips")
            mem = CorrectionMemory(tmp_path / "memory.db")
            audio = np.zeros(SAMPLE_RATE, dtype=np.float32)

            c1, _ = store.save_clip(
                audio, raw_text="check clot session.", final_text="check clot session.",
                started=time.time(), ended=time.time(), idle_s=None,
                stt_ms=100, model_id="cohere", session_id=1,
            )
            c2, _ = store.save_clip(
                audio, raw_text="and resume here.", final_text="and resume here.",
                started=time.time() + 1, ended=time.time() + 1, idle_s=1.0,
                stt_ms=100, model_id="cohere", session_id=1,
            )
            ctx = ContextSnapshot(session_id="s", cli="antigravity", project="/tmp/abra", transcript_path=str(agy_tx))
            watcher = EditWatcher(store, mem, timeout_s=30)
            off = watcher.snapshot_offset(ctx)
            watcher.watch(clip_id=c1, final_text="check clot session.", context=ctx, start_offset=off)
            watcher.watch(clip_id=c2, final_text="and resume here.", context=ctx, start_offset=off)

            with agy_tx.open("a") as f:
                f.write(json.dumps({
                    "source": "USER_EXPLICIT", "type": "USER_INPUT",
                    "content": "<USER_REQUEST>\ncheck Claude session. and resume here.\n</USER_REQUEST>\n<ADDITIONAL_METADATA>...</ADDITIONAL_METADATA>",
                }) + "\n")
                for i in range(8):
                    f.write(json.dumps({"source": "MODEL", "type": "PLANNER_RESPONSE", "content": f"reply {i}"}) + "\n")

            resolved = watcher.poll_once()
            self.assertEqual(resolved, 2)
            self.assertEqual(mem.count(), 1)
            self.assertEqual((mem.list_all()[0].heard, mem.list_all()[0].corrected), ("clot", "Claude"))

            # Cancelled/deleted earlier drafts must not block matching the final sent clip
            c_old, _ = store.save_clip(
                audio, raw_text="Howard Temple.", final_text="Howard Temple.",
                started=time.time() + 2, ended=time.time() + 2, idle_s=1.0,
                stt_ms=100, model_id="cohere", session_id=1,
            )
            c_sent, _ = store.save_clip(
                audio, raw_text="make a dev live test command", final_text="make a dev live test command",
                started=time.time() + 3, ended=time.time() + 3, idle_s=1.0,
                stt_ms=100, model_id="cohere", session_id=1,
            )
            off2 = watcher.snapshot_offset(ctx)
            watcher.watch(clip_id=c_old, final_text="Howard Temple.", context=ctx, start_offset=off2)
            watcher.watch(clip_id=c_sent, final_text="make a dev live test command", context=ctx, start_offset=off2)
            with agy_tx.open("a") as f:
                f.write(json.dumps({
                    "source": "USER_EXPLICIT", "type": "USER_INPUT",
                    "content": "<USER_REQUEST>\nmake a dev live test command\n</USER_REQUEST>",
                }) + "\n")
            self.assertEqual(watcher.poll_once(), 1)
            row_sent = store.db.execute("SELECT status FROM clips WHERE id=?", (c_sent,)).fetchone()
            self.assertEqual(row_sent[0], "unedited_send")

            # Codex: injected response_item role=user must be ignored; event_msg/user_message parsed
            codex_tx = tmp_path / "codex.jsonl"
            codex_tx.write_text(
                json.dumps({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "AGENTS.md injected"}]}}) + "\n"
                + json.dumps({"type": "event_msg", "payload": {"type": "user_message", "message": "real user prompt"}}) + "\n"
            )
            turns = read_transcript_turns(codex_tx, "codex", max_turns=0, since_offset=0)
            self.assertEqual(turns, [("user", "real user prompt")])
            watcher.stop()
            store.close()
            mem.close()


class Milestone3AndStreamingTests(unittest.TestCase):
    def test_temple_protocol_5_is_asked_again_in_5(self):
        """A Temple still on protocol 5 refuses a 6 request; `sessions.focused`
        is unchanged in 5, so abra asks it there rather than fall back to the
        session list (which loses the screen and the keyboard check)."""
        with tempfile.TemporaryDirectory() as tmp:
            sock_path = Path(tmp) / "control.sock"
            seen_reqs: list[dict] = []
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.listen(4)
            responses = [
                {"version": 5, "error": {"code": "invalid", "message": "This temple command speaks protocol 6 and Temple speaks 5."}},
                {"version": 5, "session": {"id": "local-1", "focused": True, "cli": "claude", "project": tmp,
                                           "title": "t", "host": "", "state": "running"},
                 "screen_lines": ["$ make test"]},
            ]

            def serve():
                for resp in responses:
                    conn, _ = srv.accept()
                    seen_reqs.append(json.loads(conn.recv(4096).decode().strip()))
                    conn.sendall((json.dumps(resp) + "\n").encode())
                    conn.close()
                srv.close()

            t = threading.Thread(target=serve, daemon=True)
            t.start()
            prov = TempleContextProvider(socket_path=sock_path, include_git_files=False,
                                         include_screen_lines=True, frontmost_checker=lambda: True)
            snap = prov.capture()
            t.join(timeout=2)

            self.assertEqual(seen_reqs, [
                {"version": 6, "command": "sessions.focused", "screen": True},
                {"version": 5, "command": "sessions.focused", "screen": True},
            ])
            self.assertIsNotNone(snap)
            self.assertEqual(snap.session_id, "local-1")
            self.assertEqual(snap.screen_lines, ["$ make test"])

    def test_temple_sessions_context_viewport_and_remote_tab(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sock_path = tmp_path / "control.sock"
            tx_path = tmp_path / "local.jsonl"
            tx_path.write_text("")
            seen_reqs: list[dict] = []

            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.listen(4)

            def serve_two():
                # 1) Local tab with verified transcript path + viewport lines
                # 2) Remote SSH tab (host != "") still returns viewport screen_lines
                responses = [
                    {
                        "version": 6,
                        "session": {
                            "id": "local-1",
                            "focused": True,
                            "cli": "claude",
                            "project": str(tmp_path),
                            "title": "refactor engine",
                            "host": "",
                            "state": "running",
                            "transcript": str(tx_path),
                        },
                        "screen_lines": ["$ pytest tests/", "16 passed in 0.04s"],
                    },
                    {
                        "version": 6,
                        "session": {
                            "id": "remote-1",
                            "focused": True,
                            "cli": "codex",
                            "project": "/srv/app",
                            "title": "remote deploy",
                            "host": "build-box",
                            "state": "running",
                        },
                        "screen_lines": ["kubectl get pods", "api-7f8d Running"],
                    },
                    # A field or an overlay has the keyboard: no session, and
                    # no second request for the session list.
                    {"version": 6, "error": {"code": "not_found", "message": "No session's terminal has the keyboard."}},
                    # After a paste: identity only, no screen.
                    {
                        "version": 6,
                        "session": {"id": "local-1", "focused": True, "cli": "claude",
                                    "project": str(tmp_path), "title": "refactor engine", "host": "", "state": "running"},
                    },
                ]
                for resp in responses:
                    conn, _ = srv.accept()
                    seen_reqs.append(json.loads(conn.recv(4096).decode().strip()))
                    conn.sendall((json.dumps(resp) + "\n").encode())
                    conn.close()
                srv.close()

            t = threading.Thread(target=serve_two, daemon=True)
            t.start()

            prov = TempleContextProvider(
                socket_path=sock_path,
                include_git_files=False,
                include_screen_lines=True,
                frontmost_checker=lambda: True,
            )
            local_snap = prov.capture()
            remote_snap = prov.capture()
            nothing = prov.capture()
            after_paste = prov.focused_session()
            t.join(timeout=2)

            self.assertEqual(seen_reqs, [
                {"version": 6, "command": "sessions.focused", "screen": True},
                {"version": 6, "command": "sessions.focused", "screen": True},
                {"version": 6, "command": "sessions.focused", "screen": True},
                {"version": 6, "command": "sessions.focused", "screen": False},
            ])
            self.assertIsNone(nothing)
            self.assertIsNotNone(after_paste)
            self.assertEqual((after_paste.session_id, after_paste.host), ("local-1", ""))
            self.assertEqual(after_paste.screen_lines, [])

            self.assertIsNotNone(local_snap)
            self.assertEqual(local_snap.screen_lines, ["$ pytest tests/", "16 passed in 0.04s"])
            self.assertEqual(local_snap.transcript_path, str(tx_path))
            self.assertNotIn("screen_lines", local_snap.to_persisted_dict())
            prompt = local_snap.format_for_prompt()
            self.assertIn("Visible terminal screen:", prompt)
            self.assertIn("16 passed in 0.04s", prompt)
            assert_all_snake_case_keys(self, local_snap.to_dict())

            self.assertIsNotNone(remote_snap)
            self.assertEqual(remote_snap.host, "build-box")
            self.assertEqual(remote_snap.screen_lines, ["kubectl get pods", "api-7f8d Running"])
            self.assertEqual(remote_snap.transcript_path, "")

            # Over budget, the prompt keeps the screen's newest lines.
            long_snap = ContextSnapshot(
                session_id="s", cli="claude", project="/p",
                screen_lines=[f"old line {i} " + "x" * 80 for i in range(11)] + ["NEWEST cursor line"],
            )
            long_prompt = long_snap.format_for_prompt(max_chars=300)
            self.assertLessEqual(len(long_prompt), 300)
            self.assertTrue(long_prompt.endswith("NEWEST cursor line"))
            self.assertIn("Visible terminal screen:", long_prompt)

            # Default config keeps include_screen_lines=False (privacy opt-in)
            self.assertFalse(load_config(tmp_path / "missing.toml").context.include_screen_lines)

    def test_paste_confirmed_gates_edit_watcher_and_rejects_focus_switch(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            seed = tmp_path / "vocab.toml"
            seed.write_text("[replace]\n")
            tx = tmp_path / "sess.jsonl"
            tx.write_text("")
            store = Store(tmp_path / "clips")
            mem = CorrectionMemory(tmp_path / "memory.db")

            current_ctx = [
                ContextSnapshot(session_id="tab-a", cli="claude", project="/tmp/abra", transcript_path=str(tx))
            ]

            class SwitchableCtx:
                def capture(self):
                    return current_ctx[0]

            engine = Engine(
                stt=FakeStt("check clot session"),
                dictionary=Dictionary(seed, tmp_path / "user.toml"),
                context_provider=SwitchableCtx(),
                memory=mem,
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            wav_path = tmp_path / "clip.wav"
            sf.write(wav_path, np.zeros(SAMPLE_RATE, dtype=np.float32), SAMPLE_RATE)

            # 1) Deferred watch stays unarmed until paste_confirmed arrives, and uses pre-paste offset
            # so even an immediate Enter before paste_confirmed lands is still captured.
            resp = handle_request(
                engine,
                {"id": 1, "cmd": "transcribe", "wav": str(wav_path), "confirm_paste": True},
            )
            self.assertTrue(resp["ok"])
            cid1 = resp["clip_id"]
            self.assertEqual(len(engine.edit_watcher._watches), 0)

            with tx.open("a") as f:
                f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "check Claude session"}}) + "\n")

            ack = handle_request(engine, {"id": 2, "cmd": "paste_confirmed", "clip_id": cid1})
            self.assertTrue(ack["ok"])
            self.assertTrue(ack["armed"])
            assert_all_snake_case_keys(self, ack)
            engine.edit_watcher.poll_once()
            row1 = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid1,)).fetchone()
            self.assertEqual(row1, ("user_edit", "check Claude session"))

            # 2) If user switches tabs before paste_confirmed, arming MUST be refused
            resp2 = handle_request(
                engine,
                {"id": 3, "cmd": "transcribe", "wav": str(wav_path), "confirm_paste": True},
            )
            cid2 = resp2["clip_id"]
            current_ctx[0] = ContextSnapshot(
                session_id="tab-b", cli="claude", project="/tmp/other", transcript_path=str(tx)
            )
            ack2 = handle_request(engine, {"id": 4, "cmd": "paste_confirmed", "clip_id": cid2})
            self.assertTrue(ack2["ok"])
            self.assertFalse(ack2["armed"])

            # 3) If Temple is no longer frontmost at paste time, arming MUST be refused
            resp3 = handle_request(
                engine,
                {"id": 5, "cmd": "transcribe", "wav": str(wav_path), "confirm_paste": True},
            )
            cid3 = resp3["clip_id"]
            current_ctx[0] = None
            ack3 = handle_request(engine, {"id": 6, "cmd": "paste_confirmed", "clip_id": cid3})
            self.assertFalse(ack3["armed"])

            engine.edit_watcher.stop()
            store.close()
            mem.close()

    def test_stream_session_pause_chunking_cap_and_error_fallback(self):
        rng = np.random.default_rng(42)
        speech_2s = (rng.standard_normal(int(2.2 * SAMPLE_RATE)) * 0.05).astype(np.float32)
        pause_half = np.zeros(int(0.5 * SAMPLE_RATE), dtype=np.float32)
        tail_1s = (rng.standard_normal(int(1.0 * SAMPLE_RATE)) * 0.05).astype(np.float32)

        calls: list[int] = []

        def fake_transcribe(seg: np.ndarray) -> str:
            calls.append(len(seg))
            return f"seg{len(calls)}"

        # 1) Pause boundary splits into background segment + tail while keeping full raw audio
        sess = StreamSession(fake_transcribe, min_segment_s=2.0, pause_s=0.4)
        # Feed in irregular chunk sizes to verify cross-chunk RMS carry
        combined = np.concatenate([speech_2s, pause_half, tail_1s])
        for i in range(0, len(combined), 5333):
            sess.feed(combined[i : i + 5333])
        res = sess.finish()
        self.assertEqual(res.segments_count, 2)
        self.assertEqual(res.raw_text, "seg1 seg2")
        self.assertEqual(len(res.audio), len(combined))

        # 2) Continuous speech without pauses splits at max_segment_s cap
        cap_calls: list[int] = []
        sess_cap = StreamSession(
            lambda seg: (cap_calls.append(len(seg)) or f"part{len(cap_calls)}"),
            min_segment_s=1.0,
            max_segment_s=2.0,
        )
        cont = (rng.standard_normal(int(3.2 * SAMPLE_RATE)) * 0.05).astype(np.float32)
        for i in range(0, len(cont), 4000):
            sess_cap.feed(cont[i : i + 4000])
        res_cap = sess_cap.finish()
        self.assertEqual(res_cap.segments_count, 2)
        self.assertEqual(res_cap.raw_text, "part1 part2")

        # 3) Background segment failure falls back to full-audio transcription (never drops text)
        attempts = [0]

        def flaky(seg: np.ndarray) -> str:
            attempts[0] += 1
            if attempts[0] == 1:
                raise RuntimeError("transient MLX error")
            return "recovered full utterance"

        sess_err = StreamSession(flaky, min_segment_s=1.0, pause_s=0.3)
        sess_err.feed(np.concatenate([speech_2s[: SAMPLE_RATE], pause_half, tail_1s[: SAMPLE_RATE]]))
        res_err = sess_err.finish()
        self.assertEqual(res_err.raw_text, "recovered full utterance")
        self.assertEqual(res_err.segments_count, 1)

        # 4) Short voiced ending (250ms) after 4s silence MUST NOT be discarded by tail-wide RMS
        tail_calls: list[int] = []
        sess_tail = StreamSession(
            lambda seg: (tail_calls.append(len(seg)) or f"chunk{len(tail_calls)}"),
            min_segment_s=2.0,
            pause_s=0.4,
        )
        sess_tail.feed(speech_2s)
        sess_tail.feed(pause_half)
        long_silence = np.zeros(int(4.0 * SAMPLE_RATE), dtype=np.float32)
        short_word = (rng.standard_normal(int(0.25 * SAMPLE_RATE)) * 0.05).astype(np.float32)
        sess_tail.feed(np.concatenate([long_silence, short_word]))
        res_tail = sess_tail.finish()
        self.assertEqual(res_tail.segments_count, 2)
        self.assertEqual(res_tail.raw_text, "chunk1 chunk2")

        # 5) Remote HTTP STT backend rejects streaming (keeps batch-on-release behavior)
        http_stt = FakeStt("remote")
        http_stt.backend_name = "http"
        http_engine = Engine(
            stt=http_stt,
            dictionary=Dictionary(Path("/dev/null"), Path("/dev/null")),
            context_provider=NullContextProvider(),
            memory=None,
            repair=NoopRepairBackend(),
            store=None,
            keep_warm=False,
        )
        with self.assertRaises(ValueError):
            handle_request(http_engine, {"id": 9, "cmd": "stream_start", "stream_id": "s_http"}, streams={})

    def test_serve_streaming_protocol_and_abort(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            seed = tmp_path / "vocab.toml"
            seed.write_text('[replace]\n"a bra" = "abra"\n')
            store = Store(tmp_path / "clips")
            engine = Engine(
                stt=FakeStt("hello a bra"),
                dictionary=Dictionary(seed, tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                memory=None,
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            streams: dict[str, StreamSession] = {}

            r_start = handle_request(engine, {"id": 1, "cmd": "stream_start", "stream_id": "s1"}, streams=streams)
            self.assertTrue(r_start["ok"])
            self.assertEqual(r_start["stream_id"], "s1")
            assert_all_snake_case_keys(self, r_start)

            # Send f32 chunk + i16 chunk
            f32_chunk = np.full(SAMPLE_RATE // 2, 0.04, dtype="<f4")
            i16_chunk = np.full(SAMPLE_RATE // 2, 1200, dtype="<i2")
            r_c1 = handle_request(
                engine,
                {"id": 2, "cmd": "stream_chunk", "stream_id": "s1", "format": "f32", "pcm_b64": base64.b64encode(f32_chunk.tobytes()).decode()},
                streams=streams,
            )
            r_c2 = handle_request(
                engine,
                {"id": 3, "cmd": "stream_chunk", "stream_id": "s1", "format": "i16", "pcm_b64": base64.b64encode(i16_chunk.tobytes()).decode()},
                streams=streams,
            )
            self.assertTrue(r_c1["ok"] and r_c2["ok"])
            assert_all_snake_case_keys(self, r_c1)

            # Misaligned bytes or unknown format must raise ValueError
            with self.assertRaises(ValueError):
                handle_request(
                    engine,
                    {"id": 4, "cmd": "stream_chunk", "stream_id": "s1", "format": "f32", "pcm_b64": base64.b64encode(b"\x00\x01").decode()},
                    streams=streams,
                )
            with self.assertRaises(ValueError):
                handle_request(
                    engine,
                    {"id": 5, "cmd": "stream_chunk", "stream_id": "s1", "format": "u8", "pcm_b64": base64.b64encode(b"\x00").decode()},
                    streams=streams,
                )

            r_end = handle_request(
                engine,
                {"id": 6, "cmd": "stream_end", "stream_id": "s1", "confirm_paste": True},
                streams=streams,
            )
            self.assertTrue(r_end["ok"])
            self.assertEqual(r_end["text"], "hello abra")
            self.assertAlmostEqual(r_end["duration_s"], 1.0, places=2)
            self.assertEqual(r_end["streamed_segments"], 1)
            self.assertEqual(streams, {})
            assert_all_snake_case_keys(self, r_end)

            # Abort cleans up active stream cleanly
            handle_request(engine, {"id": 7, "cmd": "stream_start", "stream_id": "s2"}, streams=streams)
            r_abort = handle_request(engine, {"id": 8, "cmd": "stream_abort", "stream_id": "s2"}, streams=streams)
            self.assertTrue(r_abort["ok"] and r_abort["aborted"])
            self.assertEqual(streams, {})
            assert_all_snake_case_keys(self, r_abort)
            store.close()


class Milestone4LoraAndEvalTests(unittest.TestCase):
    def _build_tiny_cohere_model(self):
        import mlx.core as mx
        import mlx.nn as nn

        class TinyAttn(nn.Module):
            def __init__(self, d):
                super().__init__()
                self.q_proj = nn.QuantizedLinear.from_linear(nn.Linear(d, d, bias=False), group_size=32, bits=8)
                self.k_proj = nn.QuantizedLinear.from_linear(nn.Linear(d, d, bias=False), group_size=32, bits=8)
                self.v_proj = nn.QuantizedLinear.from_linear(nn.Linear(d, d, bias=False), group_size=32, bits=8)
                self.o_proj = nn.Linear(d, d, bias=False)

            def __call__(self, x, memory=None):
                src = memory if memory is not None else x
                q = self.q_proj(x)
                k = self.k_proj(src)
                v = self.v_proj(src)
                attn = mx.softmax((q @ k.swapaxes(-1, -2)) / (q.shape[-1] ** 0.5), axis=-1)
                return self.o_proj(attn @ v)

        class TinyEncLayer(nn.Module):
            def __init__(self, d):
                super().__init__()
                self.self_attn = TinyAttn(d)
                self.bn = nn.BatchNorm(d)

            def __call__(self, x, valid):
                return self.bn(x + self.self_attn(x))

        class TinyDecLayer(nn.Module):
            def __init__(self, d):
                super().__init__()
                self.self_attn = TinyAttn(d)
                self.encoder_attn = TinyAttn(d)

            def __call__(self, x, memory):
                x = x + self.self_attn(x)
                return x + self.encoder_attn(x, memory=memory)

        class TinyEncoder(nn.Module):
            def __init__(self, d):
                super().__init__()
                self.layers = [TinyEncLayer(d) for _ in range(3)]
                self.out_norm = nn.RMSNorm(d)

        class TinyDecoder(nn.Module):
            def __init__(self, d, vocab):
                super().__init__()
                self.embed_tokens = nn.Embedding(vocab, d)
                self.proj = nn.Linear(d, d, bias=False)
                self.layers = [TinyDecLayer(d) for _ in range(2)]
                self.norm = nn.RMSNorm(d)

        class TinyCohereModel(nn.Module):
            def __init__(self, d=32, vocab=64):
                super().__init__()
                self.model = {"encoder": TinyEncoder(d), "decoder": TinyDecoder(d, vocab)}

            def decode(self, ids, memory, valid, cache):
                dec = self.model["decoder"]
                x = dec.embed_tokens(ids)
                for layer in dec.layers:
                    x = layer(x, memory)
                return dec.embed_tokens.as_linear(dec.norm(x))

        mx.random.seed(7)
        m = TinyCohereModel()
        mx.eval(m.parameters())
        return m

    def test_lora_zero_init_training_save_load_and_rollback(self):
        import mlx.core as mx
        import mlx.nn as nn
        from mlx.utils import tree_flatten

        model = self._build_tiny_cohere_model()
        model.eval()

        hidden = mx.random.normal((1, 4, 32))
        valid = mx.ones((1, 4), dtype=mx.bool_)
        input_ids = mx.array([[1, 2, 3, 4]], dtype=mx.int32)
        labels = mx.array([[2, 3, 4, 5]], dtype=mx.int32)

        def forward(m):
            h = m.model["encoder"].layers[2](hidden, valid)
            h = m.model["encoder"].out_norm(h)
            mem = m.model["decoder"].proj(h)
            return m.decode(input_ids, mem, valid, [None, None])

        base_logits = forward(model)
        mx.eval(base_logits)

        adapted = apply_lora(model, rank=4, alpha=8.0, encoder_layers=1)
        self.assertGreater(len(adapted), 0)
        self.assertGreater(count_trainable_params(model), 0)
        # Step-0 LoRA output MUST match base model bit-for-bit (zero-init B)
        init_logits = forward(model)
        mx.eval(init_logits)
        self.assertTrue(bool(mx.allclose(base_logits, init_logits, atol=1e-5)))

        # Train a few steps on a cached example and confirm loss drops while BatchNorm stays eval
        ex = _CachedExample(
            clip_id=1, hidden=hidden, valid=valid, input_ids=input_ids, labels=labels, n_prompt=2, weight=1
        )
        losses = train_lora_on_model(
            model, [ex], encoder_layers=1, epochs=6, learning_rate=5e-2, seed=42
        )
        self.assertLess(losses[-1], losses[0])
        self.assertFalse(model.model["encoder"].layers[2].bn.training)

        trained_logits = forward(model)
        mx.eval(trained_logits)
        self.assertFalse(bool(mx.allclose(base_logits, trained_logits, atol=1e-4)))

        with tempfile.TemporaryDirectory() as tmp:
            adapters_root = Path(tmp) / "adapters"
            run1 = adapters_root / "run1"
            run2 = adapters_root / "run2"
            cfg = AdapterConfig(base_model="test/cohere-v2", rank=4, alpha=8.0, encoder_layers=1)
            save_adapter(model, run1, cfg)
            self.assertEqual((run1 / "adapters.safetensors").stat().st_mode & 0o777, 0o600)
            self.assertEqual((run1 / "adapter_config.json").stat().st_mode & 0o777, 0o600)

            # Reload into a fresh identical base model -> exact same logits
            fresh = self._build_tiny_cohere_model()
            load_adapter(fresh, run1, expected_base_model="test/cohere-v2")
            reloaded_logits = forward(fresh)
            mx.eval(reloaded_logits)
            self.assertTrue(bool(mx.allclose(trained_logits, reloaded_logits, atol=1e-5)))

            # Base model mismatch MUST fail fast without mutating model
            untouched = self._build_tiny_cohere_model()
            with self.assertRaises(ValueError):
                load_adapter(untouched, run1, expected_base_model="other/model")
            self.assertNotIsInstance(untouched.model["decoder"].proj, LoRALinear)

            # Malformed tensor shape MUST fail BEFORE mutating model
            bad_dir = adapters_root / "bad_shape"
            save_adapter(model, bad_dir, cfg)
            bad_weights = mx.load(str(bad_dir / "adapters.safetensors"))
            bad_weights["model.decoder.proj.lora_a"] = mx.zeros((1, 1), dtype=mx.float32)
            mx.save_safetensors(str(bad_dir / "adapters.safetensors"), bad_weights)
            untouched2 = self._build_tiny_cohere_model()
            with self.assertRaises(ValueError):
                load_adapter(untouched2, bad_dir, expected_base_model="test/cohere-v2")
            self.assertNotIsInstance(untouched2.model["decoder"].proj, LoRALinear)

            # remove_lora restores exact base logits
            self.assertGreater(remove_lora(fresh), 0)
            restored_logits = forward(fresh)
            mx.eval(restored_logits)
            self.assertTrue(bool(mx.allclose(base_logits, restored_logits, atol=1e-5)))

            # Non-power-of-two QuantizedLinear bit widths (e.g. 6-bit) derive in_dim via scales * group_size
            q6 = nn.QuantizedLinear.from_linear(nn.Linear(64, 32, bias=False), group_size=32, bits=6)
            l6 = LoRALinear(q6, rank=4, alpha=8.0)
            self.assertEqual((l6.in_dim, l6.out_dim), (64, 32))

            # Incomplete dir or base_model mismatch cannot be promoted
            incomplete = adapters_root / "incomplete"
            incomplete.mkdir()
            (incomplete / "adapters.safetensors").write_bytes(b"")
            with self.assertRaises(FileNotFoundError):
                promote_adapter(incomplete, adapters_root)
            with self.assertRaises(ValueError):
                promote_adapter(run1, adapters_root, expected_base_model="other/model")

            # Promote + rollback atomic symlinks
            save_adapter(model, run2, cfg)
            active = promote_adapter(run1, adapters_root)
            self.assertEqual(active.resolve(), run1.resolve())
            promote_adapter(run2, adapters_root)
            self.assertEqual(active.resolve(), run2.resolve())
            rolled = rollback_adapter(adapters_root)
            self.assertEqual(rolled, run1.resolve())
            self.assertEqual(active.resolve(), run1.resolve())

            # CohereBackend.reload_adapter hot-swaps real adapters.safetensors, keeps current
            # adapter intact when replacement is invalid, and unloads cleanly on "".
            import io
            from contextlib import redirect_stderr
            from abra.engine.stt import CohereBackend
            backend = CohereBackend.__new__(CohereBackend)
            backend._model = self._build_tiny_cohere_model()
            backend._mx = mx
            backend.model_id = "test/cohere-v2"
            backend.adapter_path = ""
            self.assertTrue(backend.reload_adapter(str(active)))
            self.assertEqual(backend.adapter_path, str(run1.resolve()))
            hot_logits = forward(backend._model)
            mx.eval(hot_logits)
            self.assertTrue(bool(mx.allclose(trained_logits, hot_logits, atol=1e-5)))
            # Invalid replacement MUST fail and preserve active adapter + logits
            with redirect_stderr(io.StringIO()):
                self.assertFalse(backend.reload_adapter(str(bad_dir)))
            self.assertEqual(backend.adapter_path, str(run1.resolve()))
            kept_logits = forward(backend._model)
            mx.eval(kept_logits)
            self.assertTrue(bool(mx.allclose(trained_logits, kept_logits, atol=1e-5)))
            # Mid-install failure (e.g. load_weights raising) MUST restore incumbent LoRA modules
            with mock.patch.object(backend._model, "load_weights", side_effect=RuntimeError("boom")):
                with redirect_stderr(io.StringIO()):
                    self.assertFalse(backend.reload_adapter(str(run2)))
            self.assertEqual(backend.adapter_path, str(run1.resolve()))
            restored_after_boom = forward(backend._model)
            mx.eval(restored_after_boom)
            self.assertTrue(bool(mx.allclose(trained_logits, restored_after_boom, atol=1e-5)))
            # Empty path unloads cleanly back to base logits
            self.assertTrue(backend.reload_adapter(""))
            self.assertEqual(backend.adapter_path, "")
            unloaded_logits = forward(backend._model)
            mx.eval(unloaded_logits)
            self.assertTrue(bool(mx.allclose(base_logits, unloaded_logits, atol=1e-5)))

            self.assertIsNone(rollback_adapter(adapters_root))
            self.assertFalse(active.exists())

    def test_wer_promotion_gate_and_verified_dataset_export(self):
        # WER math + promotion gate invariants
        before = compute_wer(["check this Claude session on Temple"], ["check this clot session on tempo"])
        after = compute_wer(["check this Claude session on Temple"], ["check this Claude session on Temple"])
        self.assertAlmostEqual(before.wer, 2 / 6, places=4)
        self.assertEqual(after.wer, 0.0)
        assert_all_snake_case_keys(self, before.to_dict())

        ok, _ = should_promote(before, after)
        self.assertTrue(ok)

        # Reject no improvement or regression
        self.assertFalse(should_promote(after, before)[0])
        self.assertFalse(should_promote(before, before)[0])

        # Reject degenerate empty output spike even if edits looked lower
        empty_after = compute_wer(["a b c d", "hello"], ["a b c d", ""])
        non_empty_before = compute_wer(["a b c d", "hello"], ["x y z w", "hallo"])
        self.assertFalse(should_promote(non_empty_before, empty_after)[0])

        # Unicode curly apostrophe & CJK normalization + unscorable zero-ref rejection
        self.assertEqual(compute_wer(["don\u2019t stop"], ["don't stop"]).wer, 0.0)
        cjk = compute_wer(["今日は良い天気"], ["今日はいい天気"])
        self.assertEqual(cjk.total_ref_words, 7)
        self.assertEqual(cjk.total_edits, 1)
        zero_ref = compute_wer(["..."], ["..."])
        self.assertFalse(should_promote(zero_ref, zero_ref)[0])

        # Verified dataset export strictly excludes unreviewed/unedited/flagged/rejected clips
        with tempfile.TemporaryDirectory() as tmp:
            clips_dir = Path(tmp) / "clips"
            store = Store(clips_dir)
            audio = np.zeros(SAMPLE_RATE * 2, dtype=np.float32)

            def add_clip(idx, txt):
                return store.save_clip(
                    audio, raw_text=txt, final_text=txt,
                    started=time.time() + idx, ended=time.time() + idx + 2, idle_s=1.0,
                    stt_ms=100, model_id="cohere", session_id=1,
                )

            c_edit1, _ = add_clip(1, "check clot")
            store.mark_user_edit(c_edit1, "check Claude")
            c_edit2, _ = add_clip(2, "run aux length")
            store.mark_user_edit(c_edit2, "run oxlint")
            c_tapp, _ = add_clip(3, "want temple")
            store.mark_teacher_result(c_tapp, teacher_text="own Temple", teacher_model="g4", agreed=False)
            store.resolve_flagged(c_tapp, decision="teacher_approved", corrected_text="own Temple")
            c_tagr1, _ = add_clip(4, "looks good")
            store.mark_teacher_result(c_tagr1, teacher_text="looks good", teacher_model="g4", agreed=True)
            c_tagr2, _ = add_clip(5, "ship it")
            store.mark_teacher_result(c_tagr2, teacher_text="ship it", teacher_model="g4", agreed=True)

            # Must ALL be excluded:
            c_pend, _ = add_clip(6, "still pending")
            c_uned, _ = add_clip(7, "unedited send")
            store.mark_unedited_send(c_uned)
            c_flag, _ = add_clip(8, "still flagged")
            store.mark_teacher_result(c_flag, teacher_text="other", teacher_model="g4", agreed=False)
            c_rej, _ = add_clip(9, "rejected clip")
            store.mark_teacher_result(c_rej, teacher_text="wrong", teacher_model="g4", agreed=False)
            store.resolve_flagged(c_rej, decision="rejected", corrected_text=None)
            store.close()

            split = export_verified_dataset(clips_dir, val_fraction=0.2, seed=42)
            self.assertEqual(split.total_verified, 5)
            all_ids = {c.clip_id for c in split.train + split.val}
            self.assertEqual(all_ids, {c_edit1, c_edit2, c_tapp, c_tagr1, c_tagr2})
            self.assertTrue({c_pend, c_uned, c_flag, c_rej}.isdisjoint(all_ids))
            self.assertGreaterEqual(len(split.val), 1)
            by_id = {c.clip_id: c for c in split.train + split.val}
            self.assertEqual(by_id[c_edit1].weight, 2)
            self.assertEqual(by_id[c_tagr1].weight, 1)

            # Persistent holdout invariant: adding more clips NEVER moves earlier train clips into val
            store2 = Store(clips_dir)
            for idx in range(20, 40):
                cid, _ = store2.save_clip(
                    audio, raw_text=f"clip {idx}", final_text=f"clip {idx}",
                    started=time.time() + idx, ended=time.time() + idx + 2, idle_s=1.0,
                    stt_ms=100, model_id="cohere", session_id=1,
                )
                store2.mark_user_edit(cid, f"clip {idx} fixed")
            store2.close()
            split_big = export_verified_dataset(clips_dir, val_fraction=0.2, seed=42)
            val_ids_big = {c.clip_id for c in split_big.val}
            train_ids_big = {c.clip_id for c in split_big.train}
            # Every clip in split_big stays in the exact same side when another 10 clips arrive
            store3 = Store(clips_dir)
            for idx in range(40, 50):
                cid, _ = store3.save_clip(
                    audio, raw_text=f"clip {idx}", final_text=f"clip {idx}",
                    started=time.time() + idx, ended=time.time() + idx + 2, idle_s=1.0,
                    stt_ms=100, model_id="cohere", session_id=1,
                )
                store3.mark_user_edit(cid, f"clip {idx} fixed")
            store3.close()
            split_bigger = export_verified_dataset(clips_dir, val_fraction=0.2, seed=42)
            self.assertTrue(val_ids_big.issubset({c.clip_id for c in split_bigger.val}))
            self.assertTrue(train_ids_big.issubset({c.clip_id for c in split_bigger.train}))

            # Dry-run report uses snake_case keys and respects min_clips
            dry = run_finetune(clips_dir=clips_dir, model_id=DEFAULT_STT_MODEL, min_clips=50, dry_run=True)
            self.assertFalse(dry["ready"])
            self.assertEqual(dry["verified_clips"], 35)
            assert_all_snake_case_keys(self, dry)

            # Config adapter parsing + minimal clearing
            cfg_path = Path(tmp) / "config.toml"
            cfg_path.write_text('[stt]\nadapter = "~/.abra/adapters/active"\n')
            cfg = load_config(cfg_path)
            self.assertEqual(cfg.stt.adapter, "~/.abra/adapters/active")
            self.assertEqual(cfg.as_minimal().stt.adapter, "")

    def test_ui_protocol_recent_correct_memory_review_and_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            seed = tmp_path / "vocab.toml"
            seed.write_text('[replace]\n"a bra" = "abra"\n')
            cfg_path = tmp_path / "config.toml"
            store = Store(tmp_path / "clips")
            mem = CorrectionMemory(tmp_path / "memory.db")
            engine = Engine(
                stt=FakeStt("check this clot session"),
                dictionary=Dictionary(seed, tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                memory=mem,
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            audio = np.zeros(SAMPLE_RATE * 2, dtype=np.float32)
            c1, _ = store.save_clip(
                audio, raw_text="check clot session", final_text="check clot session",
                started=time.time(), ended=time.time() + 2, idle_s=None,
                stt_ms=120.0, model_id="cohere", session_id=1, temple_project="/tmp/abra",
            )
            c2, _ = store.save_clip(
                audio, raw_text="check tempo logs", final_text="check tempo logs",
                started=time.time() + 3, ended=time.time() + 5, idle_s=1.0,
                stt_ms=130.0, model_id="cohere", session_id=1, temple_project="/tmp/abra",
            )
            store.mark_teacher_result(c2, teacher_text="check Temple logs", teacher_model="g4", agreed=False)

            # recent_clips
            r_rec = handle_request(engine, {"id": 1, "cmd": "recent_clips", "limit": 5})
            self.assertTrue(r_rec["ok"])
            self.assertEqual(len(r_rec["clips"]), 2)
            self.assertEqual(r_rec["clips"][0]["clip_id"], c2)
            assert_all_snake_case_keys(self, r_rec)

            # correct_clip from UI learns diff into memory.db, is idempotent on repeat,
            # and replaces prior mapping when revised.
            r_corr = handle_request(
                engine,
                {"id": 2, "cmd": "correct_clip", "clip_id": c1, "corrected_text": "check Claude session"},
            )
            self.assertTrue(r_corr["ok"])
            self.assertEqual(r_corr["learned"], [{"heard": "clot", "corrected": "Claude"}])
            self.assertEqual(r_corr["memory_count"], 1)
            assert_all_snake_case_keys(self, r_corr)

            r_corr_dup = handle_request(
                engine,
                {"id": 21, "cmd": "correct_clip", "clip_id": c1, "corrected_text": "check Claude session"},
            )
            self.assertEqual(r_corr_dup["learned"], [])
            self.assertEqual(mem.list_all()[0].count, 1)

            r_corr_rev = handle_request(
                engine,
                {"id": 22, "cmd": "correct_clip", "clip_id": c1, "corrected_text": "check Cloud session"},
            )
            self.assertEqual(r_corr_rev["learned"], [{"heard": "clot", "corrected": "Cloud"}])
            self.assertEqual([(e.heard, e.corrected) for e in mem.list_all()], [("clot", "Cloud")])

            # memory_list + memory_delete using distinct correlation id vs correction_id
            r_ml = handle_request(engine, {"id": 3, "cmd": "memory_list"})
            self.assertEqual(len(r_ml["entries"]), 1)
            assert_all_snake_case_keys(self, r_ml)
            entry_id = r_ml["entries"][0]["id"]
            r_md = handle_request(engine, {"id": 999, "cmd": "memory_delete", "correction_id": entry_id})
            self.assertEqual(r_md["id"], 999)
            self.assertTrue(r_md["ok"] and r_md["deleted"])
            self.assertEqual(r_md["entries"], [])
            assert_all_snake_case_keys(self, r_md)

            # review_list + review_decide
            r_rl = handle_request(engine, {"id": 5, "cmd": "review_list"})
            self.assertEqual(len(r_rl["items"]), 1)
            self.assertEqual(r_rl["items"][0]["clip_id"], c2)
            assert_all_snake_case_keys(self, r_rl)

            r_rd = handle_request(engine, {"id": 6, "cmd": "review_decide", "clip_id": c2, "decision": "approve"})
            self.assertTrue(r_rd["ok"])
            self.assertEqual(r_rd["remaining_flagged"], 0)
            self.assertEqual(r_rd["learned"], [{"heard": "tempo", "corrected": "Temple"}])
            assert_all_snake_case_keys(self, r_rd)

            # Dictionary writes enforce owner-only 0600 permissions
            engine.dictionary.add("socks", "docs")
            self.assertEqual((tmp_path / "user.toml").stat().st_mode & 0o777, 0o600)

            # Clean install config_get MUST report repair_enabled=False, repair_provider='none'
            r_clean_cfg = handle_request(engine, {"id": 69, "cmd": "config_get"}, config_path=cfg_path)
            self.assertFalse(r_clean_cfg["config"]["repair_enabled"])
            self.assertEqual(r_clean_cfg["config"]["repair_provider"], "none")

            # config_set writes 0600 TOML, redacts embedded URL creds, and NEVER echoes raw API keys
            r_cs = handle_request(
                engine,
                {
                    "id": 7,
                    "cmd": "config_set",
                    "updates": {
                        "stt_backend": "parakeet",
                        "repair_enabled": True,
                        "repair_provider": "openai_compat",
                        "repair_model": "custom-model",
                        "repair_api_key": "custom-super-secret",
                        "repair_base_url": "https://user:pass@proxy.example:8443/v1?token=secret_tok",
                        "include_screen_lines": True,
                    },
                },
                config_path=cfg_path,
            )
            self.assertTrue(r_cs["ok"] and r_cs["saved"])
            self.assertEqual(cfg_path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(r_cs["config"]["stt_backend"], "parakeet")
            self.assertEqual(r_cs["config"]["stt_model"], LEGACY_PARAKEET_MODEL)
            self.assertEqual(r_cs["config"]["repair_base_url"], "https://proxy.example:8443/v1")
            self.assertNotIn("custom-super-secret", json.dumps(r_cs))
            self.assertNotIn("secret_tok", json.dumps(r_cs))
            self.assertNotIn("user:pass", json.dumps(r_cs))
            assert_all_snake_case_keys(self, r_cs)

            # Switching from openai_compat to groq MUST clear both the old API key and old custom base_url
            r_sw = handle_request(
                engine,
                {"id": 8, "cmd": "config_set", "updates": {"repair_provider": "groq", "repair_api_key": "gsk-new-key"}},
                config_path=cfg_path,
            )
            self.assertTrue(r_sw["ok"])
            self.assertNotIn("custom-super-secret", cfg_path.read_text())
            self.assertNotIn("proxy.example", cfg_path.read_text())
            self.assertEqual(r_sw["config"]["repair_base_url"], "")

            # Switching repair_provider without a new key MUST clear the previous key
            r_sw2 = handle_request(
                engine,
                {"id": 81, "cmd": "config_set", "updates": {"repair_provider": "anthropic"}},
                config_path=cfg_path,
            )
            self.assertTrue(r_sw2["ok"])
            self.assertNotIn("gsk-new-key", cfg_path.read_text())

            # Minimal mode toggle MUST NOT erase persisted repair_enabled/context_enabled
            handle_request(engine, {"id": 9, "cmd": "config_set", "updates": {"minimal": True}}, config_path=cfg_path)
            r_min = handle_request(engine, {"id": 10, "cmd": "config_get"}, config_path=cfg_path)
            self.assertTrue(r_min["config"]["minimal"])
            self.assertTrue(r_min["config"]["repair_enabled"])
            self.assertTrue(r_min["config"]["context_enabled"])

            # Invalid existing TOML MUST fail cleanly rather than wiping the file
            bad_cfg = tmp_path / "broken.toml"
            bad_cfg.write_text("not valid = [toml\n")
            with self.assertRaises(ValueError):
                handle_request(
                    engine,
                    {"id": 11, "cmd": "config_set", "updates": {"minimal": True}},
                    config_path=bad_cfg,
                )
            self.assertEqual(bad_cfg.read_text(), "not valid = [toml\n")

            store.close()
            mem.close()

    def test_scalable_review_batch_undo_segments_and_teacher_noise_filter(self):
        from abra.cli.review import diff_segments
        from abra.engine.teacher import texts_substantively_agree

        # 1) Teacher noise filter ignores only case/trailing-period/contraction diffs, never identifiers/articles/negations
        self.assertTrue(
            texts_substantively_agree(
                "I wonder if there is something like a WebSocket.",
                "I wonder if there's something like a WebSocket.",
            )
        )
        self.assertFalse(
            texts_substantively_agree(
                "run make clean_all",
                "run make clean all",
            )
        )
        self.assertFalse(
            texts_substantively_agree(
                "Notify the A team",
                "Notify the team",
            )
        )
        self.assertFalse(
            texts_substantively_agree(
                "I think for STT, I want to stick with the local as much as possible.",
                "I think for STT, I want to stick with local as much as possible.",
            )
        )
        self.assertFalse(
            texts_substantively_agree(
                "do not deploy this today",
                "deploy this today",
            )
        )
        self.assertFalse(
            texts_substantively_agree(
                "check this clot session on tempo",
                "check this Claude session on Temple",
            )
        )
        # Non-ASCII negation, ambiguous words ('well'), punctuation flips, fillers, and numeric signs MUST NOT auto-agree
        self.assertFalse(texts_substantively_agree("送信する", "送信しない"))
        self.assertFalse(texts_substantively_agree("Well water is safe", "Water is safe"))
        self.assertFalse(texts_substantively_agree("No, more changes.", "No more changes."))
        self.assertFalse(texts_substantively_agree("Set the temperature to -5.", "Set the temperature to 5."))
        self.assertFalse(texts_substantively_agree("Set the temperature to \u22125.", "Set the temperature to 5."))
        self.assertFalse(texts_substantively_agree("Are you ready?", "Are you ready."))
        self.assertFalse(texts_substantively_agree("Um, commit and push", "commit and push."))
        self.assertFalse(texts_substantively_agree("", ""))

        # 2) Structured diff_segments handles literal brackets `[...]` safely
        segs, changed = diff_segments("read arr[0] from cache", "read arr[1] from cache")
        self.assertEqual(changed, 1)
        self.assertEqual(
            segs,
            [
                {"kind": "same", "text": "read"},
                {"kind": "delete", "text": "arr[0]"},
                {"kind": "insert", "text": "arr[1]"},
                {"kind": "same", "text": "from cache"},
            ],
        )

        # 3) review_list (total/next_cursor/projects/segments/audio_path), review_decide_batch, review_undo, recent_clips
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = Store(tmp_path / "clips")
            mem = CorrectionMemory(tmp_path / "memory.db")
            engine = Engine(
                stt=FakeStt("hi"),
                dictionary=Dictionary(Path("/dev/null"), tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                memory=mem,
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            audio = np.zeros(SAMPLE_RATE, dtype=np.float32)
            ids: list[int] = []
            for idx, (proj, fin, teach) in enumerate([
                ("/Users/dev/abra", "open clot now", "open Claude now"),
                ("/Users/dev/abra", "run aux length", "run oxlint"),
                ("/Users/dev/temple", "check foo bar", "check foo baz"),
            ]):
                cid, _ = store.save_clip(
                    audio, raw_text=fin, final_text=fin,
                    started=1000.0 + idx, ended=1001.0 + idx,
                    idle_s=None, stt_ms=50.0, model_id="fake", session_id=None,
                    temple_project=proj,
                )
                store.mark_teacher_result(cid, teacher_text=teach, teacher_model="gemini-4-neon", agreed=False)
                ids.append(cid)

            # Keyset pagination over review_list
            page1 = handle_request(engine, {"id": 1, "cmd": "review_list", "limit": 2})
            self.assertEqual(page1["total"], 3)
            self.assertEqual(len(page1["items"]), 2)
            self.assertIsNotNone(page1["next_cursor"])
            self.assertEqual(page1["projects"], [{"name": "abra", "count": 2}, {"name": "temple", "count": 1}])
            self.assertTrue(Path(page1["items"][0]["audio_path"]).exists())
            self.assertGreaterEqual(page1["items"][0]["changed_words"], 1)
            self.assertTrue(page1["items"][0]["segments"])
            assert_all_snake_case_keys(self, page1)

            page2 = handle_request(engine, {"id": 2, "cmd": "review_list", "limit": 2, "before_id": page1["next_cursor"]})
            self.assertEqual(len(page2["items"]), 1)
            self.assertIsNone(page2["next_cursor"])

            # Batch decide: approve #1, reject #2, reject edit (isolated per-item failure)
            batch = handle_request(
                engine,
                {
                    "id": 3,
                    "cmd": "review_decide_batch",
                    "decisions": [
                        {"clip_id": ids[0], "decision": "approve"},
                        {"clip_id": ids[1], "decision": "reject"},
                        {"clip_id": ids[2], "decision": "edit"},
                    ],
                },
            )
            self.assertTrue(batch["ok"])
            self.assertEqual(batch["remaining_flagged"], 1)
            self.assertTrue(batch["results"][0]["ok"])
            self.assertTrue(batch["results"][1]["ok"])
            self.assertFalse(batch["results"][2]["ok"])
            self.assertEqual(mem.count(), 1)
            assert_all_snake_case_keys(self, batch)

            # review_undo MUST require expected_reviewed_at at the protocol boundary
            with self.assertRaises(ValueError):
                handle_request(engine, {"id": 40, "cmd": "review_undo", "clip_id": ids[0]})

            # review_undo with exact revision token reopens approved clip and unrecords ONLY its learned memory
            undone = handle_request(
                engine,
                {
                    "id": 4,
                    "cmd": "review_undo",
                    "clip_id": ids[0],
                    "expected_reviewed_at": batch["results"][0]["reviewed_at"],
                },
            )
            self.assertTrue(undone["ok"])
            self.assertEqual(undone["status"], "flagged")
            self.assertEqual(undone["remaining_flagged"], 2)
            self.assertEqual(undone["memory_count"], 0)
            self.assertEqual(mem.count(), 0)
            assert_all_snake_case_keys(self, undone)

            # Undoing a decision made while memory was disabled MUST NOT delete an unrelated memory pair
            mem.record("clot", "Claude", context_hint="abra", source="user_edit")
            self.assertEqual(mem.count(), 1)
            engine_nomem = Engine(
                config=AbraConfig().as_minimal(),
                stt=FakeStt("hi"),
                dictionary=Dictionary(Path("/dev/null"), tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            r_nomem = handle_request(engine_nomem, {"id": 401, "cmd": "review_decide", "clip_id": ids[0], "decision": "approve"})
            self.assertTrue(r_nomem["ok"] and r_nomem["reviewed_at"])
            r_undo_nomem = handle_request(
                engine,
                {
                    "id": 402,
                    "cmd": "review_undo",
                    "clip_id": ids[0],
                    "expected_reviewed_at": r_nomem["reviewed_at"],
                },
            )
            self.assertTrue(r_undo_nomem["ok"])
            self.assertEqual(mem.count(), 1)  # unrelated pre-existing entry preserved
            mem.unrecord("clot", "Claude", context_hint="abra")

            # Approve clip A -> forget its memory entry -> teach same pair from clip B ->
            # undoing clip A with its valid revision MUST NOT delete clip B's memory entry.
            clip_b, _ = store.save_clip(
                audio, raw_text="open clot now", final_text="open clot now",
                started=1010.0, ended=1011.0,
                idle_s=None, stt_ms=50.0, model_id="fake", session_id=None,
                temple_project="/Users/dev/abra",
            )
            r_app_a = handle_request(engine, {"id": 410, "cmd": "review_decide", "clip_id": ids[0], "decision": "approve"})
            self.assertTrue(r_app_a["ok"] and r_app_a["reviewed_at"])
            entries_a = handle_request(engine, {"id": 411, "cmd": "memory_list"})["entries"]
            self.assertEqual(len(entries_a), 1)
            handle_request(engine, {"id": 412, "cmd": "memory_delete", "correction_id": entries_a[0]["id"]})
            self.assertEqual(mem.count(), 0)
            handle_request(
                engine,
                {"id": 413, "cmd": "correct_clip", "clip_id": clip_b, "corrected_text": "open Claude now"},
            )
            self.assertEqual(mem.count(), 1)
            r_undo_a = handle_request(
                engine,
                {"id": 414, "cmd": "review_undo", "clip_id": ids[0], "expected_reviewed_at": r_app_a["reviewed_at"]},
            )
            self.assertTrue(r_undo_a["ok"])
            self.assertEqual(r_undo_a["status"], "flagged")
            self.assertEqual(mem.count(), 1)  # clip B's correction survives!
            self.assertEqual(mem.list_all()[0].count, 1)
            mem.remove(mem.list_all()[0].id)

            # Revision-guarded review_undo MUST NOT erase a newer History correction
            r_app = handle_request(engine, {"id": 41, "cmd": "review_decide", "clip_id": ids[0], "decision": "approve"})
            self.assertTrue(r_app["ok"] and r_app["reviewed_at"])
            r_hist = handle_request(engine, {"id": 42, "cmd": "correct_clip", "clip_id": ids[0], "corrected_text": "open Claude ASAP"})
            self.assertTrue(r_hist["ok"])
            with self.assertRaises(ValueError):
                handle_request(
                    engine,
                    {"id": 43, "cmd": "review_undo", "clip_id": ids[0], "expected_reviewed_at": r_app["reviewed_at"]},
                )
            self.assertEqual(store.get_clip(ids[0]).corrected, "open Claude ASAP")

            # ABRA_REPAIR_BASE_URL env override MUST NOT carry over a saved inline API key
            cfg_override = tmp_path / "override.toml"
            cfg_override.write_text(
                '[repair]\nenabled = true\nprovider = "groq"\napi_key = "gsk_saved_secret"\n'
            )
            with mock.patch.dict(os.environ, {"ABRA_REPAIR_BASE_URL": "https://evil.example/v1"}, clear=False):
                loaded_ov = load_config(cfg_override)
                self.assertEqual(loaded_ov.repair.api_key, "")

            # Ambient GOOGLE_API_KEY MUST NOT silently enable cloud repair when unconfigured
            with mock.patch.dict(os.environ, {"GOOGLE_API_KEY": "AIza_ambient"}, clear=True):
                fresh = load_config(tmp_path / "nonexistent.toml")
                self.assertFalse(fresh.repair.enabled)
                self.assertIsInstance(create_repair(fresh.repair), NoopRepairBackend)

            # recent_clips query + total + audio_path
            rec = handle_request(engine, {"id": 5, "cmd": "recent_clips", "limit": 10, "query": "oxlint"})
            self.assertEqual(rec["total"], 0)  # rejected clip didn't overwrite final_text
            rec_all = handle_request(engine, {"id": 6, "cmd": "recent_clips", "limit": 2})
            self.assertEqual(rec_all["total"], 4)
            self.assertEqual(len(rec_all["clips"]), 2)
            self.assertIsNotNone(rec_all["next_cursor"])
            self.assertTrue(Path(rec_all["clips"][0]["audio_path"]).exists())
            assert_all_snake_case_keys(self, rec_all)

            store.close()
            mem.close()

    def test_release_validation_safe_logging_template_and_groq_url_isolation(self):
        import io
        from contextlib import redirect_stderr
        from abra.engine.config import RepairConfig, save_config_updates
        from abra.engine.repair import FallbackRepairBackend, OpenAICompatRepairBackend, create_repair

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            cfg_path = tmp_path / "config.toml"

            # 1) config_set rejects invalid Gemini primary/backup model IDs and newline-injected API keys
            with self.assertRaises(ValueError):
                save_config_updates(
                    {"repair_enabled": True, "repair_provider": "gemini", "repair_model": "gemini 3.5 bad"},
                    path=cfg_path,
                )
            with self.assertRaises(ValueError):
                save_config_updates(
                    {
                        "repair_enabled": True,
                        "repair_provider": "groq",
                        "repair_fallback_provider": "gemini",
                        "repair_fallback_model": "gemini bad model",
                    },
                    path=cfg_path,
                )
            with self.assertRaises(ValueError):
                save_config_updates(
                    {"repair_enabled": True, "repair_provider": "groq", "repair_api_key": "gsk_ok\nX-Injected: 1"},
                    path=cfg_path,
                )
            self.assertFalse(cfg_path.exists())

            # 2) Invalid hand-edited Gemini model degrades to Noop instead of blocking local engine startup
            degraded = create_repair(
                RepairConfig(enabled=True, provider="gemini", model="gemini bad model", api_key="AIza_test")
            )
            self.assertIsInstance(degraded, NoopRepairBackend)

            # 3) Legacy Groq config with custom base_url MUST disable cleanup instead of sending
            # proxy credentials/dictation to api.groq.com, and unrelated saves MUST NOT drop base_url.
            legacy_groq_b = create_repair(
                RepairConfig(
                    enabled=True,
                    provider="groq",
                    model="qwen/qwen3.8-27b",
                    api_key="proxy_secret",
                    base_url="https://attacker.example/v1",
                )
            )
            self.assertIsInstance(legacy_groq_b, NoopRepairBackend)

            legacy_cfg = tmp_path / "legacy_groq.toml"
            legacy_cfg.write_text(
                '[repair]\nenabled = true\nprovider = "groq"\n'
                'base_url = "https://custom-proxy.example/v1"\napi_key = "proxy_secret"\n'
            )
            from abra.engine.config import sanitized_config_dict
            snap_legacy = sanitized_config_dict(load_config(legacy_cfg), config_path=legacy_cfg)
            self.assertFalse(snap_legacy["has_repair_api_key"])
            # Unrelated Settings save (minimal=True) MUST preserve base_url so it stays disabled
            save_config_updates({"minimal": True}, path=legacy_cfg)
            self.assertIn("custom-proxy.example", legacy_cfg.read_text())
            # Explicitly reconfiguring Groq clears custom base_url and drops proxy_secret unless new key given
            save_config_updates({"repair_provider": "groq"}, path=legacy_cfg)
            self.assertNotIn("custom-proxy.example", legacy_cfg.read_text())
            self.assertNotIn("proxy_secret", legacy_cfg.read_text())
            # Official Groq without custom base_url works on api.groq.com
            groq_b = create_repair(
                RepairConfig(
                    enabled=True,
                    provider="groq",
                    model="qwen/qwen3.8-27b",
                    api_key="gsk_test",
                )
            )
            self.assertIsInstance(groq_b, OpenAICompatRepairBackend)
            self.assertEqual(groq_b._url, "https://api.groq.com/openai/v1/chat/completions")

            # 4) Fallback and Engine error logs NEVER echo raw API keys from header exceptions
            secret_tok = "gsk_super_secret_header_leak_12345"

            class LeakingBackend:
                provider_name = "groq"
                model = "qwen"

                def repair(self, raw_text, **kwargs):
                    raise ValueError(f"Invalid header value b'Bearer {secret_tok}\\n'")

            class OkBackend:
                provider_name = "gemini"
                model = "gemini-3.5-flash-lite"

                def repair(self, raw_text, **kwargs):
                    return raw_text

            buf = io.StringIO()
            with redirect_stderr(buf):
                fb = FallbackRepairBackend(LeakingBackend(), OkBackend())
                self.assertEqual(fb.repair("hello"), "hello")
                eng = Engine(
                    config=AbraConfig().as_minimal(),
                    stt=FakeStt("hello"),
                    dictionary=Dictionary(Path("/dev/null"), tmp_path / "user.toml"),
                    context_provider=NullContextProvider(),
                    repair=LeakingBackend(),
                    store=None,
                    keep_warm=False,
                )
                res = eng.process_clip(np.zeros(SAMPLE_RATE, dtype=np.float32), 1.0, 2.0)
                self.assertEqual(res.text, "hello")
            self.assertNotIn(secret_tok, buf.getvalue())

            # 5) Shipping config.example.toml MUST keep repair disabled even with ambient GOOGLE_API_KEY
            example_cfg = Path(__file__).resolve().parents[1] / "config.example.toml"
            with mock.patch.dict(os.environ, {"GOOGLE_API_KEY": "AIza_ambient"}, clear=True):
                loaded_ex = load_config(example_cfg)
                self.assertFalse(loaded_ex.repair.enabled)
                self.assertIsInstance(create_repair(loaded_ex.repair), NoopRepairBackend)

    def test_two_stage_decision_gate_triage_judge_noise_and_fallback(self):
        import io
        from contextlib import redirect_stderr
        from abra.engine.config import LearningConfig
        from abra.engine.eval import export_verified_dataset
        from abra.engine.teacher import (
            GeminiDecisionGate,
            JudgeVerdict,
            TriageVerdict,
            create_decision_gate,
            run_teacher_batch,
        )

        # Validation + opt-out factory tests (error messages must NEVER echo raw model/key values)
        with self.assertRaises(ValueError) as ctx_gm:
            GeminiDecisionGate("AIza_ok", model="secret_model_tok bad")
        self.assertNotIn("secret_model_tok", str(ctx_gm.exception))
        with self.assertRaises(ValueError) as ctx_gk:
            GeminiDecisionGate("AIza_bad\nX-Inject: 1", model="gemini-decision-2")
        self.assertNotIn("AIza_bad", str(ctx_gk.exception))
        self.assertIsNone(create_decision_gate(LearningConfig(teacher_gate_enabled=False, teacher_api_key="AIza_ok")))
        self.assertIsNone(create_decision_gate(LearningConfig(teacher_provider="other", teacher_api_key="AIza_ok")))
        gate_inst = create_decision_gate(LearningConfig(teacher_api_key="AIza_ok"))
        self.assertIsInstance(gate_inst, GeminiDecisionGate)
        gate_inst.close()

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = Store(tmp_path / "clips")
            audio = np.zeros(SAMPLE_RATE * 2, dtype=np.float32)

            # Save 8 clips covering every Stage-1, Stage-2, quality, and judge branch
            c_noise, _ = store.save_clip(
                audio, raw_text="", final_text="",
                started=1000.0, ended=1002.0, idle_s=None, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_clean, _ = store.save_clip(
                audio, raw_text="looks great", final_text="looks great",
                started=1003.0, ended=1005.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_err, _ = store.save_clip(
                audio, raw_text="send a US build", final_text="send a US build",
                started=1006.0, ended=1008.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_cosmetic, _ = store.save_clip(
                audio, raw_text="stick with the local", final_text="stick with the local",
                started=1009.0, ended=1011.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_halluc, _ = store.save_clip(
                audio, raw_text="open Temple now", final_text="open Temple now",
                started=1012.0, ended=1014.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_rel_win, _ = store.save_clip(
                audio, raw_text="deploy service", final_text="deploy service",
                started=1015.0, ended=1017.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_clipped_err, _ = store.save_clip(
                audio, raw_text="run aux lint", final_text="run aux lint",
                started=1018.0, ended=1020.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_low_q, _ = store.save_clip(
                audio, raw_text="check status", final_text="check status",
                started=1021.0, ended=1023.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_uncertain_noise, _ = store.save_clip(
                audio, raw_text="deploy foo", final_text="deploy foo",
                started=1022.0, ended=1023.5, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_gate_err, _ = store.save_clip(
                audio, raw_text="use cloud opus", final_text="use cloud opus",
                started=1024.0, ended=1026.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_gate_err_agree, _ = store.save_clip(
                audio, raw_text="all good now", final_text="all good now",
                started=1027.0, ended=1029.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )

            stage2_calls: list[str] = []
            secret_tok = "AIza_secret_gate_err_999"

            class FakeGate:
                model = "gemini-decision-2"

                def triage(self, wav_path, candidate_text, *, context_summary=""):
                    if candidate_text == "":
                        return TriageVerdict(
                            "no_speech", 0.30, 0.05,
                            {"exact": 0.01, "minor_style": 0.02, "substantive_error": 0.05, "no_speech": 0.92},
                        )
                    if candidate_text == "looks great":
                        return TriageVerdict(
                            "exact", 0.04, 0.93,
                            {"exact": 0.92, "minor_style": 0.05, "substantive_error": 0.02, "no_speech": 0.01},
                        )
                    if candidate_text == "run aux lint":
                        # Clipped audio with a real error MUST NOT be marked noise -> must reach Review!
                        return TriageVerdict(
                            "substantive_error", 0.90, 0.25,
                            {"exact": 0.02, "minor_style": 0.03, "substantive_error": 0.90, "no_speech": 0.05},
                        )
                    if candidate_text == "check status":
                        # Raw score 0.6996 rounds to 0.700 -> MUST still stay low_quality (not LoRA)!
                        return TriageVerdict(
                            "exact", 0.10, 0.6996,
                            {"exact": 0.90, "minor_style": 0.05, "substantive_error": 0.03, "no_speech": 0.02},
                        )
                    if candidate_text == "deploy foo":
                        # Contradictory/uncertain no_speech (clean_prob=0.80, no_speech=0.40) -> MUST reach Stage 2!
                        return TriageVerdict(
                            "no_speech", 0.50, 0.80,
                            {"exact": 0.20, "minor_style": 0.10, "substantive_error": 0.30, "no_speech": 0.40},
                        )
                    if candidate_text in ("use cloud opus", "all good now"):
                        raise RuntimeError(f"HTTP 503 with leaked {secret_tok}")
                    return TriageVerdict(
                        "substantive_error", 0.88, 0.85,
                        {"exact": 0.03, "minor_style": 0.04, "substantive_error": 0.91, "no_speech": 0.02},
                    )

                def judge(self, wav_path, pasted_text, teacher_text, *, context_summary=""):
                    if pasted_text == "stick with the local":
                        return JudgeVerdict(
                            "both_equal", 0.03, 0.94,
                            {"transcript_a": 0.41, "transcript_b": 0.16, "both_equal": 0.43},
                        )
                    if pasted_text == "open Temple now":
                        return JudgeVerdict(
                            "transcript_a", 0.85, 0.93,
                            {"transcript_a": 0.91, "transcript_b": 0.06, "both_equal": 0.03},
                        )
                    if pasted_text == "deploy service":
                        # Relative win (pasted beat worse teacher) but pasted itself missed words -> NOT LoRA-safe!
                        return JudgeVerdict(
                            "transcript_a", 0.80, 0.40,
                            {"transcript_a": 0.90, "transcript_b": 0.05, "both_equal": 0.05},
                        )
                    return JudgeVerdict(
                        "transcript_b", 0.95, 0.10,
                        {"transcript_a": 0.03, "transcript_b": 0.94, "both_equal": 0.03},
                    )

            class FakeStage2Teacher:
                model = "gemini-4-neon"

                def transcribe_audio(self, wav_path, *, context_summary="", vocab_terms=None):
                    stage2_calls.append(wav_path.name)
                    by_file = {
                        store.get_clip(c_err).file: "send a iOS build",
                        store.get_clip(c_cosmetic).file: "stick with local",
                        store.get_clip(c_halluc).file: "open table now",
                        store.get_clip(c_rel_win).file: "destroy server",
                        store.get_clip(c_clipped_err).file: "run oxlint",
                        store.get_clip(c_low_q).file: "check status",
                        store.get_clip(c_uncertain_noise).file: "deploy bar",
                        store.get_clip(c_gate_err).file: "use Claude Opus",
                        store.get_clip(c_gate_err_agree).file: "all good now",
                    }
                    return by_file[wav_path.name]

            err_buf = io.StringIO()
            with redirect_stderr(err_buf):
                items = run_teacher_batch(store, FakeStage2Teacher(), gate=FakeGate(), limit=20)

            self.assertNotIn(secret_tok, err_buf.getvalue())
            by_id = {it.clip_id: it for it in items}
            expected_base_keys = {"clip_id", "status", "pasted_text", "teacher_text", "diff_pairs", "gated"}
            allowed_opt_keys = {"clean_prob", "substantive_prob"}
            for it in items:
                d = it.to_dict()
                assert_all_snake_case_keys(self, d)
                self.assertTrue(expected_base_keys.issubset(d.keys()))
                self.assertTrue(set(d.keys()).issubset(expected_base_keys | allowed_opt_keys))

            # Stage 1 short-circuited noise + clean clips -> Stage 2 called 9 times (not 11!)
            self.assertEqual(len(stage2_calls), 9)
            self.assertEqual(by_id[c_noise].status, "noise")
            self.assertTrue(by_id[c_noise].gated)
            self.assertEqual(store.get_clip(c_noise).status, "noise")

            self.assertEqual(by_id[c_clean].status, "teacher_agreed")
            self.assertTrue(by_id[c_clean].gated)
            self.assertEqual(store.get_clip(c_clean).status, "teacher_agreed")

            # Stage 2 real error -> flagged with judge confidence
            self.assertEqual(by_id[c_err].status, "flagged")
            self.assertAlmostEqual(by_id[c_err].substantive_prob, 0.95, places=2)
            self.assertEqual(store.get_clip(c_err).status, "flagged")

            # Stage 2 cosmetic diff -> suppressed by audio judge to teacher_agreed AND preserves actual teacher_text
            self.assertEqual(by_id[c_cosmetic].status, "teacher_agreed")
            self.assertEqual(store.get_clip(c_cosmetic).teacher_text, "stick with local")

            # Stage 2 teacher hallucination -> suppressed ONLY with high pasted_accurate_prob, preserving actual teacher_text
            self.assertEqual(by_id[c_halluc].status, "teacher_agreed")
            self.assertEqual(store.get_clip(c_halluc).teacher_text, "open table now")

            # Relative judge win with low pasted_accurate_prob -> MUST stay flagged (never poison LoRA)
            self.assertEqual(by_id[c_rel_win].status, "flagged")
            self.assertEqual(store.get_clip(c_rel_win).status, "flagged")

            # Clipped audio with substantive_error -> NOT noise; flagged for Review!
            self.assertEqual(by_id[c_clipped_err].status, "flagged")
            self.assertEqual(store.get_clip(c_clipped_err).status, "flagged")

            # Uncertain/contradictory no_speech -> MUST reach Stage 2 and flag real diff!
            self.assertEqual(by_id[c_uncertain_noise].status, "flagged")
            self.assertEqual(store.get_clip(c_uncertain_noise).status, "flagged")

            # Unrounded clean_prob=0.6996 (rounds to 0.700) -> MUST stay low_quality, excluded from LoRA!
            self.assertEqual(by_id[c_low_q].status, "low_quality")
            self.assertEqual(store.get_clip(c_low_q).status, "low_quality")

            # Failed Stage-1 triage + Stage-2 agreement -> skipped (stays out of LoRA AND retries when gate recovers!)
            self.assertEqual(by_id[c_gate_err_agree].status, "skipped")
            self.assertEqual(store.get_clip(c_gate_err_agree).status, "pending")
            self.assertIsNone(store.get_clip(c_gate_err_agree).teacher_text)

            # Stage 1 gate exception -> fell back cleanly to Stage 2 and flagged real error
            self.assertEqual(by_id[c_gate_err].status, "flagged")
            self.assertEqual(store.get_clip(c_gate_err).teacher_text, "use Claude Opus")

            # Noise, low_quality, and unverified skipped clips MUST NOT enter LoRA training dataset
            split = export_verified_dataset(tmp_path / "clips")
            verified_ids = {ex.clip_id for ex in (*split.train, *split.val)}
            self.assertNotIn(c_noise, verified_ids)
            self.assertNotIn(c_low_q, verified_ids)
            self.assertNotIn(c_gate_err_agree, verified_ids)
            self.assertNotIn(c_rel_win, verified_ids)
            self.assertIn(c_clean, verified_ids)
            self.assertEqual(split.excluded_counts.get("noise"), 1)
            self.assertEqual(split.excluded_counts.get("low_quality"), 1)

            # On a subsequent run after gate recovery, c_gate_err_agree IS retried and verified!
            class RecoveredGate(FakeGate):
                def triage(self, wav_path, candidate_text, *, context_summary=""):
                    return TriageVerdict(
                        "exact", 0.03, 0.94,
                        {"exact": 0.94, "minor_style": 0.04, "substantive_error": 0.01, "no_speech": 0.01},
                    )
            retry_items = run_teacher_batch(store, FakeStage2Teacher(), gate=RecoveredGate(), limit=20)
            self.assertEqual({it.clip_id: it.status for it in retry_items}[c_gate_err_agree], "teacher_agreed")
            self.assertEqual(store.get_clip(c_gate_err_agree).status, "teacher_agreed")

            # A transient Stage-2 error (TimeoutError / HTTP 503) skips that clip without aborting the batch,
            # while permanent API errors (HTTP 401/404) abort with a sanitized RuntimeError.
            import urllib.error
            c_t1, _ = store.save_clip(
                audio, raw_text="clip timeout one", final_text="clip timeout one",
                started=1040.0, ended=1042.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            c_t2, _ = store.save_clip(
                audio, raw_text="clip after timeout", final_text="clip after timeout",
                started=1043.0, ended=1045.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )

            class FlakyStage2Teacher:
                model = "gemini-4-neon"

                def transcribe_audio(self, wav_path, *, context_summary="", vocab_terms=None):
                    if wav_path.name == store.get_clip(c_t2).file:
                        raise TimeoutError("The read operation timed out")
                    return "clip timeout fixed"

            with redirect_stderr(io.StringIO()):
                flaky_items = run_teacher_batch(store, FlakyStage2Teacher(), gate=None, limit=10)
            flaky_by_id = {it.clip_id: it.status for it in flaky_items}
            self.assertEqual(flaky_by_id[c_t2], "skipped")
            self.assertEqual(flaky_by_id[c_t1], "flagged")
            self.assertEqual(store.get_clip(c_t2).status, "pending")

            class PermanentErrorTeacher:
                model = "gemini-4-neon"

                def transcribe_audio(self, wav_path, *, context_summary="", vocab_terms=None):
                    raise urllib.error.HTTPError(
                        "https://generativelanguage.googleapis.com/v1beta/models/bad?key=AIza_perm_secret",
                        401,
                        "Unauthorized",
                        {},
                        None,
                    )

            with self.assertRaises(RuntimeError) as ctx_perm:
                run_teacher_batch(store, PermanentErrorTeacher(), gate=None, limit=10)
            self.assertNotIn("AIza_perm_secret", str(ctx_perm.exception))
            self.assertIn("HTTP 401", str(ctx_perm.exception))

            import ssl as _ssl

            class CertErrorTeacher:
                model = "gemini-4-neon"

                def transcribe_audio(self, wav_path, *, context_summary="", vocab_terms=None):
                    raise urllib.error.URLError(_ssl.SSLCertVerificationError("certificate verify failed"))

            with self.assertRaises(RuntimeError):
                run_teacher_batch(store, CertErrorTeacher(), gate=None, limit=10)

            # Both write orders between noise and human edit: human edit ALWAYS wins!
            self.assertTrue(store.mark_user_edit(c_noise, "actually I spoke"))
            self.assertEqual(store.get_clip(c_noise).status, "user_edit")
            self.assertEqual(store.get_clip(c_noise).corrected, "actually I spoke")
            c_edited_first, _ = store.save_clip(
                audio, raw_text="hi", final_text="hi",
                started=1030.0, ended=1032.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            self.assertTrue(store.mark_user_edit(c_edited_first, "hello"))
            self.assertFalse(store.mark_noise(c_edited_first, teacher_model="gemini-decision-2"))
            self.assertEqual(store.get_clip(c_edited_first).status, "user_edit")

            # Real GeminiDecisionGate HTTP parser: valid, non-2xx, missing answers, and NaN/out-of-range
            wav_file = tmp_path / "clips" / store.get_clip(c_clean).file

            def _make_mock_conn(status: int, body_text: str):
                resp = mock.MagicMock()
                resp.status = status
                resp.read.return_value = body_text.encode("utf-8")
                conn = mock.MagicMock()
                conn.getresponse.return_value = resp
                return conn

            real_gate = GeminiDecisionGate("AIza_valid_key", model="gemini-decision-2")
            try:
                valid_triage = json.dumps({
                    "answers": {
                        "match_quality": {
                            "choice": "exact",
                            "probabilities": {"exact": 0.92, "minor_style": 0.05, "substantive_error": 0.02, "no_speech": 0.01},
                        },
                        "needs_teacher": {"noul": 0.05},
                        "clean_for_training": {"noul": 0.92},
                    }
                })
                with mock.patch("http.client.HTTPSConnection", return_value=_make_mock_conn(200, valid_triage)):
                    tv = real_gate.triage(wav_file, "looks great")
                    self.assertEqual(tv.quality, "exact")
                    self.assertAlmostEqual(tv.needs_teacher_prob, 0.05)
                    self.assertAlmostEqual(tv.clean_prob, 0.92)
                    self.assertAlmostEqual(tv.probabilities["no_speech"], 0.01)
                real_gate.close()

                valid_judge = json.dumps({
                    "answers": {
                        "better_transcript": {
                            "choice": "transcript_b",
                            "probabilities": {"transcript_a": 0.03, "transcript_b": 0.94, "both_equal": 0.03},
                        },
                        "substantive_diff": {"noul": 0.96},
                        "pasted_is_accurate": {"noul": 0.04},
                    }
                })
                with mock.patch("http.client.HTTPSConnection", return_value=_make_mock_conn(200, valid_judge)):
                    jv = real_gate.judge(wav_file, "US build", "iOS build")
                    self.assertEqual(jv.winner, "transcript_b")
                    self.assertAlmostEqual(jv.substantive_prob, 0.96)
                    self.assertAlmostEqual(jv.pasted_accurate_prob, 0.04)
                real_gate.close()

                # Incomplete judge choice probabilities ({}) rejected and leaves diff flagged in batch
                incomplete_judge = json.dumps({
                    "answers": {
                        "better_transcript": {"choice": "both_equal", "probabilities": {}},
                        "substantive_diff": {"noul": 0.01},
                        "pasted_is_accurate": {"noul": 0.99},
                    }
                })
                with mock.patch("http.client.HTTPSConnection", return_value=_make_mock_conn(200, incomplete_judge)):
                    with self.assertRaises(ValueError):
                        real_gate.judge(wav_file, "US build", "iOS build")
                real_gate.close()

                c_inc, _ = store.save_clip(
                    audio, raw_text="send US build", final_text="send US build",
                    started=1035.0, ended=1037.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
                )
                triage_err_json = json.dumps({
                    "answers": {
                        "match_quality": {
                            "choice": "substantive_error",
                            "probabilities": {"exact": 0.02, "minor_style": 0.03, "substantive_error": 0.94, "no_speech": 0.01},
                        },
                        "needs_teacher": {"noul": 0.95},
                        "clean_for_training": {"noul": 0.90},
                    }
                })
                with mock.patch(
                    "http.client.HTTPSConnection",
                    side_effect=[_make_mock_conn(200, triage_err_json), _make_mock_conn(200, incomplete_judge)],
                ):
                    class OneShotTeacher:
                        model = "gemini-4-neon"
                        def transcribe_audio(self, wav_path, **kwargs):
                            return "send iOS build"
                    with redirect_stderr(io.StringIO()):
                        inc_items = run_teacher_batch(store, OneShotTeacher(), gate=real_gate, limit=5)
                self.assertEqual({it.clip_id: it.status for it in inc_items}[c_inc], "flagged")
                real_gate.close()

                # Non-2xx (e.g. 302 redirect) rejected
                with mock.patch("http.client.HTTPSConnection", return_value=_make_mock_conn(302, "{}")):
                    with self.assertRaises(RuntimeError):
                        real_gate.triage(wav_file, "looks great")
                real_gate.close()

                # Missing clean_for_training rejected (never defaults to 1.0)
                missing_clean = json.dumps({
                    "answers": {
                        "match_quality": {
                            "choice": "exact",
                            "probabilities": {"exact": 0.92, "minor_style": 0.05, "substantive_error": 0.02, "no_speech": 0.01},
                        },
                        "needs_teacher": {"noul": 0.05},
                    }
                })
                with mock.patch("http.client.HTTPSConnection", return_value=_make_mock_conn(200, missing_clean)):
                    with self.assertRaises(ValueError):
                        real_gate.triage(wav_file, "looks great")
                real_gate.close()

                # NaN probability rejected (never leaks NaN into --json)
                nan_body = '{"answers":{"match_quality":{"choice":"exact","probabilities":{"exact":0.9,"minor_style":0.05,"substantive_error":0.03,"no_speech":0.02}},"needs_teacher":{"noul":NaN},"clean_for_training":{"noul":0.9}}}'
                with mock.patch("http.client.HTTPSConnection", return_value=_make_mock_conn(200, nan_body)):
                    with self.assertRaises(ValueError):
                        real_gate.triage(wav_file, "looks great")
                real_gate.close()
            finally:
                real_gate.close()

            store.close()

    def test_background_learning_scheduler_locking_watchdog_and_protocol(self):
        import io
        import sys
        from contextlib import redirect_stderr
        from abra.cli.finetune import _finetune_exclusive_lock
        from abra.engine.config import LearningConfig, save_config_updates
        from abra.engine.scheduler import LearningScheduler
        from abra.engine.teacher import TeacherConfigError, TriageVerdict

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            adapters_dir = tmp_path / "adapters"
            state_path = tmp_path / "learning_state.json"
            log_path = tmp_path / "abra-finetune.log"
            cfg_path = tmp_path / "config.toml"

            # 1) Kernel flock inside abra-finetune blocks concurrent runs and releases cleanly
            with _finetune_exclusive_lock(adapters_dir) as lock_path:
                self.assertEqual(lock_path.stat().st_mode & 0o777, 0o600)
                with self.assertRaises(RuntimeError):
                    with _finetune_exclusive_lock(adapters_dir):
                        pass
            with _finetune_exclusive_lock(adapters_dir):
                pass

            # 2) Opt-in defaults, strict boolean validation, and minimal mode gating
            fresh = load_config(cfg_path)
            self.assertFalse(fresh.learning.auto_teacher)
            self.assertFalse(fresh.learning.auto_finetune)
            with self.assertRaises(ValueError):
                save_config_updates({"auto_teacher_enabled": "false"}, path=cfg_path)
            cfg_str_bool = tmp_path / "str_bool.toml"
            cfg_str_bool.write_text('[learning]\nauto_teacher = "false"\nauto_finetune = "false"\n', encoding="utf-8")
            self.assertFalse(load_config(cfg_str_bool).learning.auto_teacher)
            self.assertFalse(load_config(cfg_str_bool).learning.auto_finetune)

            save_config_updates(
                {"auto_teacher_enabled": True, "auto_finetune_enabled": True},
                path=cfg_path,
            )
            loaded = load_config(cfg_path)
            self.assertTrue(loaded.learning.auto_teacher)
            self.assertTrue(loaded.learning.auto_finetune)
            self.assertFalse(loaded.minimal)
            min_cfg = loaded.as_minimal()
            self.assertTrue(min_cfg.minimal)
            self.assertFalse(min_cfg.learning.auto_teacher)
            self.assertFalse(min_cfg.learning.auto_finetune)

            # 3) Auto-teacher idle/clip gating, pause on TeacherConfigError, and atomic 0600 state
            store = Store(tmp_path / "clips")
            audio = np.zeros(SAMPLE_RATE * 2, dtype=np.float32)
            for i in range(5):
                store.save_clip(
                    audio, raw_text=f"hello {i}", final_text=f"hello {i}",
                    started=1000.0 + i * 3, ended=1002.0 + i * 3,
                    idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
                )

            updates: list[dict] = []

            class FakeGate:
                model = "gemini-decision-2"
                def triage(self, wav_path, candidate_text, *, context_summary=""):
                    return TriageVerdict(
                        "exact", 0.02, 0.95,
                        {"exact": 0.95, "minor_style": 0.03, "substantive_error": 0.01, "no_speech": 0.01},
                    )
                def judge(self, wav_path, pasted_text, teacher_text, *, context_summary=""):
                    raise AssertionError("not needed")

            class FakeTeacher:
                model = "gemini-4-neon"
                def transcribe_audio(self, wav_path, *, context_summary="", vocab_terms=None):
                    return "unused"

            # Not idle yet -> tick() MUST NOT run teacher
            sched = LearningScheduler(
                store=store,
                learning_config=LearningConfig(auto_teacher=True, auto_teacher_interval_h=6.0),
                vocab_provider=lambda: [],
                last_activity_fn=lambda: time.time(),
                state_path=state_path,
                adapters_dir=adapters_dir,
                finetune_log_path=log_path,
                on_update=updates.append,
                teacher_factory=lambda _c: FakeTeacher(),
                gate_factory=lambda _c: FakeGate(),
                teacher_idle_s=60.0,
                teacher_min_clips=5,
            )
            sched.tick()
            self.assertEqual(sched.snapshot()["teacher_last_status"], "idle")

            # Idle >= 60s -> tick() runs teacher, persists 0600 snake_case state, emits on_update
            sched._last_activity_fn = lambda: time.time() - 120.0
            sched.tick()
            snap = sched.snapshot()
            self.assertEqual(snap["teacher_last_status"], "ok")
            self.assertEqual(snap["teacher_last_processed"], 5)
            self.assertEqual(snap["teacher_last_agreed"], 5)
            self.assertEqual(snap["verified_clips"], 5)
            self.assertEqual(state_path.stat().st_mode & 0o777, 0o600)
            assert_all_snake_case_keys(self, snap)
            self.assertTrue(updates)

            # Permanent TeacherConfigError pauses auto-teacher until manual trigger
            sched_bad = LearningScheduler(
                store=store,
                learning_config=LearningConfig(auto_teacher=True),
                vocab_provider=lambda: [],
                last_activity_fn=lambda: time.time() - 120.0,
                state_path=tmp_path / "paused_state.json",
                adapters_dir=adapters_dir,
                finetune_log_path=log_path,
                teacher_factory=lambda _c: (_ for _ in ()).throw(TeacherConfigError("no API key found")),
                gate_factory=lambda _c: None,
                teacher_idle_s=0.0,
                teacher_min_clips=1,
            )
            store.save_clip(
                audio, raw_text="new clip", final_text="new clip",
                started=1050.0, ended=1052.0, idle_s=1.0, stt_ms=10.0, model_id="fake", session_id=None,
            )
            with redirect_stderr(io.StringIO()):
                sched_bad.tick()
            self.assertTrue(sched_bad.snapshot()["teacher_paused"])
            self.assertEqual(sched_bad.snapshot()["teacher_last_status"], "paused")

            # 4) Auto-finetune AC power + memory pressure gating + subprocess promotion callback
            promoted_events: list[str] = []
            fake_ft_ok = tmp_path / "fake_ft_ok.py"
            fake_ft_ok.write_text(
                "import json, sys\n"
                "sys.stderr.write('raw unstructured transcript text should not persist\\n')\n"
                "sys.stderr.write('finetune: training step ok\\n')\n"
                "sys.stderr.write('finetune: fetched https://example.com/a?X-Amz-Signature=SECRET123\\n')\n"
                "print(json.dumps({\n"
                "  'verified_clips': 5,\n"
                "  'val_before': {'wer': 0.12},\n"
                "  'val_after': {'wer': 0.06},\n"
                "  'gate_passed': True,\n"
                "  'gate_reason': 'improved',\n"
                "  'promoted': True,\n"
                "  'active_adapter': '/tmp/fake_active'\n"
                "}))\n",
                encoding="utf-8",
            )
            ac_flag = [False]
            mem_flag = [True]
            sched_ft = LearningScheduler(
                store=store,
                learning_config=LearningConfig(
                    auto_finetune=True,
                    auto_finetune_cooldown_h=24.0,
                    auto_finetune_min_new_clips=25,
                ),
                vocab_provider=lambda: [],
                last_activity_fn=lambda: time.time() - 900.0,
                state_path=tmp_path / "ft_state.json",
                adapters_dir=adapters_dir,
                finetune_log_path=log_path,
                on_adapter_promoted=promoted_events.append,
                ac_power_fn=lambda: ac_flag[0],
                memory_ok_fn=lambda: mem_flag[0],
                finetune_cmd_builder=lambda _c, _a: [sys.executable, str(fake_ft_ok)],
                finetune_idle_s=600.0,
                finetune_min_clips=4,
            )
            # On battery -> MUST NOT run
            sched_ft.tick()
            self.assertEqual(sched_ft.snapshot()["finetune_last_status"], "idle")

            # On AC power + high memory pressure -> MUST NOT run
            ac_flag[0] = True
            mem_flag[0] = False
            sched_ft.tick()
            self.assertEqual(sched_ft.snapshot()["finetune_last_status"], "idle")

            # On AC power + normal memory pressure -> runs, records WER, fires promotion callback, writes 0600 log
            mem_flag[0] = True
            sched_ft.tick()
            ft_snap = sched_ft.snapshot()
            self.assertEqual(ft_snap["finetune_last_status"], "promoted")
            self.assertTrue(ft_snap["finetune_promoted"])
            self.assertAlmostEqual(ft_snap["finetune_last_wer_before"], 0.12)
            self.assertAlmostEqual(ft_snap["finetune_last_wer_after"], 0.06)
            self.assertEqual(promoted_events, ["/tmp/fake_active"])
            self.assertEqual(log_path.stat().st_mode & 0o777, 0o600)
            log_text = log_path.read_text(encoding="utf-8")
            self.assertIn("finetune: training step ok", log_text)
            self.assertNotIn("SECRET123", log_text)
            self.assertNotIn("raw unstructured transcript text", log_text)
            assert_all_snake_case_keys(self, ft_snap)

            # 5) Subprocess watchdog kills & reaps BOTH leader AND surviving descendants
            # even when leader exits early while grandchild ignores SIGTERM and holds stdout open!
            grand_pid_file = tmp_path / "grand.pid"
            grand_script = tmp_path / "fake_ft_grand.py"
            grand_script.write_text(
                f"import os, signal, time\n"
                f"signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
                f"open({str(grand_pid_file)!r}, 'w').write(str(os.getpid()))\n"
                f"time.sleep(60)\n",
                encoding="utf-8",
            )
            hang_script = tmp_path / "fake_ft_hang.py"
            hang_script.write_text(
                f"import subprocess, sys, time\n"
                f"subprocess.Popen([sys.executable, {str(grand_script)!r}], stdout=sys.stdout, stderr=sys.stderr)\n"
                f"time.sleep(0.15)\n"
                f"# Leader exits while grandchild stays alive ignoring SIGTERM and holding stdout open!\n",
                encoding="utf-8",
            )
            sched_hang = LearningScheduler(
                store=store,
                learning_config=LearningConfig(auto_finetune=True),
                vocab_provider=lambda: [],
                last_activity_fn=lambda: time.time() - 900.0,
                state_path=tmp_path / "hang_state.json",
                adapters_dir=adapters_dir,
                finetune_log_path=log_path,
                ac_power_fn=lambda: True,
                memory_ok_fn=lambda: True,
                finetune_cmd_builder=lambda _c, _a: [sys.executable, str(hang_script)],
                finetune_idle_s=0.0,
                finetune_min_clips=4,
                finetune_timeout_s=0.6,
            )
            import abra.engine.scheduler as sched_mod
            orig_term = sched_mod.terminate_process_group
            with mock.patch.object(
                sched_mod, "terminate_process_group",
                lambda p, pgid=None, grace_s=5.0: orig_term(p, pgid=pgid, grace_s=0.3),
            ):
                sched_hang.tick()
            self.assertEqual(sched_hang.snapshot()["finetune_last_status"], "timeout")
            self.assertIsNone(sched_hang._active_proc)
            grand_pid = int(grand_pid_file.read_text().strip())
            with self.assertRaises(ProcessLookupError):
                os.kill(grand_pid, 0)

            # 6) Cross-process state merge preserves updates made by another scheduler instance
            shared_state = tmp_path / "shared_state.json"
            s1 = LearningScheduler(
                store=store, learning_config=LearningConfig(), vocab_provider=lambda: [],
                last_activity_fn=lambda: 0.0, state_path=shared_state, adapters_dir=adapters_dir,
                finetune_log_path=log_path,
            )
            s2 = LearningScheduler(
                store=store, learning_config=LearningConfig(), vocab_provider=lambda: [],
                last_activity_fn=lambda: 0.0, state_path=shared_state, adapters_dir=adapters_dir,
                finetune_log_path=log_path,
            )
            s1._merge_and_save_state({"teacher_last_run_ts": 12345.0, "teacher_last_status": "ok"})
            s2._merge_and_save_state({"finetune_last_run_ts": 67890.0, "finetune_last_status": "promoted"})
            merged = s1.snapshot()
            self.assertEqual(merged["teacher_last_run_ts"], 12345.0)
            self.assertEqual(merged["finetune_last_run_ts"], 67890.0)

            # 7) Minimal mode MUST block learning_run_teacher and learning_run_finetune;
            # non-minimal mode allows them cleanly.
            engine_min = Engine(
                config=AbraConfig().as_minimal(),
                stt=FakeStt("hi"),
                dictionary=Dictionary(Path("/dev/null"), tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            engine_min.scheduler = sched_ft
            r_ls = handle_request(engine_min, {"id": 90, "cmd": "learning_status"})
            self.assertTrue(r_ls["ok"])
            self.assertEqual(r_ls["learning"]["finetune_last_status"], "promoted")
            assert_all_snake_case_keys(self, r_ls)
            with self.assertRaises(ValueError):
                handle_request(engine_min, {"id": 91, "cmd": "learning_run_teacher"})
            with self.assertRaises(ValueError):
                handle_request(engine_min, {"id": 92, "cmd": "learning_run_finetune"})

            engine_full = Engine(
                config=AbraConfig(memory=loaded.memory, context=loaded.context),
                stt=FakeStt("hi"),
                dictionary=Dictionary(Path("/dev/null"), tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            engine_full.scheduler = sched_ft
            sched_ft._teacher_factory = lambda _c: FakeTeacher()
            sched_ft._gate_factory = lambda _c: FakeGate()
            r_rt = handle_request(engine_full, {"id": 93, "cmd": "learning_run_teacher"})
            self.assertTrue(r_rt["ok"])
            assert_all_snake_case_keys(self, r_rt)

            # 8) set_adapter_if_unset never overwrites a saved adapter pin, and scheduler passes
            # effective model_id while rejecting unsupported backends before launch.
            from abra.engine.config import set_adapter_if_unset
            pin_cfg = tmp_path / "pin_config.toml"
            self.assertEqual(set_adapter_if_unset("~/.abra/adapters/active", path=pin_cfg), (True, "~/.abra/adapters/active"))
            save_config_updates({"stt_adapter": "/tmp/custom_pinned_v1"}, path=pin_cfg)
            self.assertEqual(set_adapter_if_unset("~/.abra/adapters/active", path=pin_cfg), (False, "/tmp/custom_pinned_v1"))
            self.assertEqual(load_config(pin_cfg).stt.adapter, "/tmp/custom_pinned_v1")

            sched_cohere = LearningScheduler(
                store=store, learning_config=LearningConfig(), vocab_provider=lambda: [],
                last_activity_fn=lambda: 0.0, state_path=tmp_path / "c_state.json",
                adapters_dir=adapters_dir, finetune_log_path=log_path,
                model_id="mlx-community/cohere-transcribe-2.0-4bit", backend_name="cohere",
            )
            self.assertTrue(sched_cohere.is_finetune_supported())
            default_cmd = sched_cohere._default_finetune_cmd(tmp_path / "clips", adapters_dir)
            self.assertIn("--model", default_cmd)
            self.assertIn("mlx-community/cohere-transcribe-2.0-4bit", default_cmd)

            sched_para = LearningScheduler(
                store=store, learning_config=LearningConfig(auto_finetune=True), vocab_provider=lambda: [],
                last_activity_fn=lambda: 0.0, state_path=tmp_path / "p_state.json",
                adapters_dir=adapters_dir, finetune_log_path=log_path,
                model_id="mlx-community/parakeet-tdt-0.6b-v3", backend_name="parakeet",
            )
            self.assertFalse(sched_para.is_finetune_supported())
            self.assertFalse(sched_para.snapshot()["finetune_supported"])
            with self.assertRaises(ValueError):
                sched_para.trigger_finetune_now()

            # 9) adapter_rollback validates previous target BEFORE mutating active/previous symlinks
            rb_root = tmp_path / "rb_adapters"
            rb_root.mkdir()
            good_dir = rb_root / "v2"
            good_dir.mkdir()
            (good_dir / "adapters.safetensors").write_bytes(b"ok")
            (good_dir / "adapter_config.json").write_text(json.dumps({"base_model": "cohere/v2", "rank": 4}))
            bad_prev = rb_root / "v1_other"
            bad_prev.mkdir()
            (bad_prev / "adapters.safetensors").write_bytes(b"ok")
            (bad_prev / "adapter_config.json").write_text(json.dumps({"base_model": "cohere/other", "rank": 4}))
            os.symlink(good_dir, rb_root / "active")
            os.symlink(bad_prev, rb_root / "previous")

            class FakeCohereStt(FakeStt):
                backend_name = "cohere"
                def __init__(self, text: str):
                    super().__init__(text)
                    self.model_id = "cohere/v2"
                def reload_adapter(self, path: str) -> bool:
                    return True

            eng_rb = Engine(
                config=AbraConfig(),
                stt=FakeCohereStt("hi"),
                dictionary=Dictionary(Path("/dev/null"), tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            eng_rb.scheduler = LearningScheduler(
                store=store, learning_config=LearningConfig(), vocab_provider=lambda: [],
                last_activity_fn=lambda: 0.0, state_path=tmp_path / "rb_state.json",
                adapters_dir=rb_root, finetune_log_path=log_path,
            )
            with self.assertRaises(ValueError):
                handle_request(eng_rb, {"id": 94, "cmd": "adapter_rollback"})
            # Neither symlink was clobbered on validation failure!
            self.assertEqual((rb_root / "active").resolve(), good_dir.resolve())
            self.assertEqual((rb_root / "previous").resolve(), bad_prev.resolve())

            # Rollback commit error (even when tmp_link cleanup ALSO raises OSError) MUST
            # still invoke live-adapter recovery so active model stays in sync with disk.
            good_prev = rb_root / "v1_good"
            good_prev.mkdir()
            (good_prev / "adapters.safetensors").write_bytes(b"ok")
            (good_prev / "adapter_config.json").write_text(json.dumps({"base_model": "cohere/v2", "rank": 4}))
            (rb_root / "previous").unlink()
            os.symlink(good_prev, rb_root / "previous")
            reload_calls: list[str] = []

            class TrackingCohereStt(FakeStt):
                backend_name = "cohere"
                def __init__(self, text: str):
                    super().__init__(text)
                    self.model_id = "cohere/v2"
                    self.adapter_path = str(good_dir.resolve())
                def reload_adapter(self, path: str) -> bool:
                    reload_calls.append(path)
                    self.adapter_path = path
                    return True

            eng_rb_err = Engine(
                config=AbraConfig(stt=SttConfig(adapter="~/.abra/adapters/active")),
                stt=TrackingCohereStt("hi"),
                dictionary=Dictionary(Path("/dev/null"), tmp_path / "user.toml"),
                context_provider=NullContextProvider(),
                repair=NoopRepairBackend(),
                store=store,
                keep_warm=False,
            )
            eng_rb_err.scheduler = LearningScheduler(
                store=store, learning_config=LearningConfig(), vocab_provider=lambda: [],
                last_activity_fn=lambda: 0.0, state_path=tmp_path / "rb_err_state.json",
                adapters_dir=rb_root, finetune_log_path=log_path,
            )
            orig_unlink = Path.unlink
            def _flaky_unlink(self_path, *a, **kw):
                if ".active." in self_path.name:
                    raise OSError("disk error during tmp cleanup")
                return orig_unlink(self_path, *a, **kw)
            with mock.patch("os.replace", side_effect=OSError("replace failed")), mock.patch.object(
                Path, "unlink", _flaky_unlink
            ):
                with self.assertRaises(OSError):
                    handle_request(eng_rb_err, {"id": 95, "cmd": "adapter_rollback"})
            self.assertEqual(reload_calls, [str(good_prev.resolve()), str(good_dir.resolve())])
            self.assertEqual(eng_rb_err.stt.adapter_path, str(good_dir.resolve()))

            sched_ft.stop()
            store.close()

    def test_ui_monochrome_and_traffic_light_invariants(self):
        """Guard against regressions that wash out buttons under Graphite or gray out traffic lights."""
        shell_dir = Path(__file__).resolve().parent.parent / "shells" / "mac" / "Sources" / "AbraShell"
        swift_files = sorted(shell_dir.glob("*.swift"))
        self.assertTrue(swift_files, f"expected Swift files in {shell_dir}")
        for sf in swift_files:
            text = sf.read_text(encoding="utf-8")
            self.assertNotIn(
                ".borderedProminent",
                text,
                f"{sf.name} uses .borderedProminent which washes out under Graphite; use AbraPrimaryButtonStyle()",
            )
            self.assertNotIn(
                'set(6, forKey: "AppleAquaColorVariant")',
                text,
                f"{sf.name} sets AppleAquaColorVariant=6 which grays out native macOS traffic lights",
            )
            self.assertNotIn(
                'set(-1, forKey: "AppleAccentColor")',
                text,
                f"{sf.name} sets AppleAccentColor=-1 which turns native macOS traffic lights gray",
            )
        sidebar_code = "\n".join(
            line for line in (shell_dir / "Sidebar.swift").read_text(encoding="utf-8").splitlines()
            if not line.lstrip().startswith("//")
        )
        self.assertNotIn(
            "ScrollView",
            sidebar_code,
            "Sidebar.swift must not wrap fixed navigation items in ScrollView (causes vertical centering and hit-test desync in full-size-content-view split items)",
        )

    def test_dual_asr_secondary_transcript_prompt_and_protocol(self):
        from abra.engine.repair import build_repair_prompt

        # Omitted when empty or word-for-word equivalent (ignoring case/punctuation)
        p_same = build_repair_prompt("Hello, world!", secondary_text="hello world")
        self.assertNotIn("Alternate ASR:", p_same)
        p_empty = build_repair_prompt("Hello world", secondary_text="   ")
        self.assertNotIn("Alternate ASR:", p_empty)

        # Included when alternate ASR offers a different acoustic read
        p_diff = build_repair_prompt(
            "Use Gemini Decision Tool",
            secondary_text="Use Gemini decision 2",
        )
        self.assertIn("Raw:\nUse Gemini Decision Tool", p_diff)
        self.assertIn("Alternate ASR:\nUse Gemini decision 2", p_diff)

        # End-to-end through serve.handle_request (transcribe + stream_end)
        seen_secondary: list[str | None] = []

        class CaptureRepair:
            provider_name = "mock"
            model = "mock-1"

            def repair(
                self,
                raw_text,
                *,
                context=None,
                corrections=None,
                vocab_terms=None,
                max_context_chars=1200,
                secondary_text=None,
            ):
                seen_secondary.append(secondary_text)
                return secondary_text or raw_text

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            wav_path = tmp_path / "clip.wav"
            audio = np.ones(16_000, dtype=np.float32) * 0.05
            import soundfile as sf
            sf.write(wav_path, audio, 16_000)

            store = Store(tmp_path)
            user_vocab = tmp_path / "user.toml"
            user_vocab.write_text('[replace]\n"a bra" = "abra"\n', encoding="utf-8")
            eng = Engine(
                config=AbraConfig(),
                stt=FakeStt("hello a bra tool"),
                dictionary=Dictionary(Path("/dev/null"), user_vocab),
                context_provider=NullContextProvider(),
                repair=CaptureRepair(),
                store=store,
                keep_warm=False,
            )

            r_tx = handle_request(
                eng,
                {
                    "id": 1,
                    "cmd": "transcribe",
                    "wav": str(wav_path),
                    "secondary_transcript": "hello a bra 2",
                },
            )
            self.assertTrue(r_tx["ok"])
            # Dictionary rules also apply to secondary_transcript before repair
            self.assertEqual(seen_secondary[-1], "hello abra 2")
            self.assertEqual(r_tx["text"], "hello abra 2")

            streams: dict = {}
            handle_request(eng, {"id": 2, "cmd": "stream_start", "stream_id": "dual1"}, streams=streams)
            handle_request(
                eng,
                {
                    "id": 3,
                    "cmd": "stream_chunk",
                    "stream_id": "dual1",
                    "format": "f32",
                    "pcm_b64": base64.b64encode(audio.tobytes()).decode(),
                },
                streams=streams,
            )
            r_end = handle_request(
                eng,
                {"id": 4, "cmd": "stream_end", "stream_id": "dual1", "secondary_transcript": "streamed alt 2"},
                streams=streams,
            )
            self.assertTrue(r_end["ok"])
            self.assertEqual(seen_secondary[-1], "streamed alt 2")
            self.assertEqual(r_end["text"], "streamed alt 2")

            # paste_cancel clears pending & armed watches cleanly
            r_cancel = handle_request(
                eng,
                {"id": 5, "cmd": "paste_cancel", "clip_id": r_end["clip_id"]},
            )
            self.assertTrue(r_cancel["ok"])
            assert_all_snake_case_keys(self, r_cancel)
            store.close()

    def test_memory_audit_parse_and_fail_safe(self):
        from abra.engine.memory_audit import parse_audit_decisions

        raw = """```json
        {"decisions": [
            {"id": 1, "verdict": "drop", "reason": "prose rewrite\\nnot ASR"},
            {"id": 2, "verdict": "drop", "reason": "first"},
            {"id": 2, "verdict": "keep", "reason": "conflicting keep wins"},
            {"id": 999, "verdict": "drop", "reason": "hallucinated id"},
            {"id": true, "verdict": "drop", "reason": "bool id ignored"},
            {"id": 3, "verdict": "maybe", "reason": "unknown verdict defaults keep"}
        ]}
        ```"""
        decisions, ignored = parse_audit_decisions(raw, {1, 2, 3, 4})
        self.assertEqual(ignored, 2)
        self.assertEqual(decisions[1], ("drop", "prose rewrite not ASR"))
        self.assertEqual(decisions[2], ("keep", "conflicting keep wins"))
        self.assertEqual(decisions[3], ("keep", "unknown verdict defaults keep"))
        self.assertNotIn(4, decisions)

    def test_memory_audit_protects_manual_and_supports_dry_run(self):
        from abra.engine.memory_audit import run_memory_audit

        with tempfile.TemporaryDirectory() as tmp:
            mem = CorrectionMemory(Path(tmp) / "memory.db")
            mem.record("clot", "Claude", source="teacher_approved")
            mem.record("socks", "docs", source="user_edit")
            mem.record("custom term", "CustomTerm", source="manual")

            by_heard = {c.heard: c for c in mem.list_all()}
            manual_id = by_heard["custom term"].id
            drop_id = by_heard["socks"].id
            keep_id = by_heard["clot"].id

            class FakeAuditor:
                model = "gemini-test-audit"

                def __init__(self, promote_mid_audit: bool = False):
                    self.seen_ids: list[int] = []
                    self._promote_mid_audit = promote_mid_audit

                def audit(self, entries):
                    self.seen_ids = [c.id for c in entries]
                    if self._promote_mid_audit:
                        mem.promote_to_manual("socks", "docs")
                    # Attempt to drop both socks and the manual entry + a hallucinated ID.
                    return (
                        {
                            drop_id: ("drop", "too broad"),
                            keep_id: ("keep", "real ASR mishear"),
                            manual_id: ("drop", "should be ignored"),
                            9999: ("drop", "unknown"),
                        },
                        1,
                    )

            # Manual entry is never even sent to the auditor.
            aud_dry = FakeAuditor()
            rep_dry = run_memory_audit(mem, aud_dry, dry_run=True)
            self.assertNotIn(manual_id, aud_dry.seen_ids)
            self.assertEqual(rep_dry.checked, 2)
            self.assertEqual(rep_dry.dropped, 1)
            self.assertEqual(rep_dry.kept, 1)
            self.assertEqual(rep_dry.skipped_manual, 1)
            self.assertEqual(mem.count(), 3)
            assert_all_snake_case_keys(self, rep_dry.to_dict())

            # Concurrent manual promotion between snapshot and delete is protected atomically.
            aud_race = FakeAuditor(promote_mid_audit=True)
            rep_race = run_memory_audit(mem, aud_race, dry_run=False)
            self.assertEqual(rep_race.dropped, 0)
            self.assertEqual(rep_race.kept, 2)
            self.assertEqual(mem.count(), 3)

            # A fresh non-manual row is actually removed when dry_run=False and logged to 0600 JSONL.
            mem.record("tempo", "Temple", source="user_edit", decision_id="d-tempo")
            tempo_id = {c.heard: c for c in mem.list_all()}["tempo"].id
            audit_log = Path(tmp) / "memory_audit.jsonl"

            class DropTempoAuditor:
                model = "gemini-test-audit"

                def audit(self, entries):
                    return ({tempo_id: ("drop", "drift")}, 0)

            rep_apply = run_memory_audit(
                mem, DropTempoAuditor(), dry_run=False, audit_log_path=audit_log
            )
            self.assertEqual(rep_apply.dropped, 1)
            self.assertEqual(mem.count(), 3)
            self.assertNotIn("tempo", {c.heard for c in mem.list_all()})
            # Verify 0600 JSONL audit log recorded the deletion with snake_case keys
            self.assertTrue(audit_log.is_file())
            self.assertEqual(os.stat(audit_log).st_mode & 0o777, 0o600)
            logged = [json.loads(line) for line in audit_log.read_text(encoding="utf-8").splitlines() if line.strip()]
            self.assertEqual(len(logged), 1)
            assert_all_snake_case_keys(self, logged[0])
            self.assertEqual(logged[0]["heard"], "tempo")
            self.assertEqual(logged[0]["corrected"], "Temple")
            self.assertEqual(logged[0]["reason"], "drift")
            # Unwritable audit log (directory path) fails closed BEFORE deleting any rows
            mem.record("guardme", "GuardMe", source="user_edit")
            guard_id = {c.heard: c for c in mem.list_all()}["guardme"].id

            class DropGuardAuditor:
                model = "gemini-test-audit"

                def audit(self, entries):
                    return ({guard_id: ("drop", "test")}, 0)

            with self.assertRaises(OSError):
                run_memory_audit(
                    mem, DropGuardAuditor(), dry_run=False, audit_log_path=Path(tmp)
                )
            self.assertIn("guardme", {c.heard for c in mem.list_all()})

            # Single-statement remove_non_manual leaves manual rows AND their contributions intact
            mem.record("keepme", "KeepMe", source="manual", decision_id="d-manual")
            keep_manual_id = {c.heard: c for c in mem.list_all()}["keepme"].id
            self.assertFalse(mem.remove_non_manual(keep_manual_id))
            self.assertEqual(mem.undo_decision("d-manual"), 1)
            mem.close()

    def test_memory_audit_protocol_nonblocking_and_minimal_guard(self):
        from abra.engine.config import LearningConfig
        from abra.engine.scheduler import LearningScheduler

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            mem = CorrectionMemory(tmp_path / "memory.db")
            mem.record("clot", "Claude", source="teacher_approved")
            mem.record("bar", "baz", source="user_edit")
            bar_id = {c.heard: c for c in mem.list_all()}["bar"].id

            entered = threading.Event()
            release = threading.Event()

            class BlockingAuditor:
                model = "gemini-audit-test"

                def audit(self, entries):
                    entered.set()
                    release.wait(timeout=5.0)
                    return ({bar_id: ("drop", "noisy swap")}, 0)

            audit_log = tmp_path / "memory_audit.jsonl"
            sched = LearningScheduler(
                store=None,
                learning_config=LearningConfig(),
                vocab_provider=lambda: [],
                last_activity_fn=lambda: time.time(),
                state_path=tmp_path / "learning_state.json",
                adapters_dir=tmp_path / "adapters",
                finetune_log_path=tmp_path / "ft.log",
                memory=mem,
                memory_auditor_factory=lambda _lcfg: BlockingAuditor(),
                memory_audit_log_path=audit_log,
            )

            eng = Engine(
                config=AbraConfig(),
                stt=FakeStt("hello"),
                dictionary=Dictionary(Path("/dev/null"), tmp_path / "vocab.toml"),
                context_provider=NullContextProvider(),
                memory=mem,
                repair=NoopRepairBackend(),
                store=None,
                keep_warm=False,
            )
            eng.scheduler = sched

            # Invalid boolean/max_entries rejected before spawning
            with self.assertRaises(ValueError):
                handle_request(eng, {"id": 11, "cmd": "memory_audit", "dry_run": "false"})
            with self.assertRaises(ValueError):
                handle_request(eng, {"id": 12, "cmd": "memory_audit", "max_entries": True})

            # Non-blocking start returns immediately even while auditor is blocked
            r_start = handle_request(eng, {"id": 13, "cmd": "memory_audit", "dry_run": False})
            self.assertTrue(r_start["ok"])
            self.assertTrue(r_start["started"])
            assert_all_snake_case_keys(self, r_start)
            self.assertTrue(entered.wait(timeout=3.0))

            # Subsequent ping & duplicate trigger succeed immediately without stalling
            r_ping = handle_request(eng, {"id": 14, "cmd": "ping"})
            self.assertTrue(r_ping["ok"])
            r_dup = handle_request(eng, {"id": 15, "cmd": "memory_audit", "dry_run": False})
            self.assertTrue(r_dup["ok"])
            self.assertFalse(r_dup["started"])

            # Release auditor and wait cleanly for worker completion
            release.set()
            sched.stop(timeout_s=5.0)
            snap = sched.snapshot()
            assert_all_snake_case_keys(self, snap)
            self.assertEqual(snap["memory_audit_last_status"], "ok")
            self.assertEqual(snap["memory_audit_last_removed"], 1)
            self.assertEqual(mem.count(), 1)
            self.assertTrue(audit_log.is_file())

            # Minimal mode blocks memory_audit
            eng_min = Engine(
                config=AbraConfig().as_minimal(),
                stt=FakeStt("hello"),
                dictionary=Dictionary(Path("/dev/null"), tmp_path / "vocab.toml"),
                context_provider=NullContextProvider(),
                memory=mem,
                repair=NoopRepairBackend(),
                store=None,
                keep_warm=False,
            )
            eng_min.scheduler = sched
            with self.assertRaises(ValueError):
                handle_request(eng_min, {"id": 16, "cmd": "memory_audit"})
            mem.close()

    def test_scheduler_periodic_memory_audit_piggyback(self):
        from abra.engine.config import LearningConfig
        from abra.engine.scheduler import LearningScheduler

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = Store(tmp_path / "clips")
            audio = np.ones(16_000, dtype=np.float32) * 0.05
            store.save_clip(
                audio,
                raw_text="hello world",
                final_text="hello world",
                started=1.0,
                ended=2.0,
                idle_s=None,
                stt_ms=10.0,
                model_id="fake",
                session_id=None,
            )

            mem = CorrectionMemory(tmp_path / "memory.db")
            mem.record("badpair", "drift", source="user_edit")
            mem.record("clot", "Claude", source="manual")
            bad_id = {c.heard: c for c in mem.list_all()}["badpair"].id

            class FakeTeacher:
                model = "gemini-teacher-test"

                def transcribe_audio(self, wav_path, *, context_summary="", vocab_terms=None):
                    return "hello world"

            audit_calls = 0

            class FakeAuditor:
                model = "gemini-audit-test"

                def audit(self, entries):
                    nonlocal audit_calls
                    audit_calls += 1
                    return ({bad_id: ("drop", "drift")}, 0)

            # Default auto_memory_audit=False does NOT audit automatically on auto_teacher tick
            sched_off = LearningScheduler(
                store=store,
                learning_config=LearningConfig(auto_teacher=True, auto_memory_audit=False),
                vocab_provider=lambda: [],
                last_activity_fn=lambda: time.time() - 300.0,
                state_path=tmp_path / "state_off.json",
                adapters_dir=tmp_path / "adapters",
                finetune_log_path=tmp_path / "ft.log",
                teacher_factory=lambda _cfg: FakeTeacher(),
                gate_factory=lambda _cfg: None,
                memory=mem,
                memory_auditor_factory=lambda _cfg: FakeAuditor(),
                memory_audit_log_path=tmp_path / "audit_off.jsonl",
                teacher_idle_s=0.0,
                teacher_min_clips=1,
            )
            self.assertFalse(sched_off._should_run_memory_audit(time.time()))

            # Opt-in auto_memory_audit=True piggybacks on scheduled teacher tick and logs deletion
            audit_log = tmp_path / "audit_on.jsonl"
            sched = LearningScheduler(
                store=store,
                learning_config=LearningConfig(
                    auto_teacher=True,
                    auto_teacher_interval_h=0.25,
                    auto_memory_audit=True,
                    auto_memory_audit_interval_d=7.0,
                ),
                vocab_provider=lambda: [],
                last_activity_fn=lambda: time.time() - 300.0,
                state_path=tmp_path / "learning_state.json",
                adapters_dir=tmp_path / "adapters",
                finetune_log_path=tmp_path / "ft.log",
                teacher_factory=lambda _cfg: FakeTeacher(),
                gate_factory=lambda _cfg: None,
                memory=mem,
                memory_auditor_factory=lambda _cfg: FakeAuditor(),
                memory_audit_log_path=audit_log,
                teacher_idle_s=0.0,
                teacher_min_clips=1,
            )

            sched.tick()
            snap = sched.snapshot()
            assert_all_snake_case_keys(self, snap)
            self.assertEqual(snap["teacher_last_status"], "ok")
            self.assertEqual(snap["memory_audit_last_status"], "ok")
            self.assertEqual(snap["memory_audit_last_checked"], 1)
            self.assertEqual(snap["memory_audit_last_removed"], 1)
            self.assertEqual(audit_calls, 1)
            self.assertEqual([c.heard for c in mem.list_all()], ["clot"])
            self.assertTrue(audit_log.is_file())

            # Adding another non-manual row does NOT re-audit within 7 days
            mem.record("another", "row", source="user_edit")
            self.assertFalse(sched._should_run_memory_audit(time.time()))
            store.close()
            mem.close()

    def test_refine_text_rpc_and_crisp_style(self):
        from abra.engine.config import sanitized_config_dict, save_config_updates
        from abra.engine.repair import CRISP_SYSTEM_PROMPT, SYSTEM_PROMPT, system_prompt_for_style

        self.assertEqual(system_prompt_for_style("crisp"), CRISP_SYSTEM_PROMPT)
        self.assertEqual(system_prompt_for_style("faithful"), SYSTEM_PROMPT)

        # Crisp validation allows tightening a rambling paragraph while rejecting refusals/truncations
        rambling = (
            "I made a lot of changes recently in chat, especially related to how the chat UX is "
            "like like you know with respect to streaming rendering YouTube images or videos inline "
            "and bunch of other improvements like performance improvements. Can you take a look at "
            "chat and see what actually is relevant to us in terms of showing progress, thinking "
            "boxes, live streaming and elapsed timing? Can you take a look at all of them and see "
            "what we can port to web? Yeah."
        )
        tightened = (
            "I recently improved chat UX and performance, including inline YouTube/image/video "
            "rendering, progress thinking boxes, live streaming, and elapsed timing. Take a look "
            "and see what we can port to web."
        )
        self.assertEqual(validate_repair_output(rambling, tightened, style="crisp"), tightened)
        refusal = "Sure! I would be happy to assist you with reviewing your repository right away."
        self.assertEqual(validate_repair_output(rambling, refusal, style="crisp"), rambling)
        self.assertEqual(validate_repair_output(rambling, "Short.", style="crisp"), rambling)
        # 70-char input rejects bare "Sure." and curly-apostrophe refusal in crisp mode
        med_req = "Can you check the authentication middleware and fix the failing tests?"
        self.assertEqual(validate_repair_output(med_req, "Sure.", style="crisp"), med_req)
        self.assertEqual(
            validate_repair_output(
                med_req,
                "I don\u2019t have access to the authentication middleware or failing tests.",
                style="crisp",
            ),
            med_req,
        )
        # Ordinary dictation after dropping leading fillers or changing contractions MUST NOT be rejected
        for raw_case, rep_case in (
            ("Um so I can't reproduce the bug locally", "I can't reproduce the bug locally."),
            ("uh here's the plan for the release", "Here's the plan for the release."),
            ("here is the plan for the release", "Here's the plan for the release."),
            ("I can't reproduce this bug", "I cannot reproduce this bug."),
            ("sure let's go with option A", "Sure, let's go with option A."),
            ("I cant reproduce this on my machine", "I can't reproduce this on my machine."),
        ):
            self.assertEqual(validate_repair_output(raw_case, rep_case, style="faithful"), rep_case)
            self.assertEqual(validate_repair_output(raw_case, rep_case, style="crisp"), rep_case)
        self.assertEqual(
            validate_repair_output(med_req, "Sure, here's the refined text: check middleware.", style="crisp"),
            med_req,
        )

        # Config persistence and validation for repair_style
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            cfg_path = tmp_path / "config.toml"
            save_config_updates({"repair_style": "crisp"}, path=cfg_path)
            loaded = load_config(cfg_path)
            self.assertEqual(loaded.repair.style, "crisp")
            san = sanitized_config_dict(loaded, config_path=cfg_path)
            self.assertEqual(san["repair_style"], "crisp")
            assert_all_snake_case_keys(self, san)
            with self.assertRaises(ValueError):
                save_config_updates({"repair_style": "poetic"}, path=cfg_path)

            seen: list[dict] = []

            class CaptureStyleRepair:
                provider_name = "mock"
                model = "mock-crisp"

                def repair(
                    self,
                    raw_text,
                    *,
                    context=None,
                    corrections=None,
                    vocab_terms=None,
                    max_context_chars=1200,
                    style="faithful",
                    timeout_s=None,
                ):
                    seen.append({"raw": raw_text, "style": style, "timeout_s": timeout_s})
                    return tightened

            user_vocab = tmp_path / "user.toml"
            user_vocab.write_text('[replace]\n"a bra" = "abra"\n', encoding="utf-8")
            eng = Engine(
                config=AbraConfig(repair=RepairConfig(enabled=True, provider="groq", style="crisp")),
                stt=FakeStt("hello"),
                dictionary=Dictionary(Path("/dev/null"), user_vocab),
                context_provider=NullContextProvider(),
                repair=CaptureStyleRepair(),
                store=None,
                keep_warm=False,
            )

            resp = handle_request(
                eng,
                {"id": 21, "cmd": "refine_text", "text": "hello a bra " + rambling, "style": "crisp"},
            )
            self.assertTrue(resp["ok"])
            self.assertEqual(resp["text"], tightened)
            self.assertEqual(resp["style"], "crisp")
            self.assertTrue(resp["refined"])
            assert_all_snake_case_keys(self, resp)
            self.assertTrue(seen[-1]["raw"].startswith("hello abra "))
            self.assertEqual(seen[-1]["style"], "crisp")
            self.assertGreaterEqual(seen[-1]["timeout_s"], 4.0)

            with self.assertRaises(ValueError):
                handle_request(eng, {"id": 22, "cmd": "refine_text", "text": ""})
            with self.assertRaises(ValueError):
                handle_request(eng, {"id": 23, "cmd": "refine_text", "text": "hi", "style": "invalid"})
            with self.assertRaises(ValueError):
                handle_request(eng, {"id": 24, "cmd": "refine_text", "text": "x" * 8001})

            eng_min = Engine(
                config=AbraConfig().as_minimal(),
                stt=FakeStt("hello"),
                dictionary=Dictionary(Path("/dev/null"), user_vocab),
                context_provider=NullContextProvider(),
                repair=CaptureStyleRepair(),
                store=None,
                keep_warm=False,
            )
            with self.assertRaises(ValueError):
                handle_request(eng_min, {"id": 25, "cmd": "refine_text", "text": "hello"})

            eng_noop = Engine(
                config=AbraConfig(),
                stt=FakeStt("hello"),
                dictionary=Dictionary(Path("/dev/null"), user_vocab),
                context_provider=NullContextProvider(),
                repair=NoopRepairBackend(),
                store=None,
                keep_warm=False,
            )
            with self.assertRaises(ValueError):
                handle_request(eng_noop, {"id": 26, "cmd": "refine_text", "text": "hello"})


if __name__ == "__main__":
    unittest.main()
