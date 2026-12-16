"""Native MLX QLoRA adapters for `cohere-transcribe-2.0` (and compatible MLX STT models).

Zero external dependencies beyond `mlx` (already required by abra):
- Wraps `mlx.nn.Linear` and `mlx.nn.QuantizedLinear` with a zero-initialized low-rank
  residual (`LoRALinear`), so at initialization the adapted model matches the base
  model bit-for-bit.
- Saves and loads compact safetensors adapters (~4-12 MB) under `~/.abra/adapters/`
  with pre-mutation validation (metadata, keys, shapes, dtypes), serialized atomic
  promote/rollback, and owner-only permissions (`0700`/`0600`).
"""

from __future__ import annotations

import fcntl
import json
import os
import sys
from contextlib import contextmanager
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Iterable, Iterator

import mlx.core as mx
import mlx.nn as nn
from mlx.utils import tree_flatten

ADAPTER_FORMAT_VERSION = 1
DEFAULT_TARGET_MODULES = ("q_proj", "k_proj", "v_proj", "o_proj", "proj")
DEFAULT_ADAPTERS_DIR = Path.home() / ".abra" / "adapters"


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def _linear_dims(layer: nn.Module) -> tuple[int, int]:
    """Return `(in_features, out_features)` for an MLX Linear or QuantizedLinear."""
    if isinstance(layer, LoRALinear):
        return _linear_dims(layer.base)
    if isinstance(layer, nn.QuantizedLinear):
        out_dim = int(layer.weight.shape[0])
        if hasattr(layer, "scales") and hasattr(layer, "group_size"):
            in_dim = int(layer.scales.shape[-1]) * int(layer.group_size)
            return in_dim, out_dim
        if 32 % int(layer.bits) != 0:
            raise ValueError(f"unsupported QuantizedLinear bit width: {layer.bits}")
        in_dim = int(layer.weight.shape[1]) * (32 // int(layer.bits))
        return in_dim, out_dim
    if isinstance(layer, nn.Linear):
        out_dim, in_dim = int(layer.weight.shape[0]), int(layer.weight.shape[1])
        return in_dim, out_dim
    raise TypeError(f"LoRALinear expects nn.Linear or nn.QuantizedLinear, got {type(layer).__name__}")


class LoRALinear(nn.Module):
    """Low-rank adapter wrapping a frozen MLX Linear or QuantizedLinear layer."""

    def __init__(
        self,
        base: nn.Module,
        *,
        rank: int = 16,
        alpha: float = 32.0,
        dropout: float = 0.0,
    ):
        super().__init__()
        if rank <= 0:
            raise ValueError(f"LoRA rank must be > 0, got {rank}")
        in_dim, out_dim = _linear_dims(base)
        self.base = base
        self.in_dim = in_dim
        self.out_dim = out_dim
        self.rank = int(rank)
        self.alpha = float(alpha)
        self.scale = float(alpha) / float(rank)
        self.dropout = nn.Dropout(p=dropout) if dropout > 0.0 else None

        # Kaiming-style small init on A, strict zeros on B -> exact identity at step 0.
        std = 1.0 / (in_dim ** 0.5)
        self.lora_a = mx.random.normal((in_dim, self.rank), dtype=mx.float32) * std
        self.lora_b = mx.zeros((self.rank, out_dim), dtype=mx.float32)

    def __call__(self, x: mx.array) -> mx.array:
        y = self.base(x)
        h = self.dropout(x) if (self.dropout is not None and self.training) else x
        delta = ((h.astype(mx.float32) @ self.lora_a) @ self.lora_b) * self.scale
        return y + delta.astype(y.dtype)


@dataclass(frozen=True)
class AdapterConfig:
    format_version: int = ADAPTER_FORMAT_VERSION
    base_model: str = ""
    rank: int = 16
    alpha: float = 32.0
    dropout: float = 0.0
    encoder_layers: int = 4
    target_modules: tuple[str, ...] = DEFAULT_TARGET_MODULES
    language: str = "en"
    transcript_mode: str = "clean"
    created_at: str = ""
    train_clips: int = 0
    val_clips: int = 0
    val_wer_before: float | None = None
    val_wer_after: float | None = None

    def to_dict(self) -> dict:
        d = asdict(self)
        d["target_modules"] = list(self.target_modules)
        return d

    @classmethod
    def from_dict(cls, data: dict) -> AdapterConfig:
        tm = data.get("target_modules", DEFAULT_TARGET_MODULES)
        return cls(
            format_version=int(data.get("format_version", ADAPTER_FORMAT_VERSION)),
            base_model=str(data.get("base_model", "")),
            rank=int(data.get("rank", 16)),
            alpha=float(data.get("alpha", 32.0)),
            dropout=float(data.get("dropout", 0.0)),
            encoder_layers=int(data.get("encoder_layers", 4)),
            target_modules=tuple(str(x) for x in tm),
            language=str(data.get("language", "en")),
            transcript_mode=str(data.get("transcript_mode", "clean")),
            created_at=str(data.get("created_at", "")),
            train_clips=int(data.get("train_clips", 0)),
            val_clips=int(data.get("val_clips", 0)),
            val_wer_before=data.get("val_wer_before"),
            val_wer_after=data.get("val_wer_after"),
        )


def _iter_target_slots(
    model: nn.Module,
    *,
    encoder_layers: int,
    target_modules: Iterable[str],
) -> list[tuple[nn.Module, str, str]]:
    """Return `(parent_module, attr_name, full_path)` for every target linear slot."""
    targets = set(target_modules)
    attn_targets = [n for n in ("q_proj", "k_proj", "v_proj", "o_proj") if n in targets]
    slots: list[tuple[nn.Module, str, str]] = []

    sub = getattr(model, "model", None)
    if not isinstance(sub, dict) or "decoder" not in sub or "encoder" not in sub:
        raise ValueError(
            "LoRA expects a Cohere ASR v2 style model with model['encoder'] and model['decoder']"
        )

    decoder = sub["decoder"]
    encoder = sub["encoder"]

    def _collect(container: nn.Module, names: Iterable[str], prefix: str) -> None:
        for name in names:
            child = getattr(container, name, None)
            if isinstance(child, (nn.Linear, nn.QuantizedLinear, LoRALinear)):
                slots.append((container, name, f"{prefix}.{name}"))

    if "proj" in targets:
        _collect(decoder, ("proj",), "model.decoder")

    for idx, layer in enumerate(getattr(decoder, "layers", [])):
        for subname in ("self_attn", "encoder_attn"):
            attn = getattr(layer, subname, None)
            if attn is not None:
                _collect(attn, attn_targets, f"model.decoder.layers.{idx}.{subname}")

    enc_layers = list(getattr(encoder, "layers", []))
    n_enc = max(0, min(int(encoder_layers), len(enc_layers)))
    if n_enc > 0:
        start_idx = len(enc_layers) - n_enc
        for idx in range(start_idx, len(enc_layers)):
            attn = getattr(enc_layers[idx], "self_attn", None)
            if attn is not None:
                _collect(attn, attn_targets, f"model.encoder.layers.{idx}.self_attn")

    return slots


def _snapshot_lora_modules(model: nn.Module) -> list[tuple[nn.Module, str, LoRALinear]]:
    """Capture every currently attached `(container, attr, LoRALinear)` for transactional restore."""
    sub = getattr(model, "model", None)
    if not isinstance(sub, dict) or "decoder" not in sub or "encoder" not in sub:
        return []
    containers: list[nn.Module] = [sub["decoder"]]
    for layer in getattr(sub["decoder"], "layers", []):
        for subname in ("self_attn", "encoder_attn"):
            attn = getattr(layer, subname, None)
            if attn is not None:
                containers.append(attn)
    for layer in getattr(sub["encoder"], "layers", []):
        attn = getattr(layer, "self_attn", None)
        if attn is not None:
            containers.append(attn)
    saved: list[tuple[nn.Module, str, LoRALinear]] = []
    for container in containers:
        for attr in ("proj", "q_proj", "k_proj", "v_proj", "o_proj"):
            child = getattr(container, attr, None)
            if isinstance(child, LoRALinear):
                saved.append((container, attr, child))
    return saved


def remove_lora(model: nn.Module) -> int:
    """Unwrap every `LoRALinear` on `model` back to its frozen base layer."""
    saved = _snapshot_lora_modules(model)
    for container, attr, child in saved:
        setattr(container, attr, child.base)
    if saved:
        model.eval()
    return len(saved)


def apply_lora(
    model: nn.Module,
    *,
    rank: int = 16,
    alpha: float = 32.0,
    dropout: float = 0.0,
    encoder_layers: int = 4,
    target_modules: Iterable[str] = DEFAULT_TARGET_MODULES,
    replace_existing: bool = False,
) -> list[str]:
    """Inject `LoRALinear` adapters into a Cohere ASR v2 (or compatible) MLX model.

    Freezes all base parameters and leaves ONLY `lora_a` / `lora_b` trainable.
    Returns the list of adapted module paths.
    """
    if replace_existing:
        remove_lora(model)

    slots = _iter_target_slots(
        model, encoder_layers=encoder_layers, target_modules=target_modules
    )
    if not slots:
        raise ValueError("no matching Linear/QuantizedLinear layers found to adapt")

    for parent, attr, path in slots:
        if isinstance(getattr(parent, attr, None), LoRALinear):
            raise ValueError(f"module {path} already has a LoRA adapter; unwrap first or pass replace_existing=True")

    adapted: list[str] = []
    for parent, attr, path in slots:
        base = getattr(parent, attr)
        setattr(parent, attr, LoRALinear(base, rank=rank, alpha=alpha, dropout=dropout))
        adapted.append(path)

    model.freeze()
    for _, module in model.named_modules():
        if isinstance(module, LoRALinear):
            module.unfreeze(keys=["lora_a", "lora_b"])
    return adapted


def count_trainable_params(model: nn.Module) -> int:
    return sum(int(arr.size) for _, arr in tree_flatten(model.trainable_parameters()))


def read_adapter_config(adapter_dir: Path) -> AdapterConfig:
    """Validate an adapter directory has both config + weights and return `AdapterConfig`."""
    ad = Path(adapter_dir).expanduser().resolve()
    cfg_path = ad / "adapter_config.json"
    weights_path = ad / "adapters.safetensors"
    if not cfg_path.is_file() or not weights_path.is_file():
        raise FileNotFoundError(f"incomplete adapter directory: {ad}")
    cfg = AdapterConfig.from_dict(json.loads(cfg_path.read_text(encoding="utf-8")))
    if cfg.format_version != ADAPTER_FORMAT_VERSION:
        raise ValueError(f"unsupported adapter format_version={cfg.format_version}")
    if cfg.rank <= 0:
        raise ValueError(f"invalid adapter rank={cfg.rank}")
    return cfg


def save_adapter(model: nn.Module, out_dir: Path, config: AdapterConfig, *, exclusive: bool = False) -> Path:
    """Save trainable LoRA weights + config with owner-only (`0700`/`0600`) permissions."""
    out_dir = Path(out_dir).expanduser()
    out_dir.mkdir(parents=True, exist_ok=not exclusive)
    try:
        os.chmod(out_dir, 0o700)
    except OSError:
        pass

    weights = {
        k: v.astype(mx.float32)
        for k, v in tree_flatten(model.trainable_parameters())
        if k.endswith(".lora_a") or k.endswith(".lora_b")
    }
    if not weights:
        raise ValueError("no trainable LoRA weights found on model")

    weights_path = out_dir / "adapters.safetensors"
    cfg_path = out_dir / "adapter_config.json"

    mx.eval(*weights.values())
    mx.save_safetensors(str(weights_path), weights)
    cfg_path.write_text(json.dumps(config.to_dict(), indent=2) + "\n", encoding="utf-8")
    for p in (weights_path, cfg_path):
        try:
            os.chmod(p, 0o600)
        except OSError:
            pass
    return out_dir


def load_adapter(
    model: nn.Module,
    adapter_dir: Path,
    *,
    expected_base_model: str | None = None,
    replace_existing: bool = False,
) -> AdapterConfig:
    """Validate adapter metadata, keys, shapes, and dtypes BEFORE mutating `model`, then load."""
    ad = Path(adapter_dir).expanduser().resolve()
    cfg = read_adapter_config(ad)
    if expected_base_model and cfg.base_model and cfg.base_model != expected_base_model:
        raise ValueError(
            f"adapter base_model={cfg.base_model!r} does not match loaded model={expected_base_model!r}"
        )

    slots = _iter_target_slots(
        model, encoder_layers=cfg.encoder_layers, target_modules=cfg.target_modules
    )
    if not slots:
        raise ValueError("no matching Linear/QuantizedLinear layers found on model for adapter")
    if not replace_existing:
        for parent, attr, path in slots:
            if isinstance(getattr(parent, attr, None), LoRALinear):
                raise ValueError(
                    f"module {path} already has a LoRA adapter; call remove_lora() or pass replace_existing=True"
                )

    expected_shapes: dict[str, tuple[int, int]] = {}
    for parent, attr, path in slots:
        in_dim, out_dim = _linear_dims(getattr(parent, attr))
        expected_shapes[f"{path}.lora_a"] = (in_dim, cfg.rank)
        expected_shapes[f"{path}.lora_b"] = (cfg.rank, out_dim)

    weights_path = ad / "adapters.safetensors"
    loaded = mx.load(str(weights_path))
    if not isinstance(loaded, dict):
        raise ValueError(f"expected weight dict in {weights_path}")

    loaded_keys = set(loaded.keys())
    expected_keys = set(expected_shapes.keys())
    if loaded_keys != expected_keys:
        missing = sorted(expected_keys - loaded_keys)[:5]
        extra = sorted(loaded_keys - expected_keys)[:5]
        raise ValueError(f"adapter weight key mismatch (missing={missing}, extra={extra})")

    valid_dtypes = {mx.float16, mx.bfloat16, mx.float32}
    for key, exp_shape in expected_shapes.items():
        arr = loaded[key]
        if tuple(arr.shape) != exp_shape:
            raise ValueError(
                f"adapter weight shape mismatch for {key}: got {tuple(arr.shape)}, expected {exp_shape}"
            )
        if arr.dtype not in valid_dtypes:
            raise ValueError(f"adapter weight dtype for {key} must be floating-point, got {arr.dtype}")

    # All checks passed — now swap transactionally so any failure during install
    # or mx.eval restores the exact incumbent LoRA modules onto the live model.
    incumbent = _snapshot_lora_modules(model) if replace_existing else []
    try:
        if replace_existing:
            remove_lora(model)
        apply_lora(
            model,
            rank=cfg.rank,
            alpha=cfg.alpha,
            dropout=0.0,
            encoder_layers=cfg.encoder_layers,
            target_modules=cfg.target_modules,
            replace_existing=replace_existing,
        )
        model.load_weights([(k, v.astype(mx.float32)) for k, v in loaded.items()], strict=False)
        model.eval()
        mx.eval(model.parameters())
    except Exception:
        remove_lora(model)
        for container, attr, old_mod in incumbent:
            setattr(container, attr, old_mod)
        model.eval()
        raise
    _log(f"lora: loaded adapter {ad.name} (rank={cfg.rank}, enc_layers={cfg.encoder_layers})")
    return cfg


@contextmanager
def _adapters_lock(adapters_root: Path) -> Iterator[None]:
    adapters_root.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(adapters_root, 0o700)
    except OSError:
        pass
    lock_path = adapters_root / ".lock"
    with lock_path.open("a+") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def promote_adapter(
    candidate_dir: Path,
    adapters_root: Path = DEFAULT_ADAPTERS_DIR,
    *,
    expected_base_model: str | None = None,
) -> Path:
    """Validate and atomically switch `<adapters_root>/active` symlink to `candidate_dir`."""
    adapters_root = Path(adapters_root).expanduser()
    target = Path(candidate_dir).expanduser().resolve()
    cfg = read_adapter_config(target)
    if expected_base_model and cfg.base_model and cfg.base_model != expected_base_model:
        raise ValueError(
            f"cannot promote adapter for base_model={cfg.base_model!r} under {expected_base_model!r}"
        )

    with _adapters_lock(adapters_root):
        active = adapters_root / "active"
        prev = adapters_root / "previous"
        if active.is_symlink():
            try:
                old_target = active.resolve()
                if old_target != target and old_target.exists():
                    read_adapter_config(old_target)
                    tmp_prev = adapters_root / f".previous.{os.getpid()}.tmp"
                    tmp_prev.unlink(missing_ok=True)
                    os.symlink(old_target, tmp_prev)
                    os.replace(tmp_prev, prev)
            except (OSError, ValueError):
                pass

        tmp_link = adapters_root / f".active.{os.getpid()}.tmp"
        tmp_link.unlink(missing_ok=True)
        os.symlink(target, tmp_link)
        os.replace(tmp_link, active)
        return active


def rollback_adapter(
    adapters_root: Path = DEFAULT_ADAPTERS_DIR,
    *,
    expected_base_model: str | None = None,
    before_commit: object = None,
    on_commit_error: object = None,
    strict: bool = False,
) -> Path | None:
    """Roll back `<adapters_root>/active` to `previous` (if valid), or disable if none.

    When `before_commit` is provided, it is invoked with the validated `target` (`Path | None`)
    WHILE STILL HOLDING `_adapters_lock(adapters_root)` so validation, live reload, and symlink
    commit are atomic with respect to concurrent promotions. If `before_commit` raises (or if
    `strict=True` and `previous` is invalid/incompatible), neither symlink is mutated. If the
    filesystem update to `active` fails after `before_commit`, `on_commit_error` is invoked to
    restore the live model before re-raising.
    """
    adapters_root = Path(adapters_root).expanduser()
    with _adapters_lock(adapters_root):
        active = adapters_root / "active"
        prev = adapters_root / "previous"
        target: Path | None = None
        if prev.is_symlink():
            cand = prev.resolve()
            try:
                cfg = read_adapter_config(cand)
                if expected_base_model and cfg.base_model and cfg.base_model != expected_base_model:
                    raise ValueError(
                        f"previous adapter targets {cfg.base_model!r}, expected {expected_base_model!r}"
                    )
            except (OSError, ValueError):
                if strict:
                    raise
                prev.unlink(missing_ok=True)
            else:
                target = cand

        if callable(before_commit):
            before_commit(target)

        if target is not None:
            tmp_link = adapters_root / f".active.{os.getpid()}.tmp"
            try:
                tmp_link.unlink(missing_ok=True)
                os.symlink(target, tmp_link)
                os.replace(tmp_link, active)
            except Exception:
                try:
                    tmp_link.unlink(missing_ok=True)
                except OSError:
                    pass
                if callable(on_commit_error):
                    try:
                        on_commit_error()
                    except Exception:
                        pass
                raise
            # `active` is committed; cleanup of `previous` is best-effort so it never
            # reports failure after the rollback already took effect.
            try:
                prev.unlink(missing_ok=True)
            except OSError:
                pass
            return target
        if active.is_symlink() or active.exists():
            try:
                active.unlink(missing_ok=True)
            except Exception:
                if callable(on_commit_error):
                    try:
                        on_commit_error()
                    except Exception:
                        pass
                raise
        return None
