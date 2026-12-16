<p align="center">
  <img src="shells/mac/icon/abra-1024.png" width="128" alt="abra icon">
</p>

# abra

Local push-to-talk dictation for macOS that adapts to your voice over time.
**Hold Fn, speak, release** — clean text appears wherever your cursor is.
Speech-to-text stays 100% on-device on Apple Silicon so your audio stays local
and personal LoRA adapters can fine-tune the model to your accent and vocabulary.

> *abracadabra* — from the Aramaic **avra kehdabra**: "I create as I speak."

- **Local-first speech recognition** — **Cohere Transcribe 2.0**
  (`cohere-transcribe-2.0-8bit`) on Apple Silicon MLX by default (~570 ms warm,
  ~2.5 GB RAM, native filler cleanup), with pause-chunked local streaming so
  longer dictations transcribe while you speak. Need lower memory? Switch to
  **Parakeet TDT v3** (~1.2 GB RAM) or Minimal mode at any time.
- **Modular & optional** — every extra stage (AI cleanup, terminal context,
  correction memory, edit watching) can be toggled independently in
  **Settings (`⌘,`)** or `~/.abra/config.toml`, or turned off together via
  `minimal = true`.
- **Personal dictionary & memory** — add phrase replacements in **Dictionary**
  (`~/.abra/vocab.local.toml`) and let **Memory** (`~/.abra/memory.db`) learn
  automatically from your edits and reviewed clips.
- **Self-improving loop** — optional AI cleanup (`groq`, `gemini`, `anthropic`,
  or any OpenAI-compatible/local endpoint with automatic backup provider),
  two-stage Shadow Teacher (`gemini-decision-2` gate + `gemini-4-neon`),
  keyboard-driven **Review** queue with inline audio playback and undo, and
  on-device MLX LoRA voice adaptation gated on held-out WER. Enable hands-free
  background review and daily voice adaptation in **Personalization**, or drive
  them manually via `abra-teacher` / `abra-finetune`.
- **Native macOS app** — high-contrast monochrome menu bar popover and unified
  sidebar window (**History**, **Review**, **Dictionary**, **Memory**,
  **General**, **Models**, **Personalization**), optional obsidian floating
  recording indicator, hold-Fn (or Right ⌥ / Right ⌘) hotkey with combo
  pass-through, and Open at login.

## Install

```bash
brew install ramsrib/tap/abra
open /Applications/Abra.app
```

The cask installs the signed & notarized app, its dependencies, and the engine.
Grant Microphone, Accessibility, and Input Monitoring prompts, wait out the
one-time model download (~2.3GB for `cohere-transcribe-2.0-8bit`; menu bar icon
shows an hourglass), then hold **Fn** and talk. Holding the hotkey while
pressing any other key (Fn+arrows, ⌘ shortcuts) passes straight through with no
recording and no sound.

Updates: `brew upgrade abra` — the app and engine move together, pinned to each
release.

Requires an Apple Silicon Mac on macOS 14+.

### Configuration (optional)

Configure everything from **abra ▸ Settings… (`⌘,`)**, or copy the template
with owner-only permissions:

```bash
install -m 600 config.example.toml ~/.abra/config.toml
```

- **100% on-device by default:** AI cleanup is off until you explicitly enable
  it in Settings or `~/.abra/config.toml`.
- **Switch speech model or low-memory mode:** choose **Parakeet TDT v3** or
  **Minimal mode** in Settings (or pass `--parakeet` / `--minimal`).
- **Enable AI cleanup (opt-in):** configure `[repair]` with `enabled = true`
  and `groq` (with optional `gemini` backup), `gemini`, `anthropic`, or a local
  `openai_compat` endpoint such as Ollama. When enabled with a cloud provider,
  transcript text and enabled session context are sent to that provider.
- **Enable automatic review & voice adaptation (opt-in):** in **Settings ▸ Personalization**,
  toggle **Review recordings automatically** (uploads recent recordings to your
  configured Gemini teacher model every 6h while idle) and **Adapt voice model
  automatically** (trains locally at most once per day on AC power when 25+ new
  verified clips accumulate), or trigger **Run now** / **Train now** on demand.
  Promoted voice models hot-load automatically when **Adapt voice model
  automatically** is enabled (unless a custom adapter path is pinned) or when
  `adapter = "~/.abra/adapters/active"` is set under `[stt]`.

### From source (development)

```bash
git clone https://github.com/ramsrib/abra && cd abra
uv sync           # engine deps (needs uv + ffmpeg: brew install uv ffmpeg)
make app          # build, sign, install /Applications/Abra.app
make dev          # relaunch Abra.app pointed at this checkout's engine
make test         # offline unit & MLX test suite
```

## How it works

```
hold key ──▶ mic capture (chunked stream) ──▶ local MLX STT ──▶ dictionary ──▶ optional repair ──▶ paste
                                                                                                     │
                        on-device MLX LoRA ◀── memory.db ◀── Signal A (edits) + Signal B (teacher) ◀─┘
```

The load-bearing decision (see `ARCHITECTURE.md`): a **permanent Python engine**
behind a newline-delimited stdio JSON protocol, with **replaceable shells** — a
Swift menu bar app (`shells/mac`) and a Python terminal shell (`abra/shell`).

- `abra/engine/` — pluggable `stt.py` (`cohere` / `parakeet` / `http`),
  `stream.py` (pause-chunked local streaming), `dictionary.py`, `context.py`
  (optional Temple control socket integration, degrades cleanly when absent),
  `memory.py`, `repair.py`, `edit_watcher.py`, `teacher.py`, `scheduler.py`
  (idle-gated background teacher & AC-power/process-group-supervised LoRA
  trainer), `lora.py`, `eval.py`, `store.py`, and `serve.py`
- `abra/cli/` — `abra-review` (1-key diff reviewer) and `abra-finetune`
  (on-device MLX QLoRA trainer with held-out WER promotion gate)
- `shells/mac/` — native Swift/SwiftUI macOS app (menu bar popover, floating
  recording indicator, unified History/Review/Dictionary/Memory/Settings window)
- `vocab.toml` — shipped seed dictionary rules; yours live in
  `~/.abra/vocab.local.toml`
- `config.example.toml` — documented template for `~/.abra/config.toml`
- `EXPERIMENTS.md` · `NOTES.md` — benchmark history and engineering notes

## Self-improving CLI workflow

```bash
make teacher                   # async Shadow Teacher audit on unreviewed clips
make review                    # 1-key approve/edit flagged diffs into memory.db
make finetune ARGS="--dry-run" # check verified clip readiness for local LoRA
make finetune                  # train on Apple Silicon & promote only if WER improves
```

## Your data

Every dictation stores its wav + metadata (timings, model, audio levels,
transcript) in `clips/` with owner-only permissions — local, gitignored, yours.
Audio never leaves your Mac during dictation. Optional cloud features are
explicitly opt-in: enabling a cloud AI cleanup provider sends transcript text
and enabled session context to that provider, and enabling **Review recordings
automatically**, clicking **Run now** in **Personalization**, or running
`abra-teacher` sends saved `.wav` clips and transcripts to your configured
teacher model (default Gemini) for audit.
Unedited sends are never treated as training ground truth; only verified edits
or approved Shadow Teacher clips enter `~/.abra/memory.db` and `abra-finetune`.
Delete `clips/` or `~/.abra/` anytime.

## Prior art

[VoiceInk](https://github.com/Beingpax/VoiceInk) ·
[Handy](https://github.com/cjpais/Handy) — different takes on the same idea,
both worth reading.

## License

MIT
