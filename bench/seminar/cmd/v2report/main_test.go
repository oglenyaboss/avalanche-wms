package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestCLIRejectsOutDirInsideV1(t *testing.T) {
	root := t.TempDir()
	v1 := filepath.Join(root, "v1")
	v2 := filepath.Join(root, "v2")
	for _, d := range []string{v1, v2} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	code := run([]string{"--v1-results", v1, "--v2-dir", v2, "--out-dir", filepath.Join(v1, "charts")})
	if code == 0 {
		t.Fatal("expected non-zero exit for --out-dir inside --v1-results")
	}
	if _, err := os.Stat(filepath.Join(v1, "charts")); err == nil {
		t.Fatal("CLI wrote into v1 tree")
	}
}

func TestCLIMissingRequiredFlags(t *testing.T) {
	if code := run([]string{}); code == 0 {
		t.Fatal("expected non-zero exit without required flags")
	}
}
