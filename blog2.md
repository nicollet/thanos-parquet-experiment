# Querying Parquet vs Prometheus TSDB Through Thanos

The [first post](./blog.md) compares storage size when moving from a Prometheus
TSDB to Parquet files. The next question is whether the Parquet layout is
actually useful for queries.

So we build a small local benchmark with three query paths over the same data:

```text
Prometheus :9090 ── sidecar :10901 ──────────────────── Thanos Querier :10912
Prometheus :9090 ── thanos-promql-connector :8081 ───── Thanos Querier :10962
parquet/         ── thanos-parquet-gateway :9001 ────── Thanos Querier :10922
```

| Name in results | Path |
|---|---|
| `querier-tsdb` | Thanos Querier → Thanos sidecar → Prometheus |
| `querier-promql-connector` | Thanos Querier (distributed) → thanos-promql-connector → Prometheus HTTP API |
| `querier-parquet` | Thanos Querier (distributed) → thanos-parquet-gateway gRPC |

The connector and Parquet Queriers both run with `--query.mode=distributed`, so
they push subqueries into a leaf QueryAPI implementation instead of pulling
every series into the Querier. The connector forwards those subqueries to
Prometheus over HTTP; the Parquet gateway evaluates them against Parquet files.

Everything runs locally with podman host networking. The Parquet files are read
from the local filesystem for now; MinIO/S3 is a later step.

## Setup

- 12 hours of natural-traffic synthetic data: 25,000 concurrent series,
  36,000,000 nominal samples, 28,489 distinct series after pod churn.
- Time window: **2026-11-27 12:00 → 2026-11-28 00:00 UTC**
  (`1795780800 → 1795824000`), step `30s`; instant queries run at
  2026-11-27 18:00 UTC (`1795800000`).
- Prometheus `3.16.0`.
- Thanos `v0.39.0`.
- `thanos-parquet-gateway` at commit `7f86e0e`, with the local
  `--convert.allow-partial-days` patch so the 12-hour window is not dropped.
- `thanos-promql-connector` at commit `ff7bd8b`, with a small local patch so a
  plain HTTP backend does not require Google ADC credentials.
- Prometheus data is a scratch copy of `generate/data`.

## Queries and method

The benchmark runs 2 warm-up requests and 10 measured requests per path and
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

| Query | TSDB p50 | p95 | Connector p50 | p95 | Parquet p50 | p95 |
|---|---:|---:|---:|---:|---:|---:|
| `count` | 398 ms | 414 ms | **187 ms** | 243 ms | 224 ms | 236 ms |
| `one-series` | **0.89 ms** | 1.25 ms | 1.26 ms | 1.53 ms | 5.47 ms | 6.32 ms |

### Range queries

| Query | TSDB p50 | p95 | Connector p50 | p95 | Parquet p50 | p95 |
|---|---:|---:|---:|---:|---:|---:|
| `one-series-range` | **2.56 ms** | 3.77 ms | 6.23 ms | 7.10 ms | 9.64 ms | 10.85 ms |
| `sum-rate` | 10.565 s | 10.722 s | 11.673 s | 12.415 s | **4.561 s** | 4.859 s |
| `by-service` | 11.239 s | 11.356 s | 11.267 s | 11.589 s | **4.852 s** | 5.188 s |

## Correctness

Same queries, same data, same result?

- `one-series` and `one-series-range`: identical sample values at every
  timestamp on all three paths. The connector result lacks the
  `prometheus=bench` external label because it forwards Prometheus's HTTP
  response directly.
- `sum-rate`: the connector and Parquet paths match each other exactly. The TSDB
  path differs from them by at most `0.55` (relative `1.6e-5`).
- `by-service`: the connector and Parquet paths match each other; the TSDB path
  differs by at most `0.53` (relative `7.6e-4`).
- `count` at 2026-11-27 18:00 UTC returns `25,017` on all three paths.

The small TSDB differences come from where PromQL is evaluated. The TSDB path
has the Thanos Querier run `rate()` itself over samples streamed from the
sidecar; the connector path hands the query to Prometheus and the Parquet path
hands it to the gateway. Each engine sees slightly different sample alignment,
which is enough to move the last few digits of an extrapolated `rate()`.

## What the numbers say

### 1. Selective queries still favour the TSDB

For a single series, the TSDB path is fastest:

| Query | TSDB | Connector | Parquet |
|---|---:|---:|---:|
| `one-series` | **0.89 ms** | 1.26 ms | 5.47 ms |
| `one-series-range` | **2.56 ms** | 6.23 ms | 9.64 ms |

The connector sits between the two: it avoids StoreAPI series streaming, but
still pays HTTP/JSON/gRPC translation overhead. Parquet is slowest because a
point lookup still has to read and decompress Parquet pages that contain chunks
for many series.

The absolute numbers are small, so for interactive queries this may not matter.
For a high-QPS point-query API it would.

### 2. `count` is where the connector shines

`count(api_requests_total)` is the exception:

| Path | p50 | p95 |
|---|---:|---:|
| Connector | **187 ms** | 243 ms |
| Parquet | 224 ms | 236 ms |
| TSDB | 398 ms | 414 ms |

The connector pushes `count` into Prometheus, which does the counting
internally. The TSDB Querier path has to enumerate the matching series through
StoreAPI, which is much more expensive than returning a single number.

### 3. Full-range aggregations favour Parquet

Scanning 12 hours and 25k series:

| Query | TSDB | Connector | Parquet |
|---|---:|---:|---:|
| `sum-rate` | 10.565 s | 11.673 s | **4.561 s** |
| `by-service` | 11.239 s | 11.267 s | **4.852 s** |

The distributed Parquet Querier is **2.3× faster than the TSDB path** and
**2.4–2.6× faster than the connector**. The connector is essentially at
Prometheus-engine speed: it moves the work into Prometheus, but Prometheus still
has to scan the TSDB. It does not get Parquet's columnar scan advantage.

### 4. Distributed mode is what enables pushdown

Both the connector and Parquet Queriers use `--query.mode=distributed`. The
connector is QueryAPI-first: its StoreAPI `Series` method is unimplemented, so a
local-mode Querier cannot use it as a StoreAPI source. The Parquet gateway does
implement StoreAPI, but in local mode the Querier pulls all matching series and
chunks and evaluates the query itself, losing the pushdown benefit and putting
heavy queries back in the ~10.5 s range.

In distributed mode the Querier sends subqueries to a leaf QueryAPI endpoint:

- the connector forwards them to Prometheus over HTTP;
- the Parquet gateway evaluates them against Parquet files.

The connector therefore helps most when the expensive part is fetching and
assembling series rather than evaluating PromQL — `count` is a good example.
For heavy `rate` aggregations, Prometheus's own engine is still the bottleneck.

### 5. Local filesystem is not object storage

The Parquet path reads local files. Real object storage adds latency, especially
for the scattered reads behind selective queries. The heavy aggregation may
still win because it reads a lot of sequential data, but the selective-query gap
likely grows. The next step is to repeat this with MinIO/S3.

## Try it in the browser

Start all three stacks:

```bash
./bench/up.sh all
```

Then open:

- Thanos Querier → TSDB: <http://127.0.0.1:10912/graph>
- Thanos Querier → PromQL connector: <http://127.0.0.1:10962/graph>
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
- <http://127.0.0.1:10962/stores>
- <http://127.0.0.1:10922/stores>

## Reproduce

```bash
./bench/up.sh all
./bench/run.sh
./bench/up.sh down
```

To rerun only one path:

```bash
./bench/up.sh connector
./bench/run.sh -endpoints querier-promql-connector
```

See [`bench/README.md`](./bench/README.md) for the full setup, ports, and flags.
The benchmark writes JSON results to `bench/.run/results.json`.

**Parquet is the clear win for full-range scans, TSDB still
wins selective queries, and the PromQL connector is a useful pushdown bridge for
operations that benefit from doing work inside Prometheus** — but it does not
make Prometheus's engine as fast as the Parquet scan path.

## What's next

This is a warm-cache, local-filesystem benchmark. Those followups can be tried:

- repeat it against MinIO/S3,
- measure cold-cache and concurrent queries,
- add more selective and label-heavy queries,
- and test with a larger, noisier dataset.

But we could investigate other ways of compressing the values, the timestamps, and the labels.  Stay tuned for the next experiments.
