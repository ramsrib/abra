# Engineering notes & chores

The third notebook, complementing the other two:

- **`ARCHITECTURE.md`** — decisions and invariants (things that stay true)
- **`EXPERIMENTS.md`** — product/research questions and their findings
- **`NOTES.md`** (this file) — internal detail: engineering chores, operational
  knowledge, and todos that are neither architecture nor experiments.
  User-visible bugs/features graduate to GitHub issues.

## Todo

- [ ] **0.4: bundle the engine into Abra.app** (python-build-standalone +
  pre-synced deps in Resources) — removes the uv/git/`~/.abra/engine`
  dependency entirely; cask shrinks to "install app". The headline chore.
- [ ] **Self-relaunch after upgrade** — a running instance survives
  `brew upgrade`/`make release` bundle swaps and keeps executing old code
  ("zombie instance"). Detect the bundle change on disk and prompt to relaunch.
- [x] **STT bench + live repair + self-improving loop (experiment 02, 2026-12-14)** — graduated `cohere-transcribe-2.0-8bit` (swappable with `parakeet`), keep-alive Groq/Gemini repair, Temple `control.sock` context, `~/.abra/memory.db`, Signal A `edit_watcher`, Signal B `abra-teacher`, and `abra-review`.
- [x] **Milestone 3: Temple `sessions.focused` integration** — Temple's read-only `sessions.focused` (protocol 5, snake_case) returns the session whose terminal has the keyboard (`not_found` while a field, sheet or overlay has it), its engine-verified local `transcript`, and with `screen: true` the visible `screen_lines` for local and SSH tabs; abra falls back to `sessions.ls` only on `invalid` (an older Temple), and `paste_confirmed` re-checks identity with `screen: false`. Pre-paste offset + focus-verified `paste_confirmed` arming in `AbraShell`. (Was `sessions.context` with `max_lines` until 2026-12-14.)
- [x] **Local pause-chunked streaming STT** — shipped `abra/engine/stream.py` + stdio `stream_start`/`stream_chunk`/`stream_end`/`stream_abort` + `AbraShell` chunk streaming (local STT backends only, with automatic batch WAV fallback) so long clips overlap transcription with speech while keeping STT 100% local.
- [x] **0.3 native macOS UI overhaul** — shipped unified high-contrast monochrome ("Ink & Paper / Obsidian & Chalk" via `Theme.swift`, preserving native macOS window traffic lights) `NSSplitViewController` window (`History`, `Review` with inline WAV playback / keyboard triage / safe bulk preview / session Undo, `Dictionary`, `Memory`, and card-based `General` / `Models` / `Personalization` settings backed by atomic `config_set`), matching menu bar popover, optional obsidian floating recording indicator HUD, and `#if DEBUG` headless `SnapshotMode` visual verification.
- [x] **Autonomous background learning & two-stage teacher (0.3.2)** — shipped two-stage `gemini-decision-2` triage + audio-grounded Review judge (`teacher.py`), regularized MLX LoRA defaults (`rank=4, enc=2, lr=3e-5, 2 ep`), and `LearningScheduler` (`scheduler.py`) with cross-process `flock` locks, process-group watchdog supervision, atomic `0600` `learning_state.json`, transactional adapter hot-reload/rollback, and in-app **Personalization** controls (`auto_teacher`, `auto_finetune`, **Run now**, **Train now**, **Roll back**, WER pill, and verified-clips progress bar).
- [ ] **Bounded EngineClient I/O deadlines** — per-generation `EngineTransport` pipes and reply ID checks are shipped in `Core.swift`; add bounded per-request I/O deadlines so a wedged engine child can be retired cleanly without stalling capture fallback.
- [x] **Milestone 4: Personal MLX QLoRA fine-tuning pipeline** — shipped `abra/engine/lora.py`, `abra/engine/eval.py`, `abra-finetune` (`make finetune`), and optional `[stt] adapter` loading in `CohereBackend`: runs natively on Apple Silicon in pure MLX with frozen encoder prefix caching, strict verified-only dataset selection (`user_edit`, `teacher_approved`, `teacher_agreed`), persistent hash-based 20% holdout split evaluated against the current incumbent adapter, strict WER improvement gate, and serialized atomic promote/rollback symlinks under `~/.abra/adapters/`.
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

- **Release**: one command from a checkout of `main` with everything pushed:

  ```sh
  make release              # bump patch (0.2.9 → 0.2.10) and release
  make release BUMP=minor   # or major
  make release-verify       # test: sign, notarize, zip the current version; nothing pushed or published
  ```

  `scripts/gh-release.sh` dispatches `.github/workflows/release.yml` and
  follows the run (no checkout needed: `gh workflow run release -R
  ramsrib/abra -f bump=patch` does the same from anywhere). The workflow, on a
  GitHub-hosted Mac (`xcode-27`, the same runner as temple):
  1. bumps `CFBundleShortVersionString` and `CFBundleVersion` in
     `shells/mac/Sources/AbraShell/Info.plist` and pushes `<version>: release`
     to `main` (`scripts/next-version.sh`);
  2. runs `scripts/release.sh`: build → sign → notarize → staple → zip →
     GitHub release `v<version>` tagged at the bump commit → cask bump pushed
     to `ramsrib/homebrew-tap`.

  `make release` pulls the bump commit back afterwards. The version only bumps
  when the current one is fully released (tag exists and the cask points at
  it), so a run that failed partway is finished by running `make release`
  again, and a version set by hand in Info.plist is released as is. Run
  `make release-verify` after setting or renewing any secret or changing the
  workflow or `release.sh`; it keeps the zip as a run artifact for 14 days
  (`gh run download <run-id>`). `make release-local` runs `release.sh` on a
  Mac that holds the Developer ID identity and a `.env` with the notary key
  (`.env.example`): the fallback, releasing the Info.plist version as is.
- **Releasing from GitHub: secrets.** They live in the `release`
  environment, which only `main` may deploy to, so a workflow on another
  branch can't read them. Same certificate and notary key as temple:

  | Secret | Value |
  |---|---|
  | `DEVELOPER_ID_P12` | the Developer ID Application identity (cert + private key) only, as `.p12`, base64 |
  | `DEVELOPER_ID_P12_PASSWORD` | the `.p12`'s password |
  | `NOTARY_KEY_P8` | contents of the App Store Connect key `.p8` that `.env`'s `NOTARY_KEY_PATH` points at |
  | `NOTARY_KEY_ID` / `NOTARY_ISSUER` | its Key ID / Issuer ID (`.env`) |
  | `TAP_DEPLOY_KEY` | private half of the write deploy key "abra-release cask bump (CI)" on `ramsrib/homebrew-tap` |

  **The Developer ID certificate expires 2027-02-01.** After renewing it in
  Xcode/Keychain, re-export and re-set the two `DEVELOPER_ID_P12*` secrets
  with `--env release` (also temple's `TEMPLE_DEVELOPER_ID_P12*`), then run a
  verify. To export
  only that identity (Keychain asks to allow each key export):

  ```sh
  security export -k ~/Library/Keychains/login.keychain-db -t identities \
      -f pkcs12 -P "$EXP_PW" -o all.p12           # every identity in the keychain
  # openssl: keep the "Developer ID Application" cert and the key whose public
  # key matches it, then re-pack with -legacy (macOS `security import` wants it):
  openssl pkcs12 -export -legacy -inkey key.pem -in cert.pem -passout pass:"$P12_PW" -out devid.p12
  base64 -i devid.p12 | gh secret set DEVELOPER_ID_P12 --env release -R ramsrib/abra
  printf %s "$P12_PW" | gh secret set DEVELOPER_ID_P12_PASSWORD --env release -R ramsrib/abra
  ```

  The rest, from the repo root:

  ```sh
  (set -a; . ./.env; set +a
   gh secret set NOTARY_KEY_P8 --env release -R ramsrib/abra < "${NOTARY_KEY_PATH/#\~/$HOME}"
   printf %s "$NOTARY_KEY_ID" | gh secret set NOTARY_KEY_ID --env release -R ramsrib/abra
   printf %s "$NOTARY_ISSUER" | gh secret set NOTARY_ISSUER --env release -R ramsrib/abra)
  ssh-keygen -t ed25519 -N '' -C "abra-release cask bump (CI)" -f tap_key
  gh api -X POST repos/ramsrib/homebrew-tap/keys -f title="abra-release cask bump (CI)" \
      -f key="$(cat tap_key.pub)" -F read_only=false
  gh secret set TAP_DEPLOY_KEY --env release -R ramsrib/abra < tap_key
  rm tap_key tap_key.pub   # and every .p12/.pem from the export
  ```
  The workflow refuses to run (before building) until all six are set.
  Published releases are immutable and `v*` tags can't be moved or deleted
  (a tag ruleset): `release.sh` attaches the zip before publishing, and a
  run that stopped after publishing only bumps the cask, from the zip GitHub
  serves. To fix a bad release, cut the next version.
- **`make app` guards the installed app**: it refuses to replace
  `/Applications/Abra.app` with a build signed by another team or ad-hoc
  (no Developer ID on that Mac), since macOS would re-ask for mic,
  Accessibility and Input Monitoring. Always use the single signed
  `/Applications/Abra.app` install via `make dev` (builds, signs, and
  relaunches on this checkout's engine) — never launch an ad-hoc preview
  bundle under the same bundle ID. Override: `ALLOW_RESIGN=1 make app`.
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
- **Dev live loop (no install/re-sign needed):**
  - `make dev` — builds, Developer-ID signs, installs `/Applications/Abra.app`, relaunches it pointed at this checkout (`ABRA_ENGINE_DIR=$PWD`), waits for warmup, and prints status.
  - `make dev-status` / `make dev-watch` — one-shot or live-streaming telemetry (engine RSS, latency, raw → final diffs, Signal A status transitions).
  - `make prod` — switches `/Applications/Abra.app` back to `~/.abra/engine`.
  - `make test` — offline unit + regression suite (<0.1s, no MLX weights needed).
  - `make teacher` / `make review` — run async Shadow Teacher and approve flagged diffs into `~/.abra/memory.db`.
  - `make finetune` (`ARGS="--dry-run"` or `ARGS="--rollback"`) — check verified corpus readiness, train a personal MLX LoRA adapter on Apple Silicon, and atomically promote only if held-out WER improves.
- **Corpus queries**: `make stats`, or sqlite3 against `clips/clips.db`
  (`clips` + `sessions` tables).
