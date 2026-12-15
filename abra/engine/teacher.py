"""Signal B: Async Shadow Teacher (`abra-teacher`).

Runs completely off the live dictation path (0 ms latency impact, zero resident
laptop RAM). Reads saved `.wav` clips that were NOT manually edited (`unedited_send`
or `pending`), transcribes them from the raw audio + saved session context using
a stronger audio-capable teacher model (default: `gemini-4-neon`), and compares
against what Abra pasted:

- Substantive agreement  -> `status = 'teacher_agreed'` (safe training data)
- Substantive word diff  -> `status = 'flagged'` (surfaces in `abra-review`)
"""

from __future__ import annotations

import argparse
import base64
import difflib
import json
import re
import sys
import urllib.request
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Protocol, runtime_checkable

from .config import DEFAULT_TEACHER_MODEL, LearningConfig, is_valid_api_key, load_config, resolve_api_key
from .core import DEFAULT_CLIPS_DIR, SEED_VOCAB
from .dictionary import Dictionary
from .memory import extract_diff_pairs, normalize_words
from .store import ClipRow, Store, resolve_clips_dir

USER_AGENT = "abra-teacher/0.3 (macOS)"

_FILLER_STRIP_RE = re.compile(r"(?<!\w)(?:um+|uh+)(?!\w)\s*,?", flags=re.IGNORECASE)
# Tokenizes signed numbers (including Unicode minus U+2212), Unicode words with
# internal apostrophes, and meaning-bearing punctuation/symbols as explicit tokens.
_CANON_TOKEN_RE = re.compile(
    r"[-−+]?\d+(?:[.,]\d+)?%?|[^\W\d_]+(?:'[^\W\d_]+)*|[^\w\s]",
    flags=re.UNICODE,
)
_MODEL_ID_RE = re.compile(r"^[A-Za-z0-9._:/-]+$")
_TRIVIAL_INS_DEL = frozenset({"the", "a", "an"})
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
    # Strip pure vocal fillers ("um,", "uh") and an optional sentence-final period,
    # while keeping numeric signs (-5 / −5) and meaning-bearing punctuation (commas,
    # question marks, semicolons, etc.) so ambiguous changes go to human review.
    cleaned = _FILLER_STRIP_RE.sub(" ", text).strip()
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
    """True when pasted and teacher match after normalizing pure vocal fillers,
    optional trailing period, non-negating contractions ('there's' == 'there is'),
    and at most 2 trivial unstressed article insertions or deletions ('the'/'a'/'an').

    Preserves numeric signs (-5 vs 5) and meaning-bearing punctuation (commas,
    question marks, etc.), requires non-empty tokens, and sends any substitution,
    negation, sign flip, or punctuation change to human review.
    """
    a = _canonical_tokens(pasted)
    b = _canonical_tokens(teacher)
    if not a or not b:
        return False
    if a == b:
        return True
    sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
    trivial_count = 0
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag == "equal":
            continue
        if tag == "replace":
            return False
        diff_tokens = a[i1:i2] if tag == "delete" else b[j1:j2]
        if any(t not in _TRIVIAL_INS_DEL for t in diff_tokens):
            return False
        trivial_count += len(diff_tokens)
        if trivial_count > 2:
            return False
    return True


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


class GeminiAudioTeacher:
    """Direct multimodal audio teacher via Gemini REST API (pure stdlib)."""

    def __init__(self, api_key: str, model: str = DEFAULT_TEACHER_MODEL, timeout_s: int = 60):
        clean_model = model.strip()
        if not _MODEL_ID_RE.fullmatch(clean_model):
            raise ValueError(f"invalid Gemini teacher model id: {model!r}")
        if not is_valid_api_key(api_key):
            raise ValueError("invalid Gemini teacher API key format")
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
    status: str                  # teacher_agreed | flagged | skipped
    pasted_text: str
    teacher_text: str
    diff_pairs: list[list[str]]

    def to_dict(self) -> dict:
        return asdict(self)


def run_teacher_batch(
    store: Store,
    teacher: TeacherBackend,
    *,
    limit: int = 10,
    include_pending: bool = True,
    vocab_terms: list[str] | None = None,
    dry_run: bool = False,
) -> list[TeacherRunItem]:
    """Run the shadow teacher over up to `limit` unreviewed clips."""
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
        teacher_text = teacher.transcribe_audio(
            wav_path, context_summary=ctx_summary, vocab_terms=vocab_terms
        )
        if not teacher_text:
            results.append(TeacherRunItem(row.id, "skipped", row.final_text, "", []))
            continue

        agreed = texts_substantively_agree(row.final_text, teacher_text)
        updated = store.mark_teacher_result(
            row.id,
            teacher_text=teacher_text,
            teacher_model=teacher.model,
            agreed=agreed,
        )
        if not updated:
            results.append(TeacherRunItem(row.id, "skipped", row.final_text, teacher_text, []))
            continue
        pairs = [[h, c] for h, c in extract_diff_pairs(row.final_text, teacher_text)]
        results.append(
            TeacherRunItem(
                clip_id=row.id,
                status="teacher_agreed" if agreed else "flagged",
                pasted_text=row.final_text,
                teacher_text=teacher_text,
                diff_pairs=pairs,
            )
        )
    return results


def create_teacher(config: LearningConfig) -> TeacherBackend:
    api_key = resolve_api_key(config.teacher_provider, config.teacher_api_key)
    if not api_key:
        raise ValueError(
            f"no API key found for teacher provider={config.teacher_provider!r} "
            "(set GEMINI_API_KEY / ABRA_GEMINI_API_KEY or learning.teacher_api_key in ~/.abra/config.toml)"
        )
    if config.teacher_provider == "gemini":
        return GeminiAudioTeacher(
            api_key, model=config.teacher_model, timeout_s=config.teacher_timeout_s
        )
    raise ValueError(f"unsupported teacher provider: {config.teacher_provider!r}")


def _resolve_clips_dir(explicit: Path | None) -> Path:
    return resolve_clips_dir(explicit, DEFAULT_CLIPS_DIR)


def main() -> None:
    parser = argparse.ArgumentParser(description="Run Abra's async Shadow Teacher over unreviewed clips.")
    parser.add_argument("--config", type=Path, default=None)
    parser.add_argument("--clips-dir", type=Path, default=None)
    parser.add_argument("--model", default=None, help="override teacher model (default: gemini-4-neon)")
    parser.add_argument("--limit", type=int, default=10)
    parser.add_argument("--unedited-only", action="store_true",
                        help="only process clips marked unedited_send")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--json", action="store_true", dest="as_json")
    args = parser.parse_args()

    cfg = load_config(args.config)
    lcfg = cfg.learning
    if args.model:
        lcfg = LearningConfig(
            edit_watcher=lcfg.edit_watcher,
            edit_watch_timeout_s=lcfg.edit_watch_timeout_s,
            teacher_provider=lcfg.teacher_provider,
            teacher_model=args.model,
            teacher_api_key=lcfg.teacher_api_key,
            teacher_timeout_s=lcfg.teacher_timeout_s,
        )

    clips_dir = _resolve_clips_dir(args.clips_dir)
    store = Store(clips_dir)
    vocab = [r.replacement for r in Dictionary(SEED_VOCAB).rules() if r.replacement]

    if args.dry_run:
        rows = store.list_for_teacher(limit=args.limit, include_pending=not args.unedited_only)
        payload = {
            "clips_dir": str(clips_dir),
            "teacher_model": lcfg.teacher_model,
            "candidate_count": len(rows),
            "candidate_ids": [r.id for r in rows],
        }
        if args.as_json:
            print(json.dumps(payload))
        else:
            print(f"dry-run: {len(rows)} clips ready for teacher ({lcfg.teacher_model}) in {clips_dir}")
        return

    teacher = create_teacher(lcfg)
    items = run_teacher_batch(
        store,
        teacher,
        limit=args.limit,
        include_pending=not args.unedited_only,
        vocab_terms=vocab,
    )
    agreed = sum(1 for i in items if i.status == "teacher_agreed")
    flagged = sum(1 for i in items if i.status == "flagged")
    skipped = sum(1 for i in items if i.status == "skipped")

    if args.as_json:
        print(json.dumps({
            "clips_dir": str(clips_dir),
            "teacher_model": teacher.model,
            "processed": len(items),
            "agreed": agreed,
            "flagged": flagged,
            "skipped": skipped,
            "items": [i.to_dict() for i in items],
        }))
        return

    print(f"teacher ({teacher.model}): processed={len(items)} agreed={agreed} flagged={flagged} skipped={skipped}")
    for it in items:
        if it.status == "flagged":
            diffs = ", ".join(f"{h} -> {c}" for h, c in it.diff_pairs) or "wording changed"
            print(f"  [flagged #{it.clip_id}] {diffs}")
    if flagged:
        print("run `abra-review` to approve/edit flagged clips into personal memory.")


if __name__ == "__main__":
    main()
