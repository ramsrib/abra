# Engineering notes & chores

The third notebook, complementing the other two:

- **`ARCHITECTURE.md`** — decisions and invariants (things that stay true)
- **`EXPERIMENTS.md`** — product/research questions and their findings
- **`NOTES.md`** (this file) — internal detail: engineering chores, operational
  knowledge, and todos that are neither architecture nor experiments.
  User-visible bugs/features graduate to GitHub issues.

## Todo

- [ ] **0.3: bundle the engine into Abra.app** (python-build-standalone +
  pre-synced deps in Resources) — removes the uv/git/`~/.abra/engine`
  dependency entirely; cask shrinks to "install app". The headline chore.
- [ ] **Self-relaunch after upgrade** — a running instance survives
  `brew upgrade`/`make release` bundle swaps and keeps executing old code
  ("zombie instance"). Detect the bundle change on disk and prompt to relaunch.
- [ ] **Dictionary rules that write themselves** — the window is manual
  today. The corpus already holds `raw_text` and the `corrected` column, so a
  mishear you fix once is recoverable: diff raw vs corrected, propose the
  phrase pair, let the user accept. Needs a correction path first — either
  "Fix Last Dictation…" in the menu (prefilled with what abra just heard) or
  mining `clips.db` in the background. Rules land in the same
  `~/.abra/vocab.local.toml`; auto-proposed ones probably want a marker
  (separate `[auto]` table?) so they're distinguishable from hand-written.
- [ ] **STT bench (experiment 02)** — blocked on ~30 hand-corrected clips in
  `clips/clips.db` (`corrected` column; workflow in the clips section of the
  old experiment notes / `make stats`).
- [ ] **Memory watch** — engine grew to 5.9GB after ~a day of use, and to
  16GB after 15 days (2026-10-17). Not a leak: active memory flat at 1.2GB,
  the MLX buffer cache grew ~0.25GB per clip. 0.2.8 clears it after every
  transcription. Close this once a multi-day run stays near ~1.3GB
  (`footprint $(pgrep -f bin/abra-engine)`).
- [ ] **Per-app paste matrix** — AX insertion where supported, ⌘V fallback;
  test clipboard-restore races in Electron apps.
- [ ] **First-word clipping check** — resuming the paused AVAudioEngine on
  hotkey press takes ~tens of ms; verify no speech onset is lost, else add a
  pre-roll buffer.

## Operational knowledge

- **Release**: `make release` does everything (build → sign → notarize →
  staple → zip → GitHub release → cask bump). Notary credentials in `.env`
  (App Store Connect API key, same convention as sibling projects).
  Bump `CFBundleShortVersionString` + `CFBundleVersion` first.
- **After any upgrade/release, quit and relaunch the app** — see zombie
  instance above.
- **Shell log**: `~/Library/Logs/abra-shell.log` — engine lifecycle, engine
  stderr, protocol failures. First place to look when the menu shows ⚠.
- **Engine supervision**: auto-restart with exponential backoff (1→16s),
  gives up after 5 consecutive failures with a log pointer. Counter resets on
  each successful `ready`.
- **Homebrew postflight runs with a sanitized PATH** — always use
  `#{HOMEBREW_PREFIX}/bin/...` absolute paths in the cask.
- **The cask pins the engine to the release tag** — breaking `main` never
  affects users; things reach brew users only via `make release`.
- **Corpus queries**: `make stats`, or sqlite3 against `clips/clips.db`
  (`clips` + `sessions` tables).
