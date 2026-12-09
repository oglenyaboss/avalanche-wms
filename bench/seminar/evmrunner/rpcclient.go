package evmrunner

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"sync/atomic"

	"github.com/ethereum/go-ethereum"
	ethcommon "github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
)

type HTTPBackend struct {
	URL        string
	HTTPClient *http.Client
	nextID     int64
}

func NewHTTPBackend(url string) *HTTPBackend {
	return &HTTPBackend{URL: url}
}

type rpcRequest struct {
	JSONRPC string            `json:"jsonrpc"`
	ID      int64             `json:"id"`
	Method  string            `json:"method"`
	Params  []json.RawMessage `json:"params,omitempty"`
}

type rpcErrorBody struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data"`
}

func (e *rpcErrorBody) Error() string {
	if len(e.Data) > 0 {
		return fmt.Sprintf("rpc error %d: %s (data %s)", e.Code, e.Message, string(e.Data))
	}
	return fmt.Sprintf("rpc error %d: %s", e.Code, e.Message)
}

type rpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      int64           `json:"id"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *rpcErrorBody   `json:"error,omitempty"`
}

func (b *HTTPBackend) call(ctx context.Context, method string, params []any, out any) error {
	reqID := atomic.AddInt64(&b.nextID, 1)
	reqBody := rpcRequest{JSONRPC: "2.0", ID: reqID, Method: method}
	for _, param := range params {
		encoded, err := json.Marshal(param)
		if err != nil {
			return err
		}
		reqBody.Params = append(reqBody.Params, encoded)
	}
	payload, err := json.Marshal(reqBody)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, b.URL, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	client := b.HTTPClient
	if client == nil {
		client = http.DefaultClient
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("rpc %s: http status %d: %s", method, resp.StatusCode, string(body))
	}
	var rpcResp rpcResponse
	if err := json.Unmarshal(body, &rpcResp); err != nil {
		return fmt.Errorf("rpc %s: decode response: %w", method, err)
	}
	if rpcResp.Error != nil {
		return rpcResp.Error
	}
	if out == nil {
		return nil
	}
	if len(rpcResp.Result) == 0 || string(rpcResp.Result) == "null" {
		return ethereum.NotFound
	}
	if err := json.Unmarshal(rpcResp.Result, out); err != nil {
		return fmt.Errorf("rpc %s: decode result: %w", method, err)
	}
	return nil
}

func (b *HTTPBackend) ChainID(ctx context.Context) (*big.Int, error) {
	var raw string
	if err := b.call(ctx, "eth_chainId", nil, &raw); err != nil {
		return nil, err
	}
	return hexutil.DecodeBig(raw)
}

func (b *HTTPBackend) SuggestGasPrice(ctx context.Context) (*big.Int, error) {
	var raw string
	if err := b.call(ctx, "eth_gasPrice", nil, &raw); err != nil {
		return nil, err
	}
	return hexutil.DecodeBig(raw)
}

type callObject struct {
	From string `json:"from,omitempty"`
	To   string `json:"to,omitempty"`
	Data string `json:"data,omitempty"`
}

func (b *HTTPBackend) EstimateGas(ctx context.Context, call ethereum.CallMsg) (uint64, error) {
	var raw string
	obj := callObject{Data: hexutil.Encode(call.Data)}
	if call.From != (ethcommon.Address{}) {
		obj.From = call.From.Hex()
	}
	if call.To != nil {
		obj.To = call.To.Hex()
	}
	if err := b.call(ctx, "eth_estimateGas", []any{obj, "latest"}, &raw); err != nil {
		return 0, err
	}
	return hexutil.DecodeUint64(raw)
}

func (b *HTTPBackend) PendingNonceAt(ctx context.Context, account ethcommon.Address) (uint64, error) {
	var raw string
	if err := b.call(ctx, "eth_getTransactionCount", []any{account.Hex(), "pending"}, &raw); err != nil {
		return 0, err
	}
	return hexutil.DecodeUint64(raw)
}

func (b *HTTPBackend) SendTransaction(ctx context.Context, tx *types.Transaction) error {
	raw, err := tx.MarshalBinary()
	if err != nil {
		return err
	}
	var hash string
	if err := b.call(ctx, "eth_sendRawTransaction", []any{hexutil.Encode(raw)}, &hash); err != nil {
		return err
	}
	return nil
}

type receiptJSON struct {
	TransactionHash string    `json:"transactionHash"`
	BlockNumber     string    `json:"blockNumber"`
	Status          *string   `json:"status,omitempty"`
	Root            string    `json:"root,omitempty"`
	GasUsed         string    `json:"gasUsed"`
	Logs            []logJSON `json:"logs"`
}

type logJSON struct {
	Address ethcommon.Address `json:"address"`
	Topics  []ethcommon.Hash  `json:"topics"`
	Data    string            `json:"data"`
}

func (b *HTTPBackend) TransactionReceipt(ctx context.Context, txHash ethcommon.Hash) (*types.Receipt, error) {
	var raw receiptJSON
	if err := b.call(ctx, "eth_getTransactionReceipt", []any{txHash.Hex()}, &raw); err != nil {
		return nil, err
	}
	receipt := &types.Receipt{
		TxHash:      txHash,
		BlockNumber: big.NewInt(0),
	}
	if raw.BlockNumber != "" {
		blockNumber, err := hexutil.DecodeUint64(raw.BlockNumber)
		if err != nil {
			return nil, err
		}
		receipt.BlockNumber = new(big.Int).SetUint64(blockNumber)
	}
	if raw.GasUsed != "" {
		gasUsed, err := hexutil.DecodeUint64(raw.GasUsed)
		if err != nil {
			return nil, err
		}
		receipt.GasUsed = gasUsed
	}
	if raw.Status != nil {
		status, err := hexutil.DecodeUint64(*raw.Status)
		if err != nil {
			return nil, err
		}
		receipt.Status = status
	} else if raw.Root != "" {
		receipt.Status = types.ReceiptStatusSuccessful
	}
	for _, entry := range raw.Logs {
		data, err := hexutil.Decode(entry.Data)
		if err != nil {
			return nil, err
		}
		receipt.Logs = append(receipt.Logs, &types.Log{
			Address: entry.Address,
			Topics:  entry.Topics,
			Data:    data,
		})
	}
	return receipt, nil
}

func (b *HTTPBackend) CallContract(ctx context.Context, call ethereum.CallMsg, blockNumber *big.Int) ([]byte, error) {
	obj := callObject{Data: hexutil.Encode(call.Data)}
	if call.From != (ethcommon.Address{}) {
		obj.From = call.From.Hex()
	}
	if call.To != nil {
		obj.To = call.To.Hex()
	}
	blockTag := "latest"
	if blockNumber != nil {
		blockTag = hexutil.EncodeBig(blockNumber)
	}
	var raw string
	if err := b.call(ctx, "eth_call", []any{obj, blockTag}, &raw); err != nil {
		return nil, err
	}
	return hexutil.Decode(raw)
}
