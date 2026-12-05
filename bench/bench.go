// Command bench measures the same PromQL queries against four HTTP endpoints:
//
//   - Prometheus directly
//   - Thanos Querier backed by a Prometheus sidecar (TSDB)
//   - thanos-parquet-gateway directly
//   - Thanos Querier backed by thanos-parquet-gateway (Parquet)
//
// It is intentionally stdlib-only. Run it with `go run .` from the bench/
// directory, or `./bench/run.sh` from the repository root.
package main

import (
	"context"
	"encoding/json/jsontext"
	json "encoding/json/v2"
	"flag"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

type endpoint struct {
	Name string
	Base string
}

type query struct {
	Name    string
	Expr    string
	Instant bool
}

type apiResponse struct {
	Status string `json:"status"`
	Error  string `json:"error"`
	Data   struct {
		ResultType string `json:"resultType"`
		Result     []struct {
			Metric map[string]string  `json:"metric"`
			Value  []jsontext.Value   `json:"value"`
			Values [][]jsontext.Value `json:"values"`
		} `json:"result"`
	} `json:"data"`
}

type measurement struct {
	Endpoint string  `json:"endpoint"`
	Query    string  `json:"query"`
	P50MS    float64 `json:"p50_ms"`
	P95MS    float64 `json:"p95_ms"`
	MinMS    float64 `json:"min_ms"`
	MaxMS    float64 `json:"max_ms"`
	Bytes    int64   `json:"bytes"`
	Series   int     `json:"series"`
	Points   int     `json:"points"`
	Runs     int     `json:"runs"`
}

func main() {
	var (
		queryTSDBURL = flag.String("querier-tsdb", "http://127.0.0.1:10912", "Thanos Querier (TSDB) base URL")
		queryConnURL = flag.String("querier-promql-connector", "http://127.0.0.1:10962", "Thanos Querier (PromQL connector) base URL")
		queryPQURL   = flag.String("querier-parquet", "http://127.0.0.1:10922", "Thanos Querier (Parquet) base URL")

		endpointFilter = flag.String("endpoints", "", "comma-separated endpoint names to run (default: all)")

		runs       = flag.Int("runs", 10, "measured runs per endpoint/query")
		warmup     = flag.Int("warmup", 2, "warmup runs per endpoint/query")
		start      = flag.Int64("start", 1795780800, "range query start (unix seconds)")
		end        = flag.Int64("end", 1795824000, "range query end (unix seconds)")
		step       = flag.Int("step", 30, "range query step (seconds)")
		instantAt  = flag.Int64("instant-time", 1795800000, "instant query timestamp (unix seconds)")
		timeout    = flag.Duration("timeout", 5*time.Minute, "per-request timeout")
		jsonOutput = flag.String("json", "", "optional path for JSON results")
	)
	flag.Parse()

	endpoints := []endpoint{
		{Name: "querier-tsdb", Base: *queryTSDBURL},
		{Name: "querier-promql-connector", Base: *queryConnURL},
		{Name: "querier-parquet", Base: *queryPQURL},
	}

	if *endpointFilter != "" {
		wanted := make(map[string]bool)
		for _, name := range strings.Split(*endpointFilter, ",") {
			wanted[strings.TrimSpace(name)] = true
		}
		filtered := endpoints[:0]
		for _, ep := range endpoints {
			if wanted[ep.Name] {
				filtered = append(filtered, ep)
			}
		}
		if len(filtered) == 0 {
			fmt.Fprintf(os.Stderr, "no matching endpoints in -endpoints=%q\n", *endpointFilter)
			os.Exit(2)
		}
		endpoints = filtered
	}

	queries := []query{
		{Name: "count", Expr: "count(api_requests_total)", Instant: true},
		{Name: "one-series", Expr: `api_requests_total{pod="pod-10002"}`, Instant: true},
		{Name: "one-series-range", Expr: `api_requests_total{pod="pod-10002"}`, Instant: false},
		{Name: "sum-rate", Expr: "sum(rate(api_requests_total[5m]))", Instant: false},
		{Name: "by-service", Expr: "sum by (service) (rate(api_requests_total[5m]))", Instant: false},
	}

	transport := &http.Transport{
		MaxIdleConns:        32,
		MaxIdleConnsPerHost: 16,
		IdleConnTimeout:     90 * time.Second,
	}
	client := &http.Client{Timeout: *timeout, Transport: transport}

	ctx := context.Background()
	for _, ep := range endpoints {
		q := query{Name: "preflight", Expr: "vector(1)", Instant: true}
		if _, _, _, err := doQuery(ctx, client, ep.Base, q, *instantAt, *start, *end, *step); err != nil {
			fmt.Fprintf(os.Stderr, "preflight failed for %s (%s): %v\n", ep.Name, ep.Base, err)
			fmt.Fprintln(os.Stderr, "Start the stacks first, e.g. ./bench/up.sh all")
			os.Exit(1)
		}
	}

	fmt.Printf("%-18s %-20s %11s %11s %10s %7s %7s\n",
		"endpoint", "query", "p50(ms)", "p95(ms)", "bytes", "series", "points")
	fmt.Println("--------------------------------------------------------------------------------")

	var results []measurement
	for _, ep := range endpoints {
		for _, q := range queries {
			for i := 0; i < *warmup; i++ {
				if _, _, _, err := doQuery(ctx, client, ep.Base, q, *instantAt, *start, *end, *step); err != nil {
					fmt.Fprintf(os.Stderr, "warmup failed for %s/%s: %v\n", ep.Name, q.Name, err)
					os.Exit(1)
				}
			}

			durations := make([]time.Duration, 0, *runs)
			var lastBytes int64
			var lastSeries, lastPoints int

			for i := 0; i < *runs; i++ {
				d, n, ar, err := doQuery(ctx, client, ep.Base, q, *instantAt, *start, *end, *step)
				if err != nil {
					fmt.Fprintf(os.Stderr, "query failed for %s/%s: %v\n", ep.Name, q.Name, err)
					os.Exit(1)
				}
				durations = append(durations, d)
				lastBytes = n
				lastSeries, lastPoints = summarize(ar)
			}

			sort.Slice(durations, func(i, j int) bool { return durations[i] < durations[j] })
			p50 := percentile(durations, 0.50)
			p95 := percentile(durations, 0.95)

			m := measurement{
				Endpoint: ep.Name,
				Query:    q.Name,
				P50MS:    float64(p50.Microseconds()) / 1000,
				P95MS:    float64(p95.Microseconds()) / 1000,
				MinMS:    float64(durations[0].Microseconds()) / 1000,
				MaxMS:    float64(durations[len(durations)-1].Microseconds()) / 1000,
				Bytes:    lastBytes,
				Series:   lastSeries,
				Points:   lastPoints,
				Runs:     *runs,
			}
			results = append(results, m)

			fmt.Printf("%-18s %-20s %11.2f %11.2f %10d %7d %7d\n",
				m.Endpoint, m.Query, m.P50MS, m.P95MS, m.Bytes, m.Series, m.Points)
		}
	}

	if *jsonOutput != "" {
		if dir := filepath.Dir(*jsonOutput); dir != "." {
			if err := os.MkdirAll(dir, 0o755); err != nil {
				fmt.Fprintf(os.Stderr, "unable to create %s: %v\n", dir, err)
				os.Exit(1)
			}
		}
		data, err := json.Marshal(results, jsontext.WithIndent("  "))
		if err != nil {
			fmt.Fprintf(os.Stderr, "unable to marshal results: %v\n", err)
			os.Exit(1)
		}
		if err := os.WriteFile(*jsonOutput, append(data, '\n'), 0o644); err != nil {
			fmt.Fprintf(os.Stderr, "unable to write %s: %v\n", *jsonOutput, err)
			os.Exit(1)
		}
		fmt.Printf("\nJSON results written to %s\n", *jsonOutput)
	}
}

func doQuery(
	ctx context.Context,
	client *http.Client,
	base string,
	q query,
	instantAt, start, end int64,
	step int,
) (time.Duration, int64, apiResponse, error) {
	vals := url.Values{}
	vals.Set("query", q.Expr)

	path := "/api/v1/query_range"
	if q.Instant {
		path = "/api/v1/query"
		vals.Set("time", strconv.FormatInt(instantAt, 10))
	} else {
		vals.Set("start", strconv.FormatInt(start, 10))
		vals.Set("end", strconv.FormatInt(end, 10))
		vals.Set("step", strconv.Itoa(step))
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+path+"?"+vals.Encode(), nil)
	if err != nil {
		return 0, 0, apiResponse{}, err
	}

	t0 := time.Now()
	resp, err := client.Do(req)
	if err != nil {
		return 0, 0, apiResponse{}, err
	}
	defer resp.Body.Close()

	body, readErr := io.ReadAll(resp.Body)
	elapsed := time.Since(t0)
	if readErr != nil {
		return elapsed, int64(len(body)), apiResponse{}, readErr
	}

	var ar apiResponse
	if err := json.Unmarshal(body, &ar); err != nil {
		return elapsed, int64(len(body)), ar, fmt.Errorf("decode response: %w", err)
	}
	if resp.StatusCode != http.StatusOK {
		return elapsed, int64(len(body)), ar, fmt.Errorf("HTTP %d: %s", resp.StatusCode, ar.Error)
	}
	if ar.Status != "success" {
		return elapsed, int64(len(body)), ar, fmt.Errorf("status=%q error=%q", ar.Status, ar.Error)
	}
	return elapsed, int64(len(body)), ar, nil
}

func summarize(ar apiResponse) (series, points int) {
	series = len(ar.Data.Result)
	for _, r := range ar.Data.Result {
		switch {
		case len(r.Values) > 0:
			points += len(r.Values)
		case len(r.Value) > 0:
			points++
		}
	}
	return series, points
}

func percentile(sorted []time.Duration, p float64) time.Duration {
	if len(sorted) == 0 {
		return 0
	}
	idx := int(math.Ceil(p*float64(len(sorted)))) - 1
	if idx < 0 {
		idx = 0
	}
	if idx >= len(sorted) {
		idx = len(sorted) - 1
	}
	return sorted[idx]
}
