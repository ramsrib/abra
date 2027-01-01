"""Optional LLM-assisted drift audit for personal correction memory (`~/.abra/memory.db`).

Runs completely off the live dictation path (0 ms latency impact):
- Strictly opt-in: never runs in `minimal` mode and requires a configured Gemini API key.
- Inspects only non-`manual` rows (`user_edit`, `teacher_approved`). Explicitly curated
  `manual` rows are never sent for deletion and are guarded atomically in SQLite even
  under concurrent promotions.
- Fail-safe parsing: unknown/hallucinated IDs are ignored, omitted IDs default to `keep`,
  and conflicting duplicate verdicts default to `keep`.
"""

from __future__ import annotations

import json
import os
import re
import time
import urllib.request
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Protocol, runtime_checkable

from .config import (
    ABRA_HOME,
    DEFAULT_MEMORY_AUDIT_MODEL,
    MODEL_ID_RE,
    LearningConfig,
    is_valid_api_key,
    resolve_api_key,
)
from .memory import Correction, CorrectionMemory

USER_AGENT = "abra-memory-audit/0.5 (macOS)"
DEFAULT_MEMORY_AUDIT_LOG_PATH = ABRA_HOME / "memory_audit.jsonl"

_FENCE_RE = re.compile(r"^```(?:json)?\s*|\s*```$", re.IGNORECASE)
_CTRL_RE = re.compile(r"[\x00-\x1f\x7f]+")
_DEFAULT_BATCH_SIZE = 50
_MAX_REASON_LEN = 160

_AUDIT_SYSTEM_PROMPT = (
    "You audit learned speech-to-text correction pairs (`heard` -> `corrected`) for a "
    "macOS dictation app. Each pair will be shown to a fast post-processing LLM as a "
    "hint to fix future speech-recognition mistakes.\n\n"
    "Classify every input item by `id` as either `keep` or `drop`:\n"
    "- `keep`: Plausible speech-recognition mishear, phonetic confusion, acronym/casing "
    "fix, proper noun, product/tool name, code identifier, or recurring domain term.\n"
    "- `drop`: Prose rewrite or synonym swap (not an acoustic mishear), typo in the "
    "corrected target, opposite meaning or polarity flip, overly broad common-word "
    "replacement that would corrupt normal sentences, or nonsensical drift.\n\n"
    "When uncertain, choose `keep`.\n"
    'Respond with JSON ONLY matching: {"decisions": [{"id": <int>, "verdict": "keep"|"drop", "reason": "<short phrase>"}]}'
)


class MemoryAuditConfigError(ValueError):
    """Secret-free configuration error for the LLM memory audit."""


@dataclass(frozen=True)
class MemoryAuditItem:
    correction_id: int
    heard: str
    corrected: str
    source: str
    verdict: str       # keep | drop
    reason: str
    removed: bool

    def to_dict(self) -> dict:
        return asdict(self)


@dataclass(frozen=True)
class MemoryAuditReport:
    model: str
    dry_run: bool
    checked: int
    kept: int
    dropped: int
    skipped_manual: int
    ignored_ids: int
    items: list[MemoryAuditItem]
    audit_log_path: str = ""

    def to_dict(self) -> dict:
        out = {
            "model": self.model,
            "dry_run": self.dry_run,
            "checked": self.checked,
            "kept": self.kept,
            "dropped": self.dropped,
            "skipped_manual": self.skipped_manual,
            "ignored_ids": self.ignored_ids,
            "items": [it.to_dict() for it in self.items],
        }
        if self.audit_log_path:
            out["audit_log_path"] = self.audit_log_path
        return out


@runtime_checkable
class MemoryAuditor(Protocol):
    model: str

    def audit(self, entries: list[Correction]) -> tuple[dict[int, tuple[str, str]], int]:
        """Return `(decisions_by_id, ignored_unknown_count)` for the provided entries."""
        ...


def _sanitize_reason(raw: object) -> str:
    txt = _CTRL_RE.sub(" ", str(raw or "")).strip()
    if len(txt) > _MAX_REASON_LEN:
        txt = txt[: _MAX_REASON_LEN - 1].rstrip() + "…"
    return txt


def parse_audit_decisions(
    raw_text: str,
    valid_ids: set[int],
) -> tuple[dict[int, tuple[str, str]], int]:
    """Parse LLM JSON audit output with fail-safe validation.

    - Accepts `{"decisions": [...]}` or a bare JSON array `[...]`.
    - Ignores unknown/hallucinated IDs and counts them in `ignored_ids`.
    - Conflicting duplicate IDs resolve conservatively to `keep`.
    - Non-boolean integer IDs and valid verdicts (`keep` | `drop`) are required.
    """
    cleaned = _FENCE_RE.sub("", (raw_text or "").strip()).strip()
    parsed = json.loads(cleaned)
    if isinstance(parsed, dict):
        raw_list = parsed.get("decisions")
    elif isinstance(parsed, list):
        raw_list = parsed
    else:
        raise ValueError("malformed memory audit response: expected JSON object or array")
    if not isinstance(raw_list, list):
        raise ValueError("malformed memory audit response: missing decisions list")

    decisions: dict[int, tuple[str, str]] = {}
    ignored = 0
    for entry in raw_list:
        if not isinstance(entry, dict):
            ignored += 1
            continue
        raw_id = entry.get("id")
        if isinstance(raw_id, bool) or not isinstance(raw_id, int):
            ignored += 1
            continue
        if raw_id not in valid_ids:
            ignored += 1
            continue
        verdict = str(entry.get("verdict") or "").strip().lower()
        if verdict not in ("keep", "drop"):
            # Unrecognized verdict defaults conservatively to keep.
            verdict = "keep"
        reason = _sanitize_reason(entry.get("reason"))
        if raw_id in decisions:
            prev_verdict, prev_reason = decisions[raw_id]
            # Fail-safe on duplicates: any `keep` wins over `drop`.
            if prev_verdict == "keep" or verdict == "keep":
                decisions[raw_id] = ("keep", prev_reason if prev_verdict == "keep" else reason)
        else:
            decisions[raw_id] = (verdict, reason)
    return decisions, ignored


class GeminiMemoryAuditor:
    """Single-shot JSON memory drift auditor via Gemini REST API (pure stdlib)."""

    def __init__(
        self,
        api_key: str,
        model: str = DEFAULT_MEMORY_AUDIT_MODEL,
        timeout_s: int = 30,
    ):
        clean_model = model.strip()
        if not MODEL_ID_RE.fullmatch(clean_model):
            raise MemoryAuditConfigError("invalid Gemini memory audit model id")
        if not is_valid_api_key(api_key):
            raise MemoryAuditConfigError("invalid Gemini API key format")
        self._api_key = api_key
        self.model = clean_model
        self._timeout_s = max(5, int(timeout_s))

    def audit(self, entries: list[Correction]) -> tuple[dict[int, tuple[str, str]], int]:
        if not entries:
            return {}, 0
        payload_items = [
            {
                "id": c.id,
                "heard": c.heard,
                "corrected": c.corrected,
                "context_hint": c.context_hint,
                "source": c.source,
                "count": c.count,
            }
            for c in entries
        ]
        user_prompt = (
            "Audit these learned dictation correction entries:\n"
            + json.dumps(payload_items, ensure_ascii=False)
        )
        body = {
            "system_instruction": {"parts": [{"text": _AUDIT_SYSTEM_PROMPT}]},
            "contents": [{"parts": [{"text": user_prompt}]}],
            "generationConfig": {
                "temperature": 0.0,
                "responseMimeType": "application/json",
            },
        }
        url = (
            f"https://generativelanguage.googleapis.com/v1beta/models/"
            f"{self.model}:generateContent"
        )
        req = urllib.request.Request(
            url,
            data=json.dumps(body).encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "User-Agent": USER_AGENT,
                "x-goog-api-key": self._api_key,
            },
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=self._timeout_s) as resp:
            res = json.loads(resp.read().decode("utf-8"))
        candidates = res.get("candidates")
        if not isinstance(candidates, list) or not candidates:
            raise ValueError("empty memory audit response from Gemini")
        first = candidates[0] if isinstance(candidates[0], dict) else {}
        content = first.get("content") if isinstance(first.get("content"), dict) else {}
        parts = content.get("parts") if isinstance(content.get("parts"), list) else []
        raw_text = "".join(
            p.get("text", "") for p in parts if isinstance(p, dict) and not p.get("thought")
        ).strip()
        if not raw_text:
            raise ValueError("empty memory audit response from Gemini")
        return parse_audit_decisions(raw_text, {c.id for c in entries})


def create_memory_auditor(
    learning_config: LearningConfig,
    *,
    model_override: str | None = None,
    fallback_gemini_key: str = "",
) -> GeminiMemoryAuditor:
    """Create the Gemini memory auditor when configured; raises MemoryAuditConfigError otherwise."""
    if learning_config.teacher_provider != "gemini":
        raise MemoryAuditConfigError("unsupported memory audit provider (expected 'gemini')")
    api_key = resolve_api_key("gemini", learning_config.teacher_api_key)
    if not api_key and fallback_gemini_key.strip():
        api_key = fallback_gemini_key.strip()
    if not api_key:
        raise MemoryAuditConfigError(
            "no Gemini API key found for memory audit "
            "(set GEMINI_API_KEY / ABRA_GEMINI_API_KEY or learning.teacher_api_key in ~/.abra/config.toml)"
        )
    model = (model_override or learning_config.memory_audit_model or DEFAULT_MEMORY_AUDIT_MODEL).strip()
    timeout_s = min(45, max(10, int(learning_config.teacher_timeout_s)))
    return GeminiMemoryAuditor(api_key, model=model, timeout_s=timeout_s)


def _append_audit_log(log_path: Path, records: list[dict]) -> None:
    """Append dropped-entry records to a private 0600 JSONL audit log."""
    if not records:
        return
    path = log_path.expanduser()
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.parent.name == ".abra":
        try:
            os.chmod(path.parent, 0o700)
        except OSError:
            pass
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    with os.fdopen(fd, "a", encoding="utf-8") as fh:
        for rec in records:
            fh.write(json.dumps(rec, ensure_ascii=False, allow_nan=False) + "\n")
        fh.flush()
        os.fsync(fh.fileno())


def run_memory_audit(
    memory: CorrectionMemory,
    auditor: MemoryAuditor,
    *,
    dry_run: bool = False,
    max_entries: int | None = None,
    batch_size: int = _DEFAULT_BATCH_SIZE,
    audit_log_path: Path | None = None,
) -> MemoryAuditReport:
    """Audit non-`manual` rows in `memory` with `auditor`, optionally removing dropped rows.

    Explicit `manual` entries are skipped before calling the LLM and protected again
    atomically inside `memory.remove_non_manual()` so concurrent promotions are safe.
    When `max_entries` is None, all eligible non-`manual` rows are audited in chunks
    of `batch_size`. When `audit_log_path` is provided and `dry_run=False`, removed
    rows are appended to a private `0600` JSONL audit log so deletions are reviewable.
    """
    all_rows = memory.list_all()
    skipped_manual = sum(1 for c in all_rows if c.source == "manual")
    eligible = [c for c in all_rows if c.source != "manual"]
    if max_entries is not None:
        eligible = eligible[: max(1, int(max_entries))]
    if not eligible:
        return MemoryAuditReport(
            model=auditor.model,
            dry_run=dry_run,
            checked=0,
            kept=0,
            dropped=0,
            skipped_manual=skipped_manual,
            ignored_ids=0,
            items=[],
            audit_log_path=str(audit_log_path.expanduser()) if audit_log_path else "",
        )

    step = max(1, int(batch_size))
    decisions: dict[int, tuple[str, str]] = {}
    total_ignored = 0
    for idx in range(0, len(eligible), step):
        chunk = eligible[idx : idx + step]
        chunk_decisions, ignored = auditor.audit(chunk)
        total_ignored += max(0, int(ignored))
        valid_chunk_ids = {c.id for c in chunk}
        for cid, (verdict, reason) in chunk_decisions.items():
            if cid not in valid_chunk_ids:
                total_ignored += 1
                continue
            decisions[cid] = (verdict if verdict in ("keep", "drop") else "keep", _sanitize_reason(reason))

    items: list[MemoryAuditItem] = []
    audited_at = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime())
    log_str = str(audit_log_path.expanduser()) if audit_log_path is not None else ""
    kept = 0
    dropped = 0
    for c in eligible:
        verdict, reason = decisions.get(c.id, ("keep", "omitted by auditor"))
        removed = False
        if verdict == "drop":
            if dry_run:
                dropped += 1
            else:
                # Durable write-ahead log: record and fsync BEFORE deleting so no row
                # can ever be silently dropped if the log path is unwritable or a directory.
                if audit_log_path is not None:
                    _append_audit_log(
                        audit_log_path,
                        [{
                            "audited_at": audited_at,
                            "model": auditor.model,
                            "correction_id": c.id,
                            "heard": c.heard,
                            "corrected": c.corrected,
                            "context_hint": c.context_hint,
                            "source": c.source,
                            "count": c.count,
                            "reason": reason,
                        }],
                    )
                removed = memory.remove_non_manual(c.id)
                if removed:
                    dropped += 1
                else:
                    # Row was concurrently promoted to manual or already deleted.
                    verdict = "keep"
                    reason = "protected (manual or already removed)"
                    kept += 1
        else:
            kept += 1
        items.append(
            MemoryAuditItem(
                correction_id=c.id,
                heard=c.heard,
                corrected=c.corrected,
                source=c.source,
                verdict=verdict,
                reason=reason,
                removed=removed,
            )
        )

    return MemoryAuditReport(
        model=auditor.model,
        dry_run=dry_run,
        checked=len(eligible),
        kept=kept,
        dropped=dropped,
        skipped_manual=skipped_manual,
        ignored_ids=total_ignored,
        items=items,
        audit_log_path=log_str,
    )
