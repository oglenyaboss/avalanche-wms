// Command deployer deploys ConsortiumRegistry + SignedMappingWMS from
// Foundry artifacts. It runs on the HOST: the trace-seed owner key exists
// only in this process's memory (derived from --seed via the same HKDF as
// bench/seminar/common) and never enters Docker container metadata, argv of
// any container process, or a file. Compilation stays in Foundry
// (contract-deploy service, compile-only); deployment signing is local.
package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"os"
	"strings"
	"time"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"
	ecdsa "github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"
	"golang.org/x/crypto/sha3"

	semruntime "bench/seminar/avalanche/init/runtime"
)

var httpClient = &http.Client{Timeout: 30 * time.Second}

func keccak(data []byte) []byte {
	h := sha3.NewLegacyKeccak256()
	h.Write(data)
	return h.Sum(nil)
}

// ---- minimal RLP ----

func rlpUint(v *big.Int) []byte {
	if v.Sign() == 0 {
		return []byte{}
	}
	b := v.Bytes()
	out := make([]byte, len(b))
	copy(out, b)
	return out
}

func rlpBytes(b []byte) []byte {
	switch {
	case len(b) == 1 && b[0] < 0x80:
		return append([]byte{}, b...)
	case len(b) <= 55:
		return append([]byte{0x80 + byte(len(b))}, b...)
	default:
		lb := rlpUint(big.NewInt(int64(len(b))))
		out := []byte{0xb7 + byte(len(lb))}
		out = append(out, lb...)
		return append(out, b...)
	}
}

func rlpList(items [][]byte) []byte {
	var payload []byte
	for _, it := range items {
		payload = append(payload, it...)
	}
	if len(payload) <= 55 {
		return append([]byte{0xc0 + byte(len(payload))}, payload...)
	}
	lb := rlpUint(big.NewInt(int64(len(payload))))
	out := []byte{0xf7 + byte(len(lb))}
	out = append(out, lb...)
	return append(out, payload...)
}

func rlpTxField(v *big.Int) []byte { return rlpBytes(rlpUint(v)) }

// signLegacyTx returns the EIP-155 signed raw transaction for a legacy tx.
func signLegacyTx(priv *secp256k1.PrivateKey, nonce uint64, gasPrice, gasLimit *big.Int, to, data []byte, chainID int64) ([]byte, error) {
	chain := big.NewInt(chainID)
	sighash := keccak(rlpList([][]byte{
		rlpTxField(new(big.Int).SetUint64(nonce)),
		rlpTxField(gasPrice),
		rlpTxField(gasLimit),
		rlpBytes(to),
		rlpTxField(big.NewInt(0)),
		rlpBytes(data),
		rlpTxField(chain),
		rlpTxField(big.NewInt(0)),
		rlpTxField(big.NewInt(0)),
	}))
	compact := ecdsa.SignCompact(priv, sighash, false)
	recid := int(compact[0]-27) & 3
	r := new(big.Int).SetBytes(compact[1:33])
	s := new(big.Int).SetBytes(compact[33:65])
	v := new(big.Int).Add(new(big.Int).Mul(chain, big.NewInt(2)), big.NewInt(int64(35+recid)))
	raw := rlpList([][]byte{
		rlpTxField(new(big.Int).SetUint64(nonce)),
		rlpTxField(gasPrice),
		rlpTxField(gasLimit),
		rlpBytes(to),
		rlpTxField(big.NewInt(0)),
		rlpBytes(data),
		rlpTxField(v),
		rlpTxField(r),
		rlpTxField(s),
	})
	return raw, nil
}

func createAddress(sender []byte, nonce uint64) []byte {
	payload := rlpList([][]byte{
		rlpBytes(sender),
		rlpTxField(new(big.Int).SetUint64(nonce)),
	})
	h := keccak(payload)
	return h[len(h)-20:]
}

// ---- JSON-RPC ----

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func rpcCall(ctx context.Context, url, method string, params []any) (json.RawMessage, error) {
	body, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": method, "params": params,
	})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	var envelope struct {
		Result json.RawMessage `json:"result"`
		Error  *rpcError       `json:"error"`
	}
	if err := json.Unmarshal(data, &envelope); err != nil {
		return nil, fmt.Errorf("%s: %w (body: %s)", method, err, strings.TrimSpace(string(data)))
	}
	if envelope.Error != nil {
		return nil, fmt.Errorf("%s: rpc error %d: %s", method, envelope.Error.Code, envelope.Error.Message)
	}
	return envelope.Result, nil
}

func rpcUint(ctx context.Context, url, method string, params []any) (*big.Int, error) {
	raw, err := rpcCall(ctx, url, method, params)
	if err != nil {
		return nil, err
	}
	var hexStr string
	if err := json.Unmarshal(raw, &hexStr); err != nil {
		return nil, err
	}
	v, ok := new(big.Int).SetString(strings.TrimPrefix(hexStr, "0x"), 16)
	if !ok && hexStr != "0x0" && hexStr != "0x" {
		return nil, fmt.Errorf("%s: bad uint %q", method, hexStr)
	}
	if v == nil {
		v = big.NewInt(0)
	}
	return v, nil
}

func parseHexBytes(s string) ([]byte, error) {
	s = strings.TrimPrefix(s, "0x")
	if len(s)%2 == 1 {
		s = "0" + s
	}
	return hex.DecodeString(s)
}

var callFrom string

func ethCall(ctx context.Context, url, to, dataHex string) ([]byte, error) {
	raw, err := rpcCall(ctx, url, "eth_call", []any{
		map[string]string{"from": callFrom, "to": to, "data": dataHex}, "latest",
	})
	if err != nil {
		return nil, err
	}
	var hexStr string
	if err := json.Unmarshal(raw, &hexStr); err != nil {
		return nil, err
	}
	return parseHexBytes(hexStr)
}

func selector(sig string) []byte {
	h := keccak([]byte(sig))
	return h[:4]
}

func callWithRetry(ctx context.Context, rpc, to, dataHex, what string) ([]byte, error) {
	deadline := time.Now().Add(60 * time.Second)
	var lastErr error
	for {
		out, err := ethCall(ctx, rpc, to, dataHex)
		if err == nil && len(out) > 0 {
			return out, nil
		}
		lastErr = err
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("%s: %v", what, lastErr)
		}
		time.Sleep(1 * time.Second)
	}
}

func waitCode(ctx context.Context, rpc, addr string) error {
	deadline := time.Now().Add(60 * time.Second)
	for {
		raw, err := rpcCall(ctx, rpc, "eth_getCode", []any{addr, "latest"})
		if err == nil {
			var code string
			if json.Unmarshal(raw, &code) == nil && len(code) > 4 {
				return nil
			}
		}
		time.Sleep(1 * time.Second)
		if time.Now().After(deadline) {
			return fmt.Errorf("no code at %s within 60s", addr)
		}
	}
}

func artifactBytecode(path string) ([]byte, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var art struct {
		Bytecode struct {
			Object string `json:"object"`
		} `json:"bytecode"`
	}
	if err := json.Unmarshal(data, &art); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	if art.Bytecode.Object == "" {
		return nil, fmt.Errorf("%s: empty bytecode.object", path)
	}
	return parseHexBytes(art.Bytecode.Object)
}

func deploy(ctx context.Context, rpc string, priv *secp256k1.PrivateKey, sender []byte, bytecode []byte) (string, error) {
	chainID64, err := rpcUint(ctx, rpc, "eth_chainId", []any{})
	if err != nil {
		return "", err
	}
	chainID := chainID64.Int64()
	nonceBig, err := rpcUint(ctx, rpc, "eth_getTransactionCount", []any{"0x" + hex.EncodeToString(sender), "pending"})
	if err != nil {
		return "", err
	}
	nonce := nonceBig.Uint64()
	gasPrice, err := rpcUint(ctx, rpc, "eth_gasPrice", []any{})
	if err != nil {
		return "", err
	}
	gasPrice = new(big.Int).Mul(gasPrice, big.NewInt(3))
	if gasPrice.Sign() == 0 {
		gasPrice = big.NewInt(1)
	}
	est, err := rpcUint(ctx, rpc, "eth_estimateGas", []any{
		map[string]any{"from": "0x" + hex.EncodeToString(sender), "data": "0x" + hex.EncodeToString(bytecode)},
	})
	if err != nil {
		return "", fmt.Errorf("estimateGas: %w", err)
	}
	gasLimit := new(big.Int).Mul(est, big.NewInt(2))
	if gasLimit.Cmp(big.NewInt(60000000)) > 0 {
		gasLimit = big.NewInt(60000000)
	}
	raw, err := signLegacyTx(priv, nonce, gasPrice, gasLimit, nil, bytecode, chainID)
	if err != nil {
		return "", err
	}
	var txHash string
	rawHash, err := rpcCall(ctx, rpc, "eth_sendRawTransaction", []any{"0x" + hex.EncodeToString(raw)})
	if err != nil {
		return "", err
	}
	if err := json.Unmarshal(rawHash, &txHash); err != nil {
		return "", err
	}
	predicted := "0x" + hex.EncodeToString(createAddress(sender, nonce))
	deadline := time.Now().Add(180 * time.Second)
	for time.Now().Before(deadline) {
		receipt, err := rpcCall(ctx, rpc, "eth_getTransactionReceipt", []any{txHash})
		if err == nil && string(receipt) != "null" {
			var r struct {
				Status         string `json:"status"`
				ContractAddress string `json:"contractAddress"`
			}
			if err := json.Unmarshal(receipt, &r); err == nil {
				if r.Status != "0x1" {
					return "", fmt.Errorf("deploy tx %s reverted", txHash)
				}
				if r.ContractAddress != "" {
					return strings.ToLower(r.ContractAddress), nil
				}
				return predicted, nil
			}
		}
		time.Sleep(500 * time.Millisecond)
	}
	return "", fmt.Errorf("deploy tx %s receipt timeout", txHash)
}

func main() {
	rpc := flag.String("rpc", "", "chain JSON-RPC URL (required)")
	seed := flag.Uint64("seed", 20261209, "trace seed (key derived in-memory only)")
	registryArt := flag.String("registry-artifact", "", "ConsortiumRegistry forge artifact (required)")
	wmsArt := flag.String("wms-artifact", "", "SignedMappingWMS forge artifact (required)")
	out := flag.String("out", "", "contracts.json output path (required)")
	flag.Parse()
	if *rpc == "" || *registryArt == "" || *wmsArt == "" || *out == "" {
		fmt.Fprintln(os.Stderr, "deployer: --rpc/--registry-artifact/--wms-artifact/--out are required")
		os.Exit(2)
	}
	ctx := context.Background()
	priv := secp256k1.PrivKeyFromBytes(semruntime.OwnerPrivateKey(*seed))
	pub := priv.PubKey().SerializeUncompressed()
	sender := keccak(pub[1:])
	sender = sender[len(sender)-20:]
	senderHex := "0x" + hex.EncodeToString(sender)
	callFrom = senderHex
	if !strings.EqualFold(senderHex, semruntime.OwnerAddressHex(*seed)) {
		fmt.Fprintln(os.Stderr, "deployer: derived sender mismatch")
		os.Exit(1)
	}

	regBytecode, err := artifactBytecode(*registryArt)
	if err != nil {
		fmt.Fprintln(os.Stderr, "FATAL:", err)
		os.Exit(1)
	}
	registry, err := deploy(ctx, *rpc, priv, sender, regBytecode)
	if err != nil {
		fmt.Fprintln(os.Stderr, "FATAL: deploy ConsortiumRegistry:", err)
		os.Exit(1)
	}
	fmt.Printf("==> deployed ConsortiumRegistry at %s\n", registry)
	if err := waitCode(ctx, *rpc, registry); err != nil {
		fmt.Fprintln(os.Stderr, "FATAL: registry code:", err)
		os.Exit(1)
	}
	ownerOut, err := callWithRetry(ctx, *rpc, registry, "0x"+hex.EncodeToString(selector("owner()")), "owner()")
	if err != nil {
		fmt.Fprintln(os.Stderr, "FATAL: owner():", err)
		os.Exit(1)
	}
	if "0x"+hex.EncodeToString(ownerOut[len(ownerOut)-20:]) != senderHex {
		fmt.Fprintln(os.Stderr, "FATAL: owner() mismatch")
		os.Exit(1)
	}

	wmsBytecode, err := artifactBytecode(*wmsArt)
	if err != nil {
		fmt.Fprintln(os.Stderr, "FATAL:", err)
		os.Exit(1)
	}
	regBytes, _ := parseHexBytes(registry)
	constructorArgs := make([]byte, 32)
	copy(constructorArgs[12:], regBytes)
	wmsData := append(append([]byte{}, wmsBytecode...), constructorArgs...)
	wms, err := deploy(ctx, *rpc, priv, sender, wmsData)
	if err != nil {
		fmt.Fprintln(os.Stderr, "FATAL: deploy SignedMappingWMS:", err)
		os.Exit(1)
	}
	fmt.Printf("==> deployed SignedMappingWMS at %s\n", wms)
	if err := waitCode(ctx, *rpc, wms); err != nil {
		fmt.Fprintln(os.Stderr, "FATAL: wms code:", err)
		os.Exit(1)
	}
	regOut, err := callWithRetry(ctx, *rpc, wms, "0x"+hex.EncodeToString(selector("registry()")), "registry()")
	if err != nil {
		fmt.Fprintln(os.Stderr, "FATAL: registry():", err)
		os.Exit(1)
	}
	if "0x"+hex.EncodeToString(regOut[len(regOut)-20:]) != registry {
		fmt.Fprintln(os.Stderr, "FATAL: registry() mismatch")
		os.Exit(1)
	}
	statusData := append(selector("itemStatus(uint256)"), make([]byte, 32)...)
	stOut, err := callWithRetry(ctx, *rpc, wms, "0x"+hex.EncodeToString(statusData), "itemStatus(0)")
	if err != nil {
		fmt.Fprintln(os.Stderr, "FATAL: itemStatus(0):", err)
		os.Exit(1)
	}
	if new(big.Int).SetBytes(stOut).Sign() != 0 {
		fmt.Fprintln(os.Stderr, "FATAL: itemStatus(0) != 0")
		os.Exit(1)
	}
	payload, _ := json.MarshalIndent(map[string]string{"registry": registry, "wms": wms}, "", "  ")
	if err := os.WriteFile(*out, append(payload, '\n'), 0o644); err != nil {
		fmt.Fprintln(os.Stderr, "FATAL:", err)
		os.Exit(1)
	}
	fmt.Println("OK")
}
