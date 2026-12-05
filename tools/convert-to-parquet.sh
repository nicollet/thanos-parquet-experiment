#!/usr/bin/env bash
#
# Convert Prometheus TSDB blocks from generate/data/ into Parquet files in
# parquet/ using thanos-parquet-gateway.
# https://github.com/thanos-io/thanos-parquet-gateway.git
# You'll need to patch to be able to support partial days.
# I've run it on top of commit: 7f86e0e4daafdc69b30d6278375ab88c12afb87a
#
# Both the source TSDB blocks and the destination Parquet files are exposed to
# the converter as Thanos objstore "filesystem" buckets.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL_DIR="$REPO_ROOT/tools/thanos-parquet-gateway"
BIN="$TOOL_DIR/parquet-gateway"

TSDB_DIR="$REPO_ROOT/generate/data"
PARQUET_DIR="$REPO_ROOT/parquet"
STATE_DIR="$TOOL_DIR/.converter"
LOG_FILE="$STATE_DIR/convert.log"

mkdir -p "$STATE_DIR"

# Build the converter on first use.
if [[ ! -x "$BIN" ]]; then
    echo ">> building parquet-gateway..."
    (cd "$TOOL_DIR" && go build -tags stringlabels -o parquet-gateway \
        github.com/thanos-io/thanos-parquet-gateway/cmd)
fi

# Thanos objstore config: type FILESYSTEM points at a local directory.
cat > "$STATE_DIR/tsdb-objstore.yaml" <<EOF
type: FILESYSTEM
config:
  directory: $TSDB_DIR
EOF

cat > "$STATE_DIR/parquet-objstore.yaml" <<EOF
type: FILESYSTEM
config:
  directory: $PARQUET_DIR
EOF

# Start from a clean output directory.
rm -rf "$PARQUET_DIR"
mkdir -p "$PARQUET_DIR"

echo ">> converting TSDB blocks: $TSDB_DIR -> $PARQUET_DIR"

# The 'convert' command is a long-running service: it does an initial
# conversion pass immediately, then repeats on --convert.run-interval. We run
# it in the background and stop it once the first pass completes.
set +e
"$BIN" convert \
    --tsdb.objstore-config-file="$STATE_DIR/tsdb-objstore.yaml" \
    --parquet.objstore-config-file="$STATE_DIR/parquet-objstore.yaml" \
    --convert.grace-period=0s \
    --convert.allow-partial-days \
    --convert.run-interval=24h \
    --convert.tempdir="$STATE_DIR/tmp" \
    --http.internal.port=16060 \
    > "$LOG_FILE" 2>&1 &
PID=$!
set -e

echo ">> converter running as pid $PID (log: $LOG_FILE)"

for _ in $(seq 1 600); do
    if grep -q '"msg":"Plan completed"' "$LOG_FILE" 2>/dev/null; then
        echo ">> conversion finished"
        kill -TERM "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
        echo ">> done"
        exit 0
    fi
    if grep -q '"msg":"Nothing to do"' "$LOG_FILE" 2>/dev/null; then
        echo ">> converter reported nothing to do" >&2
        kill -TERM "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
        exit 1
    fi
    if ! kill -0 "$PID" 2>/dev/null; then
        echo ">> converter exited unexpectedly" >&2
        tail -n 40 "$LOG_FILE" >&2 || true
        exit 1
    fi
    sleep 2
done

echo ">> timed out waiting for conversion" >&2
kill -TERM "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
tail -n 40 "$LOG_FILE" >&2 || true
exit 1
