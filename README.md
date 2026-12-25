<p align="center">
  <img src="shells/mac/icon/abra-1024.png" width="128" height="128" alt="abra app icon">
</p>

<h1 align="center">abra</h1>

<p align="center">
  <strong>Private, local voice dictation for macOS.</strong><br>
  Hold a key, speak, release. Clean text appears wherever your cursor is.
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

abra is an open-source push-to-talk voice dictation app for Apple Silicon Macs. By default, speech recognition runs locally on your Mac with MLX, so your audio never leaves your device while you dictate. Over time, abra learns your vocabulary and adapts to your voice.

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

Prefer a different key? Right Option and Right Command also work, and you can change the hotkey in Settings.

Holding Fn together with another key (such as Fn+arrows or a keyboard shortcut) passes straight through without producing a transcript.

## Features

### Private on-device speech recognition

abra runs Cohere Transcribe 2.0 locally on Apple Silicon. It is fast, punctuates naturally, and cleans up filler words. Longer dictations transcribe as you pause, so the text is ready right after you release the key.

Need less memory? Switch to Parakeet TDT v3 (about 1.2 GB of RAM) or turn on **Minimal mode** in Settings.

### Learns your vocabulary

- **Dictionary:** add custom replacements for names, acronyms, and technical terms.
- **Memory:** when you correct a transcript in **History** or approve a fix in **Review**, abra picks up recurring corrections automatically.

### Adapts to your voice

- **Review:** listen back to flagged clips with inline audio playback and approve, edit, or reject suggested fixes.
- **Fine-tuning on your Mac:** with Cohere Transcribe 2.0 and at least 50 verified clips, abra can fine-tune the local speech model on your Mac. Automatic training is opt-in and runs at most once a day while plugged in when eligible, or you can run it manually whenever you want.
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

- Signed and notarized, built with Swift and SwiftUI
- Lives in the menu bar with a single sidebar window (**History**, **Review**, **Dictionary**, **Memory**, and **Settings**)
- Optional floating recording indicator
- Customizable push-to-talk hotkey
- Open at login

## Privacy and your data

**Dictation is local by default.** Speech recognition runs on your Mac unless you configure a custom remote speech server.

**Your data stays on your Mac.** Recordings, transcripts, dictionary rules, learned corrections, config, and voice models are stored locally under `~/.abra/` with owner-only permissions. Downloaded speech models live in your local Hugging Face cache, and basic app preferences (like your chosen hotkey) use macOS UserDefaults. You can delete your `~/.abra/` data at any time.

**Cloud features are strictly opt-in.** Nothing is sent to a cloud AI service unless you turn one of these on:

- **AI cleanup with a cloud provider:** sends transcript text along with your vocabulary, learned corrections, and any enabled session context to that provider.
- **Background review** (or clicking **Run now** in Personalization): uploads recent recordings, transcripts, vocabulary, and project metadata to your configured Gemini model to check for word mismatches.

**Want local-only dictation?** Leave AI cleanup and Background review off, or turn on **Minimal mode** (disables remote transcription and all cloud AI features; model downloads and update checks may still use the network).

## Build from source

Requires Xcode Command Line Tools, [uv](https://docs.astral.sh/uv/), and [ffmpeg](https://ffmpeg.org/) (`brew install uv ffmpeg`).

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

[MIT](LICENSE)
