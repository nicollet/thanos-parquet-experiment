# Querying Parquet vs Prometheus TSDB Through Thanos

If you want to reproduce the findings from this repo:

## Generate the data

The benchmark runs on 12 hours of synthetic `api_requests_total` data (25,000
series, one sample every 30s) plus a Parquet copy of it. None of it is
committed: the raw OpenMetrics file alone is ~3.6 GB.

Prerequisites: `python3`, `zstd`, `podman` (to run `promtool`), and `go` 1.27+.

```bash
cd generate

# 1. Generate 12h of synthetic OpenMetrics data
python3 gen_natural.py --hours 12 --series 25000 --output hist.om

# 2. (optional) compress the raw text
zstd -q hist.om -o hist.om.zstd

# 3. Compile it into TSDB blocks using promtool from the Prometheus image
podman run --rm --user 0 -v "$PWD":/work -w /work --entrypoint promtool \
  prom/prometheus:latest tsdb create-blocks-from openmetrics hist.om ./data

# 4. Free the ~3.6 GB of raw text
rm hist.om
```

That writes Prometheus TSDB blocks to `generate/data/`. To convert them to
Parquet in `parquet/`, clone `thanos-parquet-gateway` under `tools/`, apply
[`tools/0001-Add-convert.allow-partial-days-option-to-be-able-to-.patch`](./tools/0001-Add-convert.allow-partial-days-option-to-be-able-to-.patch)
(the converter needs `--convert.allow-partial-days` to keep the half day), then:

```bash
./tools/convert-to-parquet.sh
```

The window is anchored to when you run the generator: it ends at midnight UTC
one week before "today". The time ranges and the `-start` / `-end` /
`-instant-time` defaults elsewhere in this README assume the data was generated
on 2026-12-05; adjust them if you generate later. See
[`generate/README`](./generate/README) for the generator's traffic-shape flags.

## Try this repo in the browser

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

## License

MIT — see [`LICENSE`](./LICENSE).
