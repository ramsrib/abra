"""Live context collection for dictation repair and edit tracking.

Primary source: Temple's Unix control socket (`control.sock`, ~2ms round-trip),
which reports the currently focused tab (`id`, `cli`, `project`, `title`, `host`).
Crucially, Temple context is ONLY captured when Temple is actually the frontmost
macOS application, so dictating into another app (Mail, Slack, browser) never
leaks a background Temple session to cloud repair or arms a wrong edit watch.
"""

from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Callable, Protocol, runtime_checkable

from .config import ContextConfig, DEFAULT_TEMPLE_SOCKET

TEMPLE_PROTOCOL_VERSION = 6
# The first protocol with `sessions.focused` (Temple 0.20.4).
_FOCUSED_MIN_VERSION = 5
_SOCKET_TIMEOUT_S = 0.15
_GIT_CACHE_TTL_S = 15.0
_TAIL_BYTES = 32_768
_USER_REQ_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.DOTALL)
_TEMPLE_BUNDLE_IDS = frozenset({"com.sriramb.temple", "com.sriramb.temple.demo"})
_TEMPLE_APP_NAMES = frozenset({"temple", "templedemo", "temple-app"})


def is_temple_frontmost() -> bool:
    """Return True iff Temple is currently the frontmost macOS app (~17ms)."""
    try:
        front = subprocess.check_output(["lsappinfo", "front"], text=True, timeout=0.25).strip()
        if not front:
            return False
        info = subprocess.check_output(
            ["lsappinfo", "info", "-only", "bundleid", "-only", "name", front],
            text=True, timeout=0.25,
        )
    except (OSError, subprocess.SubprocessError):
        return False

    m_bid = re.search(r'bundleID="([^"]+)"', info)
    if m_bid and m_bid.group(1).lower() in _TEMPLE_BUNDLE_IDS:
        return True
    first_line = info.splitlines()[0] if info else ""
    m_name = re.match(r'^"([^"]+)"', first_line.strip())
    if m_name and m_name.group(1).lower() in _TEMPLE_APP_NAMES:
        return True
    return False


@dataclass(frozen=True)
class ContextSnapshot:
    source: str = "temple"
    session_id: str = ""
    cli: str = ""
    host: str = ""
    project: str = ""
    title: str = ""
    recent_files: list[str] = field(default_factory=list)
    recent_turns: list[str] = field(default_factory=list)
    screen_lines: list[str] = field(default_factory=list)
    transcript_path: str = ""

    def to_dict(self) -> dict:
        return asdict(self)

    def to_persisted_dict(self) -> dict:
        """Metadata-only snapshot safe to store in clips.db (omits raw screen_lines)."""
        d = asdict(self)
        d.pop("screen_lines", None)
        return d

    def format_for_prompt(self, max_chars: int = 1200) -> str:
        parts: list[str] = []
        if self.source == "temple":
            parts.append("app=Temple (macOS terminal app for AI coding sessions)")
        if self.project:
            proj_name = Path(self.project).name or self.project
            parts.append(f"project={proj_name} ({self.project})")
        if self.cli:
            parts.append(f"cli={self.cli}")
        if self.title:
            parts.append(f"session_title={self.title!r}")
        if self.recent_files:
            parts.append("recent_files=" + ", ".join(self.recent_files[:12]))
        header = " | ".join(parts)
        blocks: list[str] = [header] if header else []
        if self.screen_lines:
            # The screen gets what the header leaves, and keeps its end: the
            # newest lines, nearest the cursor, are the ones worth having.
            label = "Visible terminal screen:\n"
            room = max_chars - (len(header) + 1 if header else 0) - len(label)
            lines = "\n".join(self.screen_lines[-12:])
            if room > 0:
                blocks.append(label + lines[-room:])
        elif self.recent_turns:
            turns_block = "\n".join(f"- {t}" for t in self.recent_turns[-3:])
            blocks.append(f"Recent session context:\n{turns_block}")
        return "\n".join(blocks)[:max_chars]


@runtime_checkable
class ContextProvider(Protocol):
    def capture(self) -> ContextSnapshot | None: ...


class NullContextProvider:
    """Zero-overhead no-op provider for minimal mode or tests."""

    def capture(self) -> ContextSnapshot | None:
        return None


def _encode_claude_project(project_dir: str) -> str:
    return re.sub(r"[^A-Za-z0-9-]", "-", project_dir)


def resolve_transcript_path(
    *,
    session_id: str,
    cli: str,
    project: str = "",
    host: str = "",
    claude_root: Path | None = None,
    agy_root: Path | None = None,
    codex_root: Path | None = None,
) -> Path | None:
    """Locate the local transcript file for a Temple session, if it exists."""
    if not session_id or host:
        return None

    cli_low = (cli or "").lower()
    if cli_low == "claude":
        root = claude_root or (Path.home() / ".claude" / "projects")
        if project:
            direct = root / _encode_claude_project(project) / f"{session_id}.jsonl"
            if direct.exists():
                return direct
        if root.exists():
            for match in root.glob(f"*/{session_id}.jsonl"):
                return match
        return None

    if cli_low in ("antigravity", "agy"):
        root = agy_root or (Path.home() / ".gemini" / "antigravity-cli" / "brain")
        cand = root / session_id / ".system_generated" / "logs" / "transcript.jsonl"
        return cand if cand.exists() else None

    if cli_low == "codex":
        root = codex_root or (Path.home() / ".codex" / "sessions")
        if root.exists():
            for match in root.rglob(f"*{session_id}*.jsonl"):
                return match
        return None

    return None


def _extract_text_from_jsonl_record(rec: dict, cli: str) -> tuple[str, str] | None:
    """Return `(role, text)` from a single transcript JSONL record, or None."""
    cli_low = (cli or "").lower()

    if cli_low == "claude":
        rtype = rec.get("type")
        if rtype not in ("user", "assistant"):
            return None
        msg = rec.get("message") or {}
        role = msg.get("role", rtype)
        content = msg.get("content", "")
        if isinstance(content, list):
            texts = [
                p.get("text", "")
                for p in content
                if isinstance(p, dict) and p.get("type") == "text"
            ]
            text = " ".join(t.strip() for t in texts if t and t.strip())
        else:
            text = str(content).strip()
        return (role, text) if text else None

    if cli_low in ("antigravity", "agy"):
        rtype = str(rec.get("type") or "")
        source = str(rec.get("source") or "")
        # Native agy transcript.jsonl format: USER_INPUT + PLANNER_RESPONSE
        if rtype == "USER_INPUT" and source == "USER_EXPLICIT":
            raw = str(rec.get("content") or "")
            matches = _USER_REQ_RE.findall(raw)
            text = "\n".join(m.strip() for m in matches if m.strip()) if matches else raw.strip()
            return ("user", text) if text else None
        if rtype == "PLANNER_RESPONSE" and source == "MODEL":
            text = str(rec.get("content") or "").strip()
            return ("assistant", text) if text else None
        # Fallback for simplified role/content records
        role = rec.get("role") or ""
        if role in ("user", "assistant", "model"):
            text = str(rec.get("text") or rec.get("content") or "").strip()
            if text:
                return ("assistant" if role == "model" else role, text)
        return None

    if cli_low == "codex":
        rtype = rec.get("type")
        payload = rec.get("payload") or {}
        # Genuine Codex user submissions live in event_msg/user_message (never
        # injected response_item/message role=user system context blocks).
        if rtype == "event_msg" and payload.get("type") == "user_message":
            text = str(payload.get("message") or "").strip()
            return ("user", text) if text else None
        if rtype == "response_item" and payload.get("type") == "message":
            role = payload.get("role", "")
            if role != "assistant":
                return None
            parts = payload.get("content") or []
            texts = [
                p.get("text", "")
                for p in parts
                if isinstance(p, dict) and p.get("type") in ("output_text", "text")
            ]
            text = " ".join(t.strip() for t in texts if t and t.strip())
            return ("assistant", text) if text else None

    return None


def read_transcript_turns_with_offsets(
    path: Path,
    cli: str,
    *,
    since_offset: int = 0,
    max_turn_chars: int = 0,
) -> list[tuple[str, str, int]]:
    """Read `(role, text, end_byte_offset)` turns written after `since_offset`."""
    try:
        size = path.stat().st_size
        start = min(max(since_offset, 0), size)
        with path.open("rb") as f:
            f.seek(start)
            raw = f.read()
    except OSError:
        return []

    turns: list[tuple[str, str, int]] = []
    pos = start
    for raw_line in raw.splitlines(keepends=True):
        pos += len(raw_line)
        line = raw_line.decode("utf-8", errors="ignore").strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(rec, dict):
            continue
        extracted = _extract_text_from_jsonl_record(rec, cli)
        if extracted:
            role, text = extracted
            clean = " ".join(text.split())
            if max_turn_chars and len(clean) > max_turn_chars:
                clean = clean[:max_turn_chars] + "…"
            turns.append((role, clean, pos))
    return turns


def read_transcript_turns(
    path: Path,
    cli: str,
    *,
    max_turns: int = 3,
    max_turn_chars: int = 240,
    since_offset: int | None = None,
) -> list[tuple[str, str]]:
    """Read `(role, text)` turns from a JSONL transcript file.

    When `since_offset` is provided, reads all complete lines written after that
    byte offset in chronological order (set `max_turns=0` to return all of them).
    """
    try:
        size = path.stat().st_size
        with path.open("rb") as f:
            if since_offset is not None:
                f.seek(min(since_offset, size))
                raw = f.read()
            else:
                start = max(0, size - _TAIL_BYTES)
                f.seek(start)
                raw = f.read()
                if start > 0:
                    nl = raw.find(b"\n")
                    raw = raw[nl + 1:] if nl != -1 else b""
    except OSError:
        return []

    turns: list[tuple[str, str]] = []
    for line in raw.decode("utf-8", errors="ignore").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(rec, dict):
            continue
        extracted = _extract_text_from_jsonl_record(rec, cli)
        if extracted:
            role, text = extracted
            clean = " ".join(text.split())
            if max_turn_chars and len(clean) > max_turn_chars:
                clean = clean[:max_turn_chars] + "…"
            turns.append((role, clean))

    return turns[-max_turns:] if max_turns else turns


class TempleContextProvider:
    """Reads focused session context from Temple's local control socket when Temple is frontmost."""

    def __init__(
        self,
        socket_path: Path = DEFAULT_TEMPLE_SOCKET,
        *,
        include_git_files: bool = True,
        include_recent_turns: bool = True,
        include_screen_lines: bool = False,
        frontmost_checker: Callable[[], bool] = is_temple_frontmost,
    ):
        self._socket_path = socket_path
        self._include_git_files = include_git_files
        self._include_recent_turns = include_recent_turns
        self._include_screen_lines = include_screen_lines
        self._frontmost_checker = frontmost_checker
        self._git_cache: dict[str, tuple[float, list[str]]] = {}

    def _send_control(self, payload: dict, version: int = TEMPLE_PROTOCOL_VERSION) -> dict | None:
        if not self._socket_path.exists():
            return None
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(_SOCKET_TIMEOUT_S)
        try:
            sock.connect(str(self._socket_path))
            req = json.dumps({"version": version, **payload}) + "\n"
            sock.sendall(req.encode("utf-8"))
            chunks: list[bytes] = []
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                chunks.append(chunk)
                if b"\n" in chunk:
                    break
        except OSError:
            return None
        finally:
            sock.close()

        raw = b"".join(chunks).split(b"\n", 1)[0]
        if not raw:
            return None
        try:
            return json.loads(raw.decode("utf-8"))
        except json.JSONDecodeError:
            return None

    def _query_focused_context(self, screen: bool) -> tuple[dict | None, list[str], str]:
        """Ask Temple for the session whose terminal has the keyboard
        (`sessions.focused`), with the lines it shows when `screen`. Temple
        answers `not_found` while a field, a sheet or an overlay has the
        keyboard: then there is no session to use. A Temple on protocol 5
        is asked again in 5 (`sessions.focused` is unchanged there; 6 only
        added fields). Only a Temple that does not know the command
        (`invalid`: older) is asked for its session list instead."""
        resp = self._send_control({"command": "sessions.focused", "screen": screen})
        version = resp.get("version") if isinstance(resp, dict) else None
        if (isinstance(version, int) and _FOCUSED_MIN_VERSION <= version < TEMPLE_PROTOCOL_VERSION
                and isinstance(resp.get("error"), dict)):
            resp = self._send_control({"command": "sessions.focused", "screen": screen}, version=version)
        if not isinstance(resp, dict):
            return None, [], ""
        sess = resp.get("session")
        if isinstance(sess, dict):
            lines = [str(x) for x in (resp.get("screen_lines") or []) if str(x).strip()] if screen else []
            return sess, lines, str(sess.get("transcript") or "")
        err = resp.get("error")
        if not (isinstance(err, dict) and err.get("code") == "invalid"):
            return None, [], ""

        version = resp.get("version")
        resp = self._send_control(
            {"command": "sessions.ls"},
            version=version if isinstance(version, int) else TEMPLE_PROTOCOL_VERSION,
        )
        if isinstance(resp, dict):
            for sess in resp.get("sessions", []) or []:
                if isinstance(sess, dict) and sess.get("focused"):
                    return sess, [], ""
        return None, [], ""

    def focused_session(self) -> ContextSnapshot | None:
        """Only which session has the keyboard: no screen, files or turns.
        Enough to check, after a paste, that it went where it was meant to."""
        if not self._socket_path.exists() or not self._frontmost_checker():
            return None
        sess, _, _ = self._query_focused_context(screen=False)
        if not sess:
            return None
        return ContextSnapshot(
            source="temple",
            session_id=str(sess.get("id") or ""),
            cli=str(sess.get("cli") or ""),
            host=str(sess.get("host") or ""),
            project=str(sess.get("project") or ""),
            title=str(sess.get("title") or ""),
        )

    def _recent_git_files(self, project_dir: str) -> list[str]:
        if not project_dir or not os.path.isdir(project_dir):
            return []
        now = time.monotonic()
        cached = self._git_cache.get(project_dir)
        if cached and now - cached[0] < _GIT_CACHE_TTL_S:
            return cached[1]
        try:
            out = subprocess.run(
                ["git", "-C", project_dir, "status", "--porcelain"],
                capture_output=True, text=True, timeout=0.12,
            )
            if out.returncode != 0:
                return []
            files = []
            for ln in out.stdout.splitlines():
                if len(ln) > 3:
                    files.append(Path(ln[3:].strip()).name)
            uniq = list(dict.fromkeys(files))[:12]
        except (OSError, subprocess.SubprocessError):
            uniq = []
        self._git_cache[project_dir] = (now, uniq)
        return uniq

    def capture(self) -> ContextSnapshot | None:
        if not self._socket_path.exists():
            return None
        if not self._frontmost_checker():
            return None
        sess, screen_lines, temple_tx = self._query_focused_context(screen=self._include_screen_lines)
        if not sess:
            return None

        sid = str(sess.get("id") or "")
        cli = str(sess.get("cli") or "")
        host = str(sess.get("host") or "")
        project = str(sess.get("project") or "")
        title = str(sess.get("title") or "")

        recent_files = (
            self._recent_git_files(project)
            if self._include_git_files and not host
            else []
        )

        transcript: Path | None = None
        if temple_tx and not host and Path(temple_tx).exists():
            transcript = Path(temple_tx)
        else:
            transcript = resolve_transcript_path(
                session_id=sid, cli=cli, project=project, host=host
            )
        recent_turns: list[str] = []
        if self._include_recent_turns and not screen_lines and transcript is not None:
            turns = read_transcript_turns(transcript, cli, max_turns=3, max_turn_chars=220)
            recent_turns = [f"{role}: {txt}" for role, txt in turns]

        return ContextSnapshot(
            source="temple",
            session_id=sid,
            cli=cli,
            host=host,
            project=project,
            title=title,
            recent_files=recent_files,
            recent_turns=recent_turns,
            screen_lines=screen_lines,
            transcript_path=str(transcript) if transcript else "",
        )


def create_context_provider(config: ContextConfig) -> ContextProvider:
    if not config.enabled:
        return NullContextProvider()
    return TempleContextProvider(
        socket_path=config.temple_socket,
        include_git_files=config.include_git_files,
        include_recent_turns=config.include_recent_turns,
        include_screen_lines=config.include_screen_lines,
    )
