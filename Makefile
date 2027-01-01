# abra — common entry points. `make run` is the daily driver; targets stay
# stable while the implementation behind them changes.

.PHONY: help run print engine mac app dev dev-status dev-watch prod test review teacher finetune stats kill release release-verify release-local

# Auto-detect a Developer ID cert; fall back to ad-hoc signing.
SIGN_ID ?= $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/{print $$2; exit}')
ifeq ($(strip $(SIGN_ID)),)
SIGN_ID = -
endif

help:
	@grep -E '^[a-z-]+:.*#' Makefile | awk -F':.*# ' '{printf "  make %-15s %s\n", $$1, $$2}'

run: # start dictation (hold right Option, speak, release)
	uv run abra

print: # dictation without pasting — transcripts print to terminal only
	uv run abra --no-paste

engine: # engine alone on the stdio JSON protocol (for shell development)
	uv run abra-engine

dev: app # build, sign, install /Applications/Abra.app and relaunch on this checkout's engine
	@./scripts/dev.sh

dev-status: # one-shot telemetry snapshot (engine, config, recent clips, errors)
	@uv run python scripts/dev-monitor.py --clips-dir clips --limit 6

dev-watch: # live-stream new clips, repairs, and Signal A edits as you dictate
	@uv run python scripts/dev-monitor.py --clips-dir clips --watch

prod: # relaunch Abra.app back on the installed ~/.abra/engine
	@./scripts/dev.sh --prod

test: # run unit test suite (fast, offline, no MLX weights needed)
	uv run python -m unittest discover -s tests -v

review: # review flagged shadow-teacher diffs and update personal memory
	uv run abra-review --clips-dir clips

teacher: # run async shadow teacher on recent unreviewed clips
	uv run abra-teacher --clips-dir clips --limit 10

finetune: # train & evaluate personal MLX LoRA adapter on verified clips (dry-run: ARGS=--dry-run)
	uv run abra-finetune --clips-dir clips $(ARGS)

mac: dev # alias for `make dev` (always uses single signed /Applications/Abra.app)

# Auto-detect the host macOS SDK so binaries link against the current OS chrome
# (e.g. macOS 26/27 Tahoe native traffic lights & toolbar geometry) while keeping
# macOS 14.0 as the minimum deployment target.
SDK_VER ?= $(shell xcrun --sdk macosx --show-sdk-version 2>/dev/null)
PLATFORM_LDFLAGS := $(if $(strip $(SDK_VER)),-Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker $(strip $(SDK_VER)),)

app: # bundle Abra.app, sign with Developer ID, install to /Applications
	@./scripts/check-install.sh "$(SIGN_ID)"
	@if command -v cargo >/dev/null 2>&1 || [ -n "$(TINYASR_BUILD_HOST)" ] || [ -f shells/mac/Vendor/libtinyasr.a ]; then \
		./scripts/build-tinyasr.sh; \
	fi
	cd shells/mac && swift build -c release --manifest-cache none $(PLATFORM_LDFLAGS)
	@pkill -x AbraShell 2>/dev/null || true
	rm -rf /Applications/Abra.app
	mkdir -p /Applications/Abra.app/Contents/MacOS
	cp shells/mac/.build/release/AbraShell /Applications/Abra.app/Contents/MacOS/AbraShell
	cp shells/mac/Sources/AbraShell/Info.plist /Applications/Abra.app/Contents/Info.plist
	mkdir -p /Applications/Abra.app/Contents/Resources
	cp shells/mac/icon/AppIcon.icns /Applications/Abra.app/Contents/Resources/AppIcon.icns
	cp THIRD_PARTY_LICENSES.txt /Applications/Abra.app/Contents/Resources/THIRD_PARTY_LICENSES.txt
	codesign --force --options runtime \
		--entitlements shells/mac/Entitlements.plist \
		--sign "$(SIGN_ID)" /Applications/Abra.app
	@codesign --verify --deep /Applications/Abra.app && echo "signed ✔  →  open /Applications/Abra.app"

stats: # corpus numbers: per-model latency and the idle→latency curve
	@sqlite3 -header -column clips/clips.db \
		"SELECT model, COUNT(*) clips, ROUND(AVG(stt_ms)) avg_ms, MAX(stt_ms) max_ms FROM clips GROUP BY model;"
	@echo
	@sqlite3 -header -column clips/clips.db \
		"SELECT CASE WHEN idle_s IS NULL THEN 'first/unknown' WHEN idle_s<30 THEN '<30s idle' WHEN idle_s<300 THEN '30s-5m idle' ELSE '>5m idle' END bucket, COUNT(*) n, ROUND(AVG(stt_ms)) avg_ms FROM clips GROUP BY bucket ORDER BY avg_ms;"
	@echo
	@sqlite3 clips/clips.db \
		"SELECT 'sessions: ' || COUNT(*) || ', uncorrected clips: ' || (SELECT COUNT(*) FROM clips WHERE corrected IS NULL) FROM sessions;"

kill: # stop a running abra instance
	@pkill -f '\.venv/bin/abra' && echo "killed" || echo "no abra running"

BUMP ?= patch
release: # release from GitHub: bump version (BUMP=patch|minor|major), sign, notarize, publish, cask
	./scripts/gh-release.sh $(BUMP)

release-verify: # GitHub dry run: sign + notarize the current version, publish nothing
	./scripts/gh-release.sh --verify

release-local: # fallback: release the current Info.plist version from this Mac (Developer ID + .env)
	./scripts/release.sh
