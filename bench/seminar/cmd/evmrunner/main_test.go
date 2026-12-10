package main

import (
	"strings"
	"testing"
)

func baseArgs() []string {
	return []string{
		"--rpc", "http://127.0.0.1:9650/ext/bc/C/rpc",
		"--chain-id", "31337",
		"--registry", "0x2222222222222222222222222222222222222222",
		"--wms", "0x1111111111111111111111111111111111111111",
		"--owner-seed", "20261209",
		"--out-dir", "/tmp/evmrunner-out",
		"--skip-bootstrap",
	}
}

func TestParseOptionsValid(t *testing.T) {
	opts, cfg, err := parseOptions(baseArgs())
	if err != nil {
		t.Fatal(err)
	}
	if !opts.ownerSeedSet || opts.ownerSeed != 20261209 {
		t.Fatalf("owner seed not parsed: %+v", opts)
	}
	if !cfg.SkipBootstrap || cfg.GasPolicy != "auto" {
		t.Fatalf("unexpected cfg %+v", cfg)
	}
}

func TestParseOptionsRetryNonceWarmupOptIn(t *testing.T) {
	_, cfg, err := parseOptions(baseArgs())
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RetryNonceTooDistantWarmup {
		t.Fatal("warmup retry must default off (explicit opt-in only)")
	}
	_, cfg, err = parseOptions(append(baseArgs(), "--retry-nonce-too-distant-warmup"))
	if err != nil {
		t.Fatal(err)
	}
	if !cfg.RetryNonceTooDistantWarmup {
		t.Fatal("--retry-nonce-too-distant-warmup must set the warmup opt-in")
	}
}

func TestParseOptionsMutuallyExclusive(t *testing.T) {
	args := append(baseArgs(), "--bootstrap-and-probe")
	_, _, err := parseOptions(args)
	if err == nil || !strings.Contains(err.Error(), "mutually exclusive") {
		t.Fatalf("want mutually exclusive error, got %v", err)
	}
}

func TestParseOptionsRequiresOwnerSeed(t *testing.T) {
	var args []string
	for i, a := range baseArgs() {
		if a == "--owner-seed" {
			continue
		}
		if i > 0 && baseArgs()[i-1] == "--owner-seed" {
			continue
		}
		args = append(args, a)
	}
	_, _, err := parseOptions(args)
	if err == nil || !strings.Contains(err.Error(), "owner-seed") {
		t.Fatalf("want owner-seed required error, got %v", err)
	}
}
