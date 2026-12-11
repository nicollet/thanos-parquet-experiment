# Querying Parquet vs Prometheus TSDB Through Thanos

This repository contains the experiments behind two blog posts:

- [Querying Parquet vs Prometheus TSDB Through Thanos](https://mygosub.xnicollet.workers.dev/posts/parquet-thanos-2/) —
  the query benchmark: the same 12 hours of data through a Thanos sidecar,
  `thanos-promql-connector` and `thanos-parquet-gateway`.
- [Parquet Files for Long-Term Prometheus Storage](https://mygosub.xnicollet.workers.dev/posts/parquet-thanos/) —
  the storage comparison: raw OpenMetrics vs zstd vs Prometheus TSDB vs Parquet.

The repo generates 12 hours of synthetic `api_requests_total` data (25,000
concurrent series, one sample every 30s), compiles it into Prometheus TSDB
blocks, converts those blocks to Parquet, and benchmarks the three query paths
through Thanos.

Everything below is enough to go from a fresh clone to the benchmark. None of
the generated data is committed: the raw OpenMetrics file alone is ~3.6 GB.

## Prerequisites

- `git`, `python3`, `zstd`, `curl`
- `podman` (for `promtool`, Prometheus and Thanos)
- `go` 1.27+. Older Go releases also work with `GOTOOLCHAIN=auto` (the default):
  Go then downloads the toolchain required by `bench/go.mod`.

## Generate the data

### 1. Clone the two converters

Both third-party repositories are cloned under `tools/` (git-ignored) and pinned
to the commits used for the published results.

```bash
# TSDB -> Parquet converter, plus the local patch that keeps partial days.
git clone https://github.com/thanos-io/thanos-parquet-gateway.git tools/thanos-parquet-gateway
git -C tools/thanos-parquet-gateway checkout 7f86e0e4daafdc69b30d6278375ab88c12afb87a
git -C tools/thanos-parquet-gateway apply \
  "$PWD/tools/0001-Add-convert.allow-partial-days-option-to-be-able-to-.patch"

# PromQL connector used by the second query path.
git clone https://github.com/thanos-community/thanos-promql-connector.git tools/thanos-promql-connector
git -C tools/thanos-promql-connector checkout ff7bd8b9c389868e5e5041e5a16c6bcb0b87695d
```

The connector needs a no-auth patch when it talks to a plain Prometheus URL.
`bench/up.sh` applies
[`bench/patches/thanos-promql-connector-no-auth.patch`](./bench/patches/thanos-promql-connector-no-auth.patch)
and builds the binary automatically on first use. The Parquet gateway is built
by `tools/convert-to-parquet.sh` and `bench/up.sh`.

### 2. Generate 12h of synthetic OpenMetrics data

```bash
cd generate

# Natural-looking traffic: per-series rates, noise, counter resets, pod churn,
# missed scrapes and scrape jitter.
python3 gen_natural.py --hours 12 --series 25000 --output hist.om

# Optional: compress the raw text (~3.6 GB -> ~445 MB).
zstd -q hist.om -o hist.om.zstd
```

The generator also writes `generate/window.env` with the unix timestamps of the
generated window (`START`, `END`, `INSTANT`). The window always ends at midnight
UTC one week ago, so it moves from day to day; `bench/run.sh` reads this file
automatically. A full run should report:

```text
wrote hist.om: 35,964,014 samples, 28,489 distinct series, 7,322 resets,
3,489 churns, 35,986 missed scrapes, 7,145 spikes
```

### 3. Compile the OpenMetrics file into TSDB blocks

```bash
# promtool from the Prometheus image (no local install needed).
# --user 0 makes promtool run as root so the resulting files are owned by you.
podman run --rm --user 0 -v "$PWD":/work -w /work --entrypoint promtool \
  prom/prometheus:v3.16.0 tsdb create-blocks-from openmetrics hist.om ./data

# Free the ~3.6 GB of raw text; the zstd copy is enough for reference.
rm hist.om
```

That writes six 2-hour Prometheus TSDB blocks to `generate/data/` (~320 MB).

### 4. Convert the TSDB blocks to Parquet

```bash
cd ..
./tools/convert-to-parquet.sh
```

The script builds `tools/thanos-parquet-gateway/parquet-gateway`, reads
`generate/data/`, and writes `parquet/` (~300 MB of chunk data plus a ~121 KB
labels file). It needs the `--convert.allow-partial-days` patch applied in step 1;
without it, the converter drops the 12-hour window because it is not a full day.

If `generate/data/` is missing, redo step 3. Prometheus compacts and deletes
blocks in its data directory, so the benchmark keeps a scratch copy in
`bench/data/prom`; never point Prometheus at `generate/data` itself.

## Try this repo in the browser

Start all three stacks:

```bash
./bench/up.sh all
```

Then open:

- Thanos Querier → TSDB: <http://127.0.0.1:10912/graph>
- Thanos Querier → PromQL connector: <http://127.0.0.1:10962/graph>
- Thanos Querier → Parquet (distributed): <http://127.0.0.1:10922/graph>

Set a custom time range covering the generated window, for example:

```bash
source generate/window.env
date -u -d "@$START"   # window start
date -u -d "@$END"     # window end
```

The published run used **2026-11-27 12:00 → 2026-11-28 00:00 UTC**. Then run:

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

## Reproduce the benchmark

```bash
./bench/up.sh all
./bench/run.sh
./bench/up.sh down
```

`bench/run.sh` automatically uses `generate/window.env` when it exists, so no
timestamp flags are needed after a fresh generation. To rerun only one path:

```bash
./bench/up.sh connector
./bench/run.sh -endpoints querier-promql-connector
```

The benchmark writes JSON results to `bench/.run/results.json` and a summary to
stdout. Absolute latencies depend on the machine and on the OS page cache being
warm; the generated sample counts and on-disk sizes are deterministic and should
match the values above. See [`bench/README.md`](./bench/README.md) for the full
setup, ports, and flags, and the blog posts for the published numbers.

## License

MIT — see [`LICENSE`](./LICENSE).
