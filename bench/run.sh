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
mkdir -p "$ROOT/bench/.run"
cd "$ROOT/bench"

exec go run . -json "$ROOT/bench/.run/results.json" "$@"
