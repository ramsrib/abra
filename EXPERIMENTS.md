# abra — experiment backlog

The full map of things worth trying, in rough order. Each experiment is a
numbered folder under `experiments/` that answers **one question**; winners
graduate into the real app, losers get a paragraph in this file explaining
why. Numbers get assigned when an experiment actually starts — the order
below is a suggestion, not a commitment.

## Phase 1 — prove the loop

### 01 · Python end-to-end prototype ✅ graduated
**Question:** does hotkey → record → parakeet-mlx → paste feel instant enough to use daily?

**Answer: yes.** Proven in three days of daily-driving, then promoted into the
real package (`abra/engine` + `abra/shell`). What it established:

| date | finding |
|---|---|
| 2026-07-16 | Full loop feels instant: parakeet on M-series transcribes 2–6s clips in ~250ms warm. |
| 2026-07-16 | v2 emitted all-`<unk>` for a 6.9s English clip (2046ms). Re-run later on the same wav: perfect transcript from the same model. Transient runtime corruption, plausibly Metal under memory pressure — watch for recurrence. |
| 2026-07-17 | Latency spikes (800–1400ms vs ~250ms baseline) cluster after idle gaps — model paged out. Confirmed from clips.db: 859ms avg <30s idle → 1650ms avg >5m idle, max 8.8s. Led to the engine keep-warm heartbeat. |
| 2026-07-18 | Hard hang, Ctrl+C-immune. `sample` showed a CoreAudio lock-order deadlock between PortAudio's stream stop and the HAL IO thread — triggered by per-clip stream start/stop churn. Fix: one persistent mic stream, tones via afplay, transcription on a worker thread, exit via os._exit. Also: process footprint grew to 5.9GB after ~a day — watch memory over long sessions. |
| 2026-10-17 | Engine footprint 16GB after 15 days uptime, nearly all IOAccelerator (Metal) regions, mostly swapped. Repro: active memory flat at 1.21GB while `mx.get_cache_memory()` grew ~0.25GB per varying-length clip (8.5GB after 30) — MLX's buffer cache, whose default limit is min(1.5× recommended working set, 0.95× RAM), ~22.8GiB on this 24GB M2. `mx.clear_cache()` after each transcription holds it at 0 for ~45ms/clip; a 512MB cache limit cost ~200ms/clip instead. Shipped in 0.2.8. |
| 2026-07-16→18 | Mishear collection became the personal-dictionary seed rules (vocab.toml) and its test set. |

### 02 · STT, Live Repair & Shadow Teacher bench ✅ graduated
**Question:** why were accent/jargon mishears forcing constant edits, and what local STT + optional repair + shadow teacher stack wins on real clips?

**Answer (2026-12-14, 30 real clips / 21 verified failure checkpoints — full tables in `experiments/02-stt-repair-bench/README.md`):**
- **Parakeet (v3 & v2) was the primary acoustic bottleneck** (`0/21` v3, `3/21` v2 on the failure set) — it mangled speech into phonetically unrelated words (*"What do we really need"* → *"Would be really nude"*, *"the platform"* → *"D platform"*, *"we own Temple"* → *"we want temple"*) that text-only repair could not recover.
- **Local STT winner on M2 Air (24 GB):** **`mlx-community/cohere-transcribe-2.0-8bit`** (`clean` mode) — **573 ms p50**, flat **2.46 GB RAM (2.61 GB peak)**, zero truncations, native PEFT LoRA support. Parakeet (`~1.2 GB`) stays as the swappable low-RAM fallback.
- **Killed STT contenders:** `parakeet-v2` (14.3%), `distil-whisper-large-v3` (14.3%), `Qwen3-ASR-1.7B-8bit` (33.3%), `granite-speech-5.0-2b` (**6.95 GB peak RAM** on M2 Air — too heavy for laptops), `openai/gpt-4o-transcribe` (silently truncated two 13–14s clips).
- **Killed local LLMs for live repair:** On M2 Air, `Qwen3-1.7B-4bit` (`1015 ms`, 1.55 GB, `4.8%`) hallucinated prompt examples and `Qwen2.5-3B-Instruct-4bit` (`1449 ms`, 2.21 GB, `28.6%`) dropped sentences. Even `Qwen3-8B-4bit` on an M6 Mac Mini (`1263 ms`) only hit `52.4%`.
- **Winning Live Repair stack (keep-alive HTTPS):** **`groq:qwen/qwen3.8-27b`** (`~183–279 ms` p50, `reasoning_effort="none"`) with automatic transparent fallback to **`gemini:gemini-3.5-flash-lite`** (`~599 ms`, `thinkingLevel="minimal"`). Note: Gemini 4 models (`hydrogen`/`carbon`/`argon`) reject `minimal` thinking (`low` only → 1.8–3.1s), making them too slow for live repair.
- **Winning Async Shadow Teacher:** **`gemini-4-neon`** (direct audio, **20/21 = 95.2%** without even seeing Temple context; `gemini-3.8-flash` = 19/21 at lower cost).
- **Graduated into:** `abra/engine/{config,stt,context,memory,repair,edit_watcher,teacher}.py` + `abra/cli/review.py`.

## Phase 2 — make it pleasant

### Hotkey ergonomics
**Question:** which activation gesture disappears from conscious thought?

- Right Option hold (current) vs F13/F14 (remapped via Karabiner) vs double-tap-and-hold a modifier
- ~~The Fn key is special-cased by macOS and invisible to pynput — test whether a
  CGEventTap can see it~~ **ANSWERED 2026-07-19: yes.** The Swift shell's CGEventTap
  sees Fn (keycode 63 in flagsChanged) and hold-Fn-to-talk works. pynput limitation
  confirmed as Python-shell-only.
- Push-to-talk vs toggle (tap to start, tap to stop) for long dictation
- **Kill criteria:** anything that misfires during normal typing, or that you have to think about.

### Text injection methods
**Question:** what's the most reliable way to land text in *every* app?

- **Pasteboard + ⌘V** (current): works everywhere, but clobbers/restores the clipboard —
  test the restore race in Electron apps (Slack, VS Code, Discord) and terminals
- **CGEvent per-character keystrokes:** no clipboard involvement; test speed on long
  transcripts and behavior with non-ASCII
- **Accessibility API (`AXUIElement`) insertion:** cleanest when it works; map which
  apps support it and fall back per-app
- **Output:** a decision matrix (app × method → works?), and the fallback chain the real app should use.

### VAD + audio hygiene
**Question:** can silence trimming and auto-stop cut perceived latency further?

- Silero VAD (tiny, fast) to trim leading/trailing silence before STT
- Auto-stop on N seconds of silence for toggle mode
- Chunk long recordings at pause boundaries so transcription overlaps speech
- **Measure:** latency delta on real clips; false-cut rate on slow, thoughtful speech.

## Phase 3 — the magic

### LLM cleanup pass
**Question:** how much does a local LLM polish add, and is the latency worth it?

- Models: Qwen 2.5 3B / Llama 3.2 3B via Ollama or MLX; also try a 1B for speed
- Tasks, in increasing ambition: strip fillers ("um", "you know", repeated words) →
  punctuation/capitalization → self-correction handling ("meet at 3 — no wait, 4" → "meet at 4")
- Prompted rewrite vs constrained edit (the model can hallucinate; measure fidelity, not just fluency)
- **Measure:** added latency (target ≤ 500 ms), and a blind A/B — raw vs cleaned — over 20 real dictations.
- Make it a toggle from day one; raw STT is often fine for quick messages.

### Context-aware formatting
**Question:** does knowing the frontmost app improve output enough to justify the plumbing?

- Read the frontmost app via NSWorkspace: Slack → casual + emoji ok, Mail → paragraphs,
  VS Code/terminal → code-comment style, no smart quotes
- Feed app identity into the cleanup prompt
- This is the commercial dictation apps' real differentiator — worth an honest attempt before deciding it's gimmick.

### Personal dictionary — ⭐ killer feature, build early
**Question:** can a custom vocabulary fix the proper-noun problem (names, products, project jargon)?

Day-one usage already produced the test set: "CTU"→CPU, "UV run a bra"→uv run abra,
"Come in and push"→commit and push, "Oome"→OOM, and more — all preserved in
clips.db, seeded into vocab.toml / vocab.local.toml.

- Post-STT fuzzy replacement table (cheap, works with any engine)
- Engine-level: initial-prompt biasing (whisper) / keyword boosting where supported
- LLM-pass injection: "the user's vocabulary includes: …"
- **Measure:** proper-noun accuracy on the Phase 1 clip suite before/after.

### Local pause-chunked streaming transcription ✅ shipped (in `stream.py` + `AbraShell`)
**Question:** can we cut post-release STT latency on 10–30s clips from ~900–1500ms down to ~150–250ms while keeping STT 100% local?

- **Shipped approach:** `cohere-transcribe-2.0-8bit` stays 100% local (so personal LoRA fine-tuning still applies). While Fn is held, `AbraShell` flushes 16 kHz float32 PCM chunks every 450 ms over stdio (`stream_start` / `stream_chunk` / `stream_end` / `stream_abort`, opt-out via `ABRA_STREAMING=0` with automatic fallback to batch WAV).
- **Pause-boundary chunking (`abra/engine/stream.py`):** A pure-numpy 50 ms RMS detector splits right at ≥400 ms pauses after ≥2.0 s of speech (or a 10 s max cap) and transcribes completed segments on a background MLX worker thread while the user keeps speaking. Full raw audio is preserved untouched for `clips.db`, Signal B Shadow Teacher, and LoRA training.
- **On Fn release:** Only the short final tail needs transcribing; completed segments + tail are joined and passed into one coherent dictionary + repair pass. If any background segment errors, `finish()` falls back to a full-audio transcription instead of dropping text.
- **Next measurement:** Track post-release `stt_ms` p50/p95 on 10–30 s live clips and verify zero boundary word-drop regressions.

### Two-stage Shadow Teacher gate (`gemini-decision-2`) ✅ shipped (in `teacher.py`)
**Question:** can a non-generative multimodal decision model (`gemini-decision-2`, single prefill pass, `$0.10/1M` input tokens, `$0` output tokens) triage unreviewed clips and judge Review diffs before invoking `gemini-4-neon`?

- **Measured on 18 real clips (audio WAV + pasted transcript + project context):**
  - **Real + synthetic word errors (6/6):** 100% caught as `substantive_error` (including `"US build"` vs spoken `"iOS build"`, `"Cloud Opus"` vs spoken `"Claude Opus"`, negation flips, and domain-noun errors).
  - **Clean matches + cosmetic Review diffs (9/9):** 100% classified as `exact` or `minor_style` (`P(error) ≤ 0.28`), skipping `gemini-4-neon` completely.
  - **Empty / noise clips (2/2):** 100% caught as `no_speech` with `P(clean) ≤ 0.08` vs `≥ 0.77` for all real speech clips — giving automatic noise filtering (`status = 'noise'`) before LoRA training.
  - **Audio-grounded A/B Review judge (8 pairs with swapped order):** 0% position bias on clear errors (`0.84–0.94` for the true transcript in both A/B orders); cleanly separated substantive errors (`P(sub) ≥ 0.94`) from cosmetic diffs (`P(sub) ≤ 0.03`).
  - **Speed & cost:** `315–372 ms` warm keep-alive vs `~8.8 s` for `gemini-4-neon` (~25× faster); `614` avg input tokens, `0` output tokens (`~$0.061` per 1,000 clips).
- **Shipped design:** `DecisionGate` protocol + `GeminiDecisionGate` in `abra/engine/teacher.py` (enabled by default for Gemini teacher; opt out via `--no-gate` or `teacher_gate_enabled = false`). Degrades cleanly to Stage-2 `gemini-4-neon` on any Decisions API error.

### 03 · Native `tinyasr` Reflex Core, Live Streaming & Dual-ASR (in progress)
**Question:** can embedding a 32 MB CPU-only INT4 Zipformer (`dkaraush/tinyasr`) natively in `AbraShell` unlock instant 60 ms startup, live streaming captions in the floating pill, zero-latency Dual-ASR cross-checking alongside Cohere, and a foundation for hands-free mode + voice editing?

- **Measured on 110 verified clips (730.4 s) on Apple Silicon:**
  - `tinyasr` (`en-ru-uk`, `beam=4`, 32 MB download, 245 MB RSS, 60–87 ms load, 44–52 ms p50, 91–114× RT) achieved **7.59% clean WER** vs `parakeet-tdt-0.6b-v3` (**12.95% clean WER**, 640 MB, 1.08 GB RSS, 4.9 s load, 112 ms p50) — beating Parakeet on every axis while running purely on CPU.
  - `cohere-transcribe-2.0-8bit` remains #1 on accuracy (**5.13% clean WER**, 0 empty clips, on-device MLX LoRA support).
  - Running `tinyasr` (CPU) in parallel with `cohere` (MLX GPU) adds 0 ms wall-clock latency; both agreed word-for-word on 70% of clean clips (82% exact) and the Dual-ASR oracle improved clean WER to **4.58%** (16.86% all 110).
- **Design & 4-layer roadmap:** see [`docs/voice-interface.md`](docs/voice-interface.md). Building Layer 1 first (native `CTinyASR` + `TinyASR.swift` wrapper, live streaming pill, `fast`/`dual`/`accurate` modes, and `secondary_transcript` cross-check in Live Repair).

### On-device MLX QLoRA fine-tune on real personal clips (`abra-finetune`) ✅ validated
**Question:** does on-device Apple Silicon MLX QLoRA fine-tuning of `cohere-transcribe-2.0-8bit` improve held-out WER on a realistic early personal corpus (~84 verified clips: 69 train / 15 held-out val)?

| Run | Config | Trainable params | Wall time | Held-out WER (195 ref words) | Gate |
|---|---|---:|---:|---|---|
| Base | `cohere-transcribe-2.0-8bit` (no adapter) | 0 | — | `10.26%` (20 edits) | baseline |
| Run 1 | `rank=16, alpha=32, enc=4, lr=1e-4, 3 ep` | 2,658,304 | 56.5 s | `12.82%` (25 edits) | **REJECT** (overfit; loss `0.65 → 0.19`) |
| Run 2 | `rank=4, alpha=32, enc=2, lr=3e-5, 2 ep` | 582,656 | 37.5 s | **`6.67%` (13 edits, −35% relative)** | **PASS → promoted** |

- **Takeaway:** On this 84-clip corpus (69 train / 15 held-out val), comparing the two full configurations shows the higher-capacity Run 1 setup overfit and was caught by the held-out WER promotion gate, while the more regularized Run 2 configuration (`rank=4`, top 2 encoder layers, `lr=3e-5`, 2 epochs) reduced held-out WER by **35% relative** in **37.5 s** on Apple Silicon. Individual factors (rank, layer count, LR, epochs) were not ablated separately; `abra-finetune` defaults were updated to Run 2 as a safer starting point, still protected by the held-out WER gate on every corpus.

## Phase 4 — become a real app

### Swift menu bar shell
**Question:** what does the production skeleton look like?

- SwiftUI menu bar app: proper Microphone/Accessibility/Input Monitoring permission flows,
  recording indicator (floating pill or menu bar animation), launch at login, sparkle-free updates later
- CGEventTap at HID level — retest the Fn key here
- Embed the Phase 1 winner: whisper.cpp links directly; parakeet needs a helper process or a port
- Read VoiceInk's source first (github.com/Beingpax/VoiceInk) — it has already hit
  the event-tap and pasteboard-restore edge cases; Handy (github.com/cjpais/Handy) for the Rust/Tauri angle.

### Python-daemon + thin-client architecture (alternative)
**Question:** can the Python prototype just… stay, with a Swift/menu-bar veneer over a local daemon?

- Keeps MLX Python ecosystem access (models, VAD, LLM) without porting
- Costs: process management, install story, memory footprint
- Decide only after the Swift shell experiment shows how painful embedding is.

## Parking lot (unordered)

- Multilingual / code-switching dictation (parakeet is English-only; whisper handles Tamil/Hindi mixing)
- Voice commands mixed into dictation ("new line", "send it")
- iOS companion (keyboard extension) — different beast entirely
- ~~Whole-system dictation history with search~~ ✅ shipped in 0.3 (`History` pane with audio playback, search, and `Correct…`)
- ~~Fine-tuning/LoRA on own voice if accuracy plateaus~~ ✅ shipped in 0.3 (`abra-finetune` / `lora.py` / `eval.py`, native Apple Silicon MLX QLoRA gated on held-out WER)

---

**Working rules:** one question per experiment · measure before opinion ·
keep the recorded clip suite as the shared benchmark · a killed experiment
gets a paragraph here on why, so it stays killed.
