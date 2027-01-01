# Voice Interface Roadmap & Two-Tier Architecture

Abra started as a hold-Fn push-to-talk dictation app powered by local MLX Automatic Speech Recognition (ASR) models (`cohere-transcribe-2.0-8bit`, ~2.3 GB on disk, ~2.6 GB RAM). That stack is great for accuracy and personal LoRA fine-tuning, but a 2+ GB GPU model is too heavy to stay always-listening or stream live words at ~50 ms on CPU.

Adding a lightweight native Rust speech engine ([`tinyasr`](https://github.com/dkaraush/tinyasr), Apache-2.0, ~32 MB INT4 Zipformer, ~200 MB additional CPU RAM, ~60 ms cold start) inside `AbraShell` unlocks a **two-tier voice interface** for macOS, with a modular Swift/Rust bridge that can later be adapted for other Apple platforms.

## Two-Tier Architecture: Reflex + Deliberate

In this design, **Reflex** is the fast, always-available native CPU tier that reacts in tens of milliseconds, and **Deliberate** is the heavier GPU/Python tier that optimizes for maximum transcription accuracy and personalization:

1. **Reflex Layer (native Swift + `libtinyasr.a`, CPU-only, ~60 ms startup, ~200 MB additional RAM)**
   - Embedded directly in `AbraShell`, wired straight to `AudioCapture`'s 16 kHz float32 stream with zero IPC overhead.
   - Handles real-time streaming captions in the floating pill, Silero Voice Activity Detection (VAD), learned End-of-Utterance (EOU) detection, instant Fast/hands-free dictation, and voice-editing triggers.
2. **Deliberate Layer (Python/MLX + optional Live Repair + personal LoRA)**
   - Handles high-accuracy full-context transcription (`cohere-transcribe-2.0-8bit`, Parakeet TDT v3, or custom HTTP), personal LoRA voice adaptation, contextual Live Repair, and future pluggable external command/agent hooks.

Because the Reflex layer runs on CPU performance cores while MLX runs on the Apple Silicon GPU, both layers decode concurrently in Dual mode (in live usage, `AbraShell` waits up to 250 ms for the secondary CPU transcript before dispatching to the Python engine).

## Benchmark Summary (110 Real Dictation Clips, Apple Silicon)

Measured offline against a corpus of 110 verified dictation clips (730.4 s total: 71 clean clips + 39 harder edited clips) using Word Error Rate (WER):

| Engine | Download | Peak RSS | Cold Load | p50 Latency | Speed | Clean 71 WER | All 110 WER |
|---|---:|---:|---:|---:|---:|---:|---:|
| `cohere-transcribe-2.0-8bit` (MLX) | 2,300 MB | 2,611 MB | 927 ms | 77 ms | 66x RT | **5.13%** | **17.75%** |
| `tinyasr` (`en-ru-uk`, `beam=4`, CPU) | **32 MB** | **245 MB** | **60-87 ms** | **44-52 ms** | **91-114x RT** | **7.59%** | **20.6-20.7%** |
| `parakeet-tdt-0.6b-v3` (MLX) | 640 MB | 1,083 MB | 4,868 ms | 112 ms | 51x RT | 12.95% | 24.60% |
| Dual oracle (`cohere` + `tinyasr`) | 2,332 MB | 2,856 MB | - | 77 ms (offline parallel) | - | **4.58%** | **16.86%** |

Key takeaways:
- **Beats Parakeet v3 across the board:** 41% fewer errors on clean clips (7.59% vs 12.95%), 20x smaller download, 4.4x less RAM, 2.2x faster p50, 56x faster cold load, and zero Metal cache growth.
- **Cohere stays #1 for accuracy & personalization:** 5.13% vs 7.59% clean WER, zero dropped short clips, and native on-device MLX LoRA fine-tuning. (`tinyasr` float32 checkpoints are open-sourced, but training currently requires Linux + CUDA + Icefall + `k2` + QAT re-export.)
- **Concurrent cross-check improves Live Repair:** `tinyasr` and `cohere` agreed word-for-word on 70% of clean clips (82% exact match when agreeing), and `tinyasr` caught Cohere stutters/slips on 9/110 clips. Passing `tinyasr`'s transcript as `secondary_transcript` when Live Repair is enabled and the post-dictionary transcripts disagree gives Live Repair two independent acoustic reads instead of guessing from one.
- **Push-to-talk VAD note:** `tinyasr`'s built-in Silero VAD can drop very short utterances or append `"..."` when `Fn` is released quickly. For push-to-talk, `scripts/tinyasr_ptt_ext.rs` exposes a direct `no_vad` full-context decode (`tinyasr_ptt_decode`) alongside streaming `session` mode.

## Phased Foundation Plan

### Layer 1: Native `tinyasr` Core, Live Streaming Pill & Dual-ASR (shipped in v0.4.0)
- **Reusable C/Rust/Swift wrapper:** `scripts/build-tinyasr.sh` builds a static `libtinyasr.a` from a pinned commit of `dkaraush/tinyasr` with `tinyasr_ptt_decode` appended from `scripts/tinyasr_ptt_ext.rs`, wrapped in `CTinyASR` + `TinyASR.swift`. (The macOS model downloader currently uses `Process` + `/usr/bin/gzip`; iOS/iPadOS portability via native zlib is future work.)
- **Live streaming floating pill:** While holding `Fn`, `TinyASR` streams live committed + partial text directly into the monochrome floating pill next to the waveform.
- **Three operating modes (user-selectable):**
  - `dual` (default when model installed): live streaming pill + concurrent `tinyasr` CPU transcript (with up to 250 ms bounded wait) sent as `secondary_transcript` to the Python engine + Live Repair for cross-checking when Live Repair is enabled and the two transcripts disagree.
  - `fast`: native Swift `tinyasr` (~50 ms latency, ~200 MB additional CPU RAM alongside the background Python engine); pastes directly from Swift without logging to Python History, Review, or AI cleanup, and works immediately even before Python/MLX finishes booting. Falls back to the configured Python engine (Cohere, Parakeet, or custom HTTP) if a short clip decodes empty while Python is ready, or if the configured language is outside `en`/`ru`/`uk`.
  - `accurate`: configured Python engine only (no `tinyasr`).
- **On-demand model manager:** Downloads `en-ru-uk.tzf.gz` + `silero_vad.onnx.gz` (~34 MB) from `TelegramMessenger/TinyASR` on Hugging Face into `~/.abra/models/tinyasr/` with `0700`/`0600` permissions, SHA-256 verification of each download, and per-file safe replacement.

### Layer 2: Hands-Free Mode + Voice Editing ("Scratch That" / Undo) (shipped in v0.4.0)
- **Hands-free toggle (double-tap `Fn` or menu bar):** Continuous dictation using `tinyasr`'s Silero VAD + learned EOU head to commit finished sentences automatically (pasting directly from Swift, bypassing Python History/Review/AI cleanup) with a 5-minute idle pause.
- **Shipped voice editing & hands-free commands:**
  - *In-flight (before paste):* Punctuation-bounded `"<clause>, scratch that, <new clause>"` wipes the earlier clause and keeps only the replacement; trailing `"<thought>, scratch that"` discards the utterance without pasting.
  - *Post-paste:* A **Last-Utterance Buffer** (up to 5 recent pastes, 180-second expiry, matched by frontmost app bundle ID, cleared on manual typing or mouse click) lets standalone or cue-prefixed `"scratch that"` / `"undo that"` (and leading `"Scratch that, <replacement>"`) trigger immediate undo via `Cmd+Z` in apps with enabled native Undo or paced Backspace deletion (up to 600 chars) in terminals and non-undoable canvases.
  - *Hands-free session & formatting controls:* `"new line"` / `"new paragraph"` (best-effort Shift+Return or clipboard newline), `"send it"` / `"press enter"` (Return), and `"stop listening"` (exits hands-free). These hands-free controls stay active during hands-free sessions even if Voice editing is toggled off.
  - *Audio cues:* Distinct subtle cues for *committed* (`voice-commit.wav`) and *undone* (`voice-undo.wav`).
- **Future voice-editing expansions:** `"Wait, actually..."` standalone revision trigger, `"replace X with Y"`, `"make that shorter"`, per-window focus tracking, and a dedicated *command heard* cue.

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
