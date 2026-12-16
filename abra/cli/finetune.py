"""abra-finetune — on-device MLX QLoRA fine-tuning for personal voice adaptation.

Trains a compact LoRA adapter (~4-12 MB) directly on Apple Silicon using MLX
over verified `(wav, corrected)` clips from `clips.db` (Signals A + B only).
Enforces a strict held-out 20% WER promotion gate before updating
`~/.abra/adapters/active`.
"""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import json
import os
import random
import sys
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

import numpy as np
import soundfile as sf

from ..engine.config import load_config
from ..engine.core import DEFAULT_CLIPS_DIR
from ..engine.eval import (
    DatasetSplit,
    VerifiedClip,
    WerMetrics,
    compute_wer,
    export_verified_dataset,
    should_promote,
)
from ..engine.lora import (
    DEFAULT_ADAPTERS_DIR,
    DEFAULT_TARGET_MODULES,
    AdapterConfig,
    LoRALinear,
    apply_lora,
    count_trainable_params,
    load_adapter,
    promote_adapter,
    read_adapter_config,
    remove_lora,
    rollback_adapter,
    save_adapter,
)
from ..engine.repair import safe_error_summary
from ..engine.store import iso, resolve_clips_dir
from ..engine.stt import SAMPLE_RATE


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


class FinetuneBusyError(RuntimeError):
    """Raised when another `abra-finetune` process already holds the exclusive lock."""


class FinetuneInputError(ValueError):
    """Secret-free user-facing input/readiness error for `abra-finetune`."""


@contextlib.contextmanager
def _finetune_exclusive_lock(adapters_dir: Path):
    """Acquire a kernel-enforced non-blocking flock so concurrent runs never collide.

    Released automatically by the OS kernel even on crash or SIGKILL (no stale PID files).
    """
    adapters_dir = Path(adapters_dir).expanduser().resolve()
    adapters_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    if adapters_dir.parent.name == ".abra":
        try:
            os.chmod(adapters_dir, 0o700)
        except OSError:
            pass
    lock_path = adapters_dir / ".finetune.lock"
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        os.chmod(lock_path, 0o600)
    except OSError:
        pass
    fh = os.fdopen(fd, "a+")
    try:
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise FinetuneBusyError("another abra-finetune run is already in progress") from None
        try:
            yield lock_path
        finally:
            try:
                fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
    finally:
        fh.close()


@dataclass
class _CachedExample:
    clip_id: int
    hidden: object  # mx.array: frozen encoder prefix output (or out_norm if enc_layers == 0)
    valid: object   # mx.array: encoder valid mask
    input_ids: object  # mx.array: [1, seq_len - 1]
    labels: object     # mx.array: [1, seq_len - 1]
    n_prompt: int
    weight: int


def _load_wav_mono_16k(path: Path) -> np.ndarray:
    audio, sr = sf.read(str(path), dtype="float32")
    if audio.ndim > 1:
        audio = audio[:, 0]
    if sr != SAMPLE_RATE:
        raise ValueError(f"expected {SAMPLE_RATE}Hz wav, got {sr}Hz ({path.name})")
    return audio


def _prepare_cached_examples(
    model,
    clips: list[VerifiedClip],
    *,
    language: str,
    transcript_mode: str,
    encoder_layers: int,
) -> list[_CachedExample]:
    """Run the frozen lower encoder once per clip and cache `(hidden, valid, tokens)`."""
    import mlx.core as mx

    encoder = model.model["encoder"]
    enc_layers = encoder.layers
    n_enc = max(0, min(int(encoder_layers), len(enc_layers)))
    frozen_end = len(enc_layers) - n_enc

    prompt = model.prompt_tokens(language, transcript_mode)
    eos_id = int(model.config.eos_token_id)
    max_pos = int(model.config.decoder_config.get("max_position_embeddings", 4096))
    sub_dtype = encoder.subsampler.layers[0].weight.dtype

    cached: list[_CachedExample] = []
    for clip in clips:
        target_ids = list(model._tokenizer.encode(clip.target_text, add_special_tokens=False).ids)
        if not target_ids:
            continue
        full_ids = prompt + target_ids + [eos_id]
        if len(full_ids) > max_pos:
            _log(f"finetune: skipping clip #{clip.clip_id} (token length {len(full_ids)} > {max_pos})")
            continue

        audio = _load_wav_mono_16k(clip.wav_path)
        waveform = model._frontend._normalize_waveform(mx.array(audio, dtype=mx.float32))
        features, lengths = model._frontend([waveform])
        features = features.astype(sub_dtype)

        x, enc_lengths = encoder.subsampler(features, lengths)
        valid = mx.arange(x.shape[1])[None, :] < enc_lengths[:, None]
        for i in range(frozen_end):
            x = enc_layers[i](x, valid)
            mx.eval(x)
        if n_enc == 0:
            x = encoder.out_norm(x)
        mx.eval(x, valid)

        cached.append(
            _CachedExample(
                clip_id=clip.clip_id,
                hidden=mx.stop_gradient(x),
                valid=valid,
                input_ids=mx.array([full_ids[:-1]], dtype=mx.int32),
                labels=mx.array([full_ids[1:]], dtype=mx.int32),
                n_prompt=len(prompt),
                weight=clip.weight,
            )
        )
        mx.clear_cache()
    return cached


def _evaluate_model_wer(
    model,
    clips: list[VerifiedClip],
    *,
    language: str,
    transcript_mode: str,
) -> tuple[WerMetrics, list[dict]]:
    import mlx.core as mx

    model.eval()
    refs: list[str] = []
    hyps: list[str] = []
    details: list[dict] = []
    for clip in clips:
        audio = _load_wav_mono_16k(clip.wav_path)
        res = model.generate(audio, language=language, transcript_mode=transcript_mode)
        hyp = (res.text if hasattr(res, "text") else str(res)).strip()
        refs.append(clip.target_text)
        hyps.append(hyp)
        details.append(
            {
                "clip_id": clip.clip_id,
                "source_status": clip.source_status,
                "ref": clip.target_text,
                "hyp": hyp,
            }
        )
        mx.clear_cache()
    return compute_wer(refs, hyps), details


def train_lora_on_model(
    model,
    cached_examples: list[_CachedExample],
    *,
    encoder_layers: int = 4,
    epochs: int = 3,
    learning_rate: float = 1e-4,
    weight_decay: float = 0.01,
    grad_clip: float = 1.0,
    seed: int = 42,
    on_epoch: Callable[[int, float], None] | None = None,
) -> list[float]:
    """Run pure-MLX QLoRA fine-tuning over cached encoder-prefix examples.

    Keeps Conformer BatchNorm layers strictly in eval mode so single-example
    training never corrupts pretrained running statistics.
    """
    import mlx.core as mx
    import mlx.nn as nn
    import mlx.optimizers as optim

    if not cached_examples:
        raise ValueError("no training examples to train on")

    encoder = model.model["encoder"]
    decoder = model.model["decoder"]
    enc_layers = encoder.layers
    n_enc = max(0, min(int(encoder_layers), len(enc_layers)))
    frozen_end = len(enc_layers) - n_enc
    n_dec_layers = len(decoder.layers)

    # Keep BatchNorm frozen in eval mode; only enable dropout on LoRALinear if configured.
    model.eval()
    for _, mod in model.named_modules():
        if isinstance(mod, LoRALinear) and mod.dropout is not None:
            mod.train()

    # Build weighted schedule of example indices
    weighted_pool: list[_CachedExample] = []
    for ex in cached_examples:
        weighted_pool.extend([ex] * max(1, ex.weight))

    total_steps = max(1, epochs * len(weighted_pool))
    schedule = optim.cosine_decay(learning_rate, total_steps, end=learning_rate * 0.1)
    optimizer = optim.AdamW(learning_rate=schedule, weight_decay=weight_decay)

    def _loss_fn(m, ex: _CachedExample) -> mx.array:
        h = ex.hidden
        if n_enc > 0:
            for idx in range(frozen_end, len(m.model["encoder"].layers)):
                h = m.model["encoder"].layers[idx](h, ex.valid)
            h = m.model["encoder"].out_norm(h)
        memory = m.model["decoder"].proj(h)
        logits = m.decode(ex.input_ids, memory, ex.valid, [None] * n_dec_layers)
        pred_logits = logits[:, ex.n_prompt - 1 :, :].astype(mx.float32)
        pred_labels = ex.labels[:, ex.n_prompt - 1 :]
        return nn.losses.cross_entropy(pred_logits, pred_labels, reduction="mean")

    loss_and_grad = nn.value_and_grad(model, _loss_fn)
    rng = random.Random(seed)
    epoch_losses: list[float] = []

    for epoch in range(1, epochs + 1):
        order = list(weighted_pool)
        rng.shuffle(order)
        running = 0.0
        for step, ex in enumerate(order, 1):
            loss, grads = loss_and_grad(model, ex)
            if grad_clip > 0:
                grads, _ = optim.clip_grad_norm(grads, max_norm=grad_clip)
            optimizer.update(model, grads)
            mx.eval(loss, model.trainable_parameters(), optimizer.state)
            running += float(loss.item())
            if step % 4 == 0:
                mx.clear_cache()
        avg_loss = running / len(order)
        epoch_losses.append(round(avg_loss, 5))
        mx.clear_cache()
        if on_epoch:
            on_epoch(epoch, avg_loss)

    model.eval()
    return epoch_losses


def run_finetune(
    *,
    clips_dir: Path,
    adapters_dir: Path = DEFAULT_ADAPTERS_DIR,
    model_id: str,
    language: str = "en",
    transcript_mode: str = "clean",
    min_clips: int = 50,
    val_fraction: float = 0.2,
    epochs: int = 2,
    learning_rate: float = 3e-5,
    rank: int = 4,
    alpha: float = 32.0,
    dropout: float = 0.05,
    encoder_layers: int = 2,
    seed: int = 42,
    min_relative_gain: float = 0.0,
    force_promote: bool = False,
    dry_run: bool = False,
) -> dict:
    """End-to-end personal LoRA pipeline returning a snake_case summary dict."""
    clips_dir = Path(clips_dir).expanduser().resolve()
    adapters_dir = Path(adapters_dir).expanduser().resolve()
    split: DatasetSplit = export_verified_dataset(
        clips_dir,
        val_fraction=val_fraction,
        seed=seed,
    )
    summary: dict = {
        "model": model_id,
        "clips_dir": str(clips_dir),
        "adapters_dir": str(adapters_dir),
        "verified_clips": split.total_verified,
        "train_clips": len(split.train),
        "val_clips": len(split.val),
        "min_clips": min_clips,
        "excluded_counts": split.excluded_counts,
        "dry_run": dry_run,
        "ready": split.total_verified >= min_clips and len(split.val) >= 1 and len(split.train) >= 1,
    }
    if dry_run:
        return summary

    if split.total_verified < min_clips:
        raise FinetuneInputError(
            f"only {split.total_verified} verified clip(s) found (need >= {min_clips}); "
            "run `make teacher` and `make review` or pass --min-clips to override"
        )
    if not split.train or not split.val:
        raise FinetuneInputError("need at least 1 training clip and 1 validation clip")

    with _finetune_exclusive_lock(adapters_dir):
        return _run_finetune_locked(
            clips_dir=clips_dir,
            adapters_dir=adapters_dir,
            model_id=model_id,
            language=language,
            transcript_mode=transcript_mode,
            split=split,
            summary=summary,
            epochs=epochs,
            learning_rate=learning_rate,
            rank=rank,
            alpha=alpha,
            dropout=dropout,
            encoder_layers=encoder_layers,
            seed=seed,
            min_relative_gain=min_relative_gain,
            force_promote=force_promote,
        )


def _run_finetune_locked(
    *,
    clips_dir: Path,
    adapters_dir: Path,
    model_id: str,
    language: str,
    transcript_mode: str,
    split: DatasetSplit,
    summary: dict,
    epochs: int,
    learning_rate: float,
    rank: int,
    alpha: float,
    dropout: float,
    encoder_layers: int,
    seed: int,
    min_relative_gain: float,
    force_promote: bool,
) -> dict:

    t_start = time.perf_counter()
    _log(f"finetune: loading base model {model_id} …")
    from mlx_audio.stt.utils import load_model

    model = load_model(model_id)
    if not isinstance(getattr(model, "model", None), dict) or "decoder" not in model.model:
        raise FinetuneInputError(
            "configured STT model is not a Cohere ASR v2 MLX checkpoint supported by abra-finetune"
        )

    _log(f"finetune: evaluating base model on {len(split.val)} held-out clip(s) …")
    wer_base, _ = _evaluate_model_wer(
        model, split.val, language=language, transcript_mode=transcript_mode
    )
    _log(f"finetune: base held-out WER = {wer_base.wer:.4f} ({wer_base.total_edits}/{wer_base.total_ref_words} edits)")

    # If an active adapter for this base model is already deployed, evaluate it on the
    # exact same persistent holdout so a candidate can NEVER regress the active adapter.
    incumbent_wer = wer_base
    incumbent_adapter = ""
    active_link = Path(adapters_dir).expanduser() / "active"
    if active_link.exists():
        try:
            active_cfg = read_adapter_config(active_link)
            if not active_cfg.base_model or active_cfg.base_model == model_id:
                load_adapter(model, active_link, expected_base_model=model_id)
                _log("finetune: evaluating current active adapter on held-out split …")
                incumbent_wer, _ = _evaluate_model_wer(
                    model, split.val, language=language, transcript_mode=transcript_mode
                )
                incumbent_adapter = str(active_link.resolve())
                _log(
                    f"finetune: active adapter held-out WER = {incumbent_wer.wer:.4f} "
                    f"({incumbent_wer.total_edits}/{incumbent_wer.total_ref_words} edits)"
                )
                remove_lora(model)
        except (OSError, ValueError) as e:
            _log(f"finetune: ignoring unloadable active adapter ({e})")
            remove_lora(model)

    _log(f"finetune: caching frozen encoder prefix for {len(split.train)} train clip(s) (adapt top {encoder_layers} encoder layers) …")
    cached = _prepare_cached_examples(
        model,
        split.train,
        language=language,
        transcript_mode=transcript_mode,
        encoder_layers=encoder_layers,
    )
    if not cached:
        raise ValueError("no usable training examples after tokenization")

    adapted_modules = apply_lora(
        model,
        rank=rank,
        alpha=alpha,
        dropout=dropout,
        encoder_layers=encoder_layers,
        target_modules=DEFAULT_TARGET_MODULES,
    )
    trainable = count_trainable_params(model)
    _log(f"finetune: injected LoRA into {len(adapted_modules)} modules ({trainable:,} trainable params)")

    epoch_losses = train_lora_on_model(
        model,
        cached,
        encoder_layers=encoder_layers,
        epochs=epochs,
        learning_rate=learning_rate,
        seed=seed,
        on_epoch=lambda ep, loss: _log(f"finetune: epoch {ep}/{epochs} avg_loss={loss:.4f}"),
    )
    # Free cached encoder tensors before validation generation.
    train_count = len(cached)
    del cached
    import mlx.core as mx
    mx.clear_cache()

    _log(f"finetune: evaluating adapted model on {len(split.val)} held-out clip(s) …")
    wer_after, _ = _evaluate_model_wer(
        model, split.val, language=language, transcript_mode=transcript_mode
    )
    _log(f"finetune: adapted held-out WER = {wer_after.wer:.4f} ({wer_after.total_edits}/{wer_after.total_ref_words} edits)")

    stamp = time.strftime("%Y%m%d-%H%M%S", time.localtime())
    candidate_dir = Path(adapters_dir).expanduser() / f"cohere-lora-{stamp}-{os.getpid()}-{uuid.uuid4().hex[:6]}"
    adapter_cfg = AdapterConfig(
        base_model=model_id,
        rank=rank,
        alpha=alpha,
        dropout=dropout,
        encoder_layers=encoder_layers,
        target_modules=DEFAULT_TARGET_MODULES,
        language=language,
        transcript_mode=transcript_mode,
        created_at=iso(time.time()),
        train_clips=train_count,
        val_clips=len(split.val),
        val_wer_before=round(incumbent_wer.wer, 5),
        val_wer_after=round(wer_after.wer, 5),
    )
    save_adapter(model, candidate_dir, adapter_cfg, exclusive=True)

    gate_passed, gate_reason = should_promote(
        incumbent_wer, wer_after, min_relative_gain=min_relative_gain
    )
    # Never allow even --force-promote to activate an unscorable or collapsed empty-output adapter.
    safety_ok = (
        wer_after.total_clips > 0
        and wer_after.total_ref_words > 0
        and wer_after.empty_hyps <= incumbent_wer.empty_hyps
    )
    promoted = False
    forced = False
    active_path = ""

    elapsed_s = round(time.perf_counter() - t_start, 2)
    report = {
        **summary,
        "trainable_params": trainable,
        "adapted_modules_count": len(adapted_modules),
        "epochs": epochs,
        "epoch_losses": epoch_losses,
        "incumbent_adapter": incumbent_adapter,
        "val_base": wer_base.to_dict(),
        "val_before": incumbent_wer.to_dict(),
        "val_after": wer_after.to_dict(),
        "gate_passed": gate_passed,
        "gate_reason": gate_reason,
        "forced_activation": False,
        "promoted": False,
        "candidate_dir": str(candidate_dir),
        "active_adapter": "",
        "elapsed_s": elapsed_s,
    }
    report_path = candidate_dir / "report.json"
    report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    try:
        os.chmod(report_path, 0o600)
    except OSError:
        pass

    if gate_passed or (force_promote and safety_ok):
        active = promote_adapter(candidate_dir, adapters_dir, expected_base_model=model_id)
        promoted = True
        forced = not gate_passed
        active_path = str(active)
        report["promoted"] = promoted
        report["forced_activation"] = forced
        report["active_adapter"] = active_path
        report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=None)
    parser.add_argument("--clips-dir", type=Path, default=None)
    parser.add_argument("--adapters-dir", type=Path, default=DEFAULT_ADAPTERS_DIR)
    parser.add_argument("--model", default=None, help="base MLX Cohere model id")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", help="inspect verified dataset counts without training")
    mode.add_argument("--rollback", action="store_true", help="roll back active adapter to previous version")
    parser.add_argument("--min-clips", type=int, default=50, help="minimum verified clips required (default: 50)")
    parser.add_argument("--val-fraction", type=float, default=0.2)
    parser.add_argument("--epochs", type=int, default=2)
    parser.add_argument("--lr", type=float, default=3e-5)
    parser.add_argument("--rank", type=int, default=4)
    parser.add_argument("--alpha", type=float, default=32.0)
    parser.add_argument("--dropout", type=float, default=0.05)
    parser.add_argument("--encoder-layers", type=int, default=2,
                        help="number of top Conformer encoder layers to adapt (0 = decoder-only)")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--min-relative-gain", type=float, default=0.0,
                        help="minimum relative WER reduction required to promote (e.g. 0.05 = 5%%)")
    parser.add_argument("--force-promote", action="store_true",
                        help="promote adapter even if held-out WER did not improve")
    parser.add_argument("--json", action="store_true", help="emit JSON summary")
    args = parser.parse_args()

    if args.rollback:
        target = rollback_adapter(args.adapters_dir)
        out = {
            "action": "rollback",
            "adapters_dir": str(args.adapters_dir),
            "active_adapter": str(target) if target else "",
        }
        if args.json:
            print(json.dumps(out, indent=2))
        else:
            if target:
                print(f"Rolled back active adapter to: {target}")
            else:
                print("Disabled active adapter (no previous adapter available).")
        return

    cfg = load_config(args.config)
    clips_dir = resolve_clips_dir(args.clips_dir, DEFAULT_CLIPS_DIR)
    model_id = args.model or cfg.stt.model

    try:
        report = run_finetune(
            clips_dir=clips_dir,
            adapters_dir=args.adapters_dir,
            model_id=model_id,
            language=cfg.stt.language,
            transcript_mode=cfg.stt.transcript_mode,
            min_clips=args.min_clips,
            val_fraction=args.val_fraction,
            epochs=args.epochs,
            learning_rate=args.lr,
            rank=args.rank,
            alpha=args.alpha,
            dropout=args.dropout,
            encoder_layers=args.encoder_layers,
            seed=args.seed,
            min_relative_gain=args.min_relative_gain,
            force_promote=args.force_promote,
            dry_run=args.dry_run,
        )
    except FinetuneBusyError as e:
        if args.json:
            print(json.dumps({"ok": False, "error_code": "already_running", "error": str(e)}))
        else:
            print(f"abra-finetune: {e}", file=sys.stderr)
        sys.exit(1)
    except FinetuneInputError as e:
        if args.json:
            print(json.dumps({"ok": False, "error_code": "invalid_request", "error": str(e)}))
        else:
            print(f"abra-finetune: {e}", file=sys.stderr)
        sys.exit(1)
    except Exception as e:
        err = safe_error_summary(e)
        if args.json:
            print(json.dumps({"ok": False, "error_code": "training_failed", "error": err}))
        else:
            print(f"abra-finetune: {err}", file=sys.stderr)
        sys.exit(1)

    if args.json:
        print(json.dumps(report, indent=2))
        return

    if args.dry_run:
        print(
            f"Verified clips: {report['verified_clips']} "
            f"(train={report['train_clips']}, val={report['val_clips']}, min_clips={report['min_clips']}, "
            f"ready={report['ready']})"
        )
        if report["excluded_counts"]:
            print(f"Excluded: {report['excluded_counts']}")
        return

    vb = report["val_before"]
    va = report["val_after"]
    print(
        f"Held-out WER: {vb['wer']:.4f} -> {va['wer']:.4f} "
        f"({vb['total_edits']} -> {va['total_edits']} / {vb['total_ref_words']} words)"
    )
    print(f"Gate: {'PASS' if report['gate_passed'] else 'REJECT'} — {report['gate_reason']}")
    print(f"Saved: {report['candidate_dir']}")
    if report["promoted"]:
        print(f"Promoted: {report['active_adapter']}")
        print('Enable in ~/.abra/config.toml under [stt]: adapter = "~/.abra/adapters/active"')


if __name__ == "__main__":
    main()
