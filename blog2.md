# Querying Parquet vs Prometheus TSDB Through Thanos

In the first post we compared storage size gains moving from
Prometheus TSDB to Parquet files. The next question is whether the Parquet layout is
actually useful for queries.

So we built a small local benchmark with four query paths over the same data:

```text
Prometheus :9090 ──┬── sidecar :10901 ── Thanos Querier (local) :10912
                   │
                   └── (direct HTTP API :9090)

parquet/ ── thanos-parquet-gateway :9001 ── Thanos Querier (distributed) :10922
                   │
                   └── (direct HTTP API :9000)
```

| Name in results | Path |
|---|---|
| `prometheus-direct` | Prometheus HTTP API → TSDB blocks |
| `querier-tsdb` | Thanos Querier → Thanos sidecar → Prometheus |
| `parquet-direct` | thanos-parquet-gateway HTTP API → Parquet files |
| `querier-parquet` | Thanos Querier (distributed) → thanos-parquet-gateway gRPC |

The Parquet Querier runs with `--query.mode=distributed`, which lets it push
subqueries into the gateway instead of pulling every series into the Querier.
Everything runs locally with podman host networking. The Parquet files are read
from the local filesystem for now; MinIO/S3 is a later step.

## Setup

- 12 hours of natural-traffic synthetic data: 25,000 concurrent series,
  36,000,000 nominal samples, 28,489 distinct series after pod churn.
- Time window: **2026-11-27 12:00 → 2026-11-28 00:00 UTC**
  (`1795780800 → 1795824000`), step `30s`.
- Prometheus `3.16.0`.
- Thanos `v0.39.0`.
- `thanos-parquet-gateway` at commit `7f86e0e`, with the local
  `--convert.allow-partial-days` patch so the 12-hour window is not dropped.
- Prometheus data is a scratch copy of `generate/data`; Prometheus compacts and
  deletes blocks in its data directory, so the source is never used directly.
- All Thanos paths use the external label `prometheus=bench`.

## Queries and method

The benchmark ran 2 warm-up requests and 10 measured requests per endpoint and
query, sequentially, against a warm OS cache. We report p50 and p95 latency.

| Query | Type | Expression |
|---|---|---|
| `count` | instant | `count(api_requests_total)` |
| `one-series` | instant | `api_requests_total{pod="pod-10002"}` |
| `one-series-range` | 12h range | `api_requests_total{pod="pod-10002"}` |
| `sum-rate` | 12h range | `sum(rate(api_requests_total[5m]))` |
| `by-service` | 12h range | `sum by (service) (rate(api_requests_total[5m]))` |

`pod-10002` is a series present across the whole window.

## Results

### Instant queries

| Endpoint | Query | p50 | p95 | Response |
|---|---|---:|---:|---:|
| `prometheus-direct` | `count` | **169 ms** | 173 ms | 105 B |
| `querier-tsdb` | `count` | 398 ms | 414 ms | 119 B |
| `parquet-direct` | `count` | 228 ms | 265 ms | 106 B |
| `querier-parquet` | `count` | 224 ms | 236 ms | 119 B |
| `prometheus-direct` | `one-series` | **0.35 ms** | 0.50 ms | 208 B |
| `querier-tsdb` | `one-series` | 0.89 ms | 1.25 ms | 243 B |
| `parquet-direct` | `one-series` | 5.00 ms | 6.08 ms | 230 B |
| `querier-parquet` | `one-series` | 5.47 ms | 6.32 ms | 243 B |

### Range queries

| Endpoint | Query | p50 | p95 | Response |
|---|---|---:|---:|---:|
| `prometheus-direct` | `one-series-range` | **1.40 ms** | 3.44 ms | 35,452 B |
| `querier-tsdb` | `one-series-range` | 2.56 ms | 3.77 ms | 35,487 B |
| `parquet-direct` | `one-series-range` | 8.26 ms | 10.06 ms | 35,474 B |
| `querier-parquet` | `one-series-range` | 9.64 ms | 10.85 ms | 35,487 B |
| `prometheus-direct` | `sum-rate` | 11.656 s | 12.007 s | 47,901 B |
| `querier-tsdb` | `sum-rate` | 10.565 s | 10.722 s | 47,921 B |
| `parquet-direct` | `sum-rate` | **3.849 s** | 4.837 s | 47,902 B |
| `querier-parquet` | `sum-rate` | 4.561 s | 4.859 s | 47,915 B |
| `prometheus-direct` | `by-service` | 11.613 s | 11.814 s | 2.37 MB |
| `querier-tsdb` | `by-service` | 11.239 s | 11.356 s | 2.37 MB |
| `parquet-direct` | `by-service` | **4.324 s** | 4.792 s | 2.37 MB |
| `querier-parquet` | `by-service` | 4.852 s | 5.188 s | 2.37 MB |

## Correctness

Same queries, same data, same result?

- `one-series` and `one-series-range`: identical sample values at every
  timestamp across all four paths.
- `sum-rate`: `parquet-direct` and the distributed `querier-parquet` match
  Prometheus exactly (max absolute difference `0`). `querier-tsdb` differs by at
  most `0.55` (relative `1.6e-5`) because the Querier evaluates the query over
  Prometheus with its own engine.
- `by-service`: `parquet-direct` and the distributed `querier-parquet` match
  Prometheus to within float noise (`2e-12`); `querier-tsdb` differs by at most
  `0.53` (relative `7.6e-4`).
- `count` at the benchmark timestamp returned `25,017` on both storage paths.

## What the numbers say

### 1. Selective queries still favour the TSDB

For a single series, Prometheus is very fast: `0.35 ms` instant and `1.40 ms`
for the full 12-hour range. Parquet direct is `5.00 ms` and `8.26 ms` — about
6–15× slower in relative terms, but still only a few milliseconds. For an
interactive query this is unlikely to matter; for a high-QPS point-query API it
might.

### 2. Full-range aggregations favour Parquet

This is the interesting result. Scanning 12 hours and 25k series:

- Prometheus: `11.656 s`
- Querier → TSDB: `10.565 s`
- Parquet direct: **`3.849 s`**
- Querier → Parquet (distributed): **`4.561 s`**

Parquet direct is about **3.0× faster than Prometheus** and about **2.7× faster
than the TSDB Querier** for `sum(rate(...))`. The distributed Parquet Querier is
about **2.6× faster than Prometheus** and **2.3× faster than the TSDB Querier**.

The `by-service` query shows the same pattern: `4.324 s` direct and `4.852 s`
distributed, versus `11.613 s` / `11.239 s` for the TSDB paths.

This is the columnar layout doing its job: the direct gateway can scan and
project only the columns it needs, and it does not have to walk a traditional
TSDB index/chunk structure for every series.

### 3. Distributed mode is what preserves the Parquet win

The Parquet Querier must run with `--query.mode=distributed`. In local mode the
Querier treats the gateway as a plain StoreAPI backend: it pulls all matching
series and chunks over gRPC and evaluates PromQL itself. That loses the
gateway's Parquet pushdown and puts heavy queries back in the ~10.5 s range.

In distributed mode the Querier sends subqueries to leaf QueryAPI endpoints. The
gateway implements QueryAPI and evaluates those subqueries with its own
Parquet-aware engine, so the expensive scan stays in the gateway. The root
Querier only coordinates and merges results.

### 4. Local filesystem is not object storage

The Parquet path is reading local files. Real object storage will add latency,
especially for the scattered reads behind selective queries. The heavy
aggregation may still win because it reads a lot of sequential data, but the
selective-query gap will likely grow. The next step is to repeat this with
MinIO/S3.

## Try it in the browser

Start both stacks:

```bash
./bench/up.sh all
```

Then open:

- Prometheus: <http://127.0.0.1:9090/graph>
- Thanos Querier → TSDB: <http://127.0.0.1:10912/graph>
- Thanos Querier → Parquet (distributed): <http://127.0.0.1:10922/graph>

Set a custom time range of **2026-11-27 12:00 → 2026-11-28 00:00 UTC**, then run:

```promql
sum by (service) (rate(api_requests_total[5m]))
```

Other useful queries:

```promql
count(api_requests_total)
api_requests_total{pod="pod-10002"}
sum(rate(api_requests_total[5m]))
```

The stores pages are also useful:

- <http://127.0.0.1:10912/stores>
- <http://127.0.0.1:10922/stores>

## Reproduce

```bash
./bench/up.sh all
./bench/run.sh -runs 10 -warmup 2
./bench/up.sh down
```

See [`bench/README.md`](./bench/README.md) for the full setup, ports, and flags.
The benchmark writes JSON results to `bench/.run/results.json`.

## What's next

This was a warm-cache, local-filesystem benchmark. The obvious follow-ups are:

- repeat it against MinIO/S3,
- measure cold-cache and concurrent queries,
- add more selective and label-heavy queries,
- and test with a larger, noisier dataset.

The headline so far: **Parquet direct and the distributed Thanos Querier are a
real win for full-range scans, while the TSDB still wins selective queries.** If
the deployment model is “query through Thanos Querier”, the Parquet path needs
`--query.mode=distributed` to keep its advantage.
