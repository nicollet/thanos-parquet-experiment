# Trying Parquet Files for Long-Term Prometheus Storage

This is the start of a blog series about an experiment: taking Prometheus metrics,
turning them into [Parquet](https://parquet.apache.org/) files, and seeing whether
that's a viable approach for long-term, cost-effective storage.

## Why we're doing this

Prometheus is great at what it does, but its local [TSDB storage](https://prometheus.io/docs/prometheus/latest/storage/)
was designed for recent, actively-queried data, not for keeping years of metrics
around. Long-term retention with Prometheus usually means one of:

- Keeping enormous TSDB blocks on disk, which get expensive fast.
- Shipping data to a remote store (Thanos, Cortex, Mimir, etc.), which adds
  operational complexity and its own storage costs.
- Deleting old data, which defeats the purpose of having history.

We want something cheaper and simpler: write metrics out as Parquet files that can
sit in object storage, be compressed aggressively, and be queried when we actually
need them. Parquet's columnar layout is a natural fit for time series, because
labels repeat heavily and columnar compression can exploit that.

There's already good work in this direction. Two talks we've been watching as
inspiration:

- [PromCon 2025 — Beyond TSDB: Unlocking Prometheus with Parquet for Modern Scale](https://www.youtube.com/watch?v=wDN2w2xN6bA)
- [Accelerating Thanos at Scale: Faster and Cheaper Queries With Parquet — Giedrius Statkevičius](https://www.youtube.com/watch?v=PySEmqtrvL8)

If you're new to the format itself, the [Parquet File Format documentation](https://parquet.apache.org/docs/file-format/)
is a good starting point.

## The generator

Before we could reason about Parquet, we needed a realistic chunk of metrics data.
Rather than wait for our production Prometheus to accumulate history, we wrote a
small generator (`generate/gen.py`) that produces 24 hours of synthetic
[OpenMetrics](https://github.com/prometheus/OpenMetrics) data.

The generator emits a single counter, `api_requests_total`, with:

- **25,000 distinct time series**, each with `env`, `region`, `service`, and `pod` labels.
- Samples written every **30 seconds** for 24 hours.

That works out to:

- 24 hours × 120 samples/minute × 25,000 series = **72,000,000 samples**.

Each sample is written as a full OpenMetrics text line. Text is simple and
human-readable, but it is *not* compact.

## Size of the OpenMetrics file

The raw text file, `hist.om`, comes out to:

| File | Size |
|------|------|
| `hist.om` (raw OpenMetrics text) | **6.9 GB** |

That's ~6.9 GB of text for a single day of a single counter across 25k series.
Extrapolate that and you can see why long-term retention in this form is a
non-starter.

## After zstd compression

The first sanity check was to see how much of that is just text bloat. Compressing
with [zstd](https://facebook.github.io/zstd/):

| File | Size |
|------|------|
| `hist.om.zstd` (zstd compressed) | **80 MB** |

That's an **~86× reduction** (6.9 GB → 80 MB). zstd gets us a long way on its own,
because the text lines share so much repeated structure — labels, timestamps, and
metric names recur constantly.

The catch is that a zstd blob is opaque: to query a single series you still have to
decompress and scan everything. That's exactly the problem Parquet's columnar,
metadata-rich format is meant to solve.

## Native Prometheus TSDB

Of course, Prometheus already compresses this data itself. Loading the same
OpenMetrics file into Prometheus with
`promtool tsdb create-blocks-from openmetrics` gives us 13 TSDB blocks (mostly 2
hours each) under `generate/data/`:

| Directory | Size |
|-----------|------|
| `generate/data/` (13 TSDB blocks) | **150 MB** |

Interestingly, the native TSDB is about **1.9× larger than the zstd blob**. That's
the price of the index and the chunk layout that make the data queryable without
decompressing everything. Even so, it is still **~46× smaller than the raw text**.

## A first attempt: metadata only

We first tried
[`prometheus-tsdb-parquet`](https://github.com/moshe/prometheus-tsdb-parquet),
but it only exports per-chunk metadata (labels, sample counts, min/max) and throws
the sample values away. Its 13 files total 12 MB, which is not comparable to the
TSDB, so we moved on to generating real Parquet data ourselves.

## Comparison

| Format | Size | Reduction vs raw |
|--------|------|------------------|
| Raw OpenMetrics (`hist.om`) | 6.9 GB | — |
| zstd compressed (`hist.om.zstd`) | 80 MB | ~86× |
| Native Prometheus TSDB (`data/`) | 150 MB | ~46× |

So the baselines are clear: raw text is hopeless, zstd shows how compressible
the data is, and the native TSDB shows what we get when we want compression *and*
queryability. The real question is still open: can Parquet store the samples
themselves, beat the TSDB on size, and keep fast, selective queries?

## What's next

This post set up the data and the baselines. Next we'll write (or find) an
exporter that puts the actual samples into Parquet, compare its size against
these baselines, and see whether the query trade-offs are worth it for long-term
storage.

*The generator and data files live in [`generate/`](./generate/), and the
OpenMetrics → TSDB block step is documented in [`generate/README`](./generate/README).*
