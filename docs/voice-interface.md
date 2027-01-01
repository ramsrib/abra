# Voice Interface Roadmap & Two-Tier Architecture

Abra started as a hold-Fn push-to-talk dictation app powered by local MLX models (`cohere-transcribe-2.0-8bit`, ~2.3 GB on disk, ~2.6 GB RAM). That stack is great for accuracy and personal LoRA fine-tuning, but a 2+ GB GPU model is too heavy to stay always-listening, stream live words at 50 ms on CPU, or run with zero Python setup.

Adding a lightweight native Rust speech engine ([`tinyasr`](https://github.com/dkaraush/tinyasr), Apache-2.0, ~32 MB INT4 Zipformer, ~200 MB CPU RAM, ~60 ms cold start) inside `AbraShell` unlocks a **two-tier voice interface** for macOS and a reusable Swift/Rust core portable across Apple platforms and WebAssembly.

## Two-Tier Architecture: Reflex + Deliberate

1. **Reflex Layer (native Swift + `libtinyasr.a`, CPU-only, ~60 ms startup, ~200 MB RAM)**
   - Embedded directly in `AbraShell`, wired straight to `AudioCapture`'s 16 kHz float32 stream with zero IPC overhead.
   - Handles real-time streaming captions in the floating pill, Silero VAD, learned End-of-Turn (EOU) detection, instant Fast/Lite dictation (zero Python/MLX required), long-audio streaming, and voice-editing triggers.
2. **Deliberate Layer (Python/MLX + optional Live Repair + personal LoRA)**
   - Handles high-accuracy full-context transcription (`cohere-transcribe-2.0-8bit`), personal LoRA voice adaptation, contextual Live Repair, and pluggable external command/agent hooks.

Because the Reflex layer runs purely on CPU performance cores (via GCD `dispatch_apply_f`) while MLX runs on the Apple Silicon GPU, both layers can run **in parallel with zero added wall-clock latency**.

## Benchmark Summary (110 Real Dictation Clips, Apple Silicon)

Measured against a corpus of 110 verified dictation clips (730.4 s total: 71 clean clips + 39 harder edited clips):

| Engine | Download | Peak RSS | Cold Load | p50 Latency | Speed | Clean 71 WER | All 110 WER |
|---|---:|---:|---:|---:|---:|---:|---:|
| `cohere-transcribe-2.0-8bit` (MLX) | 2,300 MB | 2,611 MB | 927 ms | 77 ms | 66x RT | **5.13%** | **17.75%** |
| `tinyasr` (`en-ru-uk`, `beam=4`, CPU) | **32 MB** | **245 MB** | **60-87 ms** | **44-52 ms** | **91-114x RT** | **7.59%** | **20.6-20.7%** |
| `parakeet-tdt-0.6b-v3` (MLX) | 640 MB | 1,083 MB | 4,868 ms | 112 ms | 51x RT | 12.95% | 24.60% |
| Dual oracle (`cohere` + `tinyasr`) | 2,332 MB | 2,856 MB | - | 77 ms (parallel) | - | **4.58%** | **16.86%** |

Key takeaways:
- **Beats Parakeet v3 across the board:** 41% fewer errors on clean clips (7.59% vs 12.95%), 20x smaller download, 4.4x less RAM, 2.2x faster p50, 56x faster cold load, and zero Metal cache growth.
- **Cohere stays #1 for accuracy & personalization:** 5.13% vs 7.59% clean WER, zero dropped short clips, and native on-device MLX LoRA fine-tuning. (`tinyasr` float32 checkpoints are open-sourced, but training currently requires Linux + CUDA + Icefall + `k2` + QAT re-export.)
- **Parallel cross-check is free:** `tinyasr` and `cohere` agreed word-for-word on 70% of clean clips (82% exact match when agreeing), and `tinyasr` caught Cohere stutters/slips on 9/110 clips. Passing `tinyasr`'s transcript as `secondary_transcript` when they disagree gives Live Repair two independent acoustic reads instead of guessing from one.
- **Push-to-talk VAD note:** `tinyasr`'s built-in Silero VAD can drop very short utterances or append `"..."` when `Fn` is released quickly. For push-to-talk, the bridge exposes a direct `no_vad` full-context decode alongside streaming `session` mode.

## Phased Foundation Plan

### Layer 1: Native `tinyasr` Core, Live Streaming Pill & Dual-ASR (building now)
- **Reusable C/Rust/Swift wrapper:** `scripts/build-tinyasr.sh` builds a static `libtinyasr.a` from a pinned commit of `dkaraush/tinyasr` with a tiny push-to-talk direct-decode C entry point (`tinyasr_ptt_decode`), wrapped in a standalone `CTinyASR` + `TinyASR.swift` module (portable to iOS/iPadOS/macOS).
- **Live streaming floating pill:** While holding `Fn`, `TinyASR` streams live committed + partial text directly into the monochrome floating pill next to the waveform.
- **Three operating modes (user-selectable):**
  - `dual` (default when model installed): live streaming pill + parallel `tinyasr` CPU transcript sent as `secondary_transcript` to the MLX engine + Live Repair for cross-checking (skipped when Live Repair is off).
  - `fast`: native Swift `tinyasr` only (~50 ms, ~200 MB RAM, works immediately even before Python/MLX boots; pastes directly from Swift without logging to Python History/Review, and falls back to MLX if a short clip decodes empty while MLX is ready).
  - `accurate`: MLX engine only (no `tinyasr`).
- **On-demand model manager:** Downloads `en-ru-uk.tzf.gz` + `silero_vad.onnx.gz` (~34 MB) into `~/.abra/models/tinyasr/` with SHA-256 verification and atomic install.

### Layer 2: Hands-Free Mode + Voice Editing ("Scratch That" / Undo)
- **Hands-free toggle (e.g. double-tap `Fn`):** Continuous dictation using `tinyasr`'s Silero VAD + learned End-of-Turn (EOU) head to commit finished sentences automatically while staying near-zero CPU during silence.
- **In-flight & post-paste voice editing:**
  - *In-flight (before paste):* Say "scratch that", "never mind", or "wait, actually..." while streaming in the pill to wipe or revise the live draft before it reaches the editor.
  - *Post-paste:* Maintain a **Last-Utterance Buffer** (pasted text, character count, target app/window, timestamp) so saying "scratch that" / "undo that" triggers immediate undo (`Cmd+Z` or exact deletion), "replace X with Y" / "make that shorter" edits in place, and "press enter" / "send it" fires control keys.
  - Distinct subtle audio cues for *committed*, *undone*, and *command heard*.

### Layer 3: Always-On Addressable Mode (Wake & Intent Gate)
- Low-CPU idle Silero VAD + local `tinyasr` listening (no audio leaves the Mac while idle).
- Explicit wake address ("Abra, ..." / "Hey Abra...") plus a short follow-up window (~10 s) and an optional lightweight intent gate (`dictate` | `edit` | `command` | `ignore`).
- Unmistakable visual state in the pill and menu bar distinguishing *passively listening* from *actively capturing*.

### Layer 4: Pluggable Command & Computer-Use Hook
- Decouple voice capture from output sinks so every finalized utterance emits a structured `snake_case` JSON event:
  ```json
  {
    "transcript": "...",
    "mode": "command",
    "active_app": "...",
    "window_title": "...",
    "selected_text": "...",
    "last_paste": "..."
  }
  ```
- Route utterances to three sinks: **Dictate** (paste), **Edit** (undo/rewrite/keys), or **Command Hook** (a user-configured local CLI or webhook that can drive shell automation, coding assistants, or computer-use agents and stream status back to the pill).
- Also enables 100x realtime offline transcription for long recordings using `tinyasr_file`'s bounded ~3 MB audio window + `tinypar` paragraph formatting.
