package main

import (
	"flag"
	"fmt"
	"os"

	"bench/seminar/v2report"
)

type options struct {
	v1Results    string
	v1ArchiveDir string
	v2Dir        string
	outDir       string
	verifyRepro  bool
}

func parseOptions(args []string) (options, error) {
	var opts options
	fs := flag.NewFlagSet("v2report", flag.ContinueOnError)
	fs.StringVar(&opts.v1Results, "v1-results", "", "v1 results directory (read-only, required)")
	fs.StringVar(&opts.v1ArchiveDir, "v1-archive-dir", "", "optional verified v1 raw-events archive root")
	fs.StringVar(&opts.v2Dir, "v2-dir", "", "v2 results directory with run-plan.json etc. (required)")
	fs.StringVar(&opts.outDir, "out-dir", "", "output directory (default: --v2-dir; must not overlap --v1-results)")
	fs.BoolVar(&opts.verifyRepro, "verify-reproducible", false, "regenerate into a temp dir and byte-compare with published files in --v2-dir")
	if err := fs.Parse(args); err != nil {
		return opts, err
	}
	if opts.v1Results == "" {
		return opts, fmt.Errorf("--v1-results is required")
	}
	if opts.v2Dir == "" {
		return opts, fmt.Errorf("--v2-dir is required")
	}
	return opts, nil
}

func run(args []string) int {
	opts, err := parseOptions(args)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if err := v2report.Run(v2report.Options{
		V1ResultsDir:       opts.v1Results,
		V1ArchiveDir:       opts.v1ArchiveDir,
		V2Dir:              opts.v2Dir,
		OutDir:             opts.outDir,
		VerifyReproducible: opts.verifyRepro,
	}); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return 0
}

func main() {
	os.Exit(run(os.Args[1:]))
}
