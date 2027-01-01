"""Autonomous in-app background learning scheduler (`auto_teacher` + `auto_finetune`).

Design invariants:
- Opt-in by default (`auto_teacher = false`, `auto_finetune = false`); disabled
  completely in `minimal` mode.
- Zero live-dictation impact: never holds `Engine._lock` during network calls or
  training, re-checks idle/busy state right before spawning, and runs MLX LoRA
  fine-tuning in a separate `nice -n 15` process group (`start_new_session=True`)
  under a hard watchdog.
- Zero zombies / orphans: every timeout or engine shutdown terminates the entire
  child process group (`os.killpg(pgid, SIGTERM)` -> grace -> `SIGKILL` until
  the whole group is gone, even if the leader exited and descendants remain) and
  captures child stdout/stderr to private `0600` temp files (never blocking on
  pipe EOF).
- Cross-process coordination: `fcntl.flock` locks serialize shared state merges
  (`learning_state.json`), prevent duplicate concurrent teacher runs on the same
  corpus (`.teacher.lock`), and `abra-finetune` holds `.finetune.lock`.
- Secret-safe diagnostics: sanitizes error codes/logs before persisting to
  `~/.abra/learning_state.json` or `~/Library/Logs/abra-finetune.log`.
"""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path
from typing import Callable

from .config import ABRA_HOME, LearningConfig
from .eval import export_verified_dataset
from .lora import DEFAULT_ADAPTERS_DIR
from .memory import CorrectionMemory
from .memory_audit import (
    DEFAULT_MEMORY_AUDIT_LOG_PATH,
    MemoryAuditConfigError,
    create_memory_auditor,
    run_memory_audit,
)
from .repair import safe_error_summary
from .store import Store, iso
from .teacher import (
    TeacherConfigError,
    create_decision_gate,
    create_teacher,
    run_teacher_batch,
)

DEFAULT_LEARNING_STATE_PATH = ABRA_HOME / "learning_state.json"
DEFAULT_FINETUNE_LOG_PATH = Path.home() / "Library" / "Logs" / "abra-finetune.log"

_FINETUNE_LOG_MAX_BYTES = 512 * 1024
_FINETUNE_LOG_KEEP_BYTES = 256 * 1024
_DEFAULT_POLL_S = 60.0
_DEFAULT_TEACHER_IDLE_S = 60.0
_DEFAULT_FINETUNE_IDLE_S = 600.0
_DEFAULT_FINETUNE_TIMEOUT_S = 900.0
_DEFAULT_TEACHER_MIN_CLIPS = 5
_DEFAULT_FINETUNE_MIN_CLIPS = 50

_SECRET_SCRUB_RE = re.compile(
    r"(?i)(Bearer\s+[A-Za-z0-9._\-+/=]+|"
    r"[?&][^&\s]+|"
    r"\b(?:AIza[A-Za-z0-9_\-]{12,}|gsk_[A-Za-z0-9]{12,}|sk-[A-Za-z0-9_\-]{12,})\b)"
)


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def _scrub_log_text(text: str) -> str:
    return _SECRET_SCRUB_RE.sub("[REDACTED]", text)


def is_on_ac_power() -> bool:
    """True when macOS reports AC power (conservatively False on error/battery)."""
    try:
        out = subprocess.check_output(
            ["pmset", "-g", "ps"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=3.0,
        )
        return "AC Power" in out
    except Exception:
        return False


def is_memory_pressure_normal() -> bool:
    """True when macOS VM memory pressure level is normal (1)."""
    try:
        out = subprocess.check_output(
            ["sysctl", "-n", "kern.memorystatus_vm_pressure_level"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
        ).strip()
        return out == "1"
    except Exception:
        return False


def _trim_log_file(log_path: Path) -> None:
    """Keep the finetune log bounded so it never grows without limit."""
    try:
        if not log_path.is_file():
            return
        size = log_path.stat().st_size
        if size <= _FINETUNE_LOG_MAX_BYTES:
            return
        with log_path.open("rb") as fh:
            fh.seek(max(0, size - _FINETUNE_LOG_KEEP_BYTES))
            tail = fh.read()
        tmp = log_path.parent / f".{log_path.name}.{os.getpid()}.tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "wb") as out:
                out.write(b"--- log trimmed ---\n")
                out.write(tail)
                out.flush()
            os.chmod(tmp, 0o600)
            os.replace(tmp, log_path)
        except Exception:
            tmp.unlink(missing_ok=True)
    except OSError:
        pass


def _process_group_alive(pgid: int) -> bool:
    """True if at least one process in `pgid` still exists (even after leader exit)."""
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def terminate_process_group(
    proc: subprocess.Popen,
    *,
    pgid: int | None = None,
    grace_s: float = 5.0,
) -> None:
    """Terminate an entire subprocess group (leader + descendants) and reap cleanly."""
    target_pgid = pgid if pgid is not None else proc.pid

    # Always reap leader if already exited, then still check if descendants survive in target_pgid.
    if proc.poll() is not None:
        try:
            proc.wait(timeout=1.0)
        except Exception:
            pass

    if not _process_group_alive(target_pgid) and proc.poll() is not None:
        return

    try:
        os.killpg(target_pgid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    except OSError:
        if proc.poll() is None:
            try:
                proc.terminate()
            except OSError:
                pass

    deadline = time.monotonic() + max(0.2, grace_s)
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            try:
                proc.wait(timeout=0.1)
            except Exception:
                pass
        if proc.poll() is not None and not _process_group_alive(target_pgid):
            return
        time.sleep(0.05)

    if _process_group_alive(target_pgid) or proc.poll() is None:
        try:
            os.killpg(target_pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except OSError:
            if proc.poll() is None:
                try:
                    proc.kill()
                except OSError:
                    pass

    try:
        proc.wait(timeout=5.0)
    except Exception:
        pass
    # Wait briefly for kernel cleanup of SIGKILLed descendants.
    kill_deadline = time.monotonic() + 2.0
    while time.monotonic() < kill_deadline and _process_group_alive(target_pgid):
        time.sleep(0.05)


@contextlib.contextmanager
def _try_nonblocking_flock(lock_path: Path):
    """Try to acquire a non-blocking cross-process flock; yields True if acquired else False."""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        os.chmod(lock_path, 0o600)
    except OSError:
        pass
    fh = os.fdopen(fd, "a+")
    acquired = False
    try:
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            acquired = True
        except BlockingIOError:
            acquired = False
        yield acquired
    finally:
        if acquired:
            try:
                fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
        fh.close()


class LearningScheduler:
    """Idle-gated background scheduler for Shadow Teacher and on-device LoRA fine-tuning."""

    def __init__(
        self,
        *,
        store: Store | None,
        learning_config: LearningConfig,
        vocab_provider: Callable[[], list[str]],
        last_activity_fn: Callable[[], float],
        is_busy_fn: Callable[[], bool] = lambda: False,
        config_path: Path | None = None,
        model_id: str = "",
        backend_name: str = "",
        state_path: Path = DEFAULT_LEARNING_STATE_PATH,
        adapters_dir: Path = DEFAULT_ADAPTERS_DIR,
        finetune_log_path: Path = DEFAULT_FINETUNE_LOG_PATH,
        on_update: Callable[[dict], None] | None = None,
        on_adapter_promoted: Callable[[str], None] | None = None,
        ac_power_fn: Callable[[], bool] = is_on_ac_power,
        memory_ok_fn: Callable[[], bool] = is_memory_pressure_normal,
        finetune_cmd_builder: Callable[[Path, Path], list[str]] | None = None,
        teacher_factory: Callable[[LearningConfig], object] | None = None,
        gate_factory: Callable[[LearningConfig], object | None] | None = None,
        memory: CorrectionMemory | None = None,
        memory_auditor_factory: Callable[[LearningConfig], object | None] | None = None,
        memory_audit_log_path: Path = DEFAULT_MEMORY_AUDIT_LOG_PATH,
        poll_s: float = _DEFAULT_POLL_S,
        teacher_idle_s: float = _DEFAULT_TEACHER_IDLE_S,
        finetune_idle_s: float = _DEFAULT_FINETUNE_IDLE_S,
        finetune_timeout_s: float = _DEFAULT_FINETUNE_TIMEOUT_S,
        teacher_min_clips: int = _DEFAULT_TEACHER_MIN_CLIPS,
        finetune_min_clips: int = _DEFAULT_FINETUNE_MIN_CLIPS,
    ):
        self._store = store
        self._config = learning_config
        self._vocab_provider = vocab_provider
        self._last_activity_fn = last_activity_fn
        self._is_busy_fn = is_busy_fn
        self._config_path = config_path
        self._model_id = (model_id or "").strip()
        self._backend_name = (backend_name or "").strip().lower()
        self._state_path = state_path.expanduser()
        self._adapters_dir = adapters_dir.expanduser().resolve()
        self._finetune_log_path = finetune_log_path.expanduser()
        self._on_update = on_update
        self._on_adapter_promoted = on_adapter_promoted
        self._ac_power_fn = ac_power_fn
        self._memory_ok_fn = memory_ok_fn
        self._finetune_cmd_builder = finetune_cmd_builder or self._default_finetune_cmd
        self._teacher_factory = teacher_factory or create_teacher
        self._gate_factory = gate_factory or create_decision_gate
        self._memory = memory
        self._memory_auditor_factory = memory_auditor_factory or create_memory_auditor
        self._memory_audit_log_path = memory_audit_log_path.expanduser()
        self._poll_s = max(0.05, float(poll_s))
        self._teacher_idle_s = max(0.0, float(teacher_idle_s))
        self._finetune_idle_s = max(0.0, float(finetune_idle_s))
        self._finetune_timeout_s = max(0.5, float(finetune_timeout_s))
        self._teacher_min_clips = max(1, int(teacher_min_clips))
        self._finetune_min_clips = max(1, int(finetune_min_clips))

        self._stop_event = threading.Event()
        self._stop_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._teacher_lock = threading.Lock()
        self._finetune_lock = threading.Lock()
        self._memory_audit_lock = threading.Lock()
        # Single lifecycle lock coordinating shutdown flag, worker registration,
        # subprocess spawn, and active-proc publication so shutdown can never miss
        # a concurrent trainer launch. `_reap_lock` serializes termination + reaping.
        self._lifecycle_lock = threading.Lock()
        self._reap_lock = threading.Lock()
        self._stopped = False
        self._active_proc: tuple[subprocess.Popen, int] | None = None

        self._thread: threading.Thread | None = None
        self._worker_threads: set[threading.Thread] = set()
        self._teacher_running = False
        self._finetune_running = False
        self._memory_audit_running = False
        self._last_memory_audit_dropped: list[dict] = []
        self._teacher_backoff_mult = 1
        self._state: dict = self._read_state_from_disk()
        self._started = False

    def is_finetune_supported(self) -> bool:
        """True when the running engine uses a local Cohere model that supports MLX LoRA."""
        if self._backend_name and self._backend_name != "cohere":
            return False
        if self._model_id and "cohere" not in self._model_id.lower():
            return False
        return True

    def _default_finetune_cmd(self, clips_dir: Path, adapters_dir: Path) -> list[str]:
        cmd = [
            sys.executable,
            "-m",
            "abra.cli.finetune",
            "--clips-dir",
            str(clips_dir),
            "--adapters-dir",
            str(adapters_dir),
            "--min-clips",
            str(self._finetune_min_clips),
            "--json",
        ]
        if self._config_path is not None:
            cmd.extend(["--config", str(self._config_path)])
        if self._model_id:
            cmd.extend(["--model", self._model_id])
        nice_bin = shutil.which("nice") or "/usr/bin/nice"
        if Path(nice_bin).exists():
            return [nice_bin, "-n", "15", *cmd]
        return cmd

    def _default_state(self) -> dict:
        return {
            "teacher_last_run_at": "",
            "teacher_last_run_ts": 0.0,
            "teacher_last_status": "idle",
            "teacher_last_error": "",
            "teacher_paused": False,
            "teacher_last_processed": 0,
            "teacher_last_agreed": 0,
            "teacher_last_flagged": 0,
            "teacher_last_noise": 0,
            "finetune_last_run_at": "",
            "finetune_last_run_ts": 0.0,
            "finetune_last_status": "idle",
            "finetune_last_error": "",
            "finetune_last_verified_count": 0,
            "finetune_last_wer_before": None,
            "finetune_last_wer_after": None,
            "finetune_promoted": False,
            "finetune_log_path": str(self._finetune_log_path),
            "memory_audit_last_run_at": "",
            "memory_audit_last_run_ts": 0.0,
            "memory_audit_last_status": "idle",
            "memory_audit_last_error": "",
            "memory_audit_last_dry_run": False,
            "memory_audit_last_checked": 0,
            "memory_audit_last_proposed": 0,
            "memory_audit_last_removed": 0,
            "memory_audit_log_path": str(self._memory_audit_log_path),
        }

    def _read_state_from_disk(self) -> dict:
        base = self._default_state()
        if not self._state_path.is_file():
            return base
        try:
            loaded = json.loads(self._state_path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                for k in base:
                    if k in loaded:
                        base[k] = loaded[k]
        except (OSError, json.JSONDecodeError):
            pass
        base["finetune_log_path"] = str(self._finetune_log_path)
        base["memory_audit_log_path"] = str(self._memory_audit_log_path)
        return base

    def _merge_and_save_state(self, patch: dict) -> dict:
        """Cross-process flock-serialized read-merge-atomic-write of learning_state.json."""
        self._state_path.parent.mkdir(parents=True, exist_ok=True)
        if self._state_path.parent.name == ".abra":
            try:
                os.chmod(self._state_path.parent, 0o700)
            except OSError:
                pass
        lock_path = self._state_path.parent / f".{self._state_path.name}.lock"
        with self._state_lock:
            fd_l = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
            try:
                os.chmod(lock_path, 0o600)
            except OSError:
                pass
            with os.fdopen(fd_l, "a+") as lfh:
                fcntl.flock(lfh.fileno(), fcntl.LOCK_EX)
                try:
                    merged = self._read_state_from_disk()
                    merged.update(patch)
                    payload = json.dumps(merged, indent=2, allow_nan=False) + "\n"
                    tmp = (
                        self._state_path.parent
                        / f".{self._state_path.name}.{os.getpid()}.{uuid.uuid4().hex[:8]}.tmp"
                    )
                    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                    try:
                        with os.fdopen(fd, "w", encoding="utf-8") as fh:
                            fh.write(payload)
                            fh.flush()
                            os.fsync(fh.fileno())
                        os.chmod(tmp, 0o600)
                        os.replace(tmp, self._state_path)
                    except Exception:
                        tmp.unlink(missing_ok=True)
                        raise
                    self._state = merged
                    return dict(merged)
                finally:
                    try:
                        fcntl.flock(lfh.fileno(), fcntl.LOCK_UN)
                    except OSError:
                        pass

    def snapshot(self) -> dict:
        """Return a snake_case snapshot of persisted + live learning scheduler state."""
        with self._state_lock:
            disk = self._read_state_from_disk()
            self._state = disk
            snap = dict(disk)
            snap["teacher_running"] = self._teacher_running
            snap["finetune_running"] = self._finetune_running
            snap["memory_audit_running"] = self._memory_audit_running
            snap["memory_audit_last_items"] = list(self._last_memory_audit_dropped)
        snap["auto_teacher_enabled"] = self._config.auto_teacher
        snap["auto_finetune_enabled"] = self._config.auto_finetune
        snap["auto_memory_audit_enabled"] = (
            self._config.auto_teacher
            and self._config.auto_memory_audit
            and self._config.auto_memory_audit_interval_d > 0
        )
        snap["auto_teacher_interval_h"] = self._config.auto_teacher_interval_h
        snap["auto_finetune_cooldown_h"] = self._config.auto_finetune_cooldown_h
        snap["auto_finetune_min_new_clips"] = self._config.auto_finetune_min_new_clips
        snap["min_clips_for_finetune"] = self._finetune_min_clips
        snap["finetune_supported"] = self.is_finetune_supported()
        if self._store is not None:
            counts = self._store.count_by_status()
            verified = (
                counts.get("user_edit", 0)
                + counts.get("teacher_approved", 0)
                + counts.get("teacher_agreed", 0)
            )
            snap["verified_clips"] = verified
            snap["unreviewed_clips"] = counts.get("pending", 0) + counts.get("unedited_send", 0)
            snap["flagged_count"] = counts.get("flagged", 0)
        else:
            snap["verified_clips"] = 0
            snap["unreviewed_clips"] = 0
            snap["flagged_count"] = 0
        if snap.get("finetune_last_wer_before") is None:
            snap.pop("finetune_last_wer_before", None)
        if snap.get("finetune_last_wer_after") is None:
            snap.pop("finetune_last_wer_after", None)
        return snap

    def _notify(self) -> None:
        cb = self._on_update
        if cb is not None:
            try:
                cb(self.snapshot())
            except Exception as e:
                _log(f"scheduler: update callback failed ({safe_error_summary(e)})")

    def start(self) -> None:
        if self._store is None:
            return
        with self._lifecycle_lock:
            if self._started:
                return
            self._stopped = False
            self._started = True
            self._stop_event.clear()
            self._thread = threading.Thread(
                target=self._loop, daemon=True, name="abra-learning-scheduler"
            )
            self._thread.start()

    def _terminate_active_proc(self, *, grace_s: float) -> None:
        """Single serialized owner for terminating and reaping any active trainer process group."""
        with self._reap_lock:
            with self._lifecycle_lock:
                active = self._active_proc
                self._active_proc = None
            if active is not None:
                proc, pgid = active
                terminate_process_group(proc, pgid=pgid, grace_s=grace_s)

    def stop(self, *, timeout_s: float = 8.0) -> None:
        self._stop_event.set()
        with self._stop_lock:
            with self._lifecycle_lock:
                self._stopped = True
                sched_thread = self._thread
                workers = list(self._worker_threads)
            # Terminate and reap any already-spawned trainer under the single reap owner.
            # Because `_stopped` is already True under `_lifecycle_lock`, no new trainer
            # subprocess or manual worker can be spawned after this point.
            self._terminate_active_proc(grace_s=min(5.0, max(0.5, timeout_s / 2)))
            if sched_thread is not None and sched_thread.is_alive():
                sched_thread.join(timeout=timeout_s)
            for wt in workers:
                if wt.is_alive():
                    wt.join(timeout=timeout_s)
            # Final sweep in case a worker finished right before join.
            self._terminate_active_proc(grace_s=1.0)
            with self._lifecycle_lock:
                self._started = False

    def _spawn_worker(self, name: str, fn: Callable[[], None]) -> bool:
        def _runner() -> None:
            try:
                fn()
            finally:
                with self._lifecycle_lock:
                    self._worker_threads.discard(threading.current_thread())

        with self._lifecycle_lock:
            if self._stopped or self._stop_event.is_set():
                return False
            t = threading.Thread(target=_runner, daemon=True, name=name)
            self._worker_threads.add(t)
            t.start()
            return True

    def trigger_teacher_now(self) -> bool:
        """Start an immediate one-shot teacher pass in the background; False if already running."""
        if self._store is None or self._stop_event.is_set():
            return False
        if not self._teacher_lock.acquire(blocking=False):
            return False
        started = False
        try:
            with self._state_lock:
                self._teacher_running = True
                self._teacher_backoff_mult = 1
            started = self._spawn_worker(
                "abra-teacher-manual",
                lambda: self._execute_teacher_locked(release_lock=True, manual=True),
            )
            if started:
                self._notify()
            return started
        finally:
            if not started:
                with self._state_lock:
                    self._teacher_running = False
                self._teacher_lock.release()
                self._notify()

    def trigger_finetune_now(self) -> bool:
        """Start an immediate one-shot fine-tune pass in the background; False if already running."""
        if self._store is None or self._stop_event.is_set():
            return False
        if not self.is_finetune_supported():
            raise ValueError("voice adaptation requires a local Cohere Transcribe 2.0 model")
        if not self._finetune_lock.acquire(blocking=False):
            return False
        started = False
        try:
            with self._state_lock:
                self._finetune_running = True
            started = self._spawn_worker(
                "abra-finetune-manual",
                lambda: self._execute_finetune_locked(release_lock=True, manual=True),
            )
            if started:
                self._notify()
            return started
        finally:
            if not started:
                with self._state_lock:
                    self._finetune_running = False
                self._finetune_lock.release()
                self._notify()

    def trigger_memory_audit_now(
        self,
        *,
        dry_run: bool = False,
        max_entries: int | None = None,
        model_override: str | None = None,
    ) -> bool:
        """Start an immediate non-blocking memory drift audit in a background worker.

        Returns False if an audit is already running, memory is disabled, or the
        scheduler is stopping. Never blocks the engine stdio loop or live dictation.
        """
        if self._memory is None or self._stop_event.is_set():
            return False
        if not self._memory_audit_lock.acquire(blocking=False):
            return False
        started = False
        try:
            with self._state_lock:
                self._memory_audit_running = True
            started = self._spawn_worker(
                "abra-memory-audit-manual",
                lambda: self._execute_memory_audit_locked(
                    release_lock=True,
                    dry_run=dry_run,
                    max_entries=max_entries,
                    model_override=model_override,
                    manual=True,
                ),
            )
            if started:
                self._notify()
            return started
        finally:
            if not started:
                with self._state_lock:
                    self._memory_audit_running = False
                self._memory_audit_lock.release()
                self._notify()

    def _loop(self) -> None:
        if self._stop_event.wait(min(self._poll_s, 15.0)):
            return
        while not self._stop_event.is_set():
            try:
                self.tick()
            except Exception as e:
                _log(f"scheduler: tick error ({safe_error_summary(e)})")
            if self._stop_event.wait(self._poll_s):
                break

    def tick(self) -> None:
        """Evaluate scheduled teacher and fine-tune triggers once (safe to call in tests)."""
        if self._store is None or self._stop_event.is_set() or self._is_busy_fn():
            return
        now = time.time()
        idle_s = now - self._last_activity_fn()

        if self._should_run_teacher(now, idle_s):
            if self._teacher_lock.acquire(blocking=False):
                with self._state_lock:
                    self._teacher_running = True
                self._notify()
                self._execute_teacher_locked(release_lock=True, manual=False)

        if self._stop_event.is_set() or self._is_busy_fn():
            return

        # Re-measure idle time AFTER any teacher run so resumed dictation defers fine-tuning.
        now_ft = time.time()
        idle_ft_s = now_ft - self._last_activity_fn()
        if self._should_run_finetune(now_ft, idle_ft_s):
            if self._finetune_lock.acquire(blocking=False):
                with self._state_lock:
                    self._finetune_running = True
                self._notify()
                self._execute_finetune_locked(release_lock=True, manual=False)

    def _should_run_teacher(self, now: float, idle_s: float) -> bool:
        if not self._config.auto_teacher or self._store is None:
            return False
        if idle_s < self._teacher_idle_s:
            return False
        disk = self._read_state_from_disk()
        with self._state_lock:
            self._state = disk
            backoff = self._teacher_backoff_mult
        if disk.get("teacher_paused"):
            return False
        last_ts = float(disk.get("teacher_last_run_ts") or 0.0)
        interval_s = min(24.0 * 3600.0, self._config.auto_teacher_interval_h * 3600.0 * backoff)
        if last_ts > 0 and (now - last_ts) < interval_s:
            return False
        candidates = self._store.list_for_teacher(limit=self._teacher_min_clips, include_pending=True)
        return len(candidates) >= self._teacher_min_clips

    def _should_run_finetune(self, now: float, idle_s: float) -> bool:
        if not self._config.auto_finetune or self._store is None or not self.is_finetune_supported():
            return False
        if idle_s < self._finetune_idle_s:
            return False
        disk = self._read_state_from_disk()
        with self._state_lock:
            self._state = disk
        last_ts = float(disk.get("finetune_last_run_ts") or 0.0)
        last_verified = int(disk.get("finetune_last_verified_count") or 0)
        cooldown_s = self._config.auto_finetune_cooldown_h * 3600.0
        if last_ts > 0 and (now - last_ts) < cooldown_s:
            return False
        split = export_verified_dataset(self._store.save_dir)
        if split.total_verified < self._finetune_min_clips or not split.val or not split.train:
            return False
        if last_verified > 0 and (split.total_verified - last_verified) < self._config.auto_finetune_min_new_clips:
            return False
        if not self._ac_power_fn():
            return False
        if not self._memory_ok_fn():
            return False
        return True

    def _execute_teacher_locked(self, *, release_lock: bool, manual: bool) -> None:
        gate = None
        try:
            assert self._store is not None
            lock_path = self._store.save_dir / ".teacher.lock"
            with _try_nonblocking_flock(lock_path) as got_lock:
                if not got_lock:
                    return
                # Keep success AND failure/pause state commits inside the cross-process
                # run lock so a second engine cannot race past an uncommitted failure/pause.
                try:
                    if manual:
                        self._merge_and_save_state({"teacher_paused": False})
                    else:
                        now_chk = time.time()
                        if not self._should_run_teacher(now_chk, now_chk - self._last_activity_fn()):
                            return
                    teacher = self._teacher_factory(self._config)
                    gate = self._gate_factory(self._config)
                    vocab = self._vocab_provider()
                    items = run_teacher_batch(
                        self._store,
                        teacher,
                        gate=gate,
                        limit=self._config.auto_teacher_batch,
                        include_pending=True,
                        vocab_terms=vocab,
                    )
                    now = time.time()
                    agreed = sum(1 for i in items if i.status == "teacher_agreed")
                    flagged = sum(1 for i in items if i.status == "flagged")
                    noise = sum(1 for i in items if i.status == "noise")
                    with self._state_lock:
                        self._teacher_backoff_mult = 1
                    self._merge_and_save_state({
                        "teacher_last_run_at": iso(now) or "",
                        "teacher_last_run_ts": now,
                        "teacher_last_status": "ok",
                        "teacher_last_error": "",
                        "teacher_paused": False,
                        "teacher_last_processed": len(items),
                        "teacher_last_agreed": agreed,
                        "teacher_last_flagged": flagged,
                        "teacher_last_noise": noise,
                    })
                    if not manual:
                        self._maybe_run_periodic_memory_audit(now)
                except TeacherConfigError as e:
                    now = time.time()
                    self._merge_and_save_state({
                        "teacher_last_run_at": iso(now) or "",
                        "teacher_last_run_ts": now,
                        "teacher_last_status": "paused",
                        "teacher_last_error": str(e),
                        "teacher_paused": True,
                    })
                    _log(f"scheduler: auto-teacher paused ({e})")
                except RuntimeError as e:
                    now = time.time()
                    err = safe_error_summary(e)
                    self._merge_and_save_state({
                        "teacher_last_run_at": iso(now) or "",
                        "teacher_last_run_ts": now,
                        "teacher_last_status": "paused",
                        "teacher_last_error": err,
                        "teacher_paused": True,
                    })
                    _log(f"scheduler: auto-teacher paused ({err})")
                except Exception as e:
                    now = time.time()
                    err = safe_error_summary(e)
                    with self._state_lock:
                        self._teacher_backoff_mult = min(4, self._teacher_backoff_mult * 2)
                    self._merge_and_save_state({
                        "teacher_last_run_at": iso(now) or "",
                        "teacher_last_run_ts": now,
                        "teacher_last_status": "error",
                        "teacher_last_error": err,
                    })
                    _log(f"scheduler: auto-teacher error ({err})")
        finally:
            close_fn = getattr(gate, "close", None)
            if callable(close_fn):
                try:
                    close_fn()
                except Exception:
                    pass
            with self._state_lock:
                self._teacher_running = False
            if release_lock:
                self._teacher_lock.release()
            self._notify()

    def _should_run_memory_audit(self, now: float) -> bool:
        if (
            self._memory is None
            or not self._config.auto_teacher
            or not self._config.auto_memory_audit
            or self._config.auto_memory_audit_interval_d <= 0
        ):
            return False
        disk = self._read_state_from_disk()
        last_ts = float(disk.get("memory_audit_last_run_ts") or 0.0)
        interval_s = self._config.auto_memory_audit_interval_d * 86400.0
        if last_ts > 0 and (now - last_ts) < interval_s:
            return False
        return any(c.source != "manual" for c in self._memory.list_all())

    def _maybe_run_periodic_memory_audit(self, now: float) -> None:
        """Fail-safe periodic drift audit piggybacking on scheduled auto-teacher.

        Completely isolated from the teacher's try/except so no error here can
        corrupt a successful teacher run or trigger teacher backoff.
        """
        try:
            if self._stop_event.is_set() or not self._should_run_memory_audit(now):
                return
            if not self._memory_audit_lock.acquire(blocking=False):
                return
            with self._state_lock:
                self._memory_audit_running = True
            self._notify()
            self._execute_memory_audit_locked(
                release_lock=True,
                dry_run=False,
                max_entries=None,
                model_override=None,
                manual=False,
            )
        except Exception as e:
            _log(f"scheduler: periodic memory audit check failed ({safe_error_summary(e)})")

    def _execute_memory_audit_locked(
        self,
        *,
        release_lock: bool,
        dry_run: bool,
        max_entries: int | None,
        model_override: str | None,
        manual: bool,
    ) -> None:
        try:
            if self._memory is None or self._stop_event.is_set():
                return
            lock_path = self._memory.db_path.parent / ".memory_audit.lock"
            with _try_nonblocking_flock(lock_path) as got_lock:
                if not got_lock:
                    return
                try:
                    if not manual and not self._should_run_memory_audit(time.time()):
                        return
                    cfg_for_audit = self._config
                    if model_override:
                        from dataclasses import replace as _dc_replace
                        cfg_for_audit = _dc_replace(cfg_for_audit, memory_audit_model=model_override)
                    auditor = self._memory_auditor_factory(cfg_for_audit)
                    if auditor is None:
                        return
                    report = run_memory_audit(
                        self._memory,
                        auditor,
                        dry_run=dry_run,
                        max_entries=max_entries,
                        audit_log_path=self._memory_audit_log_path,
                    )
                    now = time.time()
                    dropped_items = [it.to_dict() for it in report.items if it.verdict == "drop"][:100]
                    with self._state_lock:
                        self._last_memory_audit_dropped = dropped_items
                    try:
                        patch: dict = {
                            "memory_audit_last_run_at": iso(now) or "",
                            "memory_audit_last_status": "dry_run" if dry_run else "ok",
                            "memory_audit_last_error": "",
                            "memory_audit_last_dry_run": bool(dry_run),
                            "memory_audit_last_checked": report.checked,
                            "memory_audit_last_proposed": report.dropped,
                            "memory_audit_last_removed": 0 if dry_run else report.dropped,
                        }
                        if not dry_run:
                            patch["memory_audit_last_run_ts"] = now
                        self._merge_and_save_state(patch)
                    except Exception as state_err:
                        _log(f"scheduler: memory audit state save failed ({safe_error_summary(state_err)})")
                except MemoryAuditConfigError as e:
                    now = time.time()
                    try:
                        # Config errors make no network call, so never advance
                        # `memory_audit_last_run_ts` (adding a key works right away).
                        self._merge_and_save_state({
                            "memory_audit_last_run_at": iso(now) or "",
                            "memory_audit_last_status": "error",
                            "memory_audit_last_error": str(e),
                            "memory_audit_last_dry_run": bool(dry_run),
                        })
                    except Exception:
                        pass
                    _log(f"scheduler: memory audit skipped ({e})")
                except Exception as e:
                    now = time.time()
                    err = safe_error_summary(e)
                    try:
                        err_patch: dict = {
                            "memory_audit_last_run_at": iso(now) or "",
                            "memory_audit_last_status": "error",
                            "memory_audit_last_error": err,
                            "memory_audit_last_dry_run": bool(dry_run),
                        }
                        if not dry_run:
                            err_patch["memory_audit_last_run_ts"] = now
                        self._merge_and_save_state(err_patch)
                    except Exception:
                        pass
                    _log(f"scheduler: memory audit error ({err})")
        finally:
            with self._state_lock:
                self._memory_audit_running = False
            if release_lock:
                self._memory_audit_lock.release()
            self._notify()

    def _execute_finetune_locked(self, *, release_lock: bool, manual: bool) -> None:
        proc: subprocess.Popen | None = None
        pgid: int | None = None
        promoted_path = ""
        out_path: Path | None = None
        err_path: Path | None = None
        sched_lock_path = self._adapters_dir / ".finetune_sched.lock"
        try:
            assert self._store is not None
            with _try_nonblocking_flock(sched_lock_path) as got_sched_lock:
                if not got_sched_lock:
                    return
                # Keep eligibility recheck, subprocess run, AND both success/failure state
                # commits inside the cross-process scheduler lock.
                try:
                    if not self.is_finetune_supported():
                        return
                    if not manual:
                        if self._stop_event.is_set() or self._is_busy_fn():
                            return
                        now_chk = time.time()
                        if not self._should_run_finetune(now_chk, now_chk - self._last_activity_fn()):
                            return

                    split = export_verified_dataset(self._store.save_dir)
                    if split.total_verified < self._finetune_min_clips or not split.val or not split.train:
                        now = time.time()
                        self._merge_and_save_state({
                            "finetune_last_run_at": iso(now) or "",
                            "finetune_last_run_ts": now,
                            "finetune_last_status": "not_ready",
                            "finetune_last_error": (
                                f"Need {self._finetune_min_clips} verified clips "
                                f"(currently {split.total_verified})."
                            ),
                            "finetune_promoted": False,
                        })
                        return

                    self._finetune_log_path.parent.mkdir(parents=True, exist_ok=True)
                    _trim_log_file(self._finetune_log_path)
                    cmd = self._finetune_cmd_builder(self._store.save_dir, self._adapters_dir)
                    now_iso = iso(time.time()) or ""

                    out_fd, out_name = tempfile.mkstemp(
                        prefix=".abra-ft-out-", suffix=".json", dir=str(self._finetune_log_path.parent)
                    )
                    err_fd, err_name = tempfile.mkstemp(
                        prefix=".abra-ft-err-", suffix=".log", dir=str(self._finetune_log_path.parent)
                    )
                    out_path = Path(out_name)
                    err_path = Path(err_name)
                    try:
                        os.chmod(out_path, 0o600)
                        os.chmod(err_path, 0o600)
                    except OSError:
                        pass

                    with os.fdopen(out_fd, "wb") as out_fh, os.fdopen(err_fd, "wb") as err_fh:
                        # Atomically check shutdown + spawn + publish `_active_proc` under
                        # `_lifecycle_lock` so `stop()` can never miss an in-flight launch.
                        with self._lifecycle_lock:
                            if self._stopped or self._stop_event.is_set():
                                return
                            proc = subprocess.Popen(
                                cmd,
                                stdin=subprocess.DEVNULL,
                                stdout=out_fh,
                                stderr=err_fh,
                                start_new_session=True,
                                close_fds=True,
                            )
                            pgid = proc.pid
                            self._active_proc = (proc, pgid)

                    t0 = time.monotonic()
                    timed_out = False
                    cancelled = False
                    while proc.poll() is None or _process_group_alive(pgid):
                        if self._stop_event.is_set():
                            cancelled = True
                            break
                        if (time.monotonic() - t0) >= self._finetune_timeout_s:
                            timed_out = True
                            break
                        time.sleep(0.1)

                    if timed_out or cancelled:
                        self._terminate_active_proc(grace_s=5.0)
                        now = time.time()
                        status = "timeout" if timed_out else "cancelled"
                        err = (
                            f"Timed out after {int(self._finetune_timeout_s)}s (process group terminated)."
                            if timed_out
                            else "Stopped on engine shutdown."
                        )
                        self._append_finetune_log(now_iso, manual, err_path, footer=f"=== {status}: {err} ===")
                        self._merge_and_save_state({
                            "finetune_last_run_at": iso(now) or "",
                            "finetune_last_run_ts": now,
                            "finetune_last_status": status,
                            "finetune_last_error": err,
                            "finetune_promoted": False,
                        })
                        return

                    # Reap under the single reap lock and clear `_active_proc`.
                    with self._reap_lock:
                        rc = proc.wait()
                        with self._lifecycle_lock:
                            if self._active_proc is not None and self._active_proc[0] is proc:
                                self._active_proc = None

                    self._append_finetune_log(now_iso, manual, err_path)
                    raw_out = out_path.read_text(encoding="utf-8", errors="replace").strip()

                    now = time.time()
                    report = None
                    if raw_out:
                        try:
                            parsed = json.loads(raw_out)
                            if isinstance(parsed, dict):
                                report = parsed
                        except json.JSONDecodeError:
                            report = None

                    if rc != 0 or not report:
                        code = str(report.get("error_code") or "") if isinstance(report, dict) else ""
                        if code == "already_running":
                            err_msg = "Another voice training run is already in progress."
                        elif code == "invalid_request":
                            err_msg = "Not enough verified clips or unsupported base model."
                        else:
                            err_msg = f"Training failed (exit {rc}; see {self._finetune_log_path.name})."
                        self._merge_and_save_state({
                            "finetune_last_run_at": iso(now) or "",
                            "finetune_last_run_ts": now,
                            "finetune_last_status": "error",
                            "finetune_last_error": err_msg,
                            "finetune_promoted": False,
                        })
                        return

                    vb = report.get("val_before") if isinstance(report.get("val_before"), dict) else {}
                    va = report.get("val_after") if isinstance(report.get("val_after"), dict) else {}
                    promoted = bool(report.get("promoted", False))
                    wer_before = vb.get("wer")
                    wer_after = va.get("wer")
                    verified_count = int(report.get("verified_clips") or split.total_verified)
                    if promoted:
                        promoted_path = str(report.get("active_adapter") or (self._adapters_dir / "active"))

                    self._merge_and_save_state({
                        "finetune_last_run_at": iso(now) or "",
                        "finetune_last_run_ts": now,
                        "finetune_last_status": "promoted" if promoted else "rejected",
                        "finetune_last_error": "" if promoted else str(report.get("gate_reason") or ""),
                        "finetune_last_verified_count": verified_count,
                        "finetune_last_wer_before": float(wer_before) if isinstance(wer_before, (int, float)) else None,
                        "finetune_last_wer_after": float(wer_after) if isinstance(wer_after, (int, float)) else None,
                        "finetune_promoted": promoted,
                    })
                except Exception as e:
                    now = time.time()
                    err = safe_error_summary(e)
                    self._merge_and_save_state({
                        "finetune_last_run_at": iso(now) or "",
                        "finetune_last_run_ts": now,
                        "finetune_last_status": "error",
                        "finetune_last_error": err,
                        "finetune_promoted": False,
                    })
                    _log(f"scheduler: auto-finetune error ({err})")
        finally:
            self._terminate_active_proc(grace_s=2.0)
            for p in (out_path, err_path):
                if p is not None:
                    try:
                        p.unlink(missing_ok=True)
                    except OSError:
                        pass
            if promoted_path and self._on_adapter_promoted is not None:
                try:
                    self._on_adapter_promoted(promoted_path)
                except Exception as e:
                    _log(f"scheduler: adapter reload callback failed ({safe_error_summary(e)})")
            with self._state_lock:
                self._finetune_running = False
            if release_lock:
                self._finetune_lock.release()
            self._notify()

    def _append_finetune_log(
        self,
        now_iso: str,
        manual: bool,
        err_path: Path | None,
        *,
        footer: str = "",
    ) -> None:
        try:
            safe_lines: list[str] = []
            if err_path is not None and err_path.is_file():
                for raw_line in err_path.read_text(encoding="utf-8", errors="replace").splitlines():
                    line = raw_line.strip()
                    if not line:
                        continue
                    # Only persist structured abra-finetune / lora progress lines (scrubbing
                    # any URL query parameters or token patterns) so raw third-party tracebacks
                    # cannot leak signed URLs or credentials to disk.
                    if line.startswith(("finetune:", "lora:", "abra-finetune:")):
                        safe_lines.append(_scrub_log_text(line))
            log_fd = os.open(self._finetune_log_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            try:
                os.chmod(self._finetune_log_path, 0o600)
            except OSError:
                pass
            with os.fdopen(log_fd, "a", encoding="utf-8") as log_fh:
                log_fh.write(f"\n=== abra-finetune ({'manual' if manual else 'auto'}) {now_iso} ===\n")
                for line in safe_lines:
                    log_fh.write(line + "\n")
                if footer:
                    log_fh.write(footer + "\n")
                log_fh.flush()
        except OSError:
            pass
