package runtime

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"math/big"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// BenchSubnetPrefixEnv optionally pins the bench /24 prefix (e.g. "172.28.119"
// for 172.28.119.0/24). Unset: a free prefix is chosen under the docker lease.
const BenchSubnetPrefixEnv = "SEMINAR_BENCH_IP_PREFIX"

// DefaultBenchPrefix is only a compose fallback; allocation normally picks a
// verified-free prefix per run (F17).
const DefaultBenchPrefix = "172.28.119"

// ExistingNetwork describes one docker network's IPAM for overlap checks.
type ExistingNetwork struct {
	Name    string
	Project string // seminar.project label, "" when absent
	Subnets []string
}

// parsePrefix validates "a.b.c" and returns its /24 network.
func parsePrefix(prefix string) (*net.IPNet, error) {
	prefix = strings.TrimSpace(prefix)
	ip := net.ParseIP(prefix + ".0")
	if ip == nil {
		return nil, fmt.Errorf("malformed IP prefix %q", prefix)
	}
	_, n, err := net.ParseCIDR(prefix + ".0/24")
	if err != nil {
		return nil, fmt.Errorf("malformed IP prefix %q: %w", prefix, err)
	}
	if !n.IP.Equal(ip.Mask(n.Mask)) {
		return nil, fmt.Errorf("prefix %q is not a /24 network base", prefix)
	}
	return n, nil
}

func prefixOfSubnet(cidr string) (string, bool) {
	_, n, err := net.ParseCIDR(cidr)
	if err != nil {
		return "", false
	}
	ip4 := n.IP.To4()
	if ip4 == nil {
		return "", false
	}
	return fmt.Sprintf("%d.%d.%d", ip4[0], ip4[1], ip4[2]), true
}

func networksOverlap(a, b *net.IPNet) bool {
	return a.Contains(b.IP) || b.Contains(a.IP)
}

// ChooseBenchPrefix picks a free /24 prefix "a.b.c" given existing networks.
// Rules: an explicit override must be free; our own labelled network's subnet
// is reused; otherwise random 172.16-31.x candidates are tried against all
// existing subnets (foreign networks are never touched).
func ChooseBenchPrefix(existing []ExistingNetwork, ownName, project, override string, randIntn func(int) int) (string, error) {
	isFree := func(cand *net.IPNet) bool {
		for _, e := range existing {
			for _, sub := range e.Subnets {
				_, en, err := net.ParseCIDR(sub)
				if err != nil {
					continue
				}
				if networksOverlap(cand, en) {
					if e.Name == ownName && project != "" && e.Project == project {
						continue
					}
					return false
				}
			}
		}
		return true
	}

	if override != "" {
		cand, err := parsePrefix(override)
		if err != nil {
			return "", err
		}
		if !isFree(cand) {
			return "", fmt.Errorf("prefix override %s overlaps an existing network", override)
		}
		return override, nil
	}

	for _, e := range existing {
		if e.Name == ownName && project != "" && e.Project == project {
			for _, sub := range e.Subnets {
				if p, ok := prefixOfSubnet(sub); ok {
					return p, nil
				}
			}
		}
	}

	for try := 0; try < 128; try++ {
		cand := fmt.Sprintf("172.%d.%d", 16+randIntn(16), randIntn(256))
		n, err := parsePrefix(cand)
		if err != nil {
			continue
		}
		if isFree(n) {
			return cand, nil
		}
	}
	return "", fmt.Errorf("no free /24 subnet found")
}

type dockerNetworkInspect struct {
	Name   string            `json:"Name"`
	Labels map[string]string `json:"Labels"`
	IPAM   struct {
		Config []struct {
			Subnet string `json:"Subnet"`
		} `json:"Config"`
	} `json:"IPAM"`
}

// ListExistingNetworks returns all docker networks with their IPAM subnets.
// Caller must hold the docker lease (allocation is serialized there).
func ListExistingNetworks(ctx context.Context) ([]ExistingNetwork, error) {
	out, err := exec.CommandContext(ctx, "docker", "network", "ls", "-q").Output()
	if err != nil {
		return nil, fmt.Errorf("docker network ls: %w", err)
	}
	var result []ExistingNetwork
	for _, id := range strings.Fields(string(out)) {
		ictx, cancel := context.WithTimeout(ctx, 15*time.Second)
		data, err := exec.CommandContext(ictx, "docker", "network", "inspect", id).Output()
		cancel()
		if err != nil {
			continue
		}
		var nets []dockerNetworkInspect
		if err := json.Unmarshal(data, &nets); err != nil || len(nets) == 0 {
			continue
		}
		n := nets[0]
		en := ExistingNetwork{Name: n.Name, Project: n.Labels["seminar.project"]}
		for _, c := range n.IPAM.Config {
			if c.Subnet != "" {
				en.Subnets = append(en.Subnets, c.Subnet)
			}
		}
		result = append(result, en)
	}
	return result, nil
}

func cryptoRandIntn(n int) int {
	v, err := rand.Int(rand.Reader, big.NewInt(int64(n)))
	if err != nil {
		return 0
	}
	return int(v.Int64())
}

// PickBenchSubnet chooses a free bench prefix, writes <runtimeDir>/subnet.txt
// and returns the prefix ("a.b.c" for a.b.c.0/24).
func PickBenchSubnet(runtimeDir, project string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
	defer cancel()
	existing, err := ListExistingNetworks(ctx)
	if err != nil {
		return "", err
	}
	prefix, err := ChooseBenchPrefix(existing, project+"_bench", project,
		strings.TrimSpace(os.Getenv(BenchSubnetPrefixEnv)), cryptoRandIntn)
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(runtimeDir, 0o755); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(runtimeDir, "subnet.txt"), []byte(prefix+"\n"), 0o644); err != nil {
		return "", err
	}
	return prefix, nil
}

// BenchPrefix returns the allocated prefix from subnet.txt, falling back to
// the environment override, then the compose default.
func BenchPrefix(runtimeDir string) string {
	if data, err := os.ReadFile(filepath.Join(runtimeDir, "subnet.txt")); err == nil {
		if p := strings.TrimSpace(string(data)); p != "" {
			return p
		}
	}
	if p := strings.TrimSpace(os.Getenv(BenchSubnetPrefixEnv)); p != "" {
		return p
	}
	return DefaultBenchPrefix
}

// NodeIPsForPrefix maps node names to fixed bench IPs under a prefix
// (avalanchego bootstrap-ips/public-ip require IP literals, not hostnames).
// Default 4-validator layout: val1..val4=.11..14, obs1=.15.
func NodeIPsForPrefix(prefix string) map[string]string {
	return NodeIPsForPrefixN(prefix, len(ValidatorNames))
}

// NodeIPsForPrefixN maps val1..valN to .11..(.10+N) and obs1 to .15 for
// N=4 or .30 for N>4 (avoiding collision with val5 at .15).
func NodeIPsForPrefixN(prefix string, n int) map[string]string {
	out := map[string]string{}
	for i := 1; i <= n; i++ {
		out[fmt.Sprintf("val%d", i)] = fmt.Sprintf("%s.%d", prefix, 10+i)
	}
	obs := ".30"
	if n == 4 {
		obs = ".15"
	}
	out[ObserverName] = prefix + obs
	return out
}
