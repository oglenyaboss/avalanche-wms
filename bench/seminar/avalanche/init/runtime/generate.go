package runtime

import (
	"crypto/x509"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ava-labs/avalanchego/ids"
	"github.com/ava-labs/avalanchego/staking"
	"github.com/ava-labs/avalanchego/utils/crypto/bls/signer/localsigner"
	platformsigner "github.com/ava-labs/avalanchego/vms/platformvm/signer"
)

const (
	NetworkID = 1337

	// Mirrors deploy/subnet/network-genesis.json economic params.
	InitialStakeDuration        = 315360000 // 87600h
	InitialStakeDurationOffset  = 5400
	PerValidatorStake           = int64(1000000000000000) // 1e15 nAVAX, equal primary stake
	ValidatorWeight             = 100                     // absolute subnet-evm validator weight (non-sovereign subnet)
	LocktimeOffsetSec           = 604800                  // +7 days
	SubnetValidatorEndBufferSec = 3600                    // subnet end = earliest primary end - 1h

	DefaultVMID = "srEXiWaHuhNyGwPUi444Tu47ZEDwxTWrbQiuD7FmgSAQ6X7Dy" // subnet-evm v0.8.0

	EwoqEthAddr  = "0x8db97C7cEcE249c2b98bDC0226Cc4C2A57BF52FC"
	EwoqXAddr    = "X-custom18jma8ppw3nhx5r4ap8clazz0dps7rv5u9xde7p"
	StakedSrcX   = "X-custom17vyx67luxklpc6xmve96nnnp5grqzf4sh3jctv"
	RewardXEarly = "X-custom1t73fa4p4dypa4s3kgufuvr6hmprjclw6yuagv7"
	EwoqBalance  = "0x295BE96E64066972000000"
)

var ValidatorNames = []string{"val1", "val2", "val3", "val4"}

// SupportedNodeCounts are the validator counts the bench supports.
var SupportedNodeCounts = []int{4, 7, 10}

func ValidNodeCount(n int) bool {
	for _, c := range SupportedNodeCounts {
		if n == c {
			return true
		}
	}
	return false
}

func ValidateNodeCount(n int) error {
	if !ValidNodeCount(n) {
		return fmt.Errorf("--nodes %d unsupported (want 4|7|10)", n)
	}
	return nil
}

// ValidatorNamesFor returns val1..valN for a supported count.
func ValidatorNamesFor(n int) ([]string, error) {
	if err := ValidateNodeCount(n); err != nil {
		return nil, err
	}
	out := make([]string, n)
	for i := range out {
		out[i] = fmt.Sprintf("val%d", i+1)
	}
	return out, nil
}

const ObserverName = "obs1"

type NodeInfo struct {
	Name              string `json:"name"`
	Role              string `json:"role"`
	NodeID            string `json:"node_id"`
	SignerPublicKey   string `json:"signer_public_key,omitempty"`
	ProofOfPossession string `json:"proof_of_possession,omitempty"`
}

type RuntimeMeta struct {
	NetworkID            int        `json:"network_id"`
	NodeCount            int        `json:"node_count"`
	StartTime            uint64     `json:"start_time"`
	Locktime             uint64     `json:"locktime"`
	OwnerAddress         string     `json:"owner_address"`
	InitialStakeDuration int64      `json:"initial_stake_duration"`
	SubnetValidatorEnd   uint64     `json:"subnet_validator_end_expected"`
	ValidatorWeight      int        `json:"validator_weight"`
	ValidatorWeights     []int      `json:"validator_weights"`
	Nodes                []NodeInfo `json:"nodes"`
}

// ValidatorWeightsFor returns N absolute weights of 100 in validator order.
func ValidatorWeightsFor(n int) []int {
	out := make([]int, n)
	for i := range out {
		out[i] = ValidatorWeight
	}
	return out
}

// ValidatorWeights returns the default (4-validator) weights.
func ValidatorWeights() []int {
	return ValidatorWeightsFor(len(ValidatorNames))
}

// ValidatorCount returns the number of validator nodes in the meta.
func (m *RuntimeMeta) ValidatorCount() int {
	c := 0
	for _, n := range m.Nodes {
		if n.Role == "validator" {
			c++
		}
	}
	return c
}

// SubnetValidatorEnd derives the subnet-validator end from a primary-validator end.
func SubnetValidatorEnd(primaryEnd uint64) uint64 {
	if primaryEnd <= SubnetValidatorEndBufferSec {
		return 0
	}
	return primaryEnd - SubnetValidatorEndBufferSec
}

func ExpectedPrimaryEndFor(startTime uint64, validatorCount int) uint64 {
	staggered := uint64(validatorCount-1) * uint64(InitialStakeDurationOffset)
	return startTime + uint64(InitialStakeDuration) - staggered
}

// ExpectedPrimaryEnd is the earliest primary-validator end in the generated
// genesis. AvalancheGo staggers initial stakers: staker i ends at
// startTime+initialStakeDuration-i*initialStakeDurationOffset, so the
// earliest end is the last staker's (genesis.go buildValidators).
func ExpectedPrimaryEnd(startTime uint64) uint64 {
	return ExpectedPrimaryEndFor(startTime, len(ValidatorNames))
}

type bootstrapFixture struct {
	OwnerAddress string `json:"owner_address"`
}

func readOwnerAddress(traceDir string) (string, error) {
	data, err := os.ReadFile(filepath.Join(traceDir, "bootstrap.json"))
	if err != nil {
		return "", fmt.Errorf("read bootstrap.json: %w", err)
	}
	var fixture bootstrapFixture
	if err := json.Unmarshal(data, &fixture); err != nil {
		return "", fmt.Errorf("parse bootstrap.json: %w", err)
	}
	if !strings.HasPrefix(fixture.OwnerAddress, "0x") || len(fixture.OwnerAddress) != 42 {
		return "", fmt.Errorf("bootstrap.json owner_address %q is not a 0x-prefixed address", fixture.OwnerAddress)
	}
	return fixture.OwnerAddress, nil
}

func generateNodeKeys(dir string) (ids.NodeID, *platformsigner.ProofOfPossession, error) {
	certPEM, keyPEM, err := staking.NewCertAndKeyBytes()
	if err != nil {
		return ids.NodeID{}, nil, fmt.Errorf("generate staking cert: %w", err)
	}
	cert, err := staking.LoadTLSCertFromBytes(keyPEM, certPEM)
	if err != nil {
		return ids.NodeID{}, nil, err
	}
	if cert.Leaf == nil {
		parsed, err := x509.ParseCertificate(cert.Certificate[0])
		if err != nil {
			return ids.NodeID{}, nil, err
		}
		cert.Leaf = parsed
	}
	nodeID := ids.NodeIDFromCert(&staking.Certificate{Raw: cert.Leaf.Raw, PublicKey: cert.Leaf.PublicKey})

	signer, err := localsigner.New()
	if err != nil {
		return ids.NodeID{}, nil, fmt.Errorf("generate BLS signer: %w", err)
	}
	pop, err := platformsigner.NewProofOfPossession(signer)
	if err != nil {
		return ids.NodeID{}, nil, fmt.Errorf("proof of possession: %w", err)
	}

	if err := os.MkdirAll(dir, 0o700); err != nil {
		return ids.NodeID{}, nil, err
	}
	writes := []struct {
		name string
		data []byte
		perm os.FileMode
	}{
		{"staker.crt", certPEM, 0o644},
		{"staker.key", keyPEM, 0o600},
		{"signer.key", signer.ToBytes(), 0o600},
	}
	for _, w := range writes {
		if err := os.WriteFile(filepath.Join(dir, w.name), w.data, w.perm); err != nil {
			return ids.NodeID{}, nil, err
		}
	}
	return nodeID, pop, nil
}

func popHex(pop *platformsigner.ProofOfPossession) (pub, sig string) {
	data, err := json.Marshal(pop)
	if err != nil {
		return "", ""
	}
	var parsed struct {
		PublicKey         string `json:"publicKey"`
		ProofOfPossession string `json:"proofOfPossession"`
	}
	if err := json.Unmarshal(data, &parsed); err != nil {
		return "", ""
	}
	return parsed.PublicKey, parsed.ProofOfPossession
}

// Generate creates runtime staking/BLS keys, network genesis and chain genesis
// under runtimeDir. Keys are never committed: runtimeDir lives in the
// gitignored bench/seminar/.runtime/<project>/ tree.
func Generate(runtimeDir, traceDir string, nowUnix int64) (*RuntimeMeta, error) {
	return GenerateN(runtimeDir, traceDir, nowUnix, len(ValidatorNames))
}

// GenerateN creates runtime staking/BLS keys, network genesis and chain
// genesis under runtimeDir for n validators (4|7|10) plus obs1. Keys are
// never committed: runtimeDir lives in the gitignored
// bench/seminar/.runtime/<project>/ tree.
func GenerateN(runtimeDir, traceDir string, nowUnix int64, nodeCount int) (*RuntimeMeta, error) {
	validatorNames, err := ValidatorNamesFor(nodeCount)
	if err != nil {
		return nil, err
	}
	owner, err := readOwnerAddress(traceDir)
	if err != nil {
		return nil, err
	}
	if nowUnix <= 0 {
		nowUnix = time.Now().Unix()
	}
	// 1h in the past: valid + recent, does not depend on wall-clock skew at boot.
	startTime := uint64(nowUnix - 3600)
	locktime := startTime + LocktimeOffsetSec

	names := append(append([]string{}, validatorNames...), ObserverName)
	nodes := make([]NodeInfo, 0, len(names))
	seen := map[string]bool{}
	var stakers []map[string]any
	for _, name := range names {
		role := "validator"
		if name == ObserverName {
			role = "observer"
		}
		nodeID, pop, err := generateNodeKeys(filepath.Join(runtimeDir, name))
		if err != nil {
			return nil, fmt.Errorf("node %s: %w", name, err)
		}
		if seen[nodeID.String()] {
			return nil, fmt.Errorf("duplicate NodeID generated for %s", name)
		}
		seen[nodeID.String()] = true
		pub, sig := popHex(pop)
		info := NodeInfo{Name: name, Role: role, NodeID: nodeID.String()}
		if role == "validator" {
			info.SignerPublicKey = pub
			info.ProofOfPossession = sig
			stakers = append(stakers, map[string]any{
				"nodeID":        nodeID.String(),
				"rewardAddress": RewardXEarly,
				"delegationFee": 10000,
				"signer":        map[string]string{"publicKey": pub, "proofOfPossession": sig},
			})
		}
		nodes = append(nodes, info)
	}

	totalStake := PerValidatorStake * int64(len(validatorNames))
	cChainGenesis := fmt.Sprintf(`{"config":{"chainId":1337},"nonce":"0x0","timestamp":"0x5fcb13d0","extraData":"0x","gasLimit":"0x5f5e100","difficulty":"0x0","mixHash":"0x0000000000000000000000000000000000000000000000000000000000000000","coinbase":"0x0000000000000000000000000000000000000000","alloc":{"8db97c7cece249c2b98bdc0226cc4c2a57bf52fc":{"balance":"0xc9f2c9cd04674edea40000000"}},"number":"0x0","gasUsed":"0x0","parentHash":"0x0000000000000000000000000000000000000000000000000000000000000000","baseFeePerGas":null,"excessBlobGas":null,"blobGasUsed":null}`)
	networkGenesis := map[string]any{
		"networkID": NetworkID,
		"allocations": []map[string]any{
			{
				"ethAddr":        "0x0000000000000000000000000000000000000000",
				"avaxAddr":       StakedSrcX,
				"initialAmount":  0,
				"unlockSchedule": []map[string]any{{"amount": totalStake, "locktime": locktime}},
			},
			{
				"ethAddr":        "0x0000000000000000000000000000000000000000",
				"avaxAddr":       EwoqXAddr,
				"initialAmount":  30000000000000000,
				"unlockSchedule": []map[string]any{{"amount": 20000000000000000, "locktime": 0}, {"amount": 1000000000000000, "locktime": locktime}},
			},
		},
		"startTime":                  startTime,
		"initialStakeDuration":       InitialStakeDuration,
		"initialStakeDurationOffset": InitialStakeDurationOffset,
		"initialStakedFunds":         []string{StakedSrcX},
		"initialStakers":             stakers,
		"cChainGenesis":              cChainGenesis,
		"message":                    "seminar avalanche bench (issue 119)",
	}
	if err := writeJSON(filepath.Join(runtimeDir, "network-genesis.json"), networkGenesis); err != nil {
		return nil, err
	}

	chainGenesis := buildChainGenesis(owner, startTime)
	if err := writeJSON(filepath.Join(runtimeDir, "chain-genesis.json"), chainGenesis); err != nil {
		return nil, err
	}

	meta := &RuntimeMeta{
		NetworkID:            NetworkID,
		NodeCount:            nodeCount,
		StartTime:            startTime,
		Locktime:             locktime,
		OwnerAddress:         owner,
		InitialStakeDuration: InitialStakeDuration,
		SubnetValidatorEnd:   SubnetValidatorEnd(ExpectedPrimaryEndFor(startTime, nodeCount)),
		ValidatorWeight:      ValidatorWeight,
		ValidatorWeights:     ValidatorWeightsFor(nodeCount),
		Nodes:                nodes,
	}
	if err := writeJSON(filepath.Join(runtimeDir, "nodes.json"), meta); err != nil {
		return nil, err
	}
	return meta, nil
}

func buildChainGenesis(owner string, startTime uint64) map[string]any {
	admins := []string{owner, EwoqEthAddr}
	return map[string]any{
		"config": map[string]any{
			"chainId":             99999,
			"homesteadBlock":      0,
			"eip150Block":         0,
			"eip155Block":         0,
			"eip158Block":         0,
			"byzantiumBlock":      0,
			"constantinopleBlock": 0,
			"petersburgBlock":     0,
			"istanbulBlock":       0,
			"muirGlacierBlock":    0,
			"berlinBlock":         0,
			"londonBlock":         0,
			"subnetEVMTimestamp":  0,
			"feeConfig": map[string]any{
				"gasLimit":                 200000000,
				"targetBlockRate":          1,
				"minBaseFee":               25000000000,
				"targetGas":                2000000000,
				"baseFeeChangeDenominator": 36,
				"minBlockGasCost":          0,
				"maxBlockGasCost":          0,
				"blockGasCostStep":         0,
			},
			"txAllowListConfig":               map[string]any{"blockTimestamp": 0, "adminAddresses": admins},
			"contractDeployerAllowListConfig": map[string]any{"blockTimestamp": 0, "adminAddresses": admins},
		},
		"alloc": map[string]any{
			strings.TrimPrefix(owner, "0x"):       map[string]any{"balance": EwoqBalance},
			strings.TrimPrefix(EwoqEthAddr, "0x"): map[string]any{"balance": EwoqBalance},
		},
		"nonce":      "0x0",
		"timestamp":  fmt.Sprintf("0x%x", startTime),
		"extraData":  "0x",
		"gasLimit":   "0xBEBC200",
		"difficulty": "0x0",
		"mixHash":    "0x0000000000000000000000000000000000000000000000000000000000000000",
		"coinbase":   "0x0000000000000000000000000000000000000000",
		"number":     "0x0",
		"gasUsed":    "0x0",
		"parentHash": "0x0000000000000000000000000000000000000000000000000000000000000000",
	}
}

func writeJSON(path string, v any) error {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

func LoadNodes(runtimeDir string) (*RuntimeMeta, error) {
	data, err := os.ReadFile(filepath.Join(runtimeDir, "nodes.json"))
	if err != nil {
		return nil, err
	}
	var meta RuntimeMeta
	if err := json.Unmarshal(data, &meta); err != nil {
		return nil, err
	}
	return &meta, nil
}

func (m *RuntimeMeta) ValidatorNodeIDs() []string {
	var out []string
	for _, n := range m.Nodes {
		if n.Role == "validator" {
			out = append(out, n.NodeID)
		}
	}
	return out
}

func (m *RuntimeMeta) NodeByName(name string) (NodeInfo, bool) {
	for _, n := range m.Nodes {
		if n.Name == name {
			return n, true
		}
	}
	return NodeInfo{}, false
}
