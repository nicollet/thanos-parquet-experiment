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
Our first generator wrote a perfectly smooth counter: the value went up by exactly
one every 30 seconds. That turned out to be a compression best case, so we wrote a
new generator (`generate/gen_natural.py`) that produces 12 hours of much more
natural-looking synthetic [OpenMetrics](https://github.com/prometheus/OpenMetrics)
data, ending one week ago.

It emits a single counter, `api_requests_total`, with 25,000 concurrent time series
(`env`, `region`, `service`, `pod` labels) scraped every 30 seconds, plus:

- random per-series request rates, per-scrape noise, and occasional traffic spikes;
- occasional counter resets (process restarts);
- pod churn: a pod gets replaced, its label set disappears, and a new series starts;
- missed scrapes, creating gaps;
- per-series scrape-time jitter around the nominal 30-second interval.

Over the 12-hour window that gives **36,000,000 nominal samples** (35,964,014 after
missed scrapes) and **28,489 distinct series** thanks to churn.

## Size of the OpenMetrics file

The raw text file, `hist.om`, comes out to:

| File | Size |
|------|------|
| `hist.om` (raw OpenMetrics text) | **3.6 GB** |

That's ~101 bytes per sample. A full day of this single counter would be ~7 GB of
text, which is a non-starter for long-term retention.

## After zstd compression

Compressing with [zstd](https://facebook.github.io/zstd/):

| File | Size |
|------|------|
| `hist.om.zstd` (zstd compressed) | **445 MB** |

That's an **~8× reduction** (3.6 GB → 445 MB). A perfectly smooth counter can
compress much better — we saw ~86× on the linear version — because random values,
jittered timestamps, and resets produce far more high-entropy digits for a
general-purpose compressor to chew on.

## Native Prometheus TSDB

Loading the same OpenMetrics file into Prometheus with
`promtool tsdb create-blocks-from openmetrics` gives us 6 TSDB blocks (2 hours
each) under `generate/data/`:

| Directory | Size |
|-----------|------|
| `generate/data/` (6 TSDB blocks) | **322 MB** |

That's **~11× smaller than the raw text** and, interestingly, **~1.4× smaller than
the zstd blob**. Prometheus's chunk encoding is built for numeric time series, so
it handles noisy counters and resets better than text + zstd does.

## Parquet via thanos-parquet-gateway

For a real Parquet export (samples and all), we used
[`thanos-parquet-gateway`](https://github.com/thanos-io/thanos-parquet-gateway),
the Thanos project's proof-of-concept for a Parquet-based TSDB. Its `convert`
command reads Prometheus TSDB blocks and writes two zstd-compressed Parquet files
per day: a labels file (one row per series) and a chunks file (the actual sample
data, sorted by `__name__`).

By default the converter skips the most recent day when it isn't a full 24 hours,
on the assumption that more blocks may still arrive. Our 12-hour window would have
been dropped entirely, so we added a `--convert.allow-partial-days` flag to keep it.

The result:

| Directory | Size |
|-----------|------|
| `parquet/` (labels + chunks Parquet) | **301 MB** |

Breaking that down:

| File | Size |
|------|------|
| `0/2026-11-27/0.chunks.parquet` | 300.5 MB (99.96%) |
| `0/2026-11-27/0.labels.parquet` | 121 KB (0.04%) |

The Parquet export is only **~1.07× smaller than the native TSDB** and **~1.5×
smaller than the zstd blob**. Almost all of it is the chunk data; the labels are
essentially free.

## Comparison

| Format | Size | Reduction vs raw | Bytes / sample |
|--------|------|------------------|----------------|
| Raw OpenMetrics (`hist.om`) | 3.6 GB | — | ~101 |
| zstd compressed (`hist.om.zstd`) | 445 MB | ~8× | ~12.4 |
| Native Prometheus TSDB (`data/`) | 322 MB | ~11× | ~8.9 |
| Parquet (`parquet/`, thanos-parquet-gateway) | 301 MB | ~12× | ~8.4 |

## What the numbers say

- **Be careful with perfectly smooth data.** On our earlier linear-counter run,
  Parquet came out ~235× smaller than the TSDB. On natural traffic it is only ~7%
  smaller. The smooth counter compressed to almost nothing because its values,
  deltas, and timestamps were perfectly predictable; that was a best case, not a
  realistic expectation.
- **zstd is a weak baseline for numeric time series.** On natural data the zstd
  blob (445 MB) is bigger than the native TSDB (322 MB). Text compression cannot
  exploit the structure of counter values the way Prometheus's chunk encoding can.
- **The native TSDB is already quite good.** It is ~11× smaller than raw text and
  ~1.4× smaller than zstd. Any replacement needs a stronger argument than size
  alone.
- **Parquet's size win is modest here.** At 301 MB it beats the TSDB by about 7%,
  and nearly all of that is still chunk data. Better encodings, codecs, or
  downsampling are where future gains would have to come from.
- **The case for Parquet may be queryability, not size.** Columnar storage with
  per-row-group statistics and sorted chunks should allow selective reads from
  object storage without touching the whole day. That trade-off is what we need to
  measure next.

## Conclusion

On more natural traffic, Parquet is about 7% smaller than the native TSDB, not 235×. That is easy
to dismiss — until you remember Knuth's point, about speedup, in the
"premature optimization is the root of all evil" paper: *"In
established engineering disciplines a 12% improvement, easily obtained, is never
considered marginal; and I believe the same viewpoint should prevail in software
engineering."* We are in the same ballpark: a ~7% saving on
years of metrics is quite relevant. The more interesting question is whether Parquet's
columnar layout can also buy us cheaper queries.

Knuth, D. E. "Structured Programming with go to Statements." *ACM Computing
Surveys* 6(4), 1974, p. 268.
[doi:10.1145/356635.356640](https://doi.org/10.1145/356635.356640)

## What's next

Now that we have a more realistic dataset, the next step is to look at query
behaviour: what the gateway can serve, how selective a query can be, what it costs
to fetch a few series instead of the whole day, and whether that — together with
object storage — is enough to justify Parquet over the already-efficient TSDB.

*The generator and data files live in [`generate/`](./generate/), and the
OpenMetrics → TSDB block step is documented in [`generate/README`](./generate/README).*
