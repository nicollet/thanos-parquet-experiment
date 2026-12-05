# Trying Parquet Files for Long-Term Prometheus Storage

This is the start of a blog series about Prometheus storage. In this first session, we've put the metrics into [Parquet](https://parquet.apache.org/) files, validating 
the approach for long-term, cost-effective storage.

## Why we're doing this

Prometheus is great, but its local [TSDB storage](https://prometheus.io/docs/prometheus/latest/storage/)
was designed for recent, actively-queried data, not for keeping years of metrics
around. Long-term retention with Prometheus usually means:

- Keeping enormous TSDB blocks on disk, which get expensive fast.
- Shipping data to a remote store (Thanos, Cortex, Mimir, etc.), which adds
  operational complexity and its own storage costs.

We will later also look at the cost for long range and instant queries far in the past.

The idea is simple: write metrics out as Parquet files that can
sit in object storage, be compressed aggressively, and be queried later on. Parquet's columnar layout is a natural fit for time series, because
labels repeat heavily and columnar compression can exploit that. We will first keep the data XOR encoded, but eventually explore changing it for a more modern alternative later on.

There's already good work in this direction:

- [PromCon 2025 — Beyond TSDB: Unlocking Prometheus with Parquet for Modern Scale](https://www.youtube.com/watch?v=wDN2w2xN6bA)
- [Accelerating Thanos at Scale: Faster and Cheaper Queries With Parquet — Giedrius Statkevičius](https://www.youtube.com/watch?v=PySEmqtrvL8)

If you're new to the format itself, the [Parquet File Format documentation](https://parquet.apache.org/docs/file-format/)
is a good starting point.

## The generator

First of all, we needed a realistic chunk of metrics data.
Rather than wait for our production Prometheus to accumulate history, we wrote a
small generator (`generate/gen.py`) that produces 12 hours of synthetic
[OpenMetrics](https://github.com/prometheus/OpenMetrics) data.

The generator emits a single counter, `api_requests_total`, with:

- **25,000 distinct time series**, each with `env`, `region`, `service`, and `pod` labels.
- Samples are written every **30 seconds** for 12 hours.

This gives us:

- 12 hours × 120 samples/minute × 25,000 series = **36,000,000 samples**.

Each sample is written as a full OpenMetrics text line. Text is simple and
human-readable, but it is *not* compact.

## Size of the OpenMetrics file

The raw text file, `hist.om`, comes out to:

| File | Size |
|------|------|
| `hist.om` (raw OpenMetrics text) | **3.4 GB** |

That's ~3.4 GB of text for half a day of a single counter across 25k series.

## After zstd compression

The first sanity check was to see how much of that is just text bloat. Compressing
with [zstd](https://facebook.github.io/zstd/):

| File | Size |
|------|------|
| `hist.om.zstd` (zstd compressed) | **40 MB** |

That's an **~86× reduction**. This test is a good anchor for comparison.
Of course a zstd blob is opaque: we can't use it for parallel range queries in production.

## Native Prometheus TSDB

Prometheus already compresses data itself. Loading the same OpenMetrics file
into Prometheus with `promtool tsdb create-blocks-from openmetrics` gives us 6 TSDB
blocks (2 hours each) under `generate/data/`:

| Directory | Size |
|-----------|------|
| `generate/data/` (6 TSDB blocks) | **72 MB** |

The native TSDB is about **1.8× larger than the zstd blob**. That's the price of
the index and the chunk layout that make the data queryable without decompressing
everything. Even so, it is still **~48× smaller than the raw text**.

## Parquet via thanos-parquet-gateway

For a real Parquet export (samples and all), we used
[`thanos-parquet-gateway`](https://github.com/thanos-io/thanos-parquet-gateway),
the Thanos project's proof-of-concept for a Parquet-based TSDB. Its `convert`
command reads Prometheus TSDB blocks and writes two zstd-compressed Parquet files
per day: a labels file (one row per series) and a chunks file (the actual sample
data, sorted by `__name__`).

One catch: by default the converter skips the most recent day when it isn't a
full 24 hours, on the assumption that more blocks may still arrive. Our 12-hour
window would have been dropped entirely, so we added a
`--convert.allow-partial-days` flag to keep it.

The result:

| Directory | Size |
|-----------|------|
| `parquet/` (labels + chunks Parquet) | **306 KB** |

That's ~235× smaller than the native TSDB and ~131× smaller than the zstd blob!

## Comparison

| Format | Size | Reduction vs raw |
|--------|------|------------------|
| Raw OpenMetrics (`hist.om`) | 3.4 GB | — |
| zstd compressed (`hist.om.zstd`) | 40 MB | ~86× |
| Native Prometheus TSDB (`data/`) | 72 MB | ~48× |
| Parquet (`parquet/`, thanos-parquet-gateway) | 306 KB | ~11,200× |

A few findings from these numbers:

- **OpenMetrics text is hopeless for retention.** ~95.6 bytes per sample means a
  day of one counter becomes gigabytes of text.
- **zstd is the cheap baseline.** At ~1.1 bytes/sample it shows how compressible
  this data is, but using zstd is unrealistic: any query means decompressing and
  scanning everything.
- **The TSDB trades some size for queryability.** At ~2.0 bytes/sample it's ~1.8×
  larger than zstd, because of the index and chunk metadata that let Prometheus
  serve selective queries.
- **Parquet is tiny here, but take it with a grain of salt.** At ~0.009
  bytes/sample it's a stunning ~235× smaller than the TSDB, but our synthetic
  counter is a best case: the value goes up by exactly 1 every 30 seconds, which
  Prometheus's XOR chunk encoding and zstd both compress almost to nothing. Noisy,
  real-world series won't get anywhere near this. What carries over, though, is the
  columnar win: labels are stored once per series and dictionary-encoded, and the
  chunks stay sorted so selective reads don't have to touch the whole file.

## What's next

This post set up the data and four baselines. Next we'll look at how the Parquet
files actually behave for queries — what the gateway can serve, how selective a
query can be, and whether the size advantage survives on noisier, more realistic
data.

*The generator and data files live in [`generate/`](./generate/), and the
OpenMetrics → TSDB block step is documented in [`generate/README`](./generate/README).*
