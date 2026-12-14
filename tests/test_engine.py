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
from abra.engine.memory import Correction, CorrectionMemory, extract_diff_pairs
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
            self.assertTrue(cfg.repair.enabled)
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

        with tempfile.TemporaryDirectory() as tmp:
            mem = CorrectionMemory(Path(tmp) / "memory.db")
            mem.record("clot", "Claude", context_hint="abra", source="user_edit")
            mem.record("clot", "Claude", context_hint="abra", source="user_edit")
            mem.record("aux length", "oxlint", context_hint="web-app", source="teacher_approved")
            self.assertEqual(mem.count(), 2)

            top = mem.relevant("check this clot session", project="/Users/s/abra", limit=5)
            self.assertEqual(top[0].heard, "clot")
            self.assertEqual(top[0].corrected, "Claude")
            self.assertEqual(top[0].count, 2)
            assert_all_snake_case_keys(self, top[0].to_dict())
            mem.close()


class RepairTests(unittest.TestCase):
    def test_noop_when_disabled_or_no_key(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertIsInstance(create_repair(RepairConfig(enabled=False)), NoopRepairBackend)
            self.assertIsInstance(create_repair(RepairConfig(enabled=True, provider="gemini")), NoopRepairBackend)

    def test_provider_selection_and_guardrails(self):
        self.assertIsInstance(
            create_repair(RepairConfig(provider="gemini", api_key="k")), GeminiRepairBackend
        )
        self.assertIsInstance(
            create_repair(RepairConfig(provider="anthropic", api_key="k")), AnthropicRepairBackend
        )
        self.assertIsInstance(
            create_repair(RepairConfig(provider="openai_compat", base_url="http://127.0.0.1:11434/v1", model="qwen")),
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
            # that does not implement sessions.context and falls back to sessions.ls).
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.listen(4)

            def serve_legacy():
                for _ in range(2):
                    conn, _ = srv.accept()
                    req = json.loads(conn.recv(4096).decode().strip())
                    if req.get("command") == "sessions.context":
                        resp = {"version": 4, "error": {"code": "invalid", "message": "unknown command"}}
                    else:
                        resp = {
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
                audio, raw_text="we want temple", final_text="we want temple",
                started=time.time(), ended=time.time(), idle_s=None,
                stt_ms=100, model_id="fake", session_id=1,
            )
            off2 = watcher.snapshot_offset(ctx)
            watcher.watch(clip_id=cid2, final_text="we want temple", context=ctx, start_offset=off2)
            with tx.open("a") as f:
                f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "we own Temple"}}) + "\n")
            watcher.poll_once()
            row2 = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid2,)).fetchone()
            self.assertEqual(row2, ("user_edit", "we own Temple"))
            self.assertEqual(mem.count(), 1)
            self.assertEqual(mem.list_all()[0].heard, "want")
            self.assertEqual(mem.list_all()[0].corrected, "own")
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
            mem.record("clot", "Claude", context_hint="abra")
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
        self.assertTrue(texts_substantively_agree("Hello, world!", "hello world"))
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
                audio, raw_text="we want temple", final_text="we want temple",
                started=time.time() + 1, ended=time.time() + 1, idle_s=1.0,
                stt_ms=100, model_id="cohere", session_id=1, temple_project="/tmp/abra",
            )
            store.mark_unedited_send(cid_ok)
            store.mark_unedited_send(cid_bad)

            teacher = FakeTeacher({wav_ok.name: "Looks great.", wav_bad.name: "We own Temple."})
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
            self.assertEqual(learned, [("want", "own")])
            self.assertEqual(store.list_flagged(), [])
            self.assertEqual(mem.count(), 1)
            row = store.db.execute("SELECT status, corrected FROM clips WHERE id=?", (cid_bad,)).fetchone()
            self.assertEqual(row, ("teacher_approved", "We own Temple."))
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
        self.assertTrue(texts_substantively_agree("Please um deploy it", "Please deploy it."))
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
                        "version": 4,
                        "context": {
                            "session": {
                                "id": "local-1",
                                "focused": True,
                                "cli": "claude",
                                "project": str(tmp_path),
                                "title": "refactor engine",
                                "host": "",
                            },
                            "screen_lines": ["$ pytest tests/", "16 passed in 0.04s"],
                            "transcript": str(tx_path),
                        },
                    },
                    {
                        "version": 4,
                        "context": {
                            "session": {
                                "id": "remote-1",
                                "focused": True,
                                "cli": "codex",
                                "project": "/srv/app",
                                "title": "remote deploy",
                                "host": "build-box",
                            },
                            "screen_lines": ["kubectl get pods", "api-7f8d Running"],
                        },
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
            t.join(timeout=2)

            self.assertEqual(seen_reqs[0]["command"], "sessions.context")
            self.assertEqual(seen_reqs[0]["max_lines"], 25)
            assert_all_snake_case_keys(self, seen_reqs[0])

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


if __name__ == "__main__":
    unittest.main()
