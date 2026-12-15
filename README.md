<p align="center">
  <img src="shells/mac/icon/abra-1024.png" width="128" alt="abra icon">
</p>

# abra

Local push-to-talk dictation for macOS that adapts to your voice over time.
**Hold Fn, speak, release** — clean text appears wherever your cursor is.
Speech-to-text stays 100% on-device on Apple Silicon so your audio stays local
and personal LoRA adapters can fine-tune the model to your accent and vocabulary.

> *abracadabra* — from the Aramaic **avra kehdabra**: "I create as I speak."

- **Local-first STT** — `cohere-transcribe-2.0-8bit` on Apple's MLX by default
  (~570ms warm, ~2.5GB RAM, native filler cleanup), with pause-chunked local
  streaming so longer dictations transcribe while you speak. Need lower memory?
  Switch to `parakeet-tdt-0.6b-v3` (~1.2GB RAM) or `--minimal` mode at any time.
- **Modular & optional** — every extra stage (live LLM repair, terminal context,
  correction memory, edit watching) can be toggled independently in
  `~/.abra/config.toml` or turned off together via `minimal = true`.
- **Personal dictionary** — phrase rules fix *your* recurring mishears
  ("come in and push" → "commit and push"); edit from the menu bar
  (**Dictionary…**) or in `~/.abra/vocab.local.toml`.
- **Self-improving loop** — optional live repair (`groq`, `gemini`, `anthropic`,
  or any OpenAI-compatible/local endpoint), async Shadow Teacher (`abra-teacher`),
  1-key diff review (`abra-review` → `~/.abra/memory.db`), and on-device MLX
  QLoRA fine-tuning (`abra-finetune`) gated on held-out WER.
- **Native macOS shell** — menu bar app, hold-Fn (or right Option / right ⌘)
  hotkey with combo pass-through, launch at login, and a mic indicator that only
  lights while recording.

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

Requires an Apple Silicon Mac on macOS 13+.

### Configuration (optional)

Copy `config.example.toml` to `~/.abra/config.toml` to customize:

- **Switch STT model or low-RAM mode:** set `backend = "parakeet"` (or launch
  with `--parakeet` / `--minimal`).
- **Enable fast live repair:** configure `[repair]` with `groq` (fastest, with
  optional `gemini` fallback), `gemini`, `anthropic`, or a local `openai_compat`
  endpoint. Without an API key configured, abra runs 100% locally.
- **Enable personal LoRA adapter:** once trained via `abra-finetune`, set
  `adapter = "~/.abra/adapters/active"` under `[stt]`.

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
  `memory.py`, `repair.py`, `edit_watcher.py`, `teacher.py`, `lora.py`,
  `eval.py`, `store.py`, and `serve.py`
- `abra/cli/` — `abra-review` (1-key diff reviewer) and `abra-finetune`
  (on-device MLX QLoRA trainer with held-out WER promotion gate)
- `shells/mac/` — native Swift menu bar shell (daily driver)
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
Unedited sends are never treated as training ground truth; only verified edits
or approved Shadow Teacher clips enter `~/.abra/memory.db` and `abra-finetune`.
Delete `clips/` or `~/.abra/` anytime.

## Prior art

[VoiceInk](https://github.com/Beingpax/VoiceInk) ·
[Handy](https://github.com/cjpais/Handy) — different takes on the same idea,
both worth reading.

## License

MIT
