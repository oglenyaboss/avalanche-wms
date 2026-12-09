package main

import (
	"strings"
	"testing"
)

func TestParseOptionsValid(t *testing.T) {
	opts, repOpts, err := parseOptions([]string{
		"--trace", "trace.jsonl",
		"--raw", "raw-events.jsonl",
		"--manifest", "manifest.json",
		"--metrics", "node-metrics.csv",
		"--fault", "fault.json",
		"--expected-fault-offset-sec", "60",
		"--expected-fault-duration-sec", "60",
		"--out", "run-summary.json",
	})
	if err != nil {
		t.Fatal(err)
	}
	if opts.out != "run-summary.json" || repOpts.ExpectedFaultOffsetSec != 60 || repOpts.ExpectedFaultDurationSec != 60 {
		t.Fatalf("unexpected opts %+v %+v", opts, repOpts)
	}
}

func TestParseOptionsRequiresOut(t *testing.T) {
	_, _, err := parseOptions([]string{"--trace", "t", "--raw", "r", "--manifest", "m"})
	if err == nil || !strings.Contains(err.Error(), "--out") {
		t.Fatalf("want --out required, got %v", err)
	}
}
