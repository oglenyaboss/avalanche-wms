package main

import (
	"flag"
	"fmt"
	"os"

	"bench/seminar/report"
)

type options struct {
	plan         string
	runsDir      string
	outDir       string
	archiveDir   string
	maxTrackedKB int
}

func parseOptions(args []string) (options, error) {
	var opts options
	fs := flag.NewFlagSet("aggregate", flag.ContinueOnError)
	fs.StringVar(&opts.plan, "plan", "", "immutable run-plan.json (required)")
	fs.StringVar(&opts.runsDir, "runs-dir", ".", "directory with per-cell run artifacts")
	fs.StringVar(&opts.outDir, "out-dir", ".", "output directory for summary.json/summary.md/charts/raw-digests.json")
	fs.StringVar(&opts.archiveDir, "archive-dir", "", "optional raw-events archive root (.archive/<run-id>/...)")
	fs.IntVar(&opts.maxTrackedKB, "max-tracked-kb", 450, "max size in KiB for each generated file")
	if err := fs.Parse(args); err != nil {
		return opts, err
	}
	if opts.plan == "" {
		return opts, fmt.Errorf("--plan is required")
	}
	if opts.maxTrackedKB <= 0 {
		return opts, fmt.Errorf("--max-tracked-kb must be positive")
	}
	return opts, nil
}

func run(args []string) int {
	opts, err := parseOptions(args)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	summary, err := report.Aggregate(report.AggregateOptions{
		PlanPath:     opts.plan,
		RunsDir:      opts.runsDir,
		OutDir:       opts.outDir,
		ArchiveDir:   opts.archiveDir,
		MaxTrackedKB: opts.maxTrackedKB,
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	_ = summary
	return 0
}

func main() {
	os.Exit(run(os.Args[1:]))
}
