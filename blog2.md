# Querying Parquet vs Prometheus TSDB Through Thanos

If you want to reproduce the findings from this repo:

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
