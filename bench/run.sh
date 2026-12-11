#!/usr/bin/env bash
#
# Run the benchmark against the already-running stacks.
#
#   ./bench/up.sh all
#   ./bench/run.sh
#   ./bench/up.sh down
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WINDOW_FILE="$ROOT/generate/window.env"
mkdir -p "$ROOT/bench/.run"
cd "$ROOT/bench"

# gen_natural.py records the generated window in generate/window.env. Use it as
# the default so a fresh clone can run the benchmark without copying timestamps.
# Explicit -start/-end/-instant-time flags still win (Go's flag package keeps the
# last value for a repeated flag).
if [[ -f "$WINDOW_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$WINDOW_FILE"
    if [[ -n "${START:-}" && -n "${END:-}" && -n "${INSTANT:-}" ]]; then
        set -- -start "$START" -end "$END" -instant-time "$INSTANT" "$@"
    fi
fi

exec go run . -json "$ROOT/bench/.run/results.json" "$@"
