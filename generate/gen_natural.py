#!/usr/bin/env python3
"""Generate synthetic OpenMetrics data with more realistic traffic patterns.

Compared to gen.py (which writes a perfectly linear counter), this generator
adds:

  * random per-series request rates and per-scrape noise,
  * occasional counter resets (process restarts),
  * pod churn (series disappear and new label sets appear),
  * missed scrapes (gaps), and
  * per-series scrape-time jitter.

The output is still a single OpenMetrics file for the ``api_requests_total``
counter, so it can be fed straight into ``promtool tsdb create-blocks-from
openmetrics``.
"""

import argparse
import math
import os
import random
import sys
import time


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--hours", type=int, default=12,
                   help="length of the generated window in hours (default: 12)")
    p.add_argument("--series", type=int, default=25000,
                   help="number of concurrent time series (default: 25000)")
    p.add_argument("--step", type=int, default=30,
                   help="nominal scrape interval in seconds (default: 30)")
    p.add_argument("--output", default="hist.om",
                   help="output OpenMetrics file (default: hist.om)")
    p.add_argument("--seed", type=int, default=42,
                   help="RNG seed for reproducible output (default: 42)")
    p.add_argument("--window-file", default=None,
                   help="write START/END/INSTANT unix timestamps for the generated "
                        "window to this file (default: window.env next to --output)")

    # Traffic shape.
    p.add_argument("--rate-median", type=float, default=1.0,
                   help="median requests/second per series (default: 1.0)")
    p.add_argument("--rate-sigma", type=float, default=0.8,
                   help="lognormal sigma for per-series rates (default: 0.8)")
    p.add_argument("--spike-prob", type=float, default=0.0002,
                   help="probability of a traffic spike per series/scrape (default: 0.0002)")
    p.add_argument("--spike-min", type=float, default=5.0,
                   help="minimum spike multiplier (default: 5)")
    p.add_argument("--spike-max", type=float, default=20.0,
                   help="maximum spike multiplier (default: 20)")

    # Failures and churn.
    p.add_argument("--restart-prob", type=float, default=0.0002,
                   help="probability of a counter reset per series/scrape (default: 0.0002)")
    p.add_argument("--churn-prob", type=float, default=0.0001,
                   help="probability of a pod being replaced per series/scrape (default: 0.0001)")
    p.add_argument("--down-prob", type=float, default=0.001,
                   help="probability of a missed scrape per series/scrape (default: 0.001)")

    # Scrape jitter.
    p.add_argument("--jitter", type=float, default=10.0,
                   help="max per-series scrape-time offset in seconds (default: 10)")
    p.add_argument("--jitter-noise", type=float, default=1.0,
                   help="extra random jitter around the per-series offset (default: 1)")

    return p.parse_args()


def main() -> None:
    args = parse_args()
    rng = random.Random(args.seed)

    step = args.step
    series = args.series
    jmax = max(0.0, args.jitter)
    jnoise = max(0.0, args.jitter_noise)

    # Anchor the end of the window to midnight UTC one week ago, so the data is
    # a clean, complete range that starts well in the past.
    now = int(time.time())
    end = (now // 86400) * 86400 - 7 * 86400
    start = end - args.hours * 3600

    # Per-series state. A "slot" represents one live pod; churn replaces the
    # pod in that slot with a new generation (new labels, counter starts at 0).
    rate_median = max(args.rate_median, 1e-9)
    rates = [rng.lognormvariate(math.log(rate_median), args.rate_sigma)
             for _ in range(series)]
    phases = [rng.uniform(-jmax, jmax) for _ in range(series)]
    values = [0.0] * series
    generations = [0] * series
    last_ts = [start - 1] * series

    samples = 0
    resets = 0
    churns = 0
    missed = 0
    spikes = 0

    n_steps = max(0, (end - start) // step)
    with open(args.output, "w") as f:
        f.write("# TYPE api_requests_total counter\n")
        for k in range(n_steps):
            base_ts = start + k * step

            for s in range(series):
                # One roll decides between churn and a plain counter reset.
                event = rng.random()
                if event < args.churn_prob:
                    # Pod replaced: new generation, new labels, rate and phase.
                    generations[s] += 1
                    rates[s] = rng.lognormvariate(math.log(rate_median), args.rate_sigma)
                    phases[s] = rng.uniform(-jmax, jmax)
                    values[s] = 0.0
                    churns += 1
                elif event < args.churn_prob + args.restart_prob:
                    # Process restart on the same pod: counter resets to zero.
                    values[s] = 0.0
                    resets += 1

                # Poisson-ish increment: mean = rate * step, sd = sqrt(mean).
                mean = rates[s] * step
                inc = rng.gauss(mean, math.sqrt(mean))
                if inc < 0.0:
                    inc = 0.0

                # A second roll decides between a missed scrape and a spike.
                fate = rng.random()
                if fate < args.down_prob:
                    # Scrape failed, but the process keeps serving traffic, so
                    # the counter still advances and the next sample jumps.
                    values[s] += inc
                    missed += 1
                    continue
                if fate < args.down_prob + args.spike_prob:
                    inc *= rng.uniform(args.spike_min, args.spike_max)
                    spikes += 1

                values[s] += inc

                # Per-series scrape schedule + a little noise around it.
                offset = phases[s] + rng.uniform(-jnoise, jnoise)
                ts = base_ts + int(round(offset))
                if ts < start:
                    ts = start
                if ts >= end:
                    ts = end - 1
                if ts <= last_ts[s]:
                    ts = last_ts[s] + 1
                last_ts[s] = ts

                pod = f"pod-{s}" if generations[s] == 0 else f"pod-{s}-{generations[s]}"
                f.write(
                    f'api_requests_total{{env="prod",region="eu-west",'
                    f'service="svc-{s % 50}",pod="{pod}"}} '
                    f'{values[s]:.3f} {ts}\n'
                )
                samples += 1

        f.write("# EOF\n")

    distinct_series = series + churns
    window_file = args.window_file
    if window_file is None:
        window_file = os.path.join(
            os.path.dirname(os.path.abspath(args.output)), "window.env"
        )
    with open(window_file, "w") as f:
        f.write("# Generated by gen_natural.py: query window for this dataset.\n")
        f.write(f"START={start}\n")
        f.write(f"END={end}\n")
        f.write(f"INSTANT={start + (end - start) // 2}\n")

    print(
        f"wrote {args.output}: {samples:,} samples, {distinct_series:,} distinct series, "
        f"{resets:,} resets, {churns:,} churns, {missed:,} missed scrapes, "
        f"{spikes:,} spikes",
        file=sys.stderr,
    )
    print(
        f"window: {start} -> {end} (bench flags written to {window_file})",
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()
