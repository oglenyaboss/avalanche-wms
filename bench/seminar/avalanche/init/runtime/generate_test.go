package runtime

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ava-labs/avalanchego/utils/crypto/bls"
	platformsigner "github.com/ava-labs/avalanchego/vms/platformvm/signer"
)

func writeBootstrap(t *testing.T, dir, owner string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	data := []byte(`{"schema_version":"v1","owner_address":"` + owner + `"}`)
	if err := os.WriteFile(filepath.Join(dir, "bootstrap.json"), data, 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestGenerateRuntimeKeysAndGenesis(t *testing.T) {
	owner := OwnerAddressHex(42)
	traceDir := t.TempDir()
	writeBootstrap(t, traceDir, owner)
	runtimeDir := t.TempDir()
	const fixedNow = int64(1780000000)

	meta, err := Generate(runtimeDir, traceDir, fixedNow)
	if err != nil {
		t.Fatal(err)
	}
	if len(meta.Nodes) != 5 {
		t.Fatalf("nodes=%d want 5", len(meta.Nodes))
	}
	idsSeen := map[string]bool{}
	validators := 0
	for _, n := range meta.Nodes {
		if idsSeen[n.NodeID] {
			t.Fatalf("duplicate NodeID %s", n.NodeID)
		}
		idsSeen[n.NodeID] = true
		for _, f := range []string{"staker.crt", "staker.key", "signer.key"} {
			if _, err := os.Stat(filepath.Join(runtimeDir, n.Name, f)); err != nil {
				t.Fatalf("%s/%s: %v", n.Name, f, err)
			}
		}
		if n.Role == "validator" {
			validators++
			// PoP must verify against the BLS public key.
			var pop platformsigner.ProofOfPossession
			raw := []byte(`{"publicKey":"` + n.SignerPublicKey + `","proofOfPossession":"` + n.ProofOfPossession + `"}`)
			if err := json.Unmarshal(raw, &pop); err != nil {
				t.Fatal(err)
			}
			if err := pop.Verify(); err != nil {
				t.Fatalf("%s PoP verify: %v", n.Name, err)
			}
			pk, err := bls.PublicKeyFromCompressedBytes(pop.PublicKey[:])
			if err != nil {
				t.Fatal(err)
			}
			if pk == nil {
				t.Fatalf("%s nil BLS public key", n.Name)
			}
		}
	}
	if validators != 4 {
		t.Fatalf("validators=%d want 4", validators)
	}
	if got := ValidatorWeights(); len(got) != 4 || got[0] != 100 || got[1] != 100 || got[2] != 100 || got[3] != 100 {
		t.Fatalf("weights=%v want [100 100 100 100]", got)
	}

	wantStart := uint64(fixedNow - 3600)
	if meta.StartTime != wantStart {
		t.Fatalf("startTime=%d want %d", meta.StartTime, wantStart)
	}
	// Regression (F20): avalanchego genesis staggers primary validator ends
	// by InitialStakeDurationOffset per staker (i-th end = start+duration-
	// i*offset), so the earliest primary end belongs to the LAST staker.
	// Compute the expectation independently from the generated genesis file
	// fields -- never via ExpectedPrimaryEnd/SubnetValidatorEnd helpers.
	genRaw, err := os.ReadFile(filepath.Join(runtimeDir, "network-genesis.json"))
	if err != nil {
		t.Fatal(err)
	}
	var genFields struct {
		StartTime uint64 `json:"startTime"`
		Duration  uint64 `json:"initialStakeDuration"`
		Offset    uint64 `json:"initialStakeDurationOffset"`
		Stakers   []struct {
			NodeID string `json:"nodeID"`
		} `json:"initialStakers"`
	}
	if err := json.Unmarshal(genRaw, &genFields); err != nil {
		t.Fatal(err)
	}
	wantSubnetEnd := genFields.StartTime + genFields.Duration -
		uint64(len(genFields.Stakers)-1)*genFields.Offset - 3600
	if meta.SubnetValidatorEnd != wantSubnetEnd {
		t.Fatalf("subnet end=%d want %d (start %d + duration %d - %d*offset %d - 3600)",
			meta.SubnetValidatorEnd, wantSubnetEnd, genFields.StartTime, genFields.Duration,
			len(genFields.Stakers)-1, genFields.Offset)
	}
	if SubnetValidatorEnd(100000) != 100000-3600 {
		t.Fatalf("SubnetValidatorEnd arithmetic wrong")
	}

	// Network genesis: 4 initialStakers.
	genData, err := os.ReadFile(filepath.Join(runtimeDir, "network-genesis.json"))
	if err != nil {
		t.Fatal(err)
	}
	var genesis struct {
		NetworkID      int    `json:"networkID"`
		StartTime      uint64 `json:"startTime"`
		InitialStakers []struct {
			NodeID string `json:"nodeID"`
		} `json:"initialStakers"`
	}
	if err := json.Unmarshal(genData, &genesis); err != nil {
		t.Fatal(err)
	}
	if genesis.NetworkID != 1337 || len(genesis.InitialStakers) != 4 || genesis.StartTime != wantStart {
		t.Fatalf("genesis=%+v", genesis)
	}

	// Chain genesis: owner in both allowlists and in alloc.
	chainData, err := os.ReadFile(filepath.Join(runtimeDir, "chain-genesis.json"))
	if err != nil {
		t.Fatal(err)
	}
	var chain struct {
		Config struct {
			ChainID int `json:"chainId"`
			TxAllow struct {
				Admins []string `json:"adminAddresses"`
			} `json:"txAllowListConfig"`
			DeployerAllow struct {
				Admins []string `json:"adminAddresses"`
			} `json:"contractDeployerAllowListConfig"`
			Fee struct {
				GasLimit int64 `json:"gasLimit"`
			} `json:"feeConfig"`
		} `json:"config"`
		Alloc map[string]any `json:"alloc"`
	}
	if err := json.Unmarshal(chainData, &chain); err != nil {
		t.Fatal(err)
	}
	if chain.Config.ChainID != 99999 || chain.Config.Fee.GasLimit != 200000000 {
		t.Fatalf("chain config=%+v", chain.Config)
	}
	contains := func(list []string, want string) bool {
		for _, s := range list {
			if s == want {
				return true
			}
		}
		return false
	}
	if !contains(chain.Config.TxAllow.Admins, owner) || !contains(chain.Config.DeployerAllow.Admins, owner) {
		t.Fatalf("owner %s not in allowlist admins tx=%v dep=%v", owner, chain.Config.TxAllow.Admins, chain.Config.DeployerAllow.Admins)
	}
	if _, ok := chain.Alloc[owner[2:]]; !ok {
		t.Fatalf("owner not in alloc keys=%v", chain.Alloc)
	}
}

func TestMinPrimaryEndAndSubnetEndDynamic(t *testing.T) {
	validators := []PrimaryValidator{
		{NodeID: "NodeID-A", EndTime: "2000000000"},
		{NodeID: "NodeID-B", EndTime: "1900000000"},
		{NodeID: "NodeID-C", EndTime: "1800000000"},
	}
	want := map[string]bool{"NodeID-A": true, "NodeID-B": true}
	min, found := MinPrimaryEnd(validators, want)
	if !found || min != 1900000000 {
		t.Fatalf("min=%d found=%v", min, found)
	}
	if SubnetValidatorEnd(min) != 1900000000-3600 {
		t.Fatalf("dynamic end wrong")
	}
}

func TestGenerateNodeCounts(t *testing.T) {
	for _, n := range []int{4, 7, 10} {
		t.Run(fmt.Sprintf("N=%d", n), func(t *testing.T) {
			traceDir := t.TempDir()
			writeBootstrap(t, traceDir, OwnerAddressHex(42))
			runtimeDir := t.TempDir()
			meta, err := GenerateN(runtimeDir, traceDir, 1780000000, n)
			if err != nil {
				t.Fatal(err)
			}
			if len(meta.Nodes) != n+1 {
				t.Fatalf("nodes=%d want %d", len(meta.Nodes), n+1)
			}
			if meta.NodeCount != n || meta.ValidatorCount() != n {
				t.Fatalf("node_count=%d validators=%d want %d", meta.NodeCount, meta.ValidatorCount(), n)
			}
			idsSeen := map[string]bool{}
			blsSeen := map[string]bool{}
			for _, nd := range meta.Nodes {
				if idsSeen[nd.NodeID] {
					t.Fatalf("duplicate NodeID %s", nd.NodeID)
				}
				idsSeen[nd.NodeID] = true
				if nd.Role == "validator" {
					if blsSeen[nd.SignerPublicKey] {
						t.Fatalf("duplicate BLS %s", nd.Name)
					}
					blsSeen[nd.SignerPublicKey] = true
				}
			}
			if got := ValidatorWeightsFor(n); len(got) != n {
				t.Fatalf("weights len=%d want %d", len(got), n)
			}
			for _, w := range ValidatorWeightsFor(n) {
				if w != 100 {
					t.Fatalf("weight=%d want 100", w)
				}
			}
			path, err := RenderCompose(runtimeDir, n)
			if err != nil {
				t.Fatal(err)
			}
			data, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			for i := 1; i <= n; i++ {
				if !strings.Contains(string(data), fmt.Sprintf("\n  val%d:", i)) {
					t.Fatalf("compose missing val%d", i)
				}
			}
			obsWant := ".30"
			if n == 4 {
				obsWant = ".15"
			}
			if !strings.Contains(string(data), obsWant+"\"") {
				t.Fatalf("compose missing obs ip %s", obsWant)
			}
		})
	}
	if _, err := GenerateN(t.TempDir(), t.TempDir(), 1, 5); err == nil {
		t.Fatal("N=5 must fail")
	}
}

func TestOwnerKeyMatchesDerivedAddress(t *testing.T) {
	// Golden vectors from bench/seminar/common (DeployerKey/OwnerAddress):
	// replicating the derivation must reproduce them exactly.
	cases := []struct {
		seed    uint64
		address string
		key     string
	}{
		{20261209, "0xc40090ed52488566b0732c411acb3672a8528893", "0xc3715a644cbdca32217ed65430e0314ce39dc2b952848dfa6eb7c12c296e8992"},
		{42, "0x6604186d790d9c3c9556d456632a1ec690f414f5", "0x2c31aae71b0a8d8369b14e5938c6d1a5b1dd940f491c0f3301731d7f1e26a2eb"},
	}
	for _, c := range cases {
		if got := OwnerAddressHex(c.seed); got != c.address {
			t.Fatalf("seed %d address=%s want %s", c.seed, got, c.address)
		}
		if got := "0x" + hex.EncodeToString(OwnerPrivateKey(c.seed)); got != c.key {
			t.Fatalf("seed %d key=%s want %s", c.seed, got, c.key)
		}
	}
}
