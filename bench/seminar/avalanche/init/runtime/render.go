package runtime

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
)

type SnowProfile struct {
	Name  string
	K     int
	Alpha int
	Beta  int
}

var SnowProfiles = map[string]SnowProfile{
	"snow32": {Name: "snow32", K: 3, Alpha: 2, Beta: 20},
	"snow43": {Name: "snow43", K: 4, Alpha: 3, Beta: 20},
}

// MinPercentConnected is alphaRatio*(1-0.2)+0.2 (avalanchego health handler).
func (p SnowProfile) MinPercentConnected() float64 {
	return float64(p.Alpha)/float64(p.K)*(1-0.2) + 0.2
}

// NodeIPs are the fixed bench-network addresses assigned in compose.yaml
// for the allocated prefix (see BenchPrefix/NodeIPsForPrefix).
var NodeIPs = NodeIPsForPrefix(DefaultBenchPrefix)

// RenderConfigs writes per-node avalanchego node-config.json files from the
// profile template plus runtime fields, and (when chainID is known) the
// per-chain Subnet-EVM config with cache sizes.
func RenderConfigs(runtimeDir, profile, templateDir, subnetID, chainID string) error {
	prof, ok := SnowProfiles[profile]
	if !ok {
		return fmt.Errorf("unknown profile %q (want snow32|snow43)", profile)
	}
	if templateDir == "" {
		return fmt.Errorf("--template-dir is required")
	}
	meta, err := LoadNodes(runtimeDir)
	if err != nil {
		return err
	}
	templatePath := filepath.Join(templateDir, "node-config."+prof.Name+".json")
	tmplData, err := os.ReadFile(templatePath)
	if err != nil {
		return fmt.Errorf("read template: %w", err)
	}
	var tmpl map[string]any
	if err := json.Unmarshal(tmplData, &tmpl); err != nil {
		return fmt.Errorf("parse template: %w", err)
	}

	valCount := meta.ValidatorCount()
	if err := ValidateNodeCount(valCount); err != nil {
		return err
	}
	val1, found := meta.NodeByName("val1")
	if !found {
		return fmt.Errorf("val1 missing from nodes.json")
	}
	nodeIPs := NodeIPsForPrefixN(BenchPrefix(runtimeDir), valCount)

	for _, node := range meta.Nodes {
		cfg := cloneMap(tmpl)
		cfg["network-id"] = NetworkID
		cfg["genesis-file"] = "/genesis/network-genesis.json"
		cfg["sybil-protection-enabled"] = true
		cfg["staking-tls-cert-file"] = "/node-runtime/staker.crt"
		cfg["staking-tls-key-file"] = "/node-runtime/staker.key"
		cfg["staking-signer-key-file"] = "/node-runtime/signer.key"
		cfg["plugin-dir"] = "/plugins"
		cfg["data-dir"] = "/data"
		cfg["chain-config-dir"] = "/etc/avalanchego/chains"
		cfg["snow-sample-size"] = prof.K
		cfg["snow-quorum-size"] = prof.Alpha
		cfg["snow-commit-threshold"] = prof.Beta
		cfg["health-check-frequency"] = "1s"
		cfg["track-subnets"] = subnetID
		cfg["public-ip"] = nodeIPs[node.Name]
		if node.Name == "val1" {
			cfg["bootstrap-ips"] = ""
			cfg["bootstrap-ids"] = ""
		} else {
			cfg["bootstrap-ips"] = nodeIPs["val1"] + ":9651"
			cfg["bootstrap-ids"] = val1.NodeID
		}
		if err := writeJSON(filepath.Join(runtimeDir, node.Name, "node-config.json"), cfg); err != nil {
			return err
		}
	}

	if chainID != "" {
		chainTmpl, err := os.ReadFile(filepath.Join(templateDir, "chain-config.json"))
		if err != nil {
			return fmt.Errorf("read chain-config template: %w", err)
		}
		var chainCfg map[string]any
		if err := json.Unmarshal(chainTmpl, &chainCfg); err != nil {
			return fmt.Errorf("parse chain-config template: %w", err)
		}
		if err := writeJSON(filepath.Join(runtimeDir, "chains", chainID, "config.json"), chainCfg); err != nil {
			return err
		}
	}
	return nil
}

func cloneMap(m map[string]any) map[string]any {
	out := make(map[string]any, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}
