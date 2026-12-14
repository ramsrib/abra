"""User configuration for abra (`~/.abra/config.toml` + env overrides).

Design rules:
- All external config keys are `snake_case`.
- Every heavy or networked component (repair LLM, Temple context, memory,
  edit watcher, shadow teacher) can be disabled independently — or all at
  once via `minimal = true` / `ABRA_MINIMAL=1` for bare-minimum local use.
- Ambient provider API keys are strictly scoped to their own official
  endpoints and never forwarded to arbitrary custom/local URLs.
"""

from __future__ import annotations

import os
import sys
import tomllib
from dataclasses import dataclass, field, replace
from pathlib import Path
from urllib.parse import urlparse

ABRA_HOME = Path(os.environ.get("ABRA_HOME", Path.home() / ".abra")).expanduser()
DEFAULT_CONFIG_PATH = Path(
    os.environ.get("ABRA_CONFIG", ABRA_HOME / "config.toml")
).expanduser()

DEFAULT_STT_MODEL = "mlx-community/cohere-transcribe-2.0-8bit"
LEGACY_PARAKEET_MODEL = "mlx-community/parakeet-tdt-0.6b-v3"
DEFAULT_REPAIR_MODEL = "gemini-3.5-flash-lite"
DEFAULT_GROQ_REPAIR_MODEL = "qwen/qwen3.8-27b"
DEFAULT_TEACHER_MODEL = "gemini-4-neon"
DEFAULT_TEMPLE_SOCKET = Path.home() / "Library" / "Application Support" / "Temple" / "control.sock"

_OPENAI_COMPAT_HOST_ENV: dict[str, tuple[str, ...]] = {
    "api.openai.com": ("ABRA_OPENAI_API_KEY", "OPENAI_API_KEY"),
    "api.groq.com": ("ABRA_GROQ_API_KEY", "GROQ_API_KEY"),
    "api.mistral.ai": ("ABRA_MISTRAL_API_KEY", "MISTRAL_API_KEY"),
}


@dataclass(frozen=True)
class SttConfig:
    backend: str = "auto"               # auto | cohere | parakeet | http
    model: str = DEFAULT_STT_MODEL
    adapter: str = ""                   # optional local LoRA adapter dir (e.g. ~/.abra/adapters/active)
    transcript_mode: str = "clean"      # used by cohere-transcribe-2.0
    language: str = "en"
    url: str = ""                       # optional remote HTTP STT endpoint
    keep_warm: bool = True


@dataclass(frozen=True)
class RepairConfig:
    enabled: bool = True
    provider: str = "gemini"            # groq | gemini | anthropic | openai_compat | none
    model: str = DEFAULT_REPAIR_MODEL
    api_key: str = ""                   # optional; else resolved from scoped env
    base_url: str = ""                  # for openai_compat (OpenAI/Groq/Ollama/MLX)
    timeout_ms: int = 1500
    fallback_provider: str = ""         # optional secondary provider (e.g. "gemini" when primary is "groq")
    fallback_model: str = ""
    fallback_api_key: str = ""
    fallback_base_url: str = ""


@dataclass(frozen=True)
class ContextConfig:
    enabled: bool = True
    temple_socket: Path = DEFAULT_TEMPLE_SOCKET
    include_git_files: bool = True
    include_recent_turns: bool = True
    include_screen_lines: bool = False  # opt-in: live terminal viewport lines (never persisted to clips.db)
    max_context_chars: int = 1200


@dataclass(frozen=True)
class MemoryConfig:
    enabled: bool = True
    path: Path = field(default_factory=lambda: ABRA_HOME / "memory.db")
    max_hints: int = 12


@dataclass(frozen=True)
class LearningConfig:
    edit_watcher: bool = True
    edit_watch_timeout_s: int = 120
    teacher_provider: str = "gemini"
    teacher_model: str = DEFAULT_TEACHER_MODEL
    teacher_api_key: str = ""
    teacher_timeout_s: int = 60


@dataclass(frozen=True)
class AbraConfig:
    stt: SttConfig = field(default_factory=SttConfig)
    repair: RepairConfig = field(default_factory=RepairConfig)
    context: ContextConfig = field(default_factory=ContextConfig)
    memory: MemoryConfig = field(default_factory=MemoryConfig)
    learning: LearningConfig = field(default_factory=LearningConfig)

    def as_minimal(self, *, use_parakeet: bool = False) -> AbraConfig:
        """Return a bare-minimum, local-only, lowest-overhead config."""
        stt = replace(self.stt, url="", adapter="", keep_warm=False)
        if use_parakeet:
            stt = replace(stt, backend="parakeet", model=LEGACY_PARAKEET_MODEL)
        elif stt.backend == "http":
            stt = replace(stt, backend="auto")
        return AbraConfig(
            stt=stt,
            repair=replace(self.repair, enabled=False, provider="none"),
            context=replace(self.context, enabled=False),
            memory=replace(self.memory, enabled=False),
            learning=replace(self.learning, edit_watcher=False),
        )


def _truthy(val: str | None) -> bool | None:
    if val is None or val == "":
        return None
    low = val.strip().lower()
    if low in ("1", "true", "yes", "on"):
        return True
    if low in ("0", "false", "no", "off"):
        return False
    return None


def resolve_api_key(provider: str, explicit_key: str = "", *, base_url: str = "") -> str:
    """Resolve provider API key safely without leaking ambient keys to foreign/plaintext hosts."""
    if explicit_key.strip():
        return explicit_key.strip()

    if provider == "gemini":
        candidates: tuple[str, ...] = ("ABRA_GEMINI_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY")
    elif provider == "groq":
        effective_url = base_url.strip() or "https://api.groq.com/openai/v1"
        parsed = urlparse(effective_url)
        if parsed.scheme == "https" and (parsed.hostname or "").lower() == "api.groq.com":
            candidates = ("ABRA_GROQ_API_KEY", "GROQ_API_KEY")
        else:
            candidates = ("ABRA_REPAIR_API_KEY",)
    elif provider == "anthropic":
        candidates = ("ABRA_ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY")
    elif provider == "openai_compat":
        effective_url = base_url.strip() or "https://api.openai.com/v1"
        parsed = urlparse(effective_url)
        host = (parsed.hostname or "").lower()
        # Require HTTPS + exact official vendor hostname before using an ambient key.
        if parsed.scheme == "https" and host in _OPENAI_COMPAT_HOST_ENV:
            candidates = _OPENAI_COMPAT_HOST_ENV[host]
        else:
            candidates = ("ABRA_REPAIR_API_KEY",)
    else:
        candidates = ()

    for var in candidates:
        val = os.environ.get(var, "").strip()
        if val:
            return val
    return ""


def _default_model_for_backend(backend: str) -> str:
    if backend.strip().lower() == "parakeet":
        return LEGACY_PARAKEET_MODEL
    return DEFAULT_STT_MODEL


def load_config(path: Path | None = None) -> AbraConfig:
    """Load config from TOML file (if present) and apply environment overrides."""
    cfg_path = (path or DEFAULT_CONFIG_PATH).expanduser()
    raw: dict = {}
    if cfg_path.exists():
        try:
            with cfg_path.open("rb") as f:
                raw = tomllib.load(f)
        except (tomllib.TOMLDecodeError, OSError) as e:
            print(f"config: ignoring {cfg_path} — {e}", file=sys.stderr, flush=True)

    s = raw.get("stt", {}) or {}
    r = raw.get("repair", {}) or {}
    c = raw.get("context", {}) or {}
    m = raw.get("memory", {}) or {}
    ln = raw.get("learning", {}) or {}

    backend = str(os.environ.get("ABRA_STT_BACKEND", s.get("backend", "auto")))
    explicit_model = os.environ.get("ABRA_MODEL") or s.get("model")
    model = str(explicit_model) if explicit_model else _default_model_for_backend(backend)

    # An explicit ABRA_MODEL env override targets a local model unless ABRA_STT_URL is also set.
    stt_url = os.environ.get("ABRA_STT_URL")
    if stt_url is None:
        stt_url = "" if os.environ.get("ABRA_MODEL") else str(s.get("url", ""))

    stt = SttConfig(
        backend=backend,
        model=model,
        adapter=str(os.environ.get("ABRA_STT_ADAPTER", s.get("adapter", ""))),
        transcript_mode=str(s.get("transcript_mode", "clean")),
        language=str(s.get("language", "en")),
        url=str(stt_url),
        keep_warm=bool(s.get("keep_warm", True)),
    )

    rep_enabled = _truthy(os.environ.get("ABRA_REPAIR_ENABLED"))
    if rep_enabled is None:
        rep_enabled = bool(r.get("enabled", True))
    rep_provider = str(os.environ.get("ABRA_REPAIR_PROVIDER", r.get("provider", "gemini")))
    default_rep_model = DEFAULT_GROQ_REPAIR_MODEL if rep_provider == "groq" else DEFAULT_REPAIR_MODEL
    repair = RepairConfig(
        enabled=rep_enabled,
        provider=rep_provider,
        model=str(os.environ.get("ABRA_REPAIR_MODEL", r.get("model", default_rep_model))),
        api_key=str(r.get("api_key", "")),
        base_url=str(os.environ.get("ABRA_REPAIR_BASE_URL", r.get("base_url", ""))),
        timeout_ms=int(r.get("timeout_ms", 1500)),
        fallback_provider=str(r.get("fallback_provider", "")),
        fallback_model=str(r.get("fallback_model", "")),
        fallback_api_key=str(r.get("fallback_api_key", "")),
        fallback_base_url=str(r.get("fallback_base_url", "")),
    )

    ctx_enabled = _truthy(os.environ.get("ABRA_CONTEXT_ENABLED"))
    if ctx_enabled is None:
        ctx_enabled = bool(c.get("enabled", True))
    temple_sock = Path(
        os.environ.get("ABRA_TEMPLE_SOCKET", c.get("temple_socket", str(DEFAULT_TEMPLE_SOCKET)))
    ).expanduser()
    context = ContextConfig(
        enabled=ctx_enabled,
        temple_socket=temple_sock,
        include_git_files=bool(c.get("include_git_files", True)),
        include_recent_turns=bool(c.get("include_recent_turns", True)),
        include_screen_lines=bool(c.get("include_screen_lines", False)),
        max_context_chars=int(c.get("max_context_chars", 1200)),
    )

    mem_enabled = _truthy(os.environ.get("ABRA_MEMORY_ENABLED"))
    if mem_enabled is None:
        mem_enabled = bool(m.get("enabled", True))
    mem_path = Path(
        os.environ.get("ABRA_MEMORY_DB", m.get("path", str(ABRA_HOME / "memory.db")))
    ).expanduser()
    memory = MemoryConfig(
        enabled=mem_enabled,
        path=mem_path,
        max_hints=int(m.get("max_hints", 12)),
    )

    ew_enabled = _truthy(os.environ.get("ABRA_EDIT_WATCHER"))
    if ew_enabled is None:
        ew_enabled = bool(ln.get("edit_watcher", True))
    learning = LearningConfig(
        edit_watcher=ew_enabled,
        edit_watch_timeout_s=int(ln.get("edit_watch_timeout_s", 120)),
        teacher_provider=str(ln.get("teacher_provider", "gemini")),
        teacher_model=str(os.environ.get("ABRA_TEACHER_MODEL", ln.get("teacher_model", DEFAULT_TEACHER_MODEL))),
        teacher_api_key=str(ln.get("teacher_api_key", "")),
        teacher_timeout_s=int(ln.get("teacher_timeout_s", 60)),
    )

    cfg = AbraConfig(stt=stt, repair=repair, context=context, memory=memory, learning=learning)

    minimal = _truthy(os.environ.get("ABRA_MINIMAL"))
    if minimal is None:
        minimal = bool(raw.get("minimal", False))
    if minimal:
        cfg = cfg.as_minimal()

    return cfg
