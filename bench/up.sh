#!/usr/bin/env bash
#
# Start/stop the three benchmark stacks:
#
#   ./bench/up.sh prom       Prometheus + Thanos sidecar + Thanos Querier (TSDB)
#   ./bench/up.sh connector  thanos-promql-connector + Thanos Querier (PromQL connector)
#   ./bench/up.sh parquet    thanos-parquet-gateway + Thanos Querier (Parquet, distributed)
#   ./bench/up.sh all        all three at once (distinct ports, shared Prometheus)
#   ./bench/up.sh down       stop everything
#
# All containers use host networking so the ports are directly reachable on
# 127.0.0.1. The Prometheus data directory is a scratch copy of generate/data;
# Prometheus compacts blocks in place, so never point it at the source.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BENCH="$ROOT/bench"
RUN="$BENCH/.run"

PROM_NAME=bench-prometheus
SIDECAR_NAME=bench-thanos-sidecar
QTSDB_NAME=bench-thanos-query-tsdb
QCONN_NAME=bench-thanos-query-connector
QPQ_NAME=bench-thanos-query-parquet

THANOS_IMAGE="${THANOS_IMAGE:-quay.io/thanos/thanos:v0.39.0}"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v3.16.0}"
CONNECTOR_BIN="$ROOT/tools/thanos-promql-connector/thanos-promql-connector"
CONNECTOR_PATCH="$BENCH/patches/thanos-promql-connector-no-auth.patch"

mkdir -p "$RUN" "$BENCH/data"

log() { printf '>> %s\n' "$*"; }

wait_http() {
    local url="$1" name="$2" tries="${3:-120}"
    for _ in $(seq 1 "$tries"); do
        if curl -fsS -o /dev/null "$url" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    echo "timed out waiting for $name ($url)" >&2
    return 1
}

wait_query() {
    local base="$1" tries="${2:-60}"
    for _ in $(seq 1 "$tries"); do
        if curl -fsS --get "$base/api/v1/query" \
            --data-urlencode 'query=vector(1)' >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    echo "timed out waiting for the query API on $base" >&2
    return 1
}

stop_prom() {
    podman rm -f "$PROM_NAME" "$SIDECAR_NAME" "$QTSDB_NAME" >/dev/null 2>&1 || true
}

stop_connector() {
    if [[ -f "$RUN/promql-connector.pid" ]]; then
        kill "$(cat "$RUN/promql-connector.pid")" >/dev/null 2>&1 || true
        rm -f "$RUN/promql-connector.pid"
    fi
    podman rm -f "$QCONN_NAME" >/dev/null 2>&1 || true
}

stop_parquet() {
    if [[ -f "$RUN/parquet-gateway.pid" ]]; then
        kill "$(cat "$RUN/parquet-gateway.pid")" >/dev/null 2>&1 || true
        rm -f "$RUN/parquet-gateway.pid"
    fi
    podman rm -f "$QPQ_NAME" >/dev/null 2>&1 || true
}

stop_all() {
    stop_prom
    stop_connector
    stop_parquet
}

ensure_prometheus() {
    if curl -fsS -o /dev/null "http://127.0.0.1:9090/-/ready" 2>/dev/null; then
        return 0
    fi

    if [[ ! -d "$ROOT/generate/data" ]]; then
        echo "missing $ROOT/generate/data; generate the TSDB blocks first" >&2
        exit 1
    fi

    log "refreshing Prometheus data copy (generate/data -> bench/data/prom)"
    rm -rf "$BENCH/data/prom"
    cp -a "$ROOT/generate/data" "$BENCH/data/prom"

    podman rm -f "$PROM_NAME" >/dev/null 2>&1 || true
    log "starting Prometheus on :9090"
    podman run -d --rm --network=host --name "$PROM_NAME" --user 0 \
        -v "$BENCH/data/prom:/prometheus" \
        -v "$BENCH/prometheus.yml:/etc/prometheus/prometheus.yml:ro" \
        "$PROM_IMAGE" \
        --config.file=/etc/prometheus/prometheus.yml \
        --storage.tsdb.path=/prometheus \
        --storage.tsdb.retention.time=10y \
        --web.listen-address=0.0.0.0:9090 >/dev/null
    wait_http "http://127.0.0.1:9090/-/ready" "Prometheus" 180
}

up_prom() {
    podman rm -f "$SIDECAR_NAME" "$QTSDB_NAME" >/dev/null 2>&1 || true
    ensure_prometheus

    log "starting Thanos sidecar on :10901 (gRPC), :10902 (HTTP)"
    podman run -d --rm --network=host --name "$SIDECAR_NAME" \
        "$THANOS_IMAGE" sidecar \
        --prometheus.url=http://127.0.0.1:9090 \
        --grpc-address=0.0.0.0:10901 \
        --http-address=0.0.0.0:10902 >/dev/null
    wait_http "http://127.0.0.1:10902/-/ready" "Thanos sidecar" 120

    log "starting Thanos Querier (TSDB) on :10912 (HTTP), :10911 (gRPC)"
    podman run -d --rm --network=host --name "$QTSDB_NAME" \
        "$THANOS_IMAGE" query \
        --http-address=0.0.0.0:10912 \
        --grpc-address=0.0.0.0:10911 \
        --endpoint=127.0.0.1:10901 >/dev/null
    wait_http "http://127.0.0.1:10912/-/ready" "Thanos Querier (TSDB)" 120

    log "Prometheus UI:          http://127.0.0.1:9090/graph"
    log "Thanos TSDB UI:         http://127.0.0.1:10912/graph"
    log "Thanos TSDB stores:     http://127.0.0.1:10912/stores"
}

up_connector() {
    stop_connector
    ensure_prometheus

    if [[ ! -x "$CONNECTOR_BIN" ]]; then
        if [[ -d "$ROOT/tools/thanos-promql-connector/.git" ]] && \
            git -C "$ROOT/tools/thanos-promql-connector" apply --check "$CONNECTOR_PATCH" 2>/dev/null; then
            log "applying thanos-promql-connector no-auth patch"
            git -C "$ROOT/tools/thanos-promql-connector" apply "$CONNECTOR_PATCH"
        fi
        log "building thanos-promql-connector"
        (cd "$ROOT/tools/thanos-promql-connector" && \
            go build -mod=mod -o thanos-promql-connector .)
    fi

    cat > "$RUN/promql-connector.yaml" <<EOF
query_target_url: "http://127.0.0.1:9090"
EOF

    log "starting thanos-promql-connector on :8081 (gRPC), :9081 (HTTP)"
    nohup "$CONNECTOR_BIN" \
        --query.config-file="$RUN/promql-connector.yaml" \
        --connector-address=127.0.0.1:8081 \
        --metrics-address=127.0.0.1:9081 \
        > "$RUN/promql-connector.log" 2>&1 &
    echo $! > "$RUN/promql-connector.pid"
    wait_http "http://127.0.0.1:9081/-/ready" "thanos-promql-connector" 60

    log "starting Thanos Querier (PromQL connector, distributed) on :10962 (HTTP), :10961 (gRPC)"
    podman run -d --rm --network=host --name "$QCONN_NAME" \
        "$THANOS_IMAGE" query \
        --http-address=0.0.0.0:10962 \
        --grpc-address=0.0.0.0:10961 \
        --endpoint=127.0.0.1:8081 \
        --query.mode=distributed >/dev/null
    wait_http "http://127.0.0.1:10962/-/ready" "Thanos Querier (PromQL connector, distributed)" 120

    log "PromQL connector UI:    http://127.0.0.1:10962/graph"
    log "PromQL connector stores:http://127.0.0.1:10962/stores"
}

up_parquet() {
    stop_parquet

    if [[ ! -d "$ROOT/parquet" ]]; then
        echo "missing $ROOT/parquet; run the TSDB -> Parquet conversion first" >&2
        exit 1
    fi

    if [[ ! -x "$ROOT/tools/thanos-parquet-gateway/parquet-gateway" ]]; then
        log "building parquet-gateway"
        (cd "$ROOT/tools/thanos-parquet-gateway" && \
            go build -tags stringlabels -o parquet-gateway ./cmd)
    fi

    cat > "$RUN/parquet-objstore.yaml" <<EOF
type: FILESYSTEM
config:
  directory: $ROOT/parquet
EOF

    mkdir -p "$RUN/labels"
    log "starting thanos-parquet-gateway on :9000 (HTTP), :9001 (gRPC)"
    nohup "$ROOT/tools/thanos-parquet-gateway/parquet-gateway" serve \
        --parquet.objstore-config-file="$RUN/parquet-objstore.yaml" \
        --http.prometheus.port=9000 \
        --http.thanos.port=9001 \
        --http.internal.port=6060 \
        --block.labelfilepath="$RUN/labels" \
        --block.discovery.interval=5s \
        --block.syncer.interval=5s \
        --query.external-label=prometheus=bench \
        > "$RUN/parquet-gateway.log" 2>&1 &
    echo $! > "$RUN/parquet-gateway.pid"
    wait_http "http://127.0.0.1:6060/-/ready" "parquet gateway" 60
    wait_query "http://127.0.0.1:9000" 60

    log "starting Thanos Querier (Parquet, distributed) on :10922 (HTTP), :10921 (gRPC)"
    podman run -d --rm --network=host --name "$QPQ_NAME" \
        "$THANOS_IMAGE" query \
        --http-address=0.0.0.0:10922 \
        --grpc-address=0.0.0.0:10921 \
        --endpoint=127.0.0.1:9001 \
        --query.mode=distributed >/dev/null
    wait_http "http://127.0.0.1:10922/-/ready" "Thanos Querier (Parquet, distributed)" 120

    log "Parquet gateway API:    http://127.0.0.1:9000/api/v1/query"
    log "Thanos Parquet UI:      http://127.0.0.1:10922/graph"
    log "Thanos Parquet stores:  http://127.0.0.1:10922/stores"
}

case "${1:-}" in
    prom)      up_prom ;;
    connector) up_connector ;;
    parquet)   up_parquet ;;
    all)       up_prom; up_connector; up_parquet ;;
    down)      stop_all ;;
    restart)   stop_all; up_prom; up_connector; up_parquet ;;
    *)
        echo "usage: $0 {prom|connector|parquet|all|down|restart}" >&2
        exit 2
        ;;
esac
