package main

import (
	"flag"
	"fmt"
	"os"
)

func main() {
	fs := flag.NewFlagSet("tracegen", flag.ContinueOnError)
	presetName := fs.String("preset", "full", "preset: full|smoke|mech90")
	seed := fs.Uint64("seed", 20261209, "deterministic seed")
	out := fs.String("out", ".", "output directory")
	if err := fs.Parse(os.Args[1:]); err != nil {
		os.Exit(2)
	}
	if _, ok := presets[*presetName]; !ok {
		fmt.Fprintf(os.Stderr, "unknown preset %q (want full|smoke|mech90)\n", *presetName)
		os.Exit(2)
	}
	if err := generate(*seed, *presetName, *out); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
