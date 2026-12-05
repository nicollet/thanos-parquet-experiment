# Parquet vs TSDB benchmark

This directory compares four query paths over the same 12 hours of synthetic
`api_requests_total` data:

| Name in results | Path |
|---|---|
| `prometheus-direct` | Prometheus HTTP API → TSDB blocks |
| `querier-tsdb` | Thanos Querier → Thanos sidecar → Prometheus |
| `parquet-direct` | thanos-parquet-gateway HTTP API → Parquet files |
| `querier-parquet` | Thanos Querier (distributed) → thanos-parquet-gateway gRPC |

Everything runs on `127.0.0.1` using podman host networking. The Parquet path
uses the local filesystem for now; MinIO/S3 is a later step.

## Prerequisites

- `podman`
- `go` (for `bench.go` and building the Parquet gateway)
- `curl` (used by `up.sh` readiness checks)
- the Prometheus image (pulled automatically): `prom/prometheus:latest`
- the Thanos image (pulled automatically): `quay.io/thanos/thanos:v0.39.0`
- `generate/data/` and `parquet/` already generated (see the top-level README)

## Start / stop

```bash
# Prometheus + sidecar + Thanos Querier (TSDB)
./bench/up.sh prom

# thanos-parquet-gateway + Thanos Querier (Parquet, distributed)
./bench/up.sh parquet

# Both stacks at once (they use different ports)
./bench/up.sh all

# Stop everything
./bench/up.sh down
```

`up.sh prom` always refreshes `bench/data/prom` from `generate/data`, because
Prometheus compacts and deletes blocks in its data directory. Never point
Prometheus at `generate/data` itself.

## Browser / UI

The data window is **2026-11-27 12:00 → 2026-11-28 00:00 UTC**. Set that custom
range in the UI; otherwise the default “last hour” will be empty.

### Prometheus

- Graph: <http://127.0.0.1:9090/graph>
- Try:

```promql
sum by (service) (rate(api_requests_total[5m]))
```

### Thanos Querier → Prometheus (TSDB)

- Graph: <http://127.0.0.1:10912/graph>
- Stores: <http://127.0.0.1:10912/stores>
- Try the same query:

```promql
sum by (service) (rate(api_requests_total[5m]))
```

### Thanos Querier → Parquet (distributed)

This Querier runs with `--query.mode=distributed`, so it pushes subqueries into
thanos-parquet-gateway's QueryAPI instead of pulling every series into the
Querier. This is the configuration used for the benchmark.

- Graph: <http://127.0.0.1:10922/graph>
- Stores: <http://127.0.0.1:10922/stores>
- Try the same query:

```promql
sum by (service) (rate(api_requests_total[5m]))
```

Other useful queries:

```promql
count(api_requests_total)
api_requests_total{pod="pod-10002"}
sum(rate(api_requests_total[5m]))
```

`pod-10002` is a series that is present across the whole window.

## Run the benchmark

With one or both stacks up:

```bash
./bench/run.sh
```

The script runs `bench.go` and writes JSON results to `bench/.run/results.json`.

Useful flags:

```bash
./bench/run.sh -runs 20 -warmup 3
./bench/run.sh -json /tmp/parquet-bench.json
./bench/run.sh -help
```

The benchmark measures, per endpoint and query:

- p50 and p95 latency (milliseconds)
- response body size in bytes
- result series and points
- min/max latency

Queries:

| Name | Type | Expression |
|---|---|---|
| `count` | instant | `count(api_requests_total)` |
| `one-series` | instant | `api_requests_total{pod="pod-10002"}` |
| `one-series-range` | 12h range | `api_requests_total{pod="pod-10002"}` |
| `sum-rate` | 12h range | `sum(rate(api_requests_total[5m]))` |
| `by-service` | 12h range | `sum by (service) (rate(api_requests_total[5m]))` |

The range window is `1795780800 → 1795824000` with `step=30`.

## Caveats

- This is local filesystem storage. Real object storage adds latency and
  bandwidth costs; the Parquet numbers will look worse with MinIO/S3.
- The Prometheus container runs with `--user 0`. Under rootless podman that maps
  to your host user, which keeps the scratch TSDB directory writable.
- Runs are sequential and warmed up. They measure warm-cache behaviour.
- Prometheus compacts the scratch TSDB copy on startup; this is expected.
- Thanos Querier is configured with the same external label
  (`prometheus=bench`) as Prometheus so result labels are comparable.
- The Parquet Querier uses `--query.mode=distributed`. In local mode the
  Querier pulls all matching series and evaluates the query itself, which loses
  the gateway's Parquet pushdown advantage.
- The Parquet gateway's block metadata covers the whole UTC day, while the TSDB
  only has samples from 12:00. Always query from 12:00 to avoid empty ranges.

## Ports

| Component | HTTP | gRPC |
|---|---:|---:|
| Prometheus | 9090 | — |
| Thanos sidecar | 10902 | 10901 |
| Querier → TSDB | 10912 | 10911 |
| Parquet gateway | 9000 | 9001 |
| Querier → Parquet (distributed) | 10922 | 10921 |
| Parquet gateway internal | 6060 | — |
