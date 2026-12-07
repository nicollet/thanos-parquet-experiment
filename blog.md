# Parquet Files for Long-Term Prometheus Storage

This post starts a series about turning Prometheus metrics into
[Parquet](https://parquet.apache.org/) files and testing them
for long-term storage.

## Goals

Prometheus is great, but its local [TSDB storage](https://prometheus.io/docs/prometheus/latest/storage/)
targets recent, actively-queried data, not years of metrics. Long-term retention
with Prometheus usually means:

- Keeping many TSDB blocks on disk, which gets expensive fast.
- Shipping blocks to a remote store with Thanos, which adds operational
  complexity, even after compaction.

The `thanos-parquet-gateway` project converts TSDB blocks into well-compressed Parquet files for long-term storage.
Parquet's columnar layout fits time series well: labels repeat heavily, and columnar
compression can exploit that.

Inspiration for this work:

- [PromCon 2025 — Beyond TSDB: Unlocking Prometheus with Parquet for Modern Scale](https://www.youtube.com/watch?v=wDN2w2xN6bA)
- [Accelerating Thanos at Scale: Faster and Cheaper Queries With Parquet — Giedrius Statkevičius](https://www.youtube.com/watch?v=PySEmqtrvL8)

This series reproduces their findings, starting from Giedrius's [thanos parquet gateway repository](https://github.com/thanos-io/thanos-parquet-gateway.git).

The [Parquet File Format documentation](https://parquet.apache.org/docs/file-format/)
is a good reference.

## Generator

We need a realistic chunk of metrics data. A first attempt uses a perfectly
smooth counter: the value goes up by exactly one every 30 seconds. That
compresses far too well, so a second generator (`generate/gen_natural.py`)
produces 12 hours of natural-looking synthetic
[OpenMetrics](https://github.com/prometheus/OpenMetrics) data, ending one week ago.

It emits one counter, `api_requests_total`, with 25,000 concurrent series (`env`,
`region`, `service`, `pod` labels) scraped every 30 seconds, plus:

- random per-series request rates, per-scrape noise, and occasional traffic spikes;
- occasional counter resets (process restarts);
- pod churn: a pod is replaced, its label set disappears, and a new series starts;
- missed scrapes, which create gaps;
- per-series scrape jitter around the nominal 30-second interval.

Over the 12-hour window that is **36,000,000 nominal samples** (35,964,014 after
missed scrapes) and **28,489 distinct series** because of churn.

## Baselines: text, zstd, native TSDB

The generator writes `hist.om`, a raw OpenMetrics text file of **3.6 GB** — ~101
bytes per sample, so a full day of this single counter is ~7 GB of text, a
non-starter for long-term retention. Compressing with
[zstd](https://facebook.github.io/zstd/) gives **445 MB**, an **~8× reduction**.
Loading the same file into Prometheus with
`promtool tsdb create-blocks-from openmetrics` produces 6 TSDB blocks (2 hours
each) totalling **322 MB**, which is **~11× smaller than the raw text** and
**~1.4× smaller than the zstd blob**. Prometheus's chunk encoding targets numeric
time series, so it handles noisy counters and resets better than text + zstd.

## Parquet via thanos-parquet-gateway

For a real Parquet export, samples included, we run that repo's `convert`
command. It reads Prometheus TSDB blocks and writes two zstd-compressed Parquet
files per day: a labels file (one row per series) and a chunks file (the sample
data, sorted by `__name__`).

By default the converter skips the most recent day when it is not a full 24
hours. That drops the 12-hour window entirely, so we had to tune it a little bit.

The result is **301 MB**, almost all of it chunk data:

| File | Size |
|------|------|
| `0/2026-11-27/0.chunks.parquet` | 300.5 MB (99.96%) |
| `0/2026-11-27/0.labels.parquet` | 121 KB (0.04%) |

The Parquet export is **~7% smaller than the native TSDB** (1.07×) and **~1.5×
smaller than the zstd blob**; the labels are essentially free.

## Comparison

| Format | Size | Reduction vs raw | Bytes / sample |
|--------|------|------------------|----------------|
| Raw OpenMetrics (`hist.om`) | 3.6 GB | — | ~101 |
| zstd compressed (`hist.om.zstd`) | 445 MB | ~8× | ~12.4 |
| Native Prometheus TSDB (`data/`) | 322 MB | ~11× | ~8.9 |
| Parquet (`parquet/`, thanos-parquet-gateway) | 301 MB | ~12× | ~8.4 |

### Interpretation

- **Smooth data flatters Parquet.** On the earlier linear-counter run Parquet is
  ~235× smaller than the TSDB; on realistic traffic it is only ~7% smaller.
- **The native TSDB is already good.** It is ~11× smaller than raw text and ~1.4×
  smaller than zstd. Any replacement needs a stronger argument than size alone.
- **Parquet's size win is modest.** At 301 MB it beats the TSDB by about 7%, and
  nearly all of that is still chunk data. Bigger gains have to come from better
  encodings, codecs, or downsampling.
- **The case for Parquet is queryability, not sheer size.** Columnar storage with
  per-row-group statistics should also help with range queries due to the way data is arranged there.

## Conclusion

On natural traffic Parquet is about 7% smaller than the native TSDB. As Knuth
points out in the "premature optimization is the root of all evil" paper: *"In
established engineering disciplines a 12% improvement, easily obtained, is never
considered marginal; and I believe the same viewpoint should prevail in software
engineering."*

We are in the same ballpark: a 7% saving over years of metrics is relevant. The
more interesting question is whether Parquet's columnar layout also buys cheaper
queries.

Knuth, D. E. "Structured Programming with go to Statements." *ACM Computing
Surveys* 6(4), 1974, p. 268.
[doi:10.1145/356635.356640](https://doi.org/10.1145/356635.356640)

## What's next

The next step is query behaviour: what the gateway can serve, how selective a
query is, what it costs to fetch a few series instead of the whole day, and
whether that — together with object storage — justifies Parquet over the
already-efficient TSDB.

*The generator and data files live in [`generate/`](./generate/), and the
OpenMetrics → TSDB block step is documented in [`generate/README`](./generate/README).*
