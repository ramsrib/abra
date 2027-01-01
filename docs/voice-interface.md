# Voice Interface Roadmap & Two-Tier Architecture

Abra started as a hold-Fn push-to-talk dictation app powered by local MLX Automatic Speech Recognition (ASR) models (`cohere-transcribe-2.0-8bit`, ~2.3 GB on disk, ~2.6 GB RAM). That stack is great for accuracy and personal LoRA fine-tuning, but a 2+ GB GPU model is too heavy to stay always-listening or stream live words at ~50 ms on CPU.

Adding a lightweight native Rust speech engine ([`tinyasr`](https://github.com/dkaraush/tinyasr), Apache-2.0, ~32 MB INT4 Zipformer, ~200 MB additional CPU RAM, ~60 ms cold start) inside `AbraShell` unlocks a **two-tier voice interface** for macOS, with a modular Swift/Rust bridge that can later be adapted for other Apple platforms.

## Two-Tier Architecture: Reflex + Deliberate

In this design, **Reflex** is the fast, always-available native CPU tier that reacts in tens of milliseconds, and **Deliberate** is the heavier GPU/Python tier that optimizes for maximum transcription accuracy and personalization:

1. **Reflex Layer (native Swift + `libtinyasr.a`, CPU-only, ~60 ms startup, ~200 MB additional RAM)**
   - Embedded directly in `AbraShell`, wired straight to `AudioCapture`'s 16 kHz float32 stream with zero IPC overhead.
   - Handles real-time streaming captions in the floating pill, Silero Voice Activity Detection (VAD), learned End-of-Utterance (EOU) detection, instant Fast/hands-free dictation, and voice-editing triggers.
2. **Deliberate Layer (Python/MLX + optional Live Repair + personal LoRA)**
   - Handles high-accuracy full-context transcription (`cohere-transcribe-2.0-8bit`, Parakeet TDT v3, or custom HTTP), personal LoRA voice adaptation, and contextual Live Repair (while `AbraShell` routes explicit commands to pluggable local CLI or webhook hooks).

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
  - `fast`: native Swift `tinyasr` (~50 ms latency, ~200 MB additional CPU RAM alongside the background Python engine); pastes directly from Swift without logging to Python History, Review, or transcript refinement, and works immediately even before Python/MLX finishes booting. Falls back to the configured Python engine (Cohere, Parakeet, or custom HTTP) if a short clip decodes empty while Python is ready, or if the configured language is outside `en`/`ru`/`uk`.
  - `accurate`: configured Python engine only (no `tinyasr`).
- **On-demand model manager:** Downloads `en-ru-uk.tzf.gz` + `silero_vad.onnx.gz` (~34 MB) from `TelegramMessenger/TinyASR` on Hugging Face into `~/.abra/models/tinyasr/` with `0700`/`0600` permissions, SHA-256 verification of each download, and per-file safe replacement.

### Layer 2: Hands-Free Mode + Voice Editing ("Scratch That" / Undo) (shipped in v0.4.0)
- **Hands-free toggle (double-tap `Fn` or menu bar):** Continuous dictation using `tinyasr`'s Silero VAD + learned EOU head to commit finished sentences automatically (pasting directly from Swift, bypassing Python History/Review/transcript refinement) with a 5-minute idle pause.
- **Shipped voice editing & hands-free commands:**
  - *In-flight (before paste):* Punctuation-bounded `"<clause>, scratch that, <new clause>"` wipes the earlier clause and keeps only the replacement; trailing `"<thought>, scratch that"` discards the utterance without pasting.
  - *Post-paste:* A **Last-Utterance Buffer** (up to 5 recent pastes, 180-second expiry, matched by frontmost app bundle ID, cleared on manual typing or mouse click) lets standalone or cue-prefixed `"scratch that"` / `"undo that"` (and leading `"Scratch that, <replacement>"`) trigger immediate undo via `Cmd+Z` in apps with enabled native Undo or paced Backspace deletion (up to 600 chars) in terminals and non-undoable canvases.
  - *Hands-free session & formatting controls:* `"new line"` / `"new paragraph"` (best-effort Shift+Return or clipboard newline), `"send it"` / `"press enter"` (Return), and `"stop listening"` (exits hands-free). These hands-free controls stay active during hands-free sessions even if Voice editing is toggled off.
  - *Audio cues:* Distinct subtle cues for *committed* (`voice-commit.wav`) and *undone* (`voice-undo.wav`).
- **Future voice-editing expansions:** `"Wait, actually..."` standalone revision trigger, `"replace X with Y"`, `"make that shorter"`, per-window focus tracking, and a dedicated *command heard* cue.

### Layer 3: Always-On Addressable Mode (available on `main`, upcoming release)
- **Local passive standby:** Uses `tinyasr`'s Silero VAD + streaming CPU decoder (`WakeWord.swift` for parsing/state types; `main.swift` for lifecycle and the rolling 10-second timer) so no audio leaves the Mac while waiting in standby. Opt-in and off by default (`Settings → General` or menu bar popover); requires the local TinyASR model, **Dual** or **Fast** mode (disabled in Accurate mode), and a supported TinyASR language (`en`, `ru`, `uk`).
- **Strict wake grammar & custom wake phrases:** Supports greeted wake (`"Hey Abra, ..."`, `"Okay Abra, ..."`), punctuation-paused bare wake (`"Abra, ..."`), bare wake + known voice commands (`"Abra scratch that"`, `"Abra send it"`), and custom natural phrases (e.g. `"Hey Jarvis"`, `"C-3PO"`), while ignoring ordinary prose mentions (`"Abra is an open source app"`, `"Abra-cadabra"`).
- **Rolling 10-second follow-up window:** Both bare wake (`"Hey Abra"`) and addressed wake instructions open a rolling 10-second engaged window with a distinct inverted **Abra** badge in the floating pill (separate from the menu bar's passive standby banner); a bare wake also plays a subtle ascending chime (`voice-wake.wav`) when sounds are enabled. While engaged, `"go to sleep"` returns to passive standby (leaving the microphone active for the wake phrase); `"Hey Abra, start hands-free"` enters continuous hands-free dictation (where `"stop listening"` exits hands-free back to wake standby); and `"Abra, turn off wake mode"` disables wake listening completely.
- **Lifecycle safety:** Push-to-talk and hands-free suspend and resume wake standby cleanly; macOS sleep/wake tears down capture before sleep and attempts to resume standby after wake when eligible, with bounded mic retry.

### Layer 4: Pluggable Command & Computer-Use Hook (available on `main`, upcoming release)
- **Decoupled utterance routing (`CommandHook.swift`):** Opt-in under `Settings → General → Automation` with two trigger modes: **Prefix** (`"Command, <instruction>"` or `"Run command <instruction>"`, excluding prose like `"Run command line tools"`) and **Wake** (routes wake-addressed utterances plus any unaddressed follow-up speech spoken while the engaged wake window is open; the rolling 10-second timeout pauses while a command runs and restarts when it finishes).
- **Structured `snake_case` JSON event contract:**
  ```json
  {
    "schema_version": 1,
    "transcript": "...",
    "mode": "command",
    "source": "push_to_talk",
    "active_app": "...",
    "active_bundle_id": "...",
    "window_title": "...",
    "selected_text": "...",
    "last_paste": "...",
    "timestamp": "..."
  }
  ```
- **Local CLI sink:** Runs local executables directly via `Foundation.Process` (never `/bin/sh`) with `F_SETNOSIGPIPE` + `SIGPIPE` ignored, a single hard 15-second timeout, bounded stdout/stderr drain, and process-group `SIGKILL` cleanup on timeout. Abra delivers the event locally, though the user-configured executable itself is not network-sandboxed.
- **Webhook sink:** Requires `https://` for non-localhost hosts, refuses all HTTP 3xx redirects, enforces a 256 KB streaming response cap, and blocks remote (non-localhost) webhooks in **Minimal mode** (localhost services are permitted locally and may themselves make outbound requests).
- **Privacy, logging & safe actions:** `selected_text` is always emitted (`""` when disabled or unavailable, capped at 4,000 characters), defaults off, and skips elements identified as `AXSecureTextField` or whose Accessibility role cannot be read. Hook targets persist in UserDefaults and hook errors log to `~/Library/Logs/abra-shell.log`, so avoid embedding credentials in target strings or returning sensitive data in error messages. Hook responses return `action` (`"none"`, `"paste"`, `"copy"`, or `"replace_last"`), optional `text`, and `status`; dispatch-time focus and paste-ID pinning prevent late hook replies from overwriting text in a different app (falling back safely to clipboard copy).
- **Future expansions:** Lightweight local intent classifier (`dictate` | `edit` | `command` | `ignore`) and 100x realtime offline transcription for long recordings using `tinyasr_file`'s bounded ~3 MB audio window + `tinypar` paragraph formatting.
