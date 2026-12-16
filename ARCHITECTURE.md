# abra architecture

## The decision (2026-07-19)

**Engine/shell split. The engine is Python, permanently. Shells are
replaceable.** Decided before feature work began so that features are never
built on throwaway code.

Rationale: every planned feature — personal dictionary, LLM cleanup,
context-aware formatting, vocabulary biasing, the corpus store — is
text-and-data pipeline logic between STT output and paste. None of it touches
the platform. The platform-coupled pieces (hotkey, mic, tones, paste, menu
bar) are small, feature-free, and cheap to rewrite per shell generation.
The STT bench therefore stops being an architecture gate: whichever backend
wins becomes an engine-internal choice.

```
┌─ shell (replaceable) ──────┐      ┌─ engine (permanent, Python) ──────────────────────┐
│ hotkey · mic · tones ·     │ ───▶ │ Context ∥ STT → dictionary → Repair (optional)    │
│ paste · menu bar           │ ◀─── │ + clips.db, memory.db, edit_watcher, teacher      │
└────────────────────────────┘      └───────────────────────────────────────────────────┘
   abra/shell (Python)                 abra/engine
   shells/mac (Swift, daily)           abra/cli (review, finetune)
```

## Product thesis: local-owned STT + cloud self-improving loop (2026-12-14)

**STT stays local; cloud is strictly optional and used for non-critical acceleration and teaching.**

- **Local STT = the owned, evolving core.** Keeping transcription on-device (`cohere-transcribe-2.0-8bit` default, swappable to `parakeet-tdt-0.6b-v3` for low-RAM mode) keeps audio private, works offline, and — crucially — gives us full control of the weights so on-device MLX QLoRA fine-tunes (`abra-finetune`) adapt the local model itself to the user's accent and vocabulary.
- **Cloud = optional booster & teacher.** Fast cloud repair (`groq:qwen/qwen3.8-27b` ~180–280ms with automatic `gemini:gemini-3.5-flash-lite` fallback) bridges today's accuracy gap, and the async Shadow Teacher (`gemini-4-neon` on saved `.wav`s) catches mistakes without manual proofreading. Personal LoRA fine-tuning runs natively on Apple Silicon via MLX (no PyTorch or cloud GPU required), gated on strict held-out WER improvement.
- **Everything optional & swappable.** Every heavy or networked component (`repair`, `context`, `memory`, `edit_watcher`, `keep_warm`) can be disabled independently in `~/.abra/config.toml` or all at once via `--minimal` / `minimal = true`. Switching STT between `cohere` and `parakeet` (lazy imports) never affects the rest of the pipeline.

### Self-improving loop invariants

1. **Never treat an unedited send as ground truth.** Signal A (`edit_watcher.py`) watches the focused Temple session transcript after paste: identical submissions are marked `unedited_send` (not `corrected`) so hitting Enter on a typo never poisons memory or fine-tuning. Only actual human edits write `corrected` (`user_edit`) and immediately update `~/.abra/memory.db`.
2. **Async Shadow Teacher catches bad sends (Signal B).** `abra-teacher` re-listens to unreviewed `.wav` files off the live path in two stages: an optional single-pass `DecisionGate` (`gemini-decision-2`, opt-out via `--no-gate`) triages non-speech clips as `noise` (excluded from LoRA training) and short-circuits clean matches as `teacher_agreed`, escalating only substantive errors to `gemini-4-neon`. On Stage-2 diffs, deterministic comparison requires exact canonical match (preserving identifiers, numeric signs, and punctuation; normalizing only case, optional trailing period, and non-negating contractions), and the audio-grounded A/B judge suppresses cosmetic differences and teacher hallucinations before marking `flagged` for `abra-review` or the in-app **Review** queue (1-key approve/edit into `memory.db` and verified ground truth; rejecting leaves `corrected = NULL`).
3. **State-guarded DB updates.** Async teacher and review writes are guarded against `status` / `corrected IS NULL` so they can never overwrite a newer human correction.
4. **Privacy & scoping.** Temple context is only captured when Temple is the frontmost macOS app (`lsappinfo`). Ambient provider API keys are strictly scoped to their vendor's official hostname (custom/local endpoints like Ollama never receive `OPENAI_API_KEY`). Corpus and memory directories/DBs use owner-only `0700`/`0600` permissions, and diagnostic logs never print raw correction text.

## Layout

- `abra/engine/` — `config.py` (`~/.abra/config.toml` + env overrides), `stt.py` (pluggable `cohere` / `parakeet` / `http` backends + optional LoRA adapter loading, lazy imports), `lora.py` (native MLX QLoRA `LoRALinear`, safetensors save/load, atomic promote/rollback), `eval.py` (verified dataset exporter, WER metrics, promotion gate), `stream.py` (pause-chunked local streaming STT over any `SttBackend`), `dictionary.py` (`vocab.toml` + `~/.abra/vocab.local.toml`), `context.py` (Temple `control.sock` protocol 5 `sessions.focused`, falling back to `sessions.ls` on an older Temple, + git/transcript context, frontmost-gated), `memory.py` (`~/.abra/memory.db` learned correction memory), `repair.py` (pluggable keep-alive HTTPS repair LLMs + fallback chain), `edit_watcher.py` (Signal A), `teacher.py` (Signal B `abra-teacher`), `scheduler.py` (idle-gated background `auto_teacher` & AC-power/process-group-supervised `auto_finetune`), `core.py` (Engine pipeline + parallel context + deferred MLX cache clear), `store.py` (SQLite corpus + additive migrations), `serve.py` (stdio JSON protocol)
- `abra/cli/` — `review.py` (`abra-review` terminal queue + `--stats --json`), `finetune.py` (`abra-finetune` native MLX QLoRA trainer + held-out WER promotion gate)
- `abra/shell/` — the Python shell: pynput hotkey, persistent mic stream, afplay tones, pasteboard injection. In-process `Engine`, no protocol hop.
- `shells/mac/` — the native Swift/SwiftUI shell (daily driver), talking to `abra-engine` over stdio: `Theme.swift` (unified Ink & Paper / Obsidian & Chalk monochrome palette, inverted primary buttons, custom switches, keycaps, cards), `Core.swift` (engine stdio client, CoreAudio capture + live RMS meter, hotkey tap, audio player, store), `MainWindow.swift` (unified `NSSplitViewController` + toolbar + main menu), `Sidebar.swift`, `SettingsPanes.swift` (`General` / `Models` / `Personalization` + Voice Adaptation hero card + atomic `config_set`), `ReviewPane.swift` (scalable triage queue with inline WAV playback, keyboard triage, bulk preview, undo), `LibraryPanes.swift` (`History`, `Dictionary`, `Memory`), `MenuBarPopover.swift`, `RecordingHUD.swift`, and `#if DEBUG` `SnapshotMode.swift`.
- `scripts/` — `dev.sh` (`make dev` / `make prod`), `dev-monitor.py` (`make dev-status` / `make dev-watch`), release scripts.
- `tests/` — offline unit & regression test suite (`make test`).
- `experiments/` — disposable bench harnesses and A/B tests only.
- `clips/` — the corpus (wavs + clips.db). Local-only, gitignored.
- `vocab.toml` — seed dictionary rules, committed, shipped with the engine.
- `config.example.toml` — documented template for `~/.abra/config.toml`.

## User data lives outside the engine copy (2026-07-25)

`~/.abra/vocab.local.toml` is the *only* personal dictionary on a machine.
Anything a user creates must sit outside whichever engine copy happens to be
running: a checkout and `~/.abra/engine` are two installs of the same program,
and rules written next to one are invisible to the other — the app and
`make run` silently disagreed about the dictionary until this moved out.
Same reasoning as `clips/` being a fixed path rather than a relative one.

Corollary: the engine owns the file, not the shells. Reading, writing,
validating and merging happen in `dictionary.py`; a shell only renders what
the protocol hands it, so every shell shows the same rules and none can
invent its own file format.

## Shell ↔ engine protocol

Newline-delimited JSON over stdio (`uv run abra-engine`). stdout is
protocol-only; diagnostics go to stderr. Defined and versioned in
`abra/engine/serve.py` — that docstring is the authoritative spec.

- `{"event": "ready", "model": …}` emitted once at startup
- `ping` → liveness + model id
- `transcribe {wav, started?, ended?, confirm_paste?}` → `{text, raw_text, stt_ms, repair_ms, duration_s, clip_id}`
  — `text` is post-dictionary + post-repair (paste this); `raw_text` is the STT output.
  When `confirm_paste: true`, the engine defers arming Signal A until the shell sends
  `paste_confirmed {clip_id}` right after paste (re-verifying frontmost focus and tab identity).
  The engine logs the clip to the corpus itself unless started with `--no-save`.
- `paste_confirmed {clip_id}` → `{clip_id, armed}` — arms Signal A at the exact paste boundary.
- `stream_start {stream_id?, started?}` / `stream_chunk {stream_id, format, pcm_b64}` /
  `stream_end {stream_id, ended?, confirm_paste?}` / `stream_abort {stream_id}` —
  optional pause-chunked local streaming over stdio (`f32` or `i16` 16 kHz mono PCM).
  Completed speech segments after ≥400 ms pauses (or 10 s cap) transcribe on a background
  worker thread while the user keeps speaking; `stream_end` transcribes only the final tail,
  preserves the full raw audio for `clips.db` / Shadow Teacher / LoRA training, and runs one
  coherent dictionary + repair pass over the joined text. Older shells or `ABRA_STREAMING=0`
  fall back cleanly to `transcribe {wav}`.
- `status` → `{stt_backend, stt_model, stt_adapter, repair_provider, repair_model, context_enabled, memory_enabled, memory_count, edit_watcher_enabled, flagged_count, clip_status_counts}`
- `dictionary` / `dictionary_add {from, to}` / `dictionary_remove {from}` →
  `{path, rules: [{from, to, builtin}]}` — all three answer with the full
  post-change list, so a shell never has to model the merge itself. `builtin`
  rules come from `vocab.toml` and are read-only; writes only ever touch
  `~/.abra/vocab.local.toml`. Rejected edits come back as `ok: false` with a
  human-readable `error` to show verbatim.
- `recent_clips {limit?, before_id?, query?}` → `{clips, total, next_cursor}` —
  paginated dictation history with optional text search and on-disk `audio_path`
  for inline playback.
- `correct_clip {clip_id, corrected_text}` → `{clip_id, learned, memory_count}` —
  idempotent human correction from History; records verified ground truth and
  updates `~/.abra/memory.db` (unrecording prior correction diffs on re-edit).
- `memory_list` / `memory_delete {correction_id}` → `{entries}` — lists or
  forgets learned correction pairs in `~/.abra/memory.db`.
- `review_list {limit?, before_id?, project?, query?}` →
  `{total, next_cursor, projects, items}` — flagged Shadow Teacher queue with
  bracket-safe structured `segments`, `changed_words`, and on-disk `audio_path`.
- `review_decide {clip_id, decision, corrected_text?}` /
  `review_decide_batch {decisions}` /
  `review_undo {clip_id, expected_reviewed_at}` — resolves single or batch (up
  to 100) flagged items with isolated per-item results and optimistic-lock
  session undo (`reopen_review` + reversing only memory pairs recorded by that
  exact decision).
- `config_get` / `config_set {updates}` → `{config, saved, restart_required}` —
  flock-serialized `0600` atomic updates to `~/.abra/config.toml` with redacted
  URL credentials, zero raw API key echoing, and automatic key clearing on
  provider switch.
- `adapter_rollback` → `{active_adapter, reloaded}` — rolls back `~/.abra/adapters/active`
  to the previous promoted MLX LoRA adapter, hot-reloading live when the engine is
  following the managed `active` symlink (`reloaded: true`).
- `learning_status` / `learning_run_teacher` / `learning_run_finetune` →
  `{learning, started?}` — inspects `~/.abra/learning_state.json` or triggers
  an on-demand background teacher / LoRA fine-tune pass (rejected in minimal
  mode; stdout stays strictly request-response).

## Hard-won platform rules (do not relearn these)

1. Open the mic stream once per session; arm/disarm capture. Per-clip
   CoreAudio start/stop deadlocks intermittently in the HAL (lock-order
   inversion, `sample`d 2026-07-18).
2. No audio output streams in-process — tones play via `afplay`.
3. The shell's main thread must never enter blocking C calls: MLX and
   audio work live on worker threads so Ctrl+C always lands. Exit with
   `os._exit`; "clean" audio teardown is what used to hang. The Swift shell
   too: every AVAudioEngine call runs on its audio queue under a watchdog
   (a main-thread `start()` froze the app for good, `sample`d 2026-09-22),
   and the engine is rebuilt whenever the input device changes.
4. Mic permission belongs to the hosting terminal for the Python shell —
   and some privacy-focused terminals ship without any mic entitlement
   (recording silently yields zeros). The native shell owns its own
   permissions (part of why it exists).
5. The model gets paged out during idle and costs seconds on wake — the
   engine keep-warm heartbeat exists because clip data proved it
   (859ms avg <30s idle vs 1650ms avg >5m, max 8.8s).
6. The shell supervises the engine: auto-restart with exponential backoff,
   bounded at 5 consecutive failures, then a visible give-up with a pointer
   to `~/Library/Logs/abra-shell.log` (where engine stderr and protocol
   failures are recorded — Finder-launched apps have no stderr otherwise).
7. A running instance survives bundle replacement (`brew upgrade`,
   `make release`) executing old code — quit and relaunch after upgrades.
