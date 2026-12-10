package main

import (
	"flag"
	"fmt"
	"os"

	semruntime "bench/seminar/avalanche/init/runtime"
)

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "generate":
		err = cmdGenerate(os.Args[2:])
	case "render-configs":
		err = cmdRender(os.Args[2:])
	case "render-compose":
		err = cmdRenderCompose(os.Args[2:])
	case "create-subnet":
		err = cmdCreateSubnet(os.Args[2:])
	case "owner-key":
		err = cmdOwnerKey(os.Args[2:])
	case "owner-address":
		err = cmdOwnerAddress(os.Args[2:])
	case "pick-subnet":
		err = cmdPickSubnet(os.Args[2:])
	default:
		usage()
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "FATAL:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: seminar-init <generate|render-configs|create-subnet|owner-key|owner-address> [flags]")
}

func cmdGenerate(args []string) error {
	fs := flag.NewFlagSet("generate", flag.ContinueOnError)
	runtimeDir := fs.String("runtime-dir", "", "runtime directory for generated keys/genesis (required)")
	traceDir := fs.String("trace-dir", "", "trace directory containing bootstrap.json (required)")
	nodes := fs.Int("nodes", 4, "validator count: 4|7|10")
	now := fs.Int64("now", 0, "override startTime base (unix seconds); 0 = time.Now().Unix()")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *runtimeDir == "" || *traceDir == "" {
		return fmt.Errorf("--runtime-dir and --trace-dir are required")
	}
	_, err := semruntime.GenerateN(*runtimeDir, *traceDir, *now, *nodes)
	return err
}

func cmdRenderCompose(args []string) error {
	fs := flag.NewFlagSet("render-compose", flag.ContinueOnError)
	runtimeDir := fs.String("runtime-dir", "", "runtime directory (required)")
	nodes := fs.Int("nodes", 0, "validator count: 4|7|10 (0 = infer from nodes.json)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *runtimeDir == "" {
		return fmt.Errorf("--runtime-dir is required")
	}
	n := *nodes
	if n == 0 {
		meta, err := semruntime.LoadNodes(*runtimeDir)
		if err != nil {
			return err
		}
		n = meta.ValidatorCount()
	}
	path, err := semruntime.RenderCompose(*runtimeDir, n)
	if err != nil {
		return err
	}
	fmt.Println(path)
	return nil
}

func cmdRender(args []string) error {
	fs := flag.NewFlagSet("render-configs", flag.ContinueOnError)
	runtimeDir := fs.String("runtime-dir", "", "runtime directory (required)")
	profile := fs.String("profile", "", "snow32|snow43 (required)")
	templateDir := fs.String("template-dir", "", "directory with node-config.<profile>.json and chain-config.json")
	subnetID := fs.String("subnet-id", "", "track-subnets value; empty = phase 1 (no subnet yet)")
	chainID := fs.String("chain-id", "", "blockchainID for per-chain subnet-evm config; empty = phase 1")
	nodes := fs.Int("nodes", 0, "validator count: 4|7|10 (0 = infer from nodes.json)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *runtimeDir == "" || *profile == "" {
		return fmt.Errorf("--runtime-dir and --profile are required")
	}
	if *nodes != 0 {
		meta, err := semruntime.LoadNodes(*runtimeDir)
		if err != nil {
			return err
		}
		if meta.ValidatorCount() != *nodes {
			return fmt.Errorf("--nodes %d disagrees with nodes.json validator count %d", *nodes, meta.ValidatorCount())
		}
	}
	return semruntime.RenderConfigs(*runtimeDir, *profile, *templateDir, *subnetID, *chainID)
}

func cmdCreateSubnet(args []string) error {
	return fmt.Errorf("create-subnet runs as init/cmd/subnetcreate in Docker (golang:1.24); see compose service subnet-create")
}

func cmdPickSubnet(args []string) error {
	fs := flag.NewFlagSet("pick-subnet", flag.ContinueOnError)
	runtimeDir := fs.String("runtime-dir", "", "runtime directory (required)")
	project := fs.String("project", "", "docker project name (required)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *runtimeDir == "" || *project == "" {
		return fmt.Errorf("--runtime-dir and --project are required")
	}
	prefix, err := semruntime.PickBenchSubnet(*runtimeDir, *project)
	if err != nil {
		return err
	}
	fmt.Println(prefix)
	return nil
}

func cmdOwnerKey(args []string) error {
	fs := flag.NewFlagSet("owner-key", flag.ContinueOnError)
	seed := fs.Uint64("seed", 20261209, "trace seed")
	if err := fs.Parse(args); err != nil {
		return err
	}
	fmt.Printf("0x%x\n", semruntime.OwnerPrivateKey(*seed))
	return nil
}

func cmdOwnerAddress(args []string) error {
	fs := flag.NewFlagSet("owner-address", flag.ContinueOnError)
	seed := fs.Uint64("seed", 20261209, "trace seed")
	if err := fs.Parse(args); err != nil {
		return err
	}
	fmt.Println(semruntime.OwnerAddressHex(*seed))
	return nil
}
