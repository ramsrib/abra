<p align="center">
  <img src="shells/mac/icon/abra-1024.png" width="128" height="128" alt="abra app icon">
</p>

<h1 align="center">abra</h1>

<p align="center">
  <strong>Private, local voice dictation for macOS.</strong><br>
  Push-to-talk or hands-free, with live captions and voice editing. Clean text appears wherever your cursor is.
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#features">Features</a> ·
  <a href="#privacy-and-your-data">Privacy</a> ·
  <a href="https://github.com/ramsrib/abra/releases/latest">Latest Release</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/review-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/review-light.png">
    <img src="docs/images/review-light.png" width="820" alt="abra Review queue showing a suggested transcript fix with audio playback and inline diff">
  </picture>
</p>

abra is an open-source local voice dictation app for Apple Silicon Macs. Speech recognition runs locally on your Mac by default (MLX for high accuracy, plus an optional ~34 MB native CPU engine for live captions and hands-free dictation), so your audio stays on your device unless you opt into a custom remote speech server or Background review. Over time, abra learns your vocabulary and adapts to your voice.

If you are looking for a private, open-source macOS voice typing alternative to Wispr Flow or Superwhisper, abra may be a good fit.

The name comes from the Aramaic *avra kehdabra*: "I create as I speak."

## Install

Requires an Apple Silicon Mac running macOS 14 or later.

```bash
brew install ramsrib/tap/abra
open /Applications/Abra.app
```

To update:

```bash
brew upgrade --cask abra
```

The app and its speech engine are updated together, pinned to each release.

## Getting started

1. **Grant permissions.** On first launch, abra asks for Microphone, Accessibility, and Input Monitoring.
2. **Wait for the speech model.** There is a one-time download of about 2.3 GB. The menu bar icon shows an hourglass until it finishes.
3. **Dictate.** Hold **Fn**, speak, and release. The text is pasted where your cursor is.
4. **Optional: enable live captions and hands-free mode.** Open **Settings → Models** (`⌘,`) and click **Download (~34 MB)** under **Live streaming & fast local ear**. Once installed, words stream live in the floating pill and double-tapping **Fn** starts hands-free dictation.

Prefer a different key? Right Option and Right Command also work, and you can change the hotkey in Settings.

Holding Fn together with another key (such as Fn+arrows or a keyboard shortcut) passes straight through without producing a transcript.

## Features

### Private on-device speech recognition

abra runs Cohere Transcribe 2.0 locally on Apple Silicon. It is fast, punctuates naturally, and cleans up filler words. Longer dictations transcribe as you pause, so the text is ready right after you release the key.

Need less memory? Switch to Parakeet TDT v3 (about 1.2 GB of RAM) or turn on **Minimal mode** in Settings.

### Live streaming captions and three voice modes

With the optional ~34 MB native CPU engine (`tinyasr`, downloaded from `TelegramMessenger/TinyASR` on Hugging Face with SHA-256 verification from Settings → Models), abra shows words live inside the floating pill as you speak and gives you three modes:

- **Dual (Live + Accurate):** streams live captions on CPU while you speak (~200 MB additional RAM for the native CPU layer). When AI cleanup is enabled, abra also runs a final native CPU pass on release (waiting up to 250 ms) and sends it alongside your configured Python engine's transcript whenever the two disagree after dictionary rules.
- **Fast (Instant CPU):** uses the native CPU engine (~50 ms latency) and pastes directly from the Swift app, so dictation works right away even while the Python engine is still loading. Successful Fast and hands-free transcriptions bypass Python History, Review, and AI cleanup. If Fast decodes empty (when the configured Python engine is ready) or you dictate in a language outside TinyASR's `en`/`ru`/`uk` model, abra falls back to your configured Python engine (Cohere, Parakeet, or custom HTTP), which logs to History and applies your configured AI cleanup or remote server.
- **Accurate (MLX only):** runs your configured Python speech engine (Cohere, Parakeet, or custom HTTP) without the native CPU layer.

### Hands-free dictation

- **Double-tap Fn** (or click **Start Hands-Free** in the menu bar) to dictate continuously without holding a key.
- Sentences stream live in the pill and paste automatically as you pause (bypassing Python History, Review, and AI cleanup), with an automatic 5-minute idle pause.
- Single-tap **Fn**, click **Stop Hands-Free**, or say **"stop listening"** to stop.

### Voice editing and hands-free controls

Voice editing works in both push-to-talk and hands-free mode and can be turned on or off in **Settings → General**:

| Say | What happens |
|---|---|
| **"scratch that"** or **"undo that"** (or **"wait, scratch that"**) | Undoes your last pasted utterance. Uses `⌘Z` in editors, browsers, and chat apps, and automatic backspace deletion in terminals or apps where Undo is unavailable. |
| **"Scratch that, \<new text\>"** | Undoes the last paste and replaces it with the new text in one step. If the previous paste exceeds the 600-character terminal backspace limit, abra leaves it untouched and copies the replacement to your clipboard instead. |
| *"\<first thought\>, scratch that, \<new thought\>"* | Wipes the earlier clause live in the pill and pastes only the new thought. |
| *"\<thought\>, scratch that"* | Discards the current utterance without pasting. |

Undo tracks up to 5 recent pastes from the last 3 minutes in the same app, clears as soon as you type manually or click elsewhere, and caps automatic backspace deletion of the previous paste at 600 characters. Ordinary phrases like *"Don't forget that"*, *"Can you cancel that?"*, or *"Scratch that off the list"* are left untouched.

During an active hands-free session, these session and formatting controls stay active even if Voice editing is turned off:

| Say *(hands-free)* | What happens |
|---|---|
| **"new line"** / **"new paragraph"** | Best-effort line or paragraph break via Shift+Return or pasted newline (behavior depends on the target app or terminal keybindings). |
| **"send it"** / **"press enter"** | Presses Return to submit. |
| **"stop listening"** | Exits hands-free mode cleanly. |

### Learns your vocabulary

- **Dictionary:** add custom replacements for names, acronyms, and technical terms.
- **Memory:** when you fix a transcript in **History** or approve/edit a fix in **Review**, abra learns plausible speech-recognition corrections immediately. Passive edits observed in supported terminal sessions pass through a phonetic filter (reducing prose rewrites, stopword swaps, polarity flips, and typos) and stay staged until they recur (or are re-confirmed in History).

### Adapts to your voice

- **Review:** listen back to flagged clips with inline audio playback and approve, edit, or reject suggested fixes.
- **Fine-tuning on your Mac:** with Cohere Transcribe 2.0 and at least 50 verified clips, abra can fine-tune the local speech model on your Mac. Automatic training is opt-in and runs at most once a day by default while plugged in when eligible, or you can run it manually whenever you want.
- **Safe by default:** a new voice model is only activated if it measurably improves accuracy on your recordings, and you can roll back with one click.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/personalization-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/personalization-light.png">
    <img src="docs/images/personalization-light.png" width="820" alt="abra Personalization settings showing on-device voice adaptation and background review">
  </picture>
</p>

### Optional AI cleanup

Off by default. Turn it on in **Settings** (`⌘,`) to polish transcripts with Groq, Gemini, Anthropic, or any local OpenAI-compatible server (such as Ollama), with an optional backup provider.

### A native macOS app

- Signed and notarized, built with Swift and SwiftUI (with an embedded native Rust CPU layer for live captions and hands-free mode)
- Lives in the menu bar with a single sidebar window (**History**, **Review**, **Dictionary**, **Memory**, and **Settings**)
- Optional floating recording pill with live streaming captions and subtle audio cues
- Customizable push-to-talk and double-tap hands-free hotkey
- Open at login

## Privacy and your data

**Dictation is local by default.** Speech recognition runs on your Mac unless you configure a custom remote speech server.

**Your data stays on your Mac.** Recordings, transcripts, dictionary rules, learned corrections, config, voice adapters, and optional TinyASR CPU models (`~/.abra/models/tinyasr/`) are stored locally under `~/.abra/` (with best-effort owner-only `0700`/`0600` permissions). If optional Temple terminal integration is enabled, recent conversation turns from the focused session can be stored in clip metadata (visible terminal screen lines are never persisted to disk). Downloaded MLX speech models live in your local Hugging Face cache, and basic app preferences (like your chosen hotkey and voice mode) use macOS UserDefaults. You can delete your `~/.abra/` data at any time.

**Cloud features are strictly opt-in.** Nothing is sent to a cloud AI service or remote server unless you turn one of these on:

- **Custom remote speech server:** posts recorded WAV audio to the HTTP server you configure.
- **AI cleanup with a cloud provider:** sends transcript text along with your vocabulary, learned corrections, and any enabled session context to that provider.
- **Background review** (or clicking **Run now** in Personalization): uploads recent recordings, transcripts, vocabulary, and project metadata to your configured Gemini model to check for word mismatches.

**Want local-only dictation?** Leave AI cleanup, Background review, and custom remote speech server off, or turn on **Minimal mode** (disables remote transcription and all cloud AI features; model downloads and update checks may still use the network).

## Build from source

Requires Xcode Command Line Tools, [uv](https://docs.astral.sh/uv/), and [ffmpeg](https://ffmpeg.org/) (`brew install uv ffmpeg`). Install [Rust](https://rustup.rs/) (`cargo`) if you want to build with the embedded TinyASR CPU layer (`make app` compiles it automatically when `cargo` is present; plain Swift builds still work without it).

```bash
git clone https://github.com/ramsrib/abra && cd abra
uv sync
make app    # build, sign, and install /Applications/Abra.app
make dev    # build and relaunch Abra.app using this checkout's engine
make test   # run the offline unit tests
```

See [`config.example.toml`](config.example.toml) for all configuration options.

## Documentation

For contributors and anyone curious about the internals:

- [`ARCHITECTURE.md`](ARCHITECTURE.md): how the macOS app and Python speech engine fit together
- [`docs/voice-interface.md`](docs/voice-interface.md): the two-tier voice architecture (fast local CPU reflex + high-accuracy MLX) and roadmap
- [`EXPERIMENTS.md`](EXPERIMENTS.md): model benchmarks, latency numbers, and what worked
- [`NOTES.md`](NOTES.md): engineering notes and design decisions

Issues and pull requests are welcome.

## Prior art

abra builds on ideas from other open-source dictation apps, both worth a look:

- [VoiceInk](https://github.com/Beingpax/VoiceInk)
- [Handy](https://github.com/cjpais/Handy)

## Security

Report a security problem privately, not in a public issue: see
[SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). Distributed macOS builds also statically embed a modified copy of Apache-2.0-licensed [TinyASR](https://github.com/dkaraush/tinyasr); see [`THIRD_PARTY_LICENSES.txt`](THIRD_PARTY_LICENSES.txt) for full third-party license text and modification notices.
