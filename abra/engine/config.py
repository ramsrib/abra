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

import fcntl
import json
import os
import re
import sys
import tomllib
import uuid
from dataclasses import dataclass, field, replace
from pathlib import Path
from urllib.parse import urlparse, urlunparse

ABRA_HOME = Path(os.environ.get("ABRA_HOME", Path.home() / ".abra")).expanduser()
DEFAULT_CONFIG_PATH = Path(
    os.environ.get("ABRA_CONFIG", ABRA_HOME / "config.toml")
).expanduser()

DEFAULT_STT_MODEL = "mlx-community/cohere-transcribe-2.0-8bit"
LEGACY_PARAKEET_MODEL = "mlx-community/parakeet-tdt-0.6b-v3"
DEFAULT_REPAIR_MODEL = "gemini-3.5-flash-lite"
DEFAULT_GROQ_REPAIR_MODEL = "qwen/qwen3.8-27b"
DEFAULT_TEACHER_MODEL = "gemini-4-neon"
DEFAULT_TEACHER_GATE_MODEL = "gemini-decision-2"
DEFAULT_MEMORY_AUDIT_MODEL = DEFAULT_REPAIR_MODEL
DEFAULT_TEMPLE_SOCKET = Path.home() / "Library" / "Application Support" / "Temple" / "control.sock"

_OPENAI_COMPAT_HOST_ENV: dict[str, tuple[str, ...]] = {
    "api.openai.com": ("ABRA_OPENAI_API_KEY", "OPENAI_API_KEY"),
    "api.groq.com": ("ABRA_GROQ_API_KEY", "GROQ_API_KEY"),
    "api.mistral.ai": ("ABRA_MISTRAL_API_KEY", "MISTRAL_API_KEY"),
}

VALID_STT_BACKENDS = frozenset({"auto", "cohere", "parakeet", "http"})
VALID_REPAIR_PROVIDERS = frozenset({"none", "groq", "gemini", "anthropic", "openai_compat"})
VALID_REPAIR_STYLES = frozenset({"faithful", "crisp"})
MODEL_ID_RE = re.compile(r"^[A-Za-z0-9._:/-]+$")


def is_valid_api_key(key: str) -> bool:
    """Reject keys containing CR/LF or ASCII control chars that break HTTP headers."""
    return not any(ord(ch) < 32 or ord(ch) == 127 for ch in key)


def validate_repair_model(provider: str, model: str, *, field_label: str = "model") -> str:
    """Validate a repair model ID; raises ValueError on whitespace, control chars, or invalid Gemini IDs."""
    clean = model.strip()
    if not clean:
        return ""
    if any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in clean):
        raise ValueError(f"invalid {field_label}: must not contain whitespace or control characters")
    p = (provider or "").strip().lower()
    if p == "gemini" and not MODEL_ID_RE.fullmatch(clean):
        raise ValueError(f"invalid Gemini {field_label}: use letters, digits, and . _ : / - only")
    return clean


def is_official_groq_url(raw_url: str) -> bool:
    """True when empty or pointing at Groq's official HTTPS endpoint."""
    clean = (raw_url or "").strip()
    if not clean:
        return True
    parsed = urlparse(clean)
    return parsed.scheme == "https" and (parsed.hostname or "").lower() == "api.groq.com"


def validate_base_url(raw_url: str) -> str:
    """Validate an optional HTTP(S) base URL for openai_compat endpoints."""
    clean = raw_url.strip()
    if not clean:
        return ""
    if any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in clean):
        raise ValueError("invalid base_url: must not contain whitespace or control characters")
    parsed = urlparse(clean)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise ValueError("invalid base_url: expected an http:// or https:// URL with a hostname")
    return clean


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
    enabled: bool = False
    provider: str = "none"              # groq | gemini | anthropic | openai_compat | none
    model: str = DEFAULT_REPAIR_MODEL
    api_key: str = ""                   # optional; else resolved from scoped env
    base_url: str = ""                  # for openai_compat (OpenAI/Groq/Ollama/MLX)
    timeout_ms: int = 1500
    style: str = "faithful"             # faithful | crisp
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
    teacher_gate_enabled: bool = True
    teacher_gate_model: str = DEFAULT_TEACHER_GATE_MODEL
    auto_teacher: bool = False
    auto_teacher_interval_h: float = 6.0
    auto_teacher_batch: int = 30
    auto_finetune: bool = False
    auto_finetune_cooldown_h: float = 24.0
    auto_finetune_min_new_clips: int = 25
    auto_memory_audit: bool = False
    memory_audit_model: str = DEFAULT_MEMORY_AUDIT_MODEL
    auto_memory_audit_interval_d: float = 7.0


def _strict_bool(val: object, *, field: str) -> bool:
    """Require an actual JSON/TOML boolean (prevents `bool('false') == True`)."""
    if isinstance(val, bool):
        return val
    raise ValueError(f"invalid boolean for {field}: expected true or false")


@dataclass(frozen=True)
class AbraConfig:
    stt: SttConfig = field(default_factory=SttConfig)
    repair: RepairConfig = field(default_factory=RepairConfig)
    context: ContextConfig = field(default_factory=ContextConfig)
    memory: MemoryConfig = field(default_factory=MemoryConfig)
    learning: LearningConfig = field(default_factory=LearningConfig)
    minimal: bool = False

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
            learning=replace(
                self.learning,
                edit_watcher=False,
                auto_teacher=False,
                auto_finetune=False,
                auto_memory_audit=False,
            ),
            minimal=True,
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

    def _toml_bool(tbl: dict, key: str, default: bool) -> bool:
        val = tbl.get(key)
        return val if isinstance(val, bool) else default

    rep_enabled = _truthy(os.environ.get("ABRA_REPAIR_ENABLED"))
    if rep_enabled is None:
        rep_enabled = _toml_bool(r, "enabled", False)
    saved_provider = str(r.get("provider", "none"))
    saved_base_url = str(r.get("base_url", ""))
    env_provider = os.environ.get("ABRA_REPAIR_PROVIDER")
    env_base_url = os.environ.get("ABRA_REPAIR_BASE_URL")
    rep_provider = str(env_provider if env_provider is not None else saved_provider)
    rep_base_url = str(env_base_url if env_base_url is not None else saved_base_url)

    # Bind a saved inline API key to its saved provider and endpoint origin so an
    # env override to a different provider/URL can never leak the vendor key.
    origin_changed = (
        (env_provider is not None and rep_provider.strip().lower() != saved_provider.strip().lower())
        or (env_base_url is not None and rep_base_url.strip() != saved_base_url.strip())
    )
    saved_api_key = "" if origin_changed else str(r.get("api_key", ""))

    default_rep_model = DEFAULT_GROQ_REPAIR_MODEL if rep_provider == "groq" else DEFAULT_REPAIR_MODEL
    raw_style = str(os.environ.get("ABRA_REPAIR_STYLE", r.get("style", "faithful"))).strip().lower()
    rep_style = raw_style if raw_style in VALID_REPAIR_STYLES else "faithful"
    repair = RepairConfig(
        enabled=rep_enabled,
        provider=rep_provider,
        model=str(os.environ.get("ABRA_REPAIR_MODEL", r.get("model", default_rep_model))),
        api_key=saved_api_key,
        base_url=rep_base_url,
        timeout_ms=int(r.get("timeout_ms", 1500)),
        style=rep_style,
        fallback_provider=str(r.get("fallback_provider", "")),
        fallback_model=str(r.get("fallback_model", "")),
        fallback_api_key=str(r.get("fallback_api_key", "")),
        fallback_base_url=str(r.get("fallback_base_url", "")),
    )

    ctx_enabled = _truthy(os.environ.get("ABRA_CONTEXT_ENABLED"))
    if ctx_enabled is None:
        ctx_enabled = _toml_bool(c, "enabled", True)
    temple_sock = Path(
        os.environ.get("ABRA_TEMPLE_SOCKET", c.get("temple_socket", str(DEFAULT_TEMPLE_SOCKET)))
    ).expanduser()
    context = ContextConfig(
        enabled=ctx_enabled,
        temple_socket=temple_sock,
        include_git_files=_toml_bool(c, "include_git_files", True),
        include_recent_turns=_toml_bool(c, "include_recent_turns", True),
        include_screen_lines=_toml_bool(c, "include_screen_lines", False),
        max_context_chars=int(c.get("max_context_chars", 1200)),
    )

    mem_enabled = _truthy(os.environ.get("ABRA_MEMORY_ENABLED"))
    if mem_enabled is None:
        mem_enabled = _toml_bool(m, "enabled", True)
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
        ew_enabled = _toml_bool(ln, "edit_watcher", True)
    gate_enabled = _truthy(os.environ.get("ABRA_TEACHER_GATE"))
    if gate_enabled is None:
        gate_enabled = _toml_bool(ln, "teacher_gate_enabled", True)
    auto_teacher = _truthy(os.environ.get("ABRA_AUTO_TEACHER"))
    if auto_teacher is None:
        auto_teacher = _toml_bool(ln, "auto_teacher", False)
    auto_finetune = _truthy(os.environ.get("ABRA_AUTO_FINETUNE"))
    if auto_finetune is None:
        auto_finetune = _toml_bool(ln, "auto_finetune", False)
    auto_memory_audit = _truthy(os.environ.get("ABRA_AUTO_MEMORY_AUDIT"))
    if auto_memory_audit is None:
        auto_memory_audit = _toml_bool(ln, "auto_memory_audit", False)
    raw_audit_interval = float(ln.get("auto_memory_audit_interval_d", 7.0))
    audit_interval_d = 0.0 if raw_audit_interval <= 0.0 else max(1.0, raw_audit_interval)
    learning = LearningConfig(
        edit_watcher=ew_enabled,
        edit_watch_timeout_s=int(ln.get("edit_watch_timeout_s", 120)),
        teacher_provider=str(ln.get("teacher_provider", "gemini")),
        teacher_model=str(os.environ.get("ABRA_TEACHER_MODEL", ln.get("teacher_model", DEFAULT_TEACHER_MODEL))),
        teacher_api_key=str(ln.get("teacher_api_key", "")),
        teacher_timeout_s=int(ln.get("teacher_timeout_s", 60)),
        teacher_gate_enabled=gate_enabled,
        teacher_gate_model=str(
            os.environ.get("ABRA_TEACHER_GATE_MODEL", ln.get("teacher_gate_model", DEFAULT_TEACHER_GATE_MODEL))
        ),
        auto_teacher=auto_teacher,
        auto_teacher_interval_h=max(0.25, float(ln.get("auto_teacher_interval_h", 6.0))),
        auto_teacher_batch=max(1, min(100, int(ln.get("auto_teacher_batch", 30)))),
        auto_finetune=auto_finetune,
        auto_finetune_cooldown_h=max(1.0, float(ln.get("auto_finetune_cooldown_h", 24.0))),
        auto_finetune_min_new_clips=max(1, int(ln.get("auto_finetune_min_new_clips", 25))),
        auto_memory_audit=auto_memory_audit,
        memory_audit_model=str(
            os.environ.get("ABRA_MEMORY_AUDIT_MODEL", ln.get("memory_audit_model", DEFAULT_MEMORY_AUDIT_MODEL))
        ),
        auto_memory_audit_interval_d=audit_interval_d,
    )

    cfg = AbraConfig(stt=stt, repair=repair, context=context, memory=memory, learning=learning)

    minimal = _truthy(os.environ.get("ABRA_MINIMAL"))
    if minimal is None:
        minimal = _toml_bool(raw, "minimal", False)
    if minimal:
        cfg = cfg.as_minimal()

    return cfg


def _toml_key(key: str) -> str:
    if re.fullmatch(r"[A-Za-z0-9_-]+", key):
        return key
    return json.dumps(key)


def _toml_value(val) -> str:
    if isinstance(val, bool):
        return "true" if val else "false"
    if isinstance(val, int):
        return str(val)
    if isinstance(val, float):
        return repr(val)
    if isinstance(val, list):
        return "[" + ", ".join(_toml_value(x) for x in val) + "]"
    # json.dumps escapes backslash, double quotes, and all ASCII control characters (\u0000-\u001f)
    return json.dumps(str(val), ensure_ascii=False)


def _dump_toml_table(prefix: str, tbl: dict, out: list[str]) -> None:
    scalars = [(k, v) for k, v in tbl.items() if not isinstance(v, dict) and v is not None]
    subtables = [(k, v) for k, v in tbl.items() if isinstance(v, dict)]
    if prefix:
        out.append(f"[{prefix}]")
    for k, v in scalars:
        out.append(f"{_toml_key(k)} = {_toml_value(v)}")
    if scalars and subtables:
        out.append("")
    for idx, (sk, sv) in enumerate(subtables):
        sub_prefix = f"{prefix}.{_toml_key(sk)}" if prefix else _toml_key(sk)
        if out and out[-1] != "":
            out.append("")
        _dump_toml_table(sub_prefix, sv, out)
        if idx < len(subtables) - 1 and out and out[-1] != "":
            out.append("")


def _dump_toml(data: dict) -> str:
    """Serialize a TOML config dict cleanly (supports nested tables, validates with tomllib)."""
    lines: list[str] = []
    _dump_toml_table("", data, lines)
    text = "\n".join(lines).rstrip() + "\n"
    # Validate round-trip parse before touching disk.
    tomllib.loads(text)
    return text


def _read_raw_toml(path: Path, *, strict: bool = False) -> dict:
    if not path.is_file():
        return {}
    try:
        with path.open("rb") as f:
            return tomllib.load(f)
    except (OSError, tomllib.TOMLDecodeError) as e:
        if strict:
            raise ValueError(f"cannot read existing config {path}: {e}") from e
        return {}


def _redact_url(raw_url: str) -> str:
    """Strip embedded userinfo, query params, and fragments from a URL before returning to UI."""
    u = (raw_url or "").strip()
    if not u:
        return ""
    try:
        p = urlparse(u)
        if not p.scheme or not p.hostname:
            return ""
        host = p.hostname
        if ":" in host:
            host = f"[{host}]"
        netloc = f"{host}:{p.port}" if p.port else host
        return urlunparse((p.scheme, netloc, p.path or "", "", "", ""))
    except ValueError:
        return ""


_ALLOWED_CONFIG_UPDATES: dict[str, tuple[str, str, type]] = {
    "minimal": ("", "minimal", bool),
    "stt_backend": ("stt", "backend", str),
    "stt_model": ("stt", "model", str),
    "stt_adapter": ("stt", "adapter", str),
    "stt_keep_warm": ("stt", "keep_warm", bool),
    "repair_enabled": ("repair", "enabled", bool),
    "repair_provider": ("repair", "provider", str),
    "repair_model": ("repair", "model", str),
    "repair_api_key": ("repair", "api_key", str),
    "repair_base_url": ("repair", "base_url", str),
    "repair_style": ("repair", "style", str),
    "repair_fallback_provider": ("repair", "fallback_provider", str),
    "repair_fallback_model": ("repair", "fallback_model", str),
    "repair_fallback_api_key": ("repair", "fallback_api_key", str),
    "context_enabled": ("context", "enabled", bool),
    "include_screen_lines": ("context", "include_screen_lines", bool),
    "memory_enabled": ("memory", "enabled", bool),
    "edit_watcher_enabled": ("learning", "edit_watcher", bool),
    "auto_teacher_enabled": ("learning", "auto_teacher", bool),
    "auto_finetune_enabled": ("learning", "auto_finetune", bool),
}


def save_config_updates(updates: dict, path: Path | None = None) -> Path:
    """Merge validated snake_case UI updates into `~/.abra/config.toml` atomically (0600, locked)."""
    cfg_path = (path or DEFAULT_CONFIG_PATH).expanduser()
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    if cfg_path.parent.name == ".abra":
        try:
            os.chmod(cfg_path.parent, 0o700)
        except OSError:
            pass

    lock_path = cfg_path.parent / f".{cfg_path.name}.lock"
    with lock_path.open("a+") as lock_fh:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
        try:
            raw = _read_raw_toml(cfg_path, strict=True)
            old_rep = raw.get("repair") if isinstance(raw.get("repair"), dict) else {}
            old_provider = str(old_rep.get("provider", ""))
            old_base_url = str(old_rep.get("base_url", ""))
            old_fb_provider = str(old_rep.get("fallback_provider", ""))

            for key, val in updates.items():
                spec = _ALLOWED_CONFIG_UPDATES.get(key)
                if spec is None:
                    raise ValueError(f"unsupported config key: {key!r}")
                section, field_name, expected_type = spec
                if expected_type is bool:
                    coerced = _strict_bool(val, field=key)
                elif expected_type is str:
                    coerced = str(val).strip()
                else:
                    coerced = expected_type(val)

                if not section:
                    raw[field_name] = coerced
                else:
                    sec_dict = raw.setdefault(section, {})
                    if not isinstance(sec_dict, dict):
                        sec_dict = {}
                        raw[section] = sec_dict
                    sec_dict[field_name] = coerced

            # Security invariant: changing provider or base_url MUST NOT forward an old
            # inline API key to the newly selected provider/endpoint.
            rep = raw.get("repair")
            if isinstance(rep, dict):
                provider_changed = "repair_provider" in updates and str(rep.get("provider", "")) != old_provider
                url_changed = "repair_base_url" in updates and str(rep.get("base_url", "")) != old_base_url
                if (provider_changed or url_changed) and "repair_api_key" not in updates:
                    rep.pop("api_key", None)
                fb_changed = (
                    "repair_fallback_provider" in updates
                    and str(rep.get("fallback_provider", "")) != old_fb_provider
                )
                if fb_changed and "repair_fallback_api_key" not in updates:
                    rep.pop("fallback_api_key", None)

                # Built-in vendor providers always use their fixed official endpoints.
                # Only clear a saved custom base_url when repair_provider or repair_base_url
                # is explicitly being updated (an unrelated save on a legacy Groq proxy
                # config must NOT silently strip base_url and redirect the proxy key to Groq).
                eff_prov = str(rep.get("provider", "none")).strip().lower()
                if eff_prov != "openai_compat" and ("repair_provider" in updates or "repair_base_url" in updates):
                    had_custom_url = bool(old_base_url) and not is_official_groq_url(old_base_url)
                    rep.pop("base_url", None)
                    if had_custom_url and "repair_api_key" not in updates:
                        rep.pop("api_key", None)

                # Validate post-merge repair settings before persisting so a typo
                # can never brick engine startup or inject malformed HTTP headers.
                if eff_prov and eff_prov not in VALID_REPAIR_PROVIDERS:
                    raise ValueError(
                        f"unsupported repair_provider: {eff_prov!r} "
                        f"(expected one of {', '.join(sorted(VALID_REPAIR_PROVIDERS))})"
                    )
                eff_fb_prov = str(rep.get("fallback_provider", "")).strip().lower()
                if eff_fb_prov and eff_fb_prov not in VALID_REPAIR_PROVIDERS:
                    raise ValueError(f"unsupported repair_fallback_provider: {eff_fb_prov!r}")
                if "model" in rep:
                    rep["model"] = validate_repair_model(
                        eff_prov, str(rep.get("model", "")), field_label="repair_model"
                    )
                if "fallback_model" in rep:
                    rep["fallback_model"] = validate_repair_model(
                        eff_fb_prov, str(rep.get("fallback_model", "")), field_label="repair_fallback_model"
                    )
                if "base_url" in rep:
                    rep["base_url"] = validate_base_url(str(rep.get("base_url", "")))
                if "style" in rep:
                    eff_style = str(rep.get("style", "faithful")).strip().lower()
                    if eff_style not in VALID_REPAIR_STYLES:
                        raise ValueError(
                            f"unsupported repair_style: {eff_style!r} "
                            f"(expected one of {', '.join(sorted(VALID_REPAIR_STYLES))})"
                        )
                    rep["style"] = eff_style
                for k_field in ("api_key", "fallback_api_key"):
                    k_val = str(rep.get(k_field, ""))
                    if k_val and not is_valid_api_key(k_val):
                        raise ValueError(
                            f"invalid {k_field}: must not contain newlines or control characters"
                        )

            stt_sec = raw.get("stt")
            if isinstance(stt_sec, dict) and "backend" in stt_sec:
                eff_backend = str(stt_sec.get("backend", "auto")).strip().lower()
                if eff_backend not in VALID_STT_BACKENDS:
                    raise ValueError(f"unsupported stt_backend: {eff_backend!r}")

            # When switching stt_backend without explicitly specifying stt_model, pick the
            # matching default model so switching Cohere <-> Parakeet works in one click.
            if "stt_backend" in updates and "stt_model" not in updates:
                raw.setdefault("stt", {})["model"] = _default_model_for_backend(str(updates["stt_backend"]))

            text = _dump_toml(raw)
            tmp = cfg_path.parent / f".{cfg_path.name}.{os.getpid()}.{uuid.uuid4().hex[:8]}.tmp"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    fh.write(text)
                    fh.flush()
                    os.fsync(fh.fileno())
                os.chmod(tmp, 0o600)
                os.replace(tmp, cfg_path)
            except Exception:
                tmp.unlink(missing_ok=True)
                raise
        finally:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
    return cfg_path


def persisted_stt_model(path: Path | None = None) -> str:
    """Return the persisted `[stt].model` from TOML on disk (ignoring env/CLI overrides)."""
    cfg_path = (path or DEFAULT_CONFIG_PATH).expanduser()
    raw = _read_raw_toml(cfg_path)
    stt_sec = raw.get("stt")
    if isinstance(stt_sec, dict):
        m = str(stt_sec.get("model", "")).strip()
        if m:
            return m
    return DEFAULT_STT_MODEL


def set_adapter_if_unset(
    adapter_path: str,
    *,
    path: Path | None = None,
    expected_model: str | None = None,
) -> tuple[bool, str]:
    """Atomically set `[stt].adapter` under the config lock ONLY if currently unset on disk
    (and, when `expected_model` is provided, only if the persisted STT model matches).

    Returns `(updated, persisted_adapter)` so callers never overwrite an adapter pin that
    was saved concurrently via `config_set` since engine startup.
    """
    cfg_path = (path or DEFAULT_CONFIG_PATH).expanduser()
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    if cfg_path.parent.name == ".abra":
        try:
            os.chmod(cfg_path.parent, 0o700)
        except OSError:
            pass

    lock_path = cfg_path.parent / f".{cfg_path.name}.lock"
    with lock_path.open("a+") as lock_fh:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
        try:
            raw = _read_raw_toml(cfg_path, strict=True)
            stt_sec = raw.get("stt")
            existing = str(stt_sec.get("adapter", "")).strip() if isinstance(stt_sec, dict) else ""
            if existing:
                return False, existing
            if expected_model:
                persisted_model = (
                    str(stt_sec.get("model", "")).strip() if isinstance(stt_sec, dict) else ""
                ) or DEFAULT_STT_MODEL
                if persisted_model != expected_model.strip():
                    return False, existing
            if not isinstance(stt_sec, dict):
                stt_sec = {}
                raw["stt"] = stt_sec
            clean = str(adapter_path).strip()
            stt_sec["adapter"] = clean
            text = _dump_toml(raw)
            tmp = cfg_path.parent / f".{cfg_path.name}.{os.getpid()}.{uuid.uuid4().hex[:8]}.tmp"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    fh.write(text)
                    fh.flush()
                    os.fsync(fh.fileno())
                os.chmod(tmp, 0o600)
                os.replace(tmp, cfg_path)
            except Exception:
                tmp.unlink(missing_ok=True)
                raise
            return True, clean
        finally:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)


def sanitized_config_dict(cfg: AbraConfig, *, config_path: Path | None = None) -> dict:
    """Return secret-free snake_case persisted config snapshot for Settings UI.

    Reads persisted TOML flags (not `as_minimal()`-masked effective values) so
    toggling Minimal mode off never overwrites the user's saved feature settings.
    """
    cfg_path = (config_path or DEFAULT_CONFIG_PATH).expanduser()
    raw = _read_raw_toml(cfg_path)
    s = raw.get("stt") if isinstance(raw.get("stt"), dict) else {}
    r = raw.get("repair") if isinstance(raw.get("repair"), dict) else {}
    c = raw.get("context") if isinstance(raw.get("context"), dict) else {}
    m = raw.get("memory") if isinstance(raw.get("memory"), dict) else {}
    ln = raw.get("learning") if isinstance(raw.get("learning"), dict) else {}

    def _tb(tbl: dict, key: str, default: bool) -> bool:
        val = tbl.get(key)
        return val if isinstance(val, bool) else default

    stt_backend = str(s.get("backend", cfg.stt.backend))
    stt_model = str(s.get("model", _default_model_for_backend(stt_backend)))
    stt_language = str(s.get("language", cfg.stt.language))
    stt_adapter = str(s.get("adapter", cfg.stt.adapter))
    stt_keep_warm = _tb(s, "keep_warm", True)

    rep_enabled = _tb(r, "enabled", False)
    rep_provider = str(r.get("provider", "none"))
    if rep_provider == "groq":
        default_rep_model = DEFAULT_GROQ_REPAIR_MODEL
    elif rep_provider == "gemini":
        default_rep_model = DEFAULT_REPAIR_MODEL
    elif rep_provider == "anthropic":
        default_rep_model = "claude-haiku-4-5-20251001"
    else:
        default_rep_model = ""
    rep_model = str(r.get("model", default_rep_model))
    raw_base_url = str(r.get("base_url", ""))
    legacy_groq_custom_url = rep_provider == "groq" and bool(raw_base_url.strip()) and not is_official_groq_url(raw_base_url)
    rep_base_url = raw_base_url if rep_provider == "openai_compat" else ""
    rep_api_key = "" if legacy_groq_custom_url else str(r.get("api_key", ""))
    rep_fb_provider = str(r.get("fallback_provider", ""))
    rep_fb_model = str(r.get("fallback_model", ""))
    rep_fb_key = str(r.get("fallback_api_key", ""))
    rep_fb_url = str(r.get("fallback_base_url", "")) if rep_fb_provider == "openai_compat" else ""

    adapters_dir = ABRA_HOME / "adapters"
    active_link = adapters_dir / "active"
    prev_link = adapters_dir / "previous"
    active_name = ""
    if active_link.exists():
        try:
            active_name = active_link.resolve().name
        except OSError:
            active_name = active_link.name

    has_repair_key = (
        False
        if legacy_groq_custom_url
        else bool(resolve_api_key(rep_provider, rep_api_key, base_url=rep_base_url))
    )
    has_fallback_key = bool(
        rep_fb_provider and resolve_api_key(rep_fb_provider, rep_fb_key, base_url=rep_fb_url)
    )
    teacher_provider = str(ln.get("teacher_provider", "gemini"))
    teacher_api_key = str(ln.get("teacher_api_key", ""))
    has_teacher_key = bool(resolve_api_key(teacher_provider, teacher_api_key))
    return {
        "config_path": str(cfg_path),
        "minimal": _tb(raw, "minimal", False),
        "stt_backend": stt_backend,
        "stt_model": stt_model,
        "stt_language": stt_language,
        "stt_adapter": stt_adapter,
        "stt_keep_warm": stt_keep_warm,
        "repair_enabled": rep_enabled,
        "repair_provider": rep_provider,
        "repair_model": rep_model,
        "repair_base_url": _redact_url(rep_base_url),
        "repair_style": (
            str(r.get("style", "faithful")).strip().lower()
            if str(r.get("style", "faithful")).strip().lower() in VALID_REPAIR_STYLES
            else "faithful"
        ),
        "repair_fallback_provider": rep_fb_provider,
        "repair_fallback_model": rep_fb_model,
        "has_repair_api_key": has_repair_key,
        "has_fallback_api_key": has_fallback_key,
        "has_teacher_api_key": has_teacher_key,
        "context_enabled": _tb(c, "enabled", True),
        "include_screen_lines": _tb(c, "include_screen_lines", False),
        "memory_enabled": _tb(m, "enabled", True),
        "edit_watcher_enabled": _tb(ln, "edit_watcher", True),
        "auto_teacher_enabled": _tb(ln, "auto_teacher", False),
        "auto_finetune_enabled": _tb(ln, "auto_finetune", False),
        "active_adapter_exists": active_link.exists(),
        "active_adapter_name": active_name,
        "previous_adapter_exists": prev_link.exists(),
    }
