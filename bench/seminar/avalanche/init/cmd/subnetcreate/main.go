// Command subnetcreate creates the seminar subnet, its Subnet-EVM chain, and
// registers the runtime validators (4|7|10) with absolute weight 100 each.
//
// It runs in a golang:1.24 container (see ../../Dockerfile): avalanchego
// v1.14.0 imports under Go >= 1.25 stdlib panics in genesis init
// (checkpoints decoding), so this wallet-SDK binary must not be built or run
// with a newer toolchain on the host. The host-side seminar-init binary
// (generate/render/owner-key) deliberately avoids those imports.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ava-labs/avalanchego/ids"
	"github.com/ava-labs/avalanchego/utils/cb58"
	"github.com/ava-labs/avalanchego/utils/crypto/secp256k1"
	"github.com/ava-labs/avalanchego/vms/platformvm/txs"
	"github.com/ava-labs/avalanchego/vms/secp256k1fx"
	"github.com/ava-labs/avalanchego/wallet/subnet/primary"

	semruntime "bench/seminar/avalanche/init/runtime"
)

const healthTimeout = 240 * time.Second

type subnetResult struct {
	SubnetID           string   `json:"subnet_id"`
	BlockchainID       string   `json:"blockchain_id"`
	ChainName          string   `json:"chain_name"`
	SubnetValidatorEnd uint64   `json:"subnet_validator_end"`
	PrimaryMinEnd      uint64   `json:"primary_min_end"`
	ValidatorWeights   []int    `json:"validator_weights"`
	ValidatorNodeIDs   []string `json:"validator_node_ids"`
}

func main() {
	runtimeDir := flag.String("runtime-dir", getenv("RUNTIME_DIR", "/runtime"), "runtime directory")
	uri := flag.String("uri", getenv("AVAGO_URI", "http://val1:9650"), "avalanchego HTTP base URL")
	vmIDStr := flag.String("vm-id", semruntime.DefaultVMID, "subnet-evm VMID")
	chainName := flag.String("chain-name", "SeminarSubnetEVM", "blockchain name")
	nodes := flag.Int("nodes", 0, "validator count: 4|7|10 (0 = infer from nodes.json)")
	flag.Parse()
	if err := run(*runtimeDir, *uri, *vmIDStr, *chainName, *nodes); err != nil {
		fmt.Fprintln(os.Stderr, "FATAL:", err)
		os.Exit(1)
	}
	fmt.Println("OK")
}

func ewoqKey() (*secp256k1.PrivateKey, error) {
	b, err := cb58.Decode("ewoqjP7PxY4yr3iLTpLisriqt94hdyDFNgchSxGGztUrTXtNN")
	if err != nil {
		return nil, err
	}
	return secp256k1.ToPrivateKey(b)
}

func run(runtimeDir, uri, vmIDStr, chainName string, wantNodes int) error {
	meta, err := semruntime.LoadNodes(runtimeDir)
	if err != nil {
		return err
	}
	var nodeIDs []ids.NodeID
	for _, idStr := range meta.ValidatorNodeIDs() {
		n, err := ids.NodeIDFromString(idStr)
		if err != nil {
			return fmt.Errorf("parse NodeID %q: %w", idStr, err)
		}
		nodeIDs = append(nodeIDs, n)
	}
	if err := semruntime.ValidateNodeCount(len(nodeIDs)); err != nil {
		return err
	}
	if wantNodes != 0 && wantNodes != len(nodeIDs) {
		return fmt.Errorf("--nodes %d disagrees with nodes.json validator count %d", wantNodes, len(nodeIDs))
	}

	ctx := context.Background()
	fmt.Printf("==> subnetcreate: uri=%s chain=%q validators=%v\n", uri, chainName, nodeIDs)
	if err := waitHealthy(uri, healthTimeout); err != nil {
		return err
	}
	primaryEnd, err := primaryMinEnd(uri, nodeIDs)
	if err != nil {
		return fmt.Errorf("derive subnet validator end: %w", err)
	}
	valEnd := semruntime.SubnetValidatorEnd(primaryEnd)
	if valEnd == 0 {
		return fmt.Errorf("primary end %d too small", primaryEnd)
	}
	fmt.Printf("==> primary min end=%d subnet validator end=%d\n", primaryEnd, valEnd)

	vmID, err := ids.FromString(vmIDStr)
	if err != nil {
		return fmt.Errorf("parse VM_ID: %w", err)
	}
	blockchainID, subnetStr, found, err := findChain(uri, chainName)
	if err != nil {
		return err
	}
	var subnetID ids.ID
	walletCfg := primary.WalletConfig{}
	if found {
		if subnetID, err = ids.FromString(subnetStr); err != nil {
			return fmt.Errorf("parse existing subnetID: %w", err)
		}
		walletCfg.SubnetIDs = []ids.ID{subnetID}
	}
	key, err := ewoqKey()
	if err != nil {
		return err
	}
	kc := secp256k1fx.NewKeychain(key)
	wallet, err := primary.MakeWallet(ctx, uri, kc, kc, walletCfg)
	if err != nil {
		return err
	}
	pWallet := wallet.P()

	if found {
		fmt.Printf("==> chain %q exists: blockchain=%s subnet=%s\n", chainName, blockchainID, subnetID)
	} else {
		fmt.Println("==> IssueCreateSubnetTx")
		createSubnetTx, err := pWallet.IssueCreateSubnetTx(&secp256k1fx.OutputOwners{
			Threshold: 1,
			Addrs:     []ids.ShortID{key.Address()},
		})
		if err != nil {
			return fmt.Errorf("create subnet: %w", err)
		}
		subnetID = createSubnetTx.ID()
		fmt.Printf("    subnetID=%s\n", subnetID)

		genesisBytes, err := os.ReadFile(filepath.Join(runtimeDir, "chain-genesis.json"))
		if err != nil {
			return err
		}
		fmt.Println("==> IssueCreateChainTx")
		createChainTx, err := pWallet.IssueCreateChainTx(subnetID, genesisBytes, vmID, nil, chainName)
		if err != nil {
			return fmt.Errorf("create chain: %w", err)
		}
		blockchainID = createChainTx.ID().String()
		fmt.Printf("    blockchainID=%s\n", blockchainID)
	}

	existing, err := subnetValidators(uri, subnetID.String())
	if err != nil {
		return err
	}
	weights := semruntime.ValidatorWeightsFor(len(nodeIDs))
	for i, nodeID := range nodeIDs {
		if existing[nodeID.String()] {
			fmt.Printf("==> %s already a subnet validator — skip\n", nodeID)
			continue
		}
		fmt.Printf("==> IssueAddSubnetValidatorTx %s weight=%d\n", nodeID, weights[i])
		if _, err := pWallet.IssueAddSubnetValidatorTx(&txs.SubnetValidator{
			Validator: txs.Validator{
				NodeID: nodeID,
				Start:  uint64(time.Now().Add(20 * time.Second).Unix()),
				End:    valEnd,
				Wght:   uint64(weights[i]),
			},
			Subnet: subnetID,
		}); err != nil {
			return fmt.Errorf("add subnet validator %s: %w", nodeID, err)
		}
	}

	result := subnetResult{
		SubnetID:           subnetID.String(),
		BlockchainID:       blockchainID,
		ChainName:          chainName,
		SubnetValidatorEnd: valEnd,
		PrimaryMinEnd:      primaryEnd,
		ValidatorWeights:   weights,
		ValidatorNodeIDs:   meta.ValidatorNodeIDs(),
	}
	data, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(runtimeDir, "subnet.json"), append(data, '\n'), 0o644); err != nil {
		return err
	}
	fmt.Printf("\n==> RESULT\nSUBNET_ID=%s\nBLOCKCHAIN_ID=%s\nSUBNET_VALIDATOR_END=%d\n", subnetID, blockchainID, valEnd)
	return nil
}

func primaryMinEnd(uri string, nodeIDs []ids.NodeID) (uint64, error) {
	var resp struct {
		Result struct {
			Validators []semruntime.PrimaryValidator `json:"validators"`
		} `json:"result"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := jsonRPC(uri+"/ext/bc/P", `{"jsonrpc":"2.0","id":1,"method":"platform.getCurrentValidators","params":{}}`, &resp); err != nil {
		return 0, err
	}
	if resp.Error != nil {
		return 0, fmt.Errorf("platform.getCurrentValidators: %s", resp.Error.Message)
	}
	want := make(map[string]bool, len(nodeIDs))
	for _, n := range nodeIDs {
		want[n.String()] = true
	}
	min, found := semruntime.MinPrimaryEnd(resp.Result.Validators, want)
	if !found {
		return 0, fmt.Errorf("none of %v found among primary validators", nodeIDs)
	}
	return min, nil
}

func findChain(uri, name string) (string, string, bool, error) {
	var resp struct {
		Result struct {
			Blockchains []struct {
				ID       string `json:"id"`
				Name     string `json:"name"`
				SubnetID string `json:"subnetID"`
			} `json:"blockchains"`
		} `json:"result"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := jsonRPC(uri+"/ext/bc/P", `{"jsonrpc":"2.0","id":1,"method":"platform.getBlockchains"}`, &resp); err != nil {
		return "", "", false, err
	}
	if resp.Error != nil {
		return "", "", false, fmt.Errorf("platform.getBlockchains: %s", resp.Error.Message)
	}
	for _, b := range resp.Result.Blockchains {
		if b.Name == name {
			return b.ID, b.SubnetID, true, nil
		}
	}
	return "", "", false, nil
}

func subnetValidators(uri, subnetID string) (map[string]bool, error) {
	body := fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"method":"platform.getCurrentValidators","params":{"subnetID":%q}}`, subnetID)
	var resp struct {
		Result struct {
			Validators []struct {
				NodeID string `json:"nodeID"`
			} `json:"validators"`
		} `json:"result"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := jsonRPC(uri+"/ext/bc/P", body, &resp); err != nil {
		return nil, err
	}
	if resp.Error != nil {
		return nil, fmt.Errorf("platform.getCurrentValidators(subnet): %s", resp.Error.Message)
	}
	set := make(map[string]bool, len(resp.Result.Validators))
	for _, v := range resp.Result.Validators {
		set[v.NodeID] = true
	}
	return set, nil
}

func waitHealthy(uri string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		resp, err := http.Get(strings.TrimSuffix(uri, "/") + "/ext/health")
		if err == nil {
			data, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			var h struct {
				Healthy bool `json:"healthy"`
			}
			if json.Unmarshal(data, &h) == nil && h.Healthy {
				return nil
			}
		}
		time.Sleep(3 * time.Second)
	}
	return fmt.Errorf("node %s not healthy within %s", uri, timeout)
}

func jsonRPC(url, body string, out any) error {
	resp, err := http.Post(url, "application/json", bytes.NewBufferString(body))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, out)
}

func getenv(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}
