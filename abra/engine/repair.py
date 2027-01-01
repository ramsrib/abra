"""Pluggable Live Repair LLM backends for abra.

Optimized for lowest live dictation latency:
- Pure Python stdlib persistent HTTPS keep-alive connection pool (zero TCP/TLS
  handshake overhead on warm clips, automatic transparent reconnect on stale socket).
- First-class `groq` (`qwen/qwen3.8-27b`, ~180ms), `gemini` (`gemini-3.5-flash-lite`,
  ~590ms), `anthropic`, `openai_compat`, and `none`.
- Optional automatic fallback chain (`FallbackRepairBackend`, e.g. Groq primary ->
  Gemini fallback on HTTP 429/timeout) with zero coupling to `Engine`.
- Safe by construction: completion status checks + truncation/refusal guards.
"""

from __future__ import annotations

import http.client
import json
import re
import sys
import threading
import time
import urllib.error
from typing import Protocol, runtime_checkable
from urllib.parse import urlparse

from .config import (
    DEFAULT_GROQ_REPAIR_MODEL,
    DEFAULT_REPAIR_MODEL,
    RepairConfig,
    is_official_groq_url,
    is_valid_api_key,
    resolve_api_key,
    validate_base_url,
    validate_repair_model,
)
from .context import ContextSnapshot
from .memory import Correction, normalize_words, similarity_ratio

USER_AGENT = "abra-engine/0.3 (macOS)"

# Tight, high-signal system prompt (~65 tokens) to minimize prefill / TTFT.
SYSTEM_PROMPT = (
    "Clean raw speech-to-text for a developer. Fix obvious ASR errors using the "
    "vocabulary, learned corrections, and context. If an Alternate ASR transcript "
    "is given, use it only to resolve unclear words or stutters. Drop fillers "
    "(um, uh, like, you know) and stutters/false starts while keeping exact intent "
    "and tone. Never answer questions or add ideas. Output ONLY the cleaned text."
)

# Whole-thought tightening prompt for `style="crisp"` and on-demand `"polish that"`.
CRISP_SYSTEM_PROMPT = (
    "Refine spoken dictation for a developer into clear, concise written text. "
    "Fix obvious ASR errors using the vocabulary, learned corrections, and context. "
    "If an Alternate ASR transcript is given, use it only to resolve unclear words. "
    "Remove verbal fillers (um, uh, like, you know, yeah, etc.), stutters, false starts, "
    "and repeated thoughts across sentences, tightening rambling phrasing while preserving "
    "every requirement, technical detail, identifier, and intent. "
    "Never answer questions or add new ideas. Output ONLY the refined text."
)


def system_prompt_for_style(style: str) -> str:
    return CRISP_SYSTEM_PROMPT if (style or "").strip().lower() == "crisp" else SYSTEM_PROMPT


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def safe_error_summary(exc: Exception) -> str:
    """Return a secret-free error summary (never echoes raw exception strings or headers)."""
    name = type(exc).__name__
    if isinstance(exc, TimeoutError):
        return "TimeoutError"
    if isinstance(exc, urllib.error.HTTPError):
        return f"{name} (HTTP {exc.code})"
    if isinstance(exc, OSError):
        return f"{name} (errno={exc.errno})" if exc.errno else name
    m = re.search(r"\bHTTP\s+(\d{3})\b", str(exc))
    if m:
        return f"{name} (HTTP {m.group(1)})"
    return name


class KeepAliveHttpPool:
    """Thread-safe persistent HTTP/HTTPS connection pool (pure stdlib).

    Uses per-origin locks so one slow host never blocks another, updates live
    socket timeouts on reused connections, and retries once transparently on a
    stale keep-alive socket.
    """

    def __init__(self) -> None:
        self._meta_lock = threading.Lock()
        self._origin_locks: dict[tuple[str, str, int], threading.Lock] = {}
        self._conns: dict[tuple[str, str, int], http.client.HTTPConnection] = {}

    def _lock_for(self, key: tuple[str, str, int]) -> threading.Lock:
        with self._meta_lock:
            lk = self._origin_locks.get(key)
            if lk is None:
                lk = threading.Lock()
                self._origin_locks[key] = lk
            return lk

    def _get_or_create(
        self, scheme: str, host: str, port: int, timeout_s: float
    ) -> http.client.HTTPConnection:
        key = (scheme, host, port)
        conn = self._conns.get(key)
        if conn is not None:
            conn.timeout = timeout_s
            if conn.sock is not None:
                try:
                    conn.sock.settimeout(timeout_s)
                except OSError:
                    pass
            return conn
        if scheme == "https":
            conn = http.client.HTTPSConnection(host, port, timeout=timeout_s)
        else:
            conn = http.client.HTTPConnection(host, port, timeout=timeout_s)
        self._conns[key] = conn
        return conn

    def _drop(self, key: tuple[str, str, int]) -> None:
        conn = self._conns.pop(key, None)
        if conn is not None:
            try:
                conn.close()
            except OSError:
                pass

    def prewarm(self, url: str, timeout_s: float = 2.0) -> None:
        """Open the TLS socket in the background at startup so clip #1 is warm."""
        parsed = urlparse(url)
        scheme = parsed.scheme or "https"
        host = parsed.hostname
        if not host:
            return
        port = parsed.port or (443 if scheme == "https" else 80)
        key = (scheme, host, port)
        with self._lock_for(key):
            conn = self._get_or_create(scheme, host, port, timeout_s)
            try:
                conn.connect()
            except OSError:
                self._drop(key)

    def post_json(
        self,
        url: str,
        headers: dict[str, str],
        payload: dict,
        timeout_s: float,
    ) -> dict:
        parsed = urlparse(url)
        scheme = parsed.scheme or "https"
        host = parsed.hostname or ""
        port = parsed.port or (443 if scheme == "https" else 80)
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"
        key = (scheme, host, port)
        body = json.dumps(payload).encode("utf-8")
        req_headers = {
            "Content-Type": "application/json",
            "User-Agent": USER_AGENT,
            "Connection": "keep-alive",
            **headers,
        }

        last_err: Exception | None = None
        for attempt in range(2):
            with self._lock_for(key):
                conn = self._get_or_create(scheme, host, port, timeout_s)
                try:
                    conn.request("POST", path, body=body, headers=req_headers)
                    resp = conn.getresponse()
                    raw = resp.read()
                    status = resp.status
                except (
                    http.client.RemoteDisconnected,
                    http.client.CannotSendRequest,
                    http.client.BadStatusLine,
                    BrokenPipeError,
                    ConnectionResetError,
                ) as e:
                    self._drop(key)
                    last_err = e
                    if attempt == 0:
                        continue
                    raise
                except Exception:
                    self._drop(key)
                    raise

            if status < 200 or status >= 300:
                raise RuntimeError(f"HTTP {status}")
            return json.loads(raw.decode("utf-8"))

        raise last_err or RuntimeError("HTTP keep-alive request failed")


_DEFAULT_POOL = KeepAliveHttpPool()


def _post_json(url: str, headers: dict[str, str], payload: dict, timeout_s: float) -> dict:
    return _DEFAULT_POOL.post_json(url, headers, payload, timeout_s)


def build_repair_prompt(
    raw_text: str,
    *,
    context: ContextSnapshot | None = None,
    corrections: list[Correction] | None = None,
    vocab_terms: list[str] | None = None,
    max_context_chars: int = 1200,
    secondary_text: str | None = None,
) -> str:
    sections: list[str] = []
    if vocab_terms:
        uniq = list(dict.fromkeys(t.strip() for t in vocab_terms if t.strip()))[:32]
        if uniq:
            sections.append("Vocab: " + ", ".join(uniq))

    if corrections:
        lines = [
            f'- "{c.heard}" -> "{c.corrected}"' + (f" ({c.context_hint})" if c.context_hint else "")
            for c in corrections
        ]
        sections.append("Personal corrections:\n" + "\n".join(lines))

    if context is not None and max_context_chars > 0:
        ctx_str = context.format_for_prompt(max_chars=max_context_chars)
        if ctx_str:
            sections.append(f"Context:\n{ctx_str}")

    sections.append(f"Raw:\n{raw_text}")
    sec = (secondary_text or "").strip()
    if sec and normalize_words(sec) != normalize_words(raw_text):
        sections.append(f"Alternate ASR:\n{sec}")
    return "\n\n".join(sections)


def _strip_think_tags(text: str) -> str:
    if "</think>" in text:
        text = text.split("</think>", 1)[1]
    return text.strip()


def _max_output_tokens(raw_text: str) -> int:
    return max(64, int(len(raw_text.split()) * 2.2) + 28)


_REFUSAL_OPENERS = (
    "i am sorry",
    "i cannot",
    "i do not have access",
    "as an ai",
    "here is the",
    "sure i can",
    "sure i would be happy",
    "sure here is",
)

_OPENER_CONTRACTIONS: dict[str, str] = {
    "im": "i am",
    "cant": "cannot",
    "dont": "do not",
    "heres": "here is",
    "id": "i would",
}


def _norm_for_opener_check(text: str) -> str:
    # Normalize curly apostrophes, expand contractions so "can't" == "cannot"
    # and "here's" == "here is", and collapse all other punctuation to spaces.
    s = (
        text.lower()
        .replace("\u2019", "'")
        .replace("\u2018", "'")
        .replace("\u02bc", "'")
        .replace("'", "")
    )
    toks = re.sub(r"[^a-z0-9]+", " ", s).split()
    return " ".join(_OPENER_CONTRACTIONS.get(t, t) for t in toks)


def validate_repair_output(raw_text: str, repaired: str, *, style: str = "faithful") -> str:
    """Guard against empty outputs, truncations, refusals, or model answers."""
    raw = raw_text.strip()
    rep = repaired.strip()
    if not raw:
        return ""
    if not rep:
        return raw
    if len(rep) > max(int(len(raw) * 2.2) + 40, 80):
        _log("repair: rejected oversized output, falling back to raw")
        return raw

    is_crisp = (style or "").strip().lower() == "crisp"
    min_len_ratio = 0.22 if is_crisp else 0.35
    if len(raw) >= 60 and len(rep) < int(len(raw) * min_len_ratio):
        _log("repair: rejected over-truncated output, falling back to raw")
        return raw

    raw_norm = _norm_for_opener_check(raw)
    rep_norm = _norm_for_opener_check(rep)
    if rep_norm == "sure" and raw_norm != "sure" and len(raw_norm.split()) >= 3:
        _log("repair: rejected bare acknowledgement, falling back to raw")
        return raw
    for opener in _REFUSAL_OPENERS:
        if (rep_norm == opener or rep_norm.startswith(opener + " ")) and opener not in raw_norm:
            _log("repair: rejected refusal/assistant opener, falling back to raw")
            return raw

    raw_words = normalize_words(raw)
    rep_words = normalize_words(rep)
    if len(raw_words) >= 4 and len(rep_words) >= 4:
        raw_set = set(raw_words)
        rep_set = set(rep_words)
        shared = len(raw_set & rep_set)
        recall = shared / max(len(raw_set), 1)
        precision = shared / max(len(rep_set), 1)
        seq_sim = similarity_ratio(raw, rep)
        if is_crisp:
            # Crisp tightening legitimately drops repeated/filler words, so check
            # both recall and precision against raw words to reject refusals/answers.
            if recall < 0.18 and precision < 0.35 and seq_sim < 0.22:
                _log("repair: rejected divergent output (possible refusal/answer), falling back to raw")
                return raw
        elif recall < 0.25 and seq_sim < 0.30:
            _log("repair: rejected divergent output (possible refusal/answer), falling back to raw")
            return raw
    return rep


@runtime_checkable
class RepairBackend(Protocol):
    provider_name: str
    model: str

    def repair(
        self,
        raw_text: str,
        *,
        context: ContextSnapshot | None = None,
        corrections: list[Correction] | None = None,
        vocab_terms: list[str] | None = None,
        max_context_chars: int = 1200,
        secondary_text: str | None = None,
        style: str = "faithful",
        timeout_s: float | None = None,
    ) -> str: ...


class NoopRepairBackend:
    """Pass-through backend for minimal/offline mode or when no API key is set."""

    provider_name = "none"
    model = ""

    def repair(
        self,
        raw_text: str,
        *,
        context: ContextSnapshot | None = None,
        corrections: list[Correction] | None = None,
        vocab_terms: list[str] | None = None,
        max_context_chars: int = 1200,
        secondary_text: str | None = None,
        style: str = "faithful",
        timeout_s: float | None = None,
    ) -> str:
        return raw_text


class GeminiRepairBackend:
    """Google Gemini repair backend (default: `gemini-3.5-flash-lite`, minimal think)."""

    provider_name = "gemini"

    def __init__(self, api_key: str, model: str = DEFAULT_REPAIR_MODEL, timeout_ms: int = 1500):
        clean_model = validate_repair_model("gemini", model, field_label="model")
        if not clean_model:
            raise ValueError("Gemini repair model id must not be empty")
        if not is_valid_api_key(api_key):
            raise ValueError("invalid Gemini API key format")
        self._api_key = api_key
        self.model = clean_model
        self._timeout_s = max(timeout_ms / 1000.0, 0.2)
        self._thinking_level = (
            "minimal"
            if any(k in clean_model for k in ("3.5-flash", "3.6-flash"))
            else "low"
        )
        self._url = (
            f"https://generativelanguage.googleapis.com/v1beta/models/"
            f"{self.model}:generateContent"
        )

    def prewarm(self) -> None:
        _DEFAULT_POOL.prewarm(self._url)

    def repair(
        self,
        raw_text: str,
        *,
        context: ContextSnapshot | None = None,
        corrections: list[Correction] | None = None,
        vocab_terms: list[str] | None = None,
        max_context_chars: int = 1200,
        secondary_text: str | None = None,
        style: str = "faithful",
        timeout_s: float | None = None,
    ) -> str:
        user_prompt = build_repair_prompt(
            raw_text,
            context=context,
            corrections=corrections,
            vocab_terms=vocab_terms,
            max_context_chars=max_context_chars,
            secondary_text=secondary_text,
        )
        payload = {
            "systemInstruction": {"parts": [{"text": system_prompt_for_style(style)}]},
            "contents": [{"parts": [{"text": user_prompt}]}],
            "generationConfig": {
                "temperature": 0.0,
                "maxOutputTokens": _max_output_tokens(raw_text),
                "thinkingConfig": {"thinkingLevel": self._thinking_level},
            },
        }
        eff_timeout = max(0.2, float(timeout_s)) if timeout_s is not None else self._timeout_s
        res = _post_json(
            self._url,
            {"x-goog-api-key": self._api_key},
            payload,
            timeout_s=eff_timeout,
        )
        cands = res.get("candidates") or []
        if not cands:
            return raw_text
        finish = str(cands[0].get("finishReason") or "STOP")
        if finish not in ("STOP", "FINISH_REASON_UNSPECIFIED"):
            _log(f"repair: gemini finishReason={finish}, falling back to raw")
            return raw_text
        parts = cands[0].get("content", {}).get("parts", [])
        text = "".join(p.get("text", "") for p in parts if not p.get("thought"))
        return validate_repair_output(raw_text, _strip_think_tags(text), style=style)


class AnthropicRepairBackend:
    """Anthropic Claude repair backend (e.g. `claude-haiku-4-5-20251001`)."""

    provider_name = "anthropic"
    _url = "https://api.anthropic.com/v1/messages"

    def __init__(self, api_key: str, model: str = "claude-haiku-4-5-20251001", timeout_ms: int = 1500):
        if not is_valid_api_key(api_key):
            raise ValueError("invalid Anthropic API key format")
        self._api_key = api_key
        self.model = validate_repair_model("anthropic", model, field_label="model") or "claude-haiku-4-5-20251001"
        self._timeout_s = max(timeout_ms / 1000.0, 0.2)

    def prewarm(self) -> None:
        _DEFAULT_POOL.prewarm(self._url)

    def repair(
        self,
        raw_text: str,
        *,
        context: ContextSnapshot | None = None,
        corrections: list[Correction] | None = None,
        vocab_terms: list[str] | None = None,
        max_context_chars: int = 1200,
        secondary_text: str | None = None,
        style: str = "faithful",
        timeout_s: float | None = None,
    ) -> str:
        user_prompt = build_repair_prompt(
            raw_text,
            context=context,
            corrections=corrections,
            vocab_terms=vocab_terms,
            max_context_chars=max_context_chars,
            secondary_text=secondary_text,
        )
        payload = {
            "model": self.model,
            "max_tokens": _max_output_tokens(raw_text),
            "temperature": 0.0,
            "system": system_prompt_for_style(style),
            "messages": [{"role": "user", "content": user_prompt}],
        }
        eff_timeout = max(0.2, float(timeout_s)) if timeout_s is not None else self._timeout_s
        res = _post_json(
            self._url,
            {"x-api-key": self._api_key, "anthropic-version": "2023-06-01"},
            payload,
            timeout_s=eff_timeout,
        )
        stop = str(res.get("stop_reason") or "end_turn")
        if stop == "max_tokens":
            _log("repair: anthropic hit max_tokens, falling back to raw")
            return raw_text
        text = "".join(
            b.get("text", "") for b in res.get("content", []) if b.get("type") == "text"
        )
        return validate_repair_output(raw_text, _strip_think_tags(text), style=style)


class OpenAICompatRepairBackend:
    """OpenAI-compatible `/v1/chat/completions` backend (Groq, OpenAI, Mistral, Ollama, MLX)."""

    def __init__(
        self,
        api_key: str,
        model: str,
        *,
        base_url: str = "https://api.openai.com/v1",
        timeout_ms: int = 1500,
        provider_name: str = "openai_compat",
        extra_body: dict | None = None,
    ):
        if api_key and not is_valid_api_key(api_key):
            raise ValueError(f"invalid API key format for {provider_name}")
        self.provider_name = provider_name
        self._api_key = api_key
        self.model = validate_repair_model(provider_name, model, field_label="model")
        self._base_url = validate_base_url(base_url or "https://api.openai.com/v1").rstrip("/")
        self._url = f"{self._base_url}/chat/completions"
        self._timeout_s = max(timeout_ms / 1000.0, 0.2)
        self._extra_body = dict(extra_body) if extra_body else {}

    def prewarm(self) -> None:
        _DEFAULT_POOL.prewarm(self._url)

    def repair(
        self,
        raw_text: str,
        *,
        context: ContextSnapshot | None = None,
        corrections: list[Correction] | None = None,
        vocab_terms: list[str] | None = None,
        max_context_chars: int = 1200,
        secondary_text: str | None = None,
        style: str = "faithful",
        timeout_s: float | None = None,
    ) -> str:
        user_prompt = build_repair_prompt(
            raw_text,
            context=context,
            corrections=corrections,
            vocab_terms=vocab_terms,
            max_context_chars=max_context_chars,
            secondary_text=secondary_text,
        )
        payload = {
            "model": self.model,
            "temperature": 0.0,
            "max_tokens": _max_output_tokens(raw_text),
            "messages": [
                {"role": "system", "content": system_prompt_for_style(style)},
                {"role": "user", "content": user_prompt},
            ],
            **self._extra_body,
        }
        headers = {"Authorization": f"Bearer {self._api_key}"} if self._api_key else {}
        eff_timeout = max(0.2, float(timeout_s)) if timeout_s is not None else self._timeout_s
        res = _post_json(self._url, headers, payload, timeout_s=eff_timeout)
        choices = res.get("choices") or []
        if not choices:
            return raw_text
        finish = str(choices[0].get("finish_reason") or "stop")
        if finish not in ("stop", "end_turn"):
            _log(f"repair: {self.provider_name} finish_reason={finish}, falling back to raw")
            return raw_text
        text = (choices[0]["message"].get("content") or "")
        return validate_repair_output(raw_text, _strip_think_tags(text), style=style)


class FallbackRepairBackend:
    """Tries `primary` first (e.g. Groq ~180ms), transparently falling back to `secondary`
    (e.g. Gemini Flash-Lite ~590ms) on rate limit, timeout, or transient error."""

    def __init__(self, primary: RepairBackend, secondary: RepairBackend):
        self._primary = primary
        self._secondary = secondary
        self.provider_name = primary.provider_name
        self.model = primary.model
        self.last_used_model = f"{primary.provider_name}:{primary.model}"

    def prewarm(self) -> None:
        for b in (self._primary, self._secondary):
            fn = getattr(b, "prewarm", None)
            if callable(fn):
                fn()

    def repair(
        self,
        raw_text: str,
        *,
        context: ContextSnapshot | None = None,
        corrections: list[Correction] | None = None,
        vocab_terms: list[str] | None = None,
        max_context_chars: int = 1200,
        secondary_text: str | None = None,
        style: str = "faithful",
        timeout_s: float | None = None,
    ) -> str:
        import inspect

        deadline = (time.monotonic() + max(0.5, float(timeout_s))) if timeout_s is not None else None

        def _invoke(backend: RepairBackend, *, budget_s: float | None) -> str:
            kw: dict = {
                "context": context,
                "corrections": corrections,
                "vocab_terms": vocab_terms,
                "max_context_chars": max_context_chars,
            }
            sig = inspect.signature(backend.repair)
            has_var_kw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in sig.parameters.values())
            if secondary_text and ("secondary_text" in sig.parameters or has_var_kw):
                kw["secondary_text"] = secondary_text
            if "style" in sig.parameters or has_var_kw:
                kw["style"] = style
            if budget_s is not None and ("timeout_s" in sig.parameters or has_var_kw):
                kw["timeout_s"] = max(0.2, budget_s)
            return backend.repair(raw_text, **kw)

        primary_budget = (
            min(float(timeout_s), max(0.5, float(timeout_s) * 0.6))
            if timeout_s is not None
            else None
        )
        try:
            out = _invoke(self._primary, budget_s=primary_budget)
            self.last_used_model = f"{self._primary.provider_name}:{self._primary.model}"
            return out
        except Exception as e:
            if deadline is not None:
                remaining = deadline - time.monotonic()
                if remaining < 0.3:
                    raise
                fb_budget: float | None = remaining
            else:
                fb_budget = None
            _log(
                f"repair: primary {self._primary.provider_name}:{self._primary.model} failed "
                f"({safe_error_summary(e)}), trying fallback {self._secondary.provider_name}:{self._secondary.model}"
            )
            out = _invoke(self._secondary, budget_s=fb_budget)
            self.last_used_model = f"{self._secondary.provider_name}:{self._secondary.model}"
            return out


def _build_single_backend(
    provider: str,
    *,
    model: str,
    api_key: str,
    base_url: str,
    timeout_ms: int,
) -> RepairBackend:
    p = (provider or "none").strip().lower()
    if p == "none" or not p:
        return NoopRepairBackend()

    if p == "groq":
        # Legacy configs that paired provider='groq' with a custom proxy base_url MUST NOT
        # silently redirect that proxy credential or dictation to api.groq.com.
        if base_url.strip() and not is_official_groq_url(base_url):
            _log(
                "repair: disabled (provider='groq' has a custom base_url; switch to "
                "provider='openai_compat' for custom endpoints or reconfigure Groq in Settings)"
            )
            return NoopRepairBackend()
        eff_url = "https://api.groq.com/openai/v1"
        eff_model = validate_repair_model("groq", model or DEFAULT_GROQ_REPAIR_MODEL) or DEFAULT_GROQ_REPAIR_MODEL
        key = resolve_api_key("groq", api_key, base_url=eff_url)
        if not key:
            _log("repair: disabled (no API key found for provider='groq')")
            return NoopRepairBackend()
        if not is_valid_api_key(key):
            _log("repair: disabled (invalid API key format for provider='groq')")
            return NoopRepairBackend()
        extra = {"reasoning_effort": "none"} if "qwen" in eff_model.lower() else {}
        return OpenAICompatRepairBackend(
            key, eff_model, base_url=eff_url, timeout_ms=timeout_ms,
            provider_name="groq", extra_body=extra,
        )

    eff_url = validate_base_url(base_url) if p == "openai_compat" and base_url else (
        "https://api.openai.com/v1" if p == "openai_compat" else ""
    )
    key = resolve_api_key(p, api_key, base_url=eff_url)
    parsed_host = (urlparse(eff_url).hostname or "").lower() if eff_url else ""
    is_local_compat = p == "openai_compat" and parsed_host in {"localhost", "127.0.0.1", "::1"}
    if not key and not is_local_compat:
        _log(f"repair: disabled (no API key found for provider={p!r})")
        return NoopRepairBackend()
    if key and not is_valid_api_key(key):
        _log(f"repair: disabled (invalid API key format for provider={p!r})")
        return NoopRepairBackend()

    if p == "gemini":
        return GeminiRepairBackend(key, model=model or DEFAULT_REPAIR_MODEL, timeout_ms=timeout_ms)
    if p == "anthropic":
        return AnthropicRepairBackend(key, model=model or "claude-haiku-4-5-20251001", timeout_ms=timeout_ms)
    if p == "openai_compat":
        return OpenAICompatRepairBackend(key, model, base_url=eff_url, timeout_ms=timeout_ms)
    raise ValueError(
        f"unknown repair provider: {p!r} (expected groq, gemini, anthropic, openai_compat, none)"
    )


def create_repair(config: RepairConfig) -> RepairBackend:
    """Instantiate primary (and optional fallback) repair backend; degrade safely to Noop.

    Invalid cloud repair configuration logs a warning and degrades to local-only
    dictation instead of preventing the engine from starting.
    """
    if not config.enabled or (config.provider or "").strip().lower() == "none":
        return NoopRepairBackend()

    try:
        primary = _build_single_backend(
            config.provider,
            model=config.model,
            api_key=config.api_key,
            base_url=config.base_url,
            timeout_ms=config.timeout_ms,
        )
    except ValueError as e:
        _log(f"repair: disabled invalid primary configuration ({e})")
        return NoopRepairBackend()

    fb_provider = (config.fallback_provider or "").strip().lower()
    if fb_provider and fb_provider != "none":
        try:
            secondary = _build_single_backend(
                fb_provider,
                model=config.fallback_model,
                api_key=config.fallback_api_key,
                base_url=config.fallback_base_url,
                timeout_ms=config.timeout_ms,
            )
        except ValueError as e:
            _log(f"repair: ignoring invalid fallback configuration ({e})")
            secondary = NoopRepairBackend()
        if isinstance(primary, NoopRepairBackend):
            return secondary
        if not isinstance(secondary, NoopRepairBackend):
            return FallbackRepairBackend(primary, secondary)
    return primary
