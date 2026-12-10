package main

import (
	"context"
	"flag"
	"fmt"
	"math/big"
	"os"
	"time"

	ethcommon "github.com/ethereum/go-ethereum/common"

	"bench/seminar/common"
	"bench/seminar/evmrunner"
)

type options struct {
	rpc               string
	chainID           int64
	registry          string
	wms               string
	ownerSeed         uint64
	ownerSeedSet      bool
	gasPolicy         string
	traceDir          string
	outDir            string
	submitTimeout     time.Duration
	drainTimeout      time.Duration
	durationMs        int64
	bootstrapAndProbe bool
	skipBootstrap     bool
	retryNonceWarmup  bool
}

func parseOptions(args []string) (options, evmrunner.Config, error) {
	var opts options
	fs := flag.NewFlagSet("evmrunner", flag.ContinueOnError)
	fs.StringVar(&opts.rpc, "rpc", "", "JSON-RPC endpoint")
	fs.Int64Var(&opts.chainID, "chain-id", 0, "expected chain id, checked against eth_chainId")
	fs.StringVar(&opts.registry, "registry", "", "ConsortiumRegistry address")
	fs.StringVar(&opts.wms, "wms", "", "SignedMappingWMS address")
	fs.Uint64Var(&opts.ownerSeed, "owner-seed", 0, "seed deriving the in-memory owner secp256k1 key")
	fs.StringVar(&opts.gasPolicy, "gas-policy", evmrunner.GasPolicyAuto, "gas-policy: auto|zero")
	fs.StringVar(&opts.traceDir, "trace-dir", ".", "directory with bootstrap.json, probes.json, warmup.jsonl, trace.jsonl")
	fs.StringVar(&opts.outDir, "out-dir", "", "output directory for trace-start.json, raw-events.jsonl, probe-result.json")
	fs.DurationVar(&opts.submitTimeout, "submit-timeout", evmrunner.DefaultSubmitTimeout, "per-submission RPC timeout")
	fs.DurationVar(&opts.drainTimeout, "drain-timeout", evmrunner.DefaultDrainTimeout, "receipt drain timeout")
	fs.Int64Var(&opts.durationMs, "duration-ms", 0, "timed window duration in ms (0 = infer from trace offsets)")
	fs.BoolVar(&opts.bootstrapAndProbe, "bootstrap-and-probe", false, "register org, register 5 keys, verify getKey, run probes")
	fs.BoolVar(&opts.skipBootstrap, "skip-bootstrap", false, "verify operator keys, run warmup then timed trace")
	fs.BoolVar(&opts.retryNonceWarmup, "retry-nonce-too-distant-warmup", false, "warmup only: resend identical signed tx after exact Besu nonce-distance rejection within the submit budget")
	if err := fs.Parse(args); err != nil {
		return opts, evmrunner.Config{}, err
	}
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "owner-seed" {
			opts.ownerSeedSet = true
		}
	})
	if opts.rpc == "" {
		return opts, evmrunner.Config{}, fmt.Errorf("--rpc is required")
	}
	if opts.chainID <= 0 {
		return opts, evmrunner.Config{}, fmt.Errorf("--chain-id is required and must be positive")
	}
	if opts.registry == "" {
		return opts, evmrunner.Config{}, fmt.Errorf("--registry is required")
	}
	if opts.wms == "" {
		return opts, evmrunner.Config{}, fmt.Errorf("--wms is required")
	}
	if !opts.ownerSeedSet {
		return opts, evmrunner.Config{}, fmt.Errorf("--owner-seed is required")
	}
	if opts.outDir == "" {
		return opts, evmrunner.Config{}, fmt.Errorf("--out-dir is required")
	}
	if opts.bootstrapAndProbe && opts.skipBootstrap {
		return opts, evmrunner.Config{}, fmt.Errorf("--bootstrap-and-probe and --skip-bootstrap are mutually exclusive")
	}
	cfg := evmrunner.Config{
		ChainID:           big.NewInt(opts.chainID),
		GasPolicy:         opts.gasPolicy,
		TraceDir:          opts.traceDir,
		OutDir:            opts.outDir,
		SubmitTimeout:     opts.submitTimeout,
		DrainTimeout:      opts.drainTimeout,
		DurationMs:        opts.durationMs,
		BootstrapAndProbe: opts.bootstrapAndProbe,
		SkipBootstrap:     opts.skipBootstrap,
		// Explicit opt-in (Besu warmup); never inferred from gas policy,
		// chain id or labels. Only the warmup send path honors it.
		RetryNonceTooDistantWarmup: opts.retryNonceWarmup,
	}
	return opts, cfg, nil
}

func main() {
	opts, cfg, err := parseOptions(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	cfg.Registry = ethcommon.HexToAddress(opts.registry)
	cfg.WMS = ethcommon.HexToAddress(opts.wms)
	cfg.OwnerKey = common.DeployerKey(opts.ownerSeed)
	backend := evmrunner.NewHTTPBackend(opts.rpc)
	if err := evmrunner.Run(context.Background(), cfg, backend); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
