#!/usr/bin/env bash
# Relaunch /Applications/Abra.app pointed at this checkout's engine (or back to
# the installed ~/.abra/engine with --prod), wait until the engine warms up,
# and print a crisp live status summary.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG_FILE="$HOME/Library/Logs/abra-shell.log"
MODE="dev"
if [[ "${1:-}" == "--prod" ]]; then
  MODE="prod"
fi

mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"
BEFORE_LINES="$(wc -l < "$LOG_FILE" | tr -d ' ')"

pkill -x AbraShell 2>/dev/null || true
pkill -f '\.venv/bin/abra-engine' 2>/dev/null || true
sleep 1

if [[ "$MODE" == "dev" ]]; then
  echo "launching Abra.app (dev engine: $REPO_ROOT)…"
  open --env "ABRA_ENGINE_DIR=$REPO_ROOT" /Applications/Abra.app
else
  echo "launching Abra.app (installed engine: ~/.abra/engine)…"
  open /Applications/Abra.app
fi

# Wait up to 25s for the engine to finish initialization (dictionary log fires
# right after STT + store + repair init, for both local MLX and HTTP backends).
READY=0
for _ in $(seq 1 50); do
  if tail -n +"$((BEFORE_LINES + 1))" "$LOG_FILE" | grep -q "dictionary: "; then
    READY=1
    break
  fi
  sleep 0.5
done

echo "--- startup log ---"
tail -n +"$((BEFORE_LINES + 1))" "$LOG_FILE"

if [[ "$READY" -ne 1 ]]; then
  echo "⚠ engine did not finish warmup within 25s — check $LOG_FILE" >&2
  exit 1
fi

if [[ "$MODE" == "dev" ]]; then
  uv run --project "$REPO_ROOT" python "$REPO_ROOT/scripts/dev-monitor.py" --clips-dir "$REPO_ROOT/clips" --limit 3
fi
