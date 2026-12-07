# Parquet Files for Long-Term Prometheus Storage

This post starts a series about turning Prometheus metrics into
[Parquet](https://parquet.apache.org/) files and testing them
for long-term storage.

## Goals

Prometheus is great, but its local [TSDB storage](https://prometheus.io/docs/prometheus/latest/storage/)
targets recent, actively-queried data, not years of metrics. Long-term retention
with Prometheus usually means one of:

- Keeping many TSDB blocks on disk, which gets expensive fast.
- Even when shipping them to a remote store with Thanos,
  operational complexity remains and storage costs remain high,
  even after compaction.

Thanos can convert time series into well compressed Parquet files, when moving them to long term storage. Parquet's columnar
layout fits time series: labels repeat heavily, and columnar compression should be ideal.

Inspiration for this work:

- [PromCon 2025 — Beyond TSDB: Unlocking Prometheus with Parquet for Modern Scale](https://www.youtube.com/watch?v=wDN2w2xN6bA)
- [Accelerating Thanos at Scale: Faster and Cheaper Queries With Parquet — Giedrius Statkevičius](https://www.youtube.com/watch?v=PySEmqtrvL8)

This series reproduces their findings, starting from Giedrius' thanos repo. The
[Parquet File Format documentation](https://parquet.apache.org/docs/file-format/)
is a good reference.

## Generator

We need a relatively realistic chunk of metrics data. A first
attempt wrote a perfectly smooth counter: the value goes up by exactly one
every 30 seconds. The result was too good!  So a second generator
(`generate/gen_natural.py`) produces 12 hours of natural-looking synthetic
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

## OpenMetrics file size

The raw text file, `hist.om`, is:

| File | Size |
|------|------|
| `hist.om` (raw OpenMetrics text) | **3.6 GB** |

That is ~101 bytes per sample. A full day of this single counter is ~7 GB of text,
which is a non-starter for long-term retention.

## Compression: zstd vs native TSDB

Compressing with [zstd](https://facebook.github.io/zstd/) gives:

| File | Size |
|------|------|
| `hist.om.zstd` (zstd compressed) | **445 MB** |

That is an **~8× reduction** (3.6 GB → 445 MB).
Loading the same file into Prometheus with
`promtool tsdb create-blocks-from openmetrics` produces 6 TSDB blocks (2 hours
each) under `generate/data/`:

| Directory | Size |
|-----------|------|
| `generate/data/` (6 TSDB blocks) | **322 MB** |

That is **~11× smaller than the raw text** and **~1.4× smaller than the zstd
blob**. Prometheus's chunk encoding targets numeric time series, so it handles
noisy counters and resets better than text + zstd.

## Parquet via thanos-parquet-gateway

For a real Parquet export (samples and all), we use
[`thanos-parquet-gateway`](https://github.com/thanos-io/thanos-parquet-gateway),
Its `convert`
command reads Prometheus TSDB blocks and writes two zstd-compressed Parquet files
per day: a labels file (one row per series) and a chunks file (the sample data,
sorted by `__name__`).

By default the converter skips the most recent day when it is not a full 24 hours.
That drops the 12-hour window entirely, so we add a `--convert.allow-partial-days` flag to keep it.

The result:

| Directory | Size |
|-----------|------|
| `parquet/` (labels + chunks Parquet) | **301 MB** |

| File | Size |
|------|------|
| `0/2026-11-27/0.chunks.parquet` | 300.5 MB (99.96%) |
| `0/2026-11-27/0.labels.parquet` | 121 KB (0.04%) |

The Parquet export is slightly **~1.07× smaller than the native TSDB** and **~1.5×
smaller than the zstd blob**. Almost all of it is chunk data; the labels are
essentially free.

## Comparison

| Format | Size | Reduction vs raw | Bytes / sample |
|--------|------|------------------|----------------|
| Raw OpenMetrics (`hist.om`) | 3.6 GB | — | ~101 |
| zstd compressed (`hist.om.zstd`) | 445 MB | ~8× | ~12.4 |
| Native Prometheus TSDB (`data/`) | 322 MB | ~11× | ~8.9 |
| Parquet (`parquet/`, thanos-parquet-gateway) | 301 MB | ~12× | ~8.4 |

### Interpretation

- **Smooth data misleads.** If on the earlier linear-counter run, Parquet was ~235×
  smaller than the TSDB, on more realistic traffic it is only ~7% smaller. 
- **The native TSDB is already good.** It is ~11× smaller than raw text and ~1.4×
  smaller than zstd. Any replacement needs a stronger argument than size alone.
- **Parquet's size win is modest.** At 301 MB it beats the TSDB by about 7%, and
  nearly all of that is still chunk data. Bigger gains have to come from better
  encodings, codecs, or downsampling.
- **The case for Parquet is queryability, not size.** Columnar storage with
  per-row-group statistics should help with range queries.

## Conclusion

On natural traffic Parquet is about 7% smaller than the native TSDB.
As Knuth's points out in the "premature
optimization is the root of all evil" paper: *"In established engineering
disciplines a 12% improvement, easily obtained, is never considered marginal; and
I believe the same viewpoint should prevail in software engineering."

* We are in
the same ballpark: a ~7% saving on years of metrics is relevant. The more
interesting question is whether Parquet's columnar layout also buys cheaper
queries.

Knuth, D. E. "Structured Programming with go to Statements." *ACM Computing
Surveys* 6(4), 1974, p. 268.
[doi:10.1145/356635.356640](https://doi.org/10.1145/356635.356640)

## What's next

The next step is query behaviour: what the gateway can
serve, how selective a query is, what it costs to fetch a few series instead of
the whole day, and whether that — together with object storage — justifies
Parquet over the already-efficient TSDB.

*The generator and data files live in [`generate/`](./generate/), and the
OpenMetrics → TSDB block step is documented in [`generate/README`](./generate/README).*
