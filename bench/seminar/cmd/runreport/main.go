package main

import (
	"flag"
	"fmt"
	"os"

	"bench/seminar/report"
)

type options struct {
	trace            string
	raw              string
	manifest         string
	metrics          string
	fault            string
	expectedOffset   float64
	expectedDuration float64
	drainCutoffSec   float64
	durationMs       int64
	out              string
	faultOut         string
}

func parseOptions(args []string) (options, report.Options, error) {
	var opts options
	fs := flag.NewFlagSet("runreport", flag.ContinueOnError)
	fs.StringVar(&opts.trace, "trace", "", "trace.jsonl")
	fs.StringVar(&opts.raw, "raw", "", "raw-events.jsonl")
	fs.StringVar(&opts.manifest, "manifest", "", "manifest.json")
	fs.StringVar(&opts.metrics, "metrics", "", "node-metrics.csv")
	fs.StringVar(&opts.fault, "fault", "", "fault record JSON (optional)")
	fs.Float64Var(&opts.expectedOffset, "expected-fault-offset-sec", 0, "expected kill1/kill2 offset from trace start in seconds")
	fs.Float64Var(&opts.expectedDuration, "expected-fault-duration-sec", 0, "expected kill1/kill2 duration in seconds")
	fs.Float64Var(&opts.drainCutoffSec, "drain-cutoff-sec", 0, "drain cutoff in seconds (0 = preset default)")
	fs.Int64Var(&opts.durationMs, "duration-ms", 0, "timed window duration in ms (0 = preset default)")
	fs.StringVar(&opts.out, "out", "", "output run-summary.json")
	fs.StringVar(&opts.faultOut, "fault-out", "", "output fault record JSON with recomputed overlap_tx_count (optional)")
	if err := fs.Parse(args); err != nil {
		return opts, report.Options{}, err
	}
	if opts.trace == "" {
		return opts, report.Options{}, fmt.Errorf("--trace is required")
	}
	if opts.raw == "" {
		return opts, report.Options{}, fmt.Errorf("--raw is required")
	}
	if opts.manifest == "" {
		return opts, report.Options{}, fmt.Errorf("--manifest is required")
	}
	if opts.out == "" {
		return opts, report.Options{}, fmt.Errorf("--out is required")
	}
	repOpts := report.Options{
		TracePath:                opts.trace,
		RawPath:                  opts.raw,
		ManifestPath:             opts.manifest,
		MetricsPath:              opts.metrics,
		FaultPath:                opts.fault,
		ExpectedFaultOffsetSec:   opts.expectedOffset,
		ExpectedFaultDurationSec: opts.expectedDuration,
		DrainCutoffSec:           opts.drainCutoffSec,
		DurationMs:               opts.durationMs,
		FaultOutPath:             opts.faultOut,
	}
	return opts, repOpts, nil
}

func main() {
	opts, repOpts, err := parseOptions(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	summary, err := report.Write(repOpts, opts.out)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	_ = summary
}
