"""Signal B: Async Shadow Teacher (`abra-teacher`).

Runs completely off the live dictation path (0 ms latency impact, zero resident
laptop RAM). Reads saved `.wav` clips that were NOT manually edited (`unedited_send`
or `pending`) and evaluates them in two stages when the decision gate is enabled:

1. Stage 1 (`gemini-decision-2`, single-pass multimodal Decisions API):
   - Non-speech / noise      -> `status = 'noise'` (excluded from LoRA training)
   - Clean match             -> `status = 'teacher_agreed'` (skips Stage 2)
   - Substantive error       -> escalates to Stage 2
2. Stage 2 (`gemini-4-neon`, generative audio teacher):
   - Transcribes from raw audio + saved session context
   - Compares deterministically, and if a decision gate is active, runs an
     audio-grounded A/B judge to suppress cosmetic diffs or teacher hallucinations:
     - Substantive agreement -> `status = 'teacher_agreed'` (safe training data)
     - Substantive word diff -> `status = 'flagged'` (surfaces in `abra-review`)
"""

from __future__ import annotations

import argparse
import base64
import http.client
import json
import math
import re
import socket
import ssl
import sys
import threading
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Protocol, runtime_checkable

from .config import (
    DEFAULT_TEACHER_GATE_MODEL,
    DEFAULT_TEACHER_MODEL,
    LearningConfig,
    is_valid_api_key,
    load_config,
    resolve_api_key,
)
from .core import DEFAULT_CLIPS_DIR, SEED_VOCAB
from .dictionary import Dictionary
from .memory import extract_diff_pairs
from .repair import safe_error_summary
from .store import ClipRow, Store, resolve_clips_dir

USER_AGENT = "abra-teacher/0.3 (macOS)"

# Tokenizes signed numbers (including Unicode minus U+2212), Unicode words/identifiers
# (preserving underscores like `clean_all` and internal apostrophes), and
# meaning-bearing punctuation/symbols as explicit tokens.
_CANON_TOKEN_RE = re.compile(
    r"[-−+]?\d+(?:[.,]\d+)?%?|[^\W]+(?:'[^\W]+)*|[^\w\s]",
    flags=re.UNICODE,
)
_MODEL_ID_RE = re.compile(r"^[A-Za-z0-9._:/-]+$")
_CONTRACTIONS: dict[str, tuple[str, ...]] = {
    "there's": ("there", "is"),
    "here's": ("here", "is"),
    "where's": ("where", "is"),
    "it's": ("it", "is"),
    "that's": ("that", "is"),
    "what's": ("what", "is"),
    "who's": ("who", "is"),
    "he's": ("he", "is"),
    "she's": ("she", "is"),
    "i'm": ("i", "am"),
    "we're": ("we", "are"),
    "you're": ("you", "are"),
    "they're": ("they", "are"),
    "i've": ("i", "have"),
    "we've": ("we", "have"),
    "you've": ("you", "have"),
    "they've": ("they", "have"),
    "i'll": ("i", "will"),
    "we'll": ("we", "will"),
    "you'll": ("you", "will"),
    "they'll": ("they", "will"),
    "it'll": ("it", "will"),
    "that'll": ("that", "will"),
    "let's": ("let", "us"),
    "gonna": ("going", "to"),
    "wanna": ("want", "to"),
    "gotta": ("got", "to"),
}


def _canonical_tokens(text: str) -> list[str]:
    # Normalize only case, Unicode minus (U+2212 -> '-'), optional sentence-final
    # period, and non-negating contractions ('there's' == 'there is').
    # Preserves identifier underscores (`clean_all`), numeric signs (`-5`),
    # articles/letters (`A team`), and internal punctuation (`No, more` vs `No more`).
    cleaned = text.strip()
    if cleaned.endswith(".") and not cleaned.endswith(".."):
        cleaned = cleaned[:-1].rstrip()
    out: list[str] = []
    for raw_tok in _CANON_TOKEN_RE.findall(cleaned.lower()):
        tok = raw_tok.replace("\u2212", "-")
        if tok in _CONTRACTIONS:
            out.extend(_CONTRACTIONS[tok])
        else:
            out.append(tok)
    return out


def texts_substantively_agree(pasted: str, teacher: str) -> bool:
    """True only when pasted and teacher match after normalizing case, optional
    trailing period, Unicode minus, and non-negating contractions ('there's' == 'there is').

    Preserves identifier characters (`clean_all`), numeric signs (`-5` vs `5`),
    meaning-bearing punctuation (commas, question marks, etc.), and all words
    (including articles/fillers) so any substantive or ambiguous diff goes to
    human review instead of auto-verifying training data.
    """
    a = _canonical_tokens(pasted)
    b = _canonical_tokens(teacher)
    if not a or not b:
        return False
    return a == b


class TeacherConfigError(ValueError):
    """Secret-free user-facing configuration error for `abra-teacher`."""


@runtime_checkable
class TeacherBackend(Protocol):
    model: str

    def transcribe_audio(
        self,
        wav_path: Path,
        *,
        context_summary: str = "",
        vocab_terms: list[str] | None = None,
    ) -> str: ...


@dataclass(frozen=True)
class TriageVerdict:
    """Stage-1 audio-vs-transcript triage result from a DecisionGate."""
    quality: str              # exact | minor_style | substantive_error | no_speech
    needs_teacher_prob: float
    clean_prob: float
    probabilities: dict[str, float] = None  # type: ignore[assignment]

    def __post_init__(self) -> None:
        if self.probabilities is None:
            object.__setattr__(self, "probabilities", {})


@dataclass(frozen=True)
class JudgeVerdict:
    """Stage-2 audio-grounded A/B review judge result from a DecisionGate."""
    winner: str               # transcript_a | transcript_b | both_equal
    substantive_prob: float
    pasted_accurate_prob: float
    probabilities: dict[str, float]


@runtime_checkable
class DecisionGate(Protocol):
    model: str

    def triage(
        self,
        wav_path: Path,
        candidate_text: str,
        *,
        context_summary: str = "",
    ) -> TriageVerdict: ...

    def judge(
        self,
        wav_path: Path,
        pasted_text: str,
        teacher_text: str,
        *,
        context_summary: str = "",
    ) -> JudgeVerdict: ...


_TRIAGE_QUESTIONS: dict = {
    "match_quality": {
        "type": "choice",
        "instructions": (
            "Listen carefully to the audio and compare it with the candidate transcript. "
            "Classify how accurately the transcript matches what the speaker actually said."
        ),
        "criteria": {
            "exact": (
                "The transcript accurately captures every word and meaning spoken "
                "(ignoring harmless capitalization or punctuation cleanup)."
            ),
            "minor_style": (
                "Same meaning, only trivial filler removal ('um'/'uh'), contraction "
                "('there is' vs 'there's'), or minor article/grammar polish."
            ),
            "substantive_error": (
                "Wrong word, wrong technical term or proper noun, dropped/added content "
                "word, sign/number error, or changed meaning."
            ),
            "no_speech": (
                "The audio contains only silence, background noise, keyclicks, "
                "or unintelligible mumble rather than clear speech."
            ),
        },
    },
    "needs_teacher": {
        "type": "noul",
        "instructions": (
            "Does the candidate transcript contain a real transcription error (wrong word, "
            "wrong technical term/name, missing content word, or altered meaning) that "
            "should be re-transcribed?"
        ),
        "criteria": {
            "true_description": "A real word, proper noun, technical term, or meaning was misheard or dropped.",
            "false_description": "The transcript accurately matches what the speaker meant, or only differs in harmless punctuation/filler cleanup.",
        },
    },
    "clean_for_training": {
        "type": "noul",
        "instructions": (
            "Is the audio clean, intelligible speech (not cut off mid-word, not pure noise "
            "or silence) suitable as a voice training sample?"
        ),
    },
}

_JUDGE_QUESTIONS: dict = {
    "better_transcript": {
        "type": "choice",
        "instructions": (
            "Listen to the audio and decide whether Transcript A or Transcript B "
            "more accurately reflects what the speaker actually said."
        ),
        "criteria": {
            "transcript_a": "Transcript A is clearly more accurate to the spoken audio (better word/name/meaning match).",
            "transcript_b": "Transcript B is clearly more accurate to the spoken audio (better word/name/meaning match).",
            "both_equal": "Both transcripts capture the same spoken words and meaning (only cosmetic punctuation/contraction/article differences).",
        },
    },
    "substantive_diff": {
        "type": "noul",
        "instructions": (
            "Is there a substantive meaning, proper-noun, identifier, number, or "
            "technical-term difference between Transcript A and Transcript B (not just "
            "punctuation, contractions, or filler cleanup)?"
        ),
    },
    "pasted_is_accurate": {
        "type": "noul",
        "instructions": (
            "Does Transcript A accurately and completely match every word and meaning "
            "the speaker said in the audio (without missing spoken words or errors)?"
        ),
    },
}

_VALID_TRIAGE_QUALITIES = frozenset({"exact", "minor_style", "substantive_error", "no_speech"})
_VALID_JUDGE_WINNERS = frozenset({"transcript_a", "transcript_b", "both_equal"})


def _parse_prob(raw: object, *, field: str) -> float:
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        raise ValueError(f"missing or non-numeric probability for {field}")
    val = float(raw)
    if not math.isfinite(val) or val < 0.0 or val > 1.0:
        raise ValueError(f"out-of-range probability for {field}")
    return val

_DECISION_HOST = "generativelanguage.googleapis.com"
_DECISION_PATH = "/v1beta/decisions"


class GeminiDecisionGate:
    """Single-pass multimodal triage & review judge via Gemini Decisions API (pure stdlib)."""

    def __init__(
        self,
        api_key: str,
        model: str = DEFAULT_TEACHER_GATE_MODEL,
        timeout_s: int = 30,
    ):
        clean_model = model.strip()
        if not _MODEL_ID_RE.fullmatch(clean_model):
            raise TeacherConfigError("invalid Gemini decision gate model id")
        if not is_valid_api_key(api_key):
            raise TeacherConfigError("invalid Gemini decision gate API key format")
        self._api_key = api_key
        self.model = clean_model
        self._timeout_s = max(5, int(timeout_s))
        self._ssl_ctx = ssl.create_default_context()
        self._lock = threading.Lock()
        self._conn: http.client.HTTPSConnection | None = None

    def close(self) -> None:
        with self._lock:
            if self._conn is not None:
                try:
                    self._conn.close()
                except OSError:
                    pass
                self._conn = None

    def _post_decision(self, inputs: list[dict], questions: dict) -> dict:
        body = json.dumps({
            "model": self.model,
            "input": inputs,
            "questions": questions,
        }).encode("utf-8")
        headers = {
            "Content-Type": "application/json",
            "User-Agent": USER_AGENT,
            "x-goog-api-key": self._api_key,
            "Connection": "keep-alive",
        }
        with self._lock:
            for attempt in range(2):
                if self._conn is None:
                    self._conn = http.client.HTTPSConnection(
                        _DECISION_HOST, timeout=self._timeout_s, context=self._ssl_ctx
                    )
                try:
                    self._conn.request("POST", _DECISION_PATH, body=body, headers=headers)
                    resp = self._conn.getresponse()
                    raw = resp.read().decode("utf-8", errors="replace")
                    if not (200 <= resp.status < 300):
                        raise RuntimeError(f"HTTP {resp.status}")
                    parsed = json.loads(raw)
                    if not isinstance(parsed, dict):
                        raise ValueError("malformed decision response: expected JSON object")
                    return parsed
                except (http.client.HTTPException, OSError):
                    try:
                        self._conn.close()
                    except OSError:
                        pass
                    self._conn = None
                    if attempt == 1:
                        raise
        raise RuntimeError("unreachable")

    @staticmethod
    def _audio_input(wav_path: Path) -> dict:
        b64 = base64.b64encode(wav_path.read_bytes()).decode("ascii")
        return {"type": "audio", "mime_type": "audio/wav", "data": b64}

    def triage(
        self,
        wav_path: Path,
        candidate_text: str,
        *,
        context_summary: str = "",
    ) -> TriageVerdict:
        lines = []
        if context_summary:
            lines.append(f"Session context: {context_summary}")
        lines.append(f"Candidate transcript: {candidate_text.strip() or '<empty>'}")
        res = self._post_decision(
            [self._audio_input(wav_path), {"type": "text", "text": "\n".join(lines)}],
            _TRIAGE_QUESTIONS,
        )
        ans = res.get("answers")
        if not isinstance(ans, dict):
            raise ValueError("malformed triage response: missing answers")
        mq = ans.get("match_quality")
        nt = ans.get("needs_teacher")
        cl = ans.get("clean_for_training")
        if not (isinstance(mq, dict) and isinstance(nt, dict) and isinstance(cl, dict)):
            raise ValueError("malformed triage response: missing required question answers")
        quality = str(mq.get("choice") or "")
        if quality not in _VALID_TRIAGE_QUALITIES:
            raise ValueError(f"malformed triage response: invalid quality {quality!r}")
        raw_mq_probs = mq.get("probabilities")
        if not isinstance(raw_mq_probs, dict) or not _VALID_TRIAGE_QUALITIES.issubset(raw_mq_probs.keys()):
            raise ValueError("malformed triage response: incomplete match_quality probabilities")
        mq_probs = {
            k: _parse_prob(raw_mq_probs[k], field=f"match_quality.{k}")
            for k in _VALID_TRIAGE_QUALITIES
        }
        return TriageVerdict(
            quality=quality,
            needs_teacher_prob=_parse_prob(nt.get("noul"), field="needs_teacher"),
            clean_prob=_parse_prob(cl.get("noul"), field="clean_for_training"),
            probabilities=mq_probs,
        )

    def judge(
        self,
        wav_path: Path,
        pasted_text: str,
        teacher_text: str,
        *,
        context_summary: str = "",
    ) -> JudgeVerdict:
        lines = []
        if context_summary:
            lines.append(f"Session context: {context_summary}")
        lines.append(f"Transcript A: {pasted_text.strip() or '<empty>'}")
        lines.append(f"Transcript B: {teacher_text.strip() or '<empty>'}")
        res = self._post_decision(
            [self._audio_input(wav_path), {"type": "text", "text": "\n".join(lines)}],
            _JUDGE_QUESTIONS,
        )
        ans = res.get("answers")
        if not isinstance(ans, dict):
            raise ValueError("malformed judge response: missing answers")
        bt = ans.get("better_transcript")
        sub = ans.get("substantive_diff")
        acc = ans.get("pasted_is_accurate")
        if not (isinstance(bt, dict) and isinstance(sub, dict) and isinstance(acc, dict)):
            raise ValueError("malformed judge response: missing required question answers")
        winner = str(bt.get("choice") or "")
        if winner not in _VALID_JUDGE_WINNERS:
            raise ValueError(f"malformed judge response: invalid winner {winner!r}")
        raw_probs = bt.get("probabilities")
        if not isinstance(raw_probs, dict) or not _VALID_JUDGE_WINNERS.issubset(raw_probs.keys()):
            raise ValueError("malformed judge response: incomplete better_transcript probabilities")
        probs = {
            k: _parse_prob(raw_probs[k], field=f"better_transcript.{k}")
            for k in _VALID_JUDGE_WINNERS
        }
        return JudgeVerdict(
            winner=winner,
            substantive_prob=_parse_prob(sub.get("noul"), field="substantive_diff"),
            pasted_accurate_prob=_parse_prob(acc.get("noul"), field="pasted_is_accurate"),
            probabilities=probs,
        )


class GeminiAudioTeacher:
    """Direct multimodal audio teacher via Gemini REST API (pure stdlib)."""

    def __init__(self, api_key: str, model: str = DEFAULT_TEACHER_MODEL, timeout_s: int = 60):
        clean_model = model.strip()
        if not _MODEL_ID_RE.fullmatch(clean_model):
            raise TeacherConfigError("invalid Gemini teacher model id")
        if not is_valid_api_key(api_key):
            raise TeacherConfigError("invalid Gemini teacher API key format")
        self._api_key = api_key
        self.model = clean_model
        self._timeout_s = timeout_s

    def transcribe_audio(
        self,
        wav_path: Path,
        *,
        context_summary: str = "",
        vocab_terms: list[str] | None = None,
    ) -> str:
        b64 = base64.b64encode(wav_path.read_bytes()).decode("ascii")
        lines = [
            "Listen carefully to this English dictation audio.",
            "Transcribe what the speaker actually said accurately into clean text.",
            "Remove verbal fillers (um, uh, like, you know) and stutters/false starts, "
            "keeping exact meaning and wording.",
        ]
        if vocab_terms:
            uniq = list(dict.fromkeys(t.strip() for t in vocab_terms if t.strip()))[:40]
            if uniq:
                lines.append("Known domain vocabulary: " + ", ".join(uniq))
        if context_summary:
            lines.append(f"Session context: {context_summary}")
        lines.append("Output ONLY the clean transcript text, nothing else.")

        payload = {
            "contents": [{
                "parts": [
                    {"text": "\n".join(lines)},
                    {"inline_data": {"mime_type": "audio/wav", "data": b64}},
                ]
            }],
            "generationConfig": {"temperature": 0.0},
        }
        url = (
            f"https://generativelanguage.googleapis.com/v1beta/models/"
            f"{self.model}:generateContent"
        )
        req = urllib.request.Request(
            url,
            data=json.dumps(payload).encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "User-Agent": USER_AGENT,
                "x-goog-api-key": self._api_key,
            },
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=self._timeout_s) as resp:
            res = json.loads(resp.read().decode("utf-8"))
        parts = res.get("candidates", [{}])[0].get("content", {}).get("parts", [])
        return "".join(p.get("text", "") for p in parts if not p.get("thought")).strip()


def _summarize_context_json(context_json: str | None) -> str:
    if not context_json:
        return ""
    try:
        d = json.loads(context_json)
    except json.JSONDecodeError:
        return ""
    bits = []
    if d.get("project"):
        bits.append(f"project={Path(d['project']).name}")
    if d.get("title"):
        bits.append(f"title={d['title']!r}")
    if d.get("recent_files"):
        bits.append("files=" + ", ".join(d["recent_files"][:8]))
    return " | ".join(bits)


@dataclass(frozen=True)
class TeacherRunItem:
    clip_id: int
    status: str                  # teacher_agreed | flagged | noise | low_quality | skipped
    pasted_text: str
    teacher_text: str
    diff_pairs: list[list[str]]
    gated: bool = False
    clean_prob: float | None = None
    substantive_prob: float | None = None

    def to_dict(self) -> dict:
        d = asdict(self)
        if d["clean_prob"] is None:
            d.pop("clean_prob")
        if d["substantive_prob"] is None:
            d.pop("substantive_prob")
        return d


_TRANSIENT_HTTP_CODES = frozenset({408, 429, 500, 502, 503, 504})


def _is_transient_teacher_error(exc: Exception) -> bool:
    """True only for recoverable transport/timeout/rate-limit/5xx errors."""
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code in _TRANSIENT_HTTP_CODES
    if isinstance(exc, urllib.error.URLError):
        reason = exc.reason
        if isinstance(reason, ssl.SSLError):
            return isinstance(reason, TimeoutError)
        return isinstance(reason, (TimeoutError, ConnectionError, socket.gaierror, OSError))
    if isinstance(exc, ssl.SSLError):
        return isinstance(exc, TimeoutError)
    return isinstance(exc, (TimeoutError, ConnectionError, http.client.HTTPException))


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def run_teacher_batch(
    store: Store,
    teacher: TeacherBackend,
    *,
    gate: DecisionGate | None = None,
    limit: int = 10,
    include_pending: bool = True,
    vocab_terms: list[str] | None = None,
    dry_run: bool = False,
) -> list[TeacherRunItem]:
    """Run the shadow teacher (with optional Stage-1/Stage-2 DecisionGate) over up to `limit` clips."""
    rows: list[ClipRow] = store.list_for_teacher(limit=limit, include_pending=include_pending)
    results: list[TeacherRunItem] = []

    for row in rows:
        wav_path = store.save_dir / row.file
        if not wav_path.exists():
            results.append(TeacherRunItem(row.id, "skipped", row.final_text, "", []))
            continue
        if dry_run:
            results.append(TeacherRunItem(row.id, "skipped", row.final_text, "", []))
            continue

        ctx_summary = _summarize_context_json(row.context_json)
        raw_clean_prob: float | None = None
        clean_prob: float | None = None

        # Stage 1: fast single-pass decision gate (noise filter + clean-match short-circuit)
        if gate is not None:
            verdict: TriageVerdict | None = None
            try:
                verdict = gate.triage(wav_path, row.final_text, context_summary=ctx_summary)
            except Exception as e:
                _log(f"teacher gate: clip #{row.id} fallback to full teacher ({safe_error_summary(e)})")

            if verdict is not None:
                raw_clean_prob = verdict.clean_prob
                clean_prob = round(raw_clean_prob, 3)
                no_speech_prob = verdict.probabilities.get("no_speech", 0.0)
                # Reserve `noise` strictly for strong, unambiguous non-speech; uncertain
                # or contradictory verdicts still proceed to Stage 2 / Review.
                if (
                    verdict.quality == "no_speech"
                    and no_speech_prob >= 0.70
                    and raw_clean_prob < 0.35
                ):
                    updated = store.mark_noise(
                        row.id, teacher_model=gate.model, clean_prob=clean_prob
                    )
                    results.append(
                        TeacherRunItem(
                            clip_id=row.id,
                            status="noise" if updated else "skipped",
                            pasted_text=row.final_text,
                            teacher_text="",
                            diff_pairs=[],
                            gated=True,
                            clean_prob=clean_prob,
                        )
                    )
                    continue
                # Require affirmative unrounded audio cleanliness (>= 0.70) before auto-verifying into LoRA data.
                if (
                    row.final_text.strip()
                    and verdict.quality in ("exact", "minor_style")
                    and verdict.needs_teacher_prob < 0.50
                    and raw_clean_prob >= 0.70
                ):
                    updated = store.mark_teacher_result(
                        row.id,
                        teacher_text=row.final_text,
                        teacher_model=gate.model,
                        agreed=True,
                        confidence=round(1.0 - verdict.needs_teacher_prob, 3),
                    )
                    results.append(
                        TeacherRunItem(
                            clip_id=row.id,
                            status="teacher_agreed" if updated else "skipped",
                            pasted_text=row.final_text,
                            teacher_text=row.final_text,
                            diff_pairs=[],
                            gated=True,
                            clean_prob=clean_prob,
                        )
                    )
                    continue

        # Stage 2: generative audio teacher transcription
        try:
            teacher_text = teacher.transcribe_audio(
                wav_path, context_summary=ctx_summary, vocab_terms=vocab_terms
            )
        except Exception as e:
            if _is_transient_teacher_error(e):
                _log(f"teacher: clip #{row.id} skipped ({safe_error_summary(e)})")
                results.append(
                    TeacherRunItem(row.id, "skipped", row.final_text, "", [], clean_prob=clean_prob)
                )
                continue
            raise RuntimeError(
                f"teacher failed on clip #{row.id} ({safe_error_summary(e)})"
            ) from None
        if not teacher_text:
            results.append(
                TeacherRunItem(row.id, "skipped", row.final_text, "", [], clean_prob=clean_prob)
            )
            continue

        agreed = texts_substantively_agree(row.final_text, teacher_text)
        substantive_prob: float | None = None

        # Audio-grounded A/B review judge suppresses cosmetic diffs & clear teacher hallucinations
        # ONLY when it also confirms Transcript A is accurate & complete (never promoting an
        # incomplete pasted transcript into LoRA training just because it beat a worse teacher),
        # and always preserves the actual Stage-2 `teacher_text`.
        if not agreed and gate is not None and row.final_text.strip():
            try:
                j = gate.judge(
                    wav_path, row.final_text, teacher_text, context_summary=ctx_summary
                )
                substantive_prob = round(j.substantive_prob, 3)
                p_pasted = j.probabilities.get("transcript_a", 0.0)
                if j.pasted_accurate_prob >= 0.85 and (
                    (j.winner == "both_equal" and j.substantive_prob < 0.25)
                    or (j.winner == "transcript_a" and p_pasted >= 0.85)
                ):
                    agreed = True
            except Exception as e:
                _log(f"teacher judge: clip #{row.id} fallback to flag ({safe_error_summary(e)})")

        # When the decision gate is active and Stage-1 triage failed transiently,
        # keep agreed clips unfinalized (skipped) so they stay out of LoRA and
        # retry automatically once the gate recovers (real diffs still flag immediately).
        if agreed and gate is not None and raw_clean_prob is None:
            results.append(
                TeacherRunItem(
                    row.id, "skipped", row.final_text, teacher_text, [],
                    substantive_prob=substantive_prob,
                )
            )
            continue

        # When the decision gate is active, require an unrounded clean_prob >= 0.70
        # before automatically promoting an agreed clip into LoRA training.
        is_low_quality = gate is not None and raw_clean_prob is not None and raw_clean_prob < 0.70
        updated = store.mark_teacher_result(
            row.id,
            teacher_text=teacher_text,
            teacher_model=teacher.model,
            agreed=agreed,
            confidence=substantive_prob,
            low_quality=is_low_quality,
        )
        if not updated:
            results.append(
                TeacherRunItem(
                    row.id, "skipped", row.final_text, teacher_text, [],
                    clean_prob=clean_prob, substantive_prob=substantive_prob,
                )
            )
            continue
        pairs = (
            []
            if agreed
            else [[h, c] for h, c in extract_diff_pairs(row.final_text, teacher_text)]
        )
        final_status = (
            ("low_quality" if is_low_quality else "teacher_agreed")
            if agreed
            else "flagged"
        )
        results.append(
            TeacherRunItem(
                clip_id=row.id,
                status=final_status,
                pasted_text=row.final_text,
                teacher_text=teacher_text,
                diff_pairs=pairs,
                clean_prob=clean_prob,
                substantive_prob=substantive_prob,
            )
        )
    return results


def create_decision_gate(config: LearningConfig) -> DecisionGate | None:
    """Create Stage-1/Stage-2 GeminiDecisionGate when enabled and using Gemini."""
    if not config.teacher_gate_enabled or config.teacher_provider != "gemini":
        return None
    gate_model = (config.teacher_gate_model or "").strip()
    if not gate_model or gate_model.lower() == "none":
        return None
    api_key = resolve_api_key("gemini", config.teacher_api_key)
    if not api_key:
        return None
    try:
        return GeminiDecisionGate(
            api_key, model=gate_model, timeout_s=min(30, max(5, config.teacher_timeout_s))
        )
    except TeacherConfigError as e:
        _log(f"teacher gate: disabled ({e})")
        return None


def create_teacher(config: LearningConfig) -> TeacherBackend:
    api_key = resolve_api_key(config.teacher_provider, config.teacher_api_key)
    if not api_key:
        raise TeacherConfigError(
            "no API key found for teacher "
            "(set GEMINI_API_KEY / ABRA_GEMINI_API_KEY or learning.teacher_api_key in ~/.abra/config.toml)"
        )
    if config.teacher_provider == "gemini":
        return GeminiAudioTeacher(
            api_key, model=config.teacher_model, timeout_s=config.teacher_timeout_s
        )
    raise TeacherConfigError("unsupported teacher provider (expected 'gemini')")


def _resolve_clips_dir(explicit: Path | None) -> Path:
    return resolve_clips_dir(explicit, DEFAULT_CLIPS_DIR)


def main() -> None:
    parser = argparse.ArgumentParser(description="Run Abra's async Shadow Teacher over unreviewed clips.")
    parser.add_argument("--config", type=Path, default=None)
    parser.add_argument("--clips-dir", type=Path, default=None)
    parser.add_argument("--model", default=None, help="override teacher model (default: gemini-4-neon)")
    parser.add_argument("--gate-model", default=None,
                        help="override Stage-1 decision gate model (default: gemini-decision-2)")
    parser.add_argument("--no-gate", action="store_true",
                        help="disable Stage-1 decision gate and run full teacher on every clip")
    parser.add_argument("--limit", type=int, default=10)
    parser.add_argument("--unedited-only", action="store_true",
                        help="only process clips marked unedited_send")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--json", action="store_true", dest="as_json")
    args = parser.parse_args()

    cfg = load_config(args.config)
    lcfg = cfg.learning
    if args.model:
        lcfg = replace(lcfg, teacher_model=args.model)
    if args.gate_model:
        lcfg = replace(lcfg, teacher_gate_model=args.gate_model)
    if args.no_gate:
        lcfg = replace(lcfg, teacher_gate_enabled=False)

    clips_dir = _resolve_clips_dir(args.clips_dir)
    store = Store(clips_dir)
    vocab = [r.replacement for r in Dictionary(SEED_VOCAB).rules() if r.replacement]

    if args.dry_run:
        rows = store.list_for_teacher(limit=args.limit, include_pending=not args.unedited_only)
        gate_label = lcfg.teacher_gate_model if lcfg.teacher_gate_enabled and lcfg.teacher_provider == "gemini" else "off"
        payload = {
            "clips_dir": str(clips_dir),
            "teacher_model": lcfg.teacher_model,
            "gate_model": gate_label,
            "candidate_count": len(rows),
            "candidate_ids": [r.id for r in rows],
        }
        if args.as_json:
            print(json.dumps(payload))
        else:
            print(
                f"dry-run: {len(rows)} clips ready for teacher ({lcfg.teacher_model}, "
                f"gate={gate_label}) in {clips_dir}"
            )
        return

    try:
        teacher = create_teacher(lcfg)
        gate = create_decision_gate(lcfg)
        try:
            items = run_teacher_batch(
                store,
                teacher,
                gate=gate,
                limit=args.limit,
                include_pending=not args.unedited_only,
                vocab_terms=vocab,
            )
        finally:
            close_fn = getattr(gate, "close", None)
            if callable(close_fn):
                close_fn()
    except TeacherConfigError as e:
        _log(f"abra-teacher: {e}")
        sys.exit(1)
    except Exception as e:
        _log(f"abra-teacher: {safe_error_summary(e)}")
        sys.exit(1)

    agreed = sum(1 for i in items if i.status == "teacher_agreed")
    flagged = sum(1 for i in items if i.status == "flagged")
    noise = sum(1 for i in items if i.status == "noise")
    low_quality = sum(1 for i in items if i.status == "low_quality")
    skipped = sum(1 for i in items if i.status == "skipped")
    gated_saved = sum(1 for i in items if i.gated and i.status in ("teacher_agreed", "noise"))

    if args.as_json:
        print(json.dumps({
            "clips_dir": str(clips_dir),
            "teacher_model": teacher.model,
            "gate_model": gate.model if gate is not None else "",
            "processed": len(items),
            "agreed": agreed,
            "flagged": flagged,
            "noise": noise,
            "low_quality": low_quality,
            "skipped": skipped,
            "gated_saved": gated_saved,
            "items": [i.to_dict() for i in items],
        }, allow_nan=False))
        return

    gate_info = f" + gate={gate.model}, saved={gated_saved}" if gate is not None else ""
    print(
        f"teacher ({teacher.model}{gate_info}): "
        f"processed={len(items)} agreed={agreed} flagged={flagged} "
        f"noise={noise} low_quality={low_quality} skipped={skipped}"
    )
    for it in items:
        if it.status == "flagged":
            diffs = ", ".join(f"{h} -> {c}" for h, c in it.diff_pairs) or "wording changed"
            conf = f" (p={it.substantive_prob:.2f})" if it.substantive_prob is not None else ""
            print(f"  [flagged #{it.clip_id}{conf}] {diffs}")
    if flagged:
        print("run `abra-review` to approve/edit flagged clips into personal memory.")


if __name__ == "__main__":
    main()
