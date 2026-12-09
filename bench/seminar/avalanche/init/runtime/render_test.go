package runtime

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func readJSONMap(t *testing.T, path string) map[string]any {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(data, &m); err != nil {
		t.Fatal(err)
	}
	return m
}

func TestRenderSnow43Config(t *testing.T) {
	traceDir := t.TempDir()
	writeBootstrap(t, traceDir, "0x8db97C7cEcE249c2b98bDC0226Cc4C2A57BF52FC")
	runtimeDir := t.TempDir()
	if _, err := Generate(runtimeDir, traceDir, 1780000000); err != nil {
		t.Fatal(err)
	}
	templateDir := filepath.Join("..", "..")
	const subnetID = "2W9boARgCWL25z6pMFNtkCfNA5v28VGg9PmBgUJfuKndEdhrvw"
	const chainID = "abc123chain"
	if err := RenderConfigs(runtimeDir, "snow43", templateDir, subnetID, chainID); err != nil {
		t.Fatal(err)
	}
	cfg := readJSONMap(t, filepath.Join(runtimeDir, "val1", "node-config.json"))
	if cfg["sybil-protection-enabled"] != true {
		t.Fatalf("sybil=%v want true", cfg["sybil-protection-enabled"])
	}
	if cfg["network-id"] != float64(1337) {
		t.Fatalf("network-id=%v", cfg["network-id"])
	}
	if cfg["snow-sample-size"] != float64(4) || cfg["snow-quorum-size"] != float64(3) || cfg["snow-commit-threshold"] != float64(20) {
		t.Fatalf("snow params k=%v alpha=%v beta=%v want 4/3/20", cfg["snow-sample-size"], cfg["snow-quorum-size"], cfg["snow-commit-threshold"])
	}
	if cfg["health-check-frequency"] != "1s" {
		t.Fatalf("health-check-frequency=%v", cfg["health-check-frequency"])
	}
	if cfg["track-subnets"] != subnetID {
		t.Fatalf("track-subnets=%v", cfg["track-subnets"])
	}
	if cfg["bootstrap-ips"] != "" {
		t.Fatalf("val1 bootstrap-ips=%v want empty", cfg["bootstrap-ips"])
	}
	obs := readJSONMap(t, filepath.Join(runtimeDir, "obs1", "node-config.json"))
	if obs["bootstrap-ips"] != "172.28.119.11:9651" {
		t.Fatalf("obs bootstrap-ips=%v", obs["bootstrap-ips"])
	}
	chainCfg := readJSONMap(t, filepath.Join(runtimeDir, "chains", chainID, "config.json"))
	if chainCfg["trie-clean-cache"] != float64(64) || chainCfg["trie-dirty-cache"] != float64(64) || chainCfg["snapshot-cache"] != float64(32) {
		t.Fatalf("chain caches=%v", chainCfg)
	}
	if got := SnowProfiles["snow43"].MinPercentConnected(); got != 0.8 {
		t.Fatalf("snow43 minPercentConnected=%v want 0.8", got)
	}
	if got := SnowProfiles["snow32"].MinPercentConnected(); got < 0.7333 || got > 0.7334 {
		t.Fatalf("snow32 minPercentConnected=%v want ~0.73333", got)
	}
}
