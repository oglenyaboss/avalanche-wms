package evmrunner

import (
	"context"
	"crypto/ecdsa"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ethereum/go-ethereum"
	ethcommon "github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"

	"bench/seminar/common"
)

const (
	DefaultSubmitTimeout = 15 * time.Second
	DefaultDrainTimeout  = 180 * time.Second

	GasPolicyAuto = "auto"
	GasPolicyZero = "zero"

	StatusApplied  = "applied"
	StatusRejected = "rejected"
	StatusTimeout  = "timeout"
	StatusError    = "error"

	ErrorReceiptTimeout    = "receipt_timeout"
	ErrorTxReverted        = "tx_reverted"
	ErrorSubmit            = "submit_error"
	ErrorDependencyFailed  = "dependency_failed"
	ErrorDependencyTimeout = "dependency_timeout"
	ErrorMissingLog        = "missing_action_log"
)

type Backend interface {
	ChainID(ctx context.Context) (*big.Int, error)
	SuggestGasPrice(ctx context.Context) (*big.Int, error)
	EstimateGas(ctx context.Context, call ethereum.CallMsg) (uint64, error)
	PendingNonceAt(ctx context.Context, account ethcommon.Address) (uint64, error)
	SendTransaction(ctx context.Context, tx *types.Transaction) error
	TransactionReceipt(ctx context.Context, txHash ethcommon.Hash) (*types.Receipt, error)
	CallContract(ctx context.Context, call ethereum.CallMsg, blockNumber *big.Int) ([]byte, error)
}

type Config struct {
	ChainID           *big.Int
	Registry          ethcommon.Address
	WMS               ethcommon.Address
	OwnerKey          *ecdsa.PrivateKey
	GasPolicy         string
	TraceDir          string
	OutDir            string
	SubmitTimeout     time.Duration
	DrainTimeout      time.Duration
	DurationMs        int64
	BootstrapAndProbe bool
	SkipBootstrap     bool
	// RetryNonceTooDistantWarmup is an explicit opt-in honored only on the
	// untimed warmup path: when the node definitively rejects a warmup
	// submission with the typed Besu nonce-distance error, resend the
	// identical signed envelope within the original submit budget.
	// Timed, bootstrap and probe submissions never retry.
	RetryNonceTooDistantWarmup bool
	PollInterval               time.Duration
	Workers                    int
	Now                        func() time.Time
}

type TraceStart struct {
	TraceStartTsMs int64 `json:"trace_start_ts_ms"`
	PID            int   `json:"pid"`
}

type ProbeOutcome struct {
	ActionID         string `json:"action_id"`
	Status           string `json:"status"`
	TxHash           string `json:"tx_hash,omitempty"`
	GasUsed          uint64 `json:"gas_used,omitempty"`
	RejectReason     uint8  `json:"reject_reason"`
	RejectReasonName string `json:"reject_reason_name,omitempty"`
	Error            string `json:"error,omitempty"`
}

type ProbeResult struct {
	OK             bool         `json:"ok"`
	ValidReceive   ProbeOutcome `json:"valid_receive"`
	InvalidReceive ProbeOutcome `json:"invalid_receive"`
	Error          string       `json:"error,omitempty"`
}

func (c *Config) normalize() {
	if c.GasPolicy == "" {
		c.GasPolicy = GasPolicyAuto
	}
	if c.SubmitTimeout <= 0 {
		c.SubmitTimeout = DefaultSubmitTimeout
	}
	if c.DrainTimeout <= 0 {
		c.DrainTimeout = DefaultDrainTimeout
	}
	if c.PollInterval <= 0 {
		c.PollInterval = 50 * time.Millisecond
	}
	if c.Workers <= 0 {
		c.Workers = 8
	}
	if c.Now == nil {
		c.Now = time.Now
	}
}

type runner struct {
	cfg     Config
	backend Backend
	chainID *big.Int
	owner   ethcommon.Address

	sendMu      sync.Mutex
	nonce       uint64
	nonceSeeded bool

	warmupMu     sync.Mutex
	warmupCancel context.CancelFunc
	warmupTerm   string
}

func Run(ctx context.Context, cfg Config, backend Backend) error {
	if backend == nil {
		return fmt.Errorf("evmrunner: backend is nil")
	}
	if cfg.BootstrapAndProbe && cfg.SkipBootstrap {
		return fmt.Errorf("evmrunner: --bootstrap-and-probe and --skip-bootstrap are mutually exclusive")
	}
	cfg.normalize()
	if cfg.OwnerKey == nil || cfg.OwnerKey.D == nil {
		return fmt.Errorf("evmrunner: owner key is required")
	}
	if cfg.Registry == (ethcommon.Address{}) {
		return fmt.Errorf("evmrunner: registry address is required")
	}
	if cfg.WMS == (ethcommon.Address{}) {
		return fmt.Errorf("evmrunner: wms address is required")
	}
	if cfg.TraceDir == "" {
		return fmt.Errorf("evmrunner: trace dir is required")
	}
	if cfg.OutDir == "" {
		return fmt.Errorf("evmrunner: out dir is required")
	}
	if cfg.GasPolicy != GasPolicyAuto && cfg.GasPolicy != GasPolicyZero {
		return fmt.Errorf("evmrunner: unknown gas policy %q (want auto|zero)", cfg.GasPolicy)
	}
	r := &runner{cfg: cfg, backend: backend, owner: crypto.PubkeyToAddress(cfg.OwnerKey.PublicKey)}
	chainCtx, chainCancel := context.WithTimeout(ctx, cfg.SubmitTimeout)
	defer chainCancel()
	chainID, err := backend.ChainID(chainCtx)
	if err != nil {
		return fmt.Errorf("evmrunner: eth_chainId: %w", err)
	}
	if chainID == nil {
		return fmt.Errorf("evmrunner: eth_chainId returned nil")
	}
	if cfg.ChainID != nil && chainID.Cmp(cfg.ChainID) != 0 {
		return fmt.Errorf("evmrunner: chain id mismatch: rpc=%s want=%s", chainID.String(), cfg.ChainID.String())
	}
	r.chainID = chainID
	if err := os.MkdirAll(cfg.OutDir, 0o755); err != nil {
		return err
	}
	if cfg.BootstrapAndProbe {
		return r.bootstrapAndProbe(ctx)
	}
	return r.replay(ctx)
}

func (r *runner) nowMs() int64 {
	return r.cfg.Now().UnixMilli()
}

func (r *runner) withTimeout(parent context.Context, d time.Duration) (context.Context, context.CancelFunc) {
	if d <= 0 {
		d = r.cfg.DrainTimeout
	}
	return context.WithTimeout(parent, d)
}

func ApplyActionsGasFloor(actions []common.TraceAction) uint64 {
	floor := uint64(21000)
	for _, action := range actions {
		floor += 70000
		perItem := uint64(9000)
		if action.ActionType == common.ActionReceive {
			perItem = 28000
		}
		floor += perItem * uint64(len(action.ItemIDs))
	}
	return floor
}

func KeyActionsGasFloor(n int) uint64 {
	return 21000 + uint64(n)*135000
}

func RegisterOrganizationGasFloor() uint64 {
	return 21000 + 135000
}

// Submission seams, used only to classify warmup diagnostics into an
// allowlisted operation name. Their texts preserve the historical
// "<seam> for <label>: <err>" wrapping for other callers.
var (
	errSeamNonceSeed  = errors.New("nonce")
	errSeamGasPrice   = errors.New("gas price")
	errSeamEstimate   = errors.New("estimate gas")
	errSeamSign       = errors.New("sign tx")
	errSeamSend       = errors.New("send tx")
	errNonceExhausted = errors.New("nonce_too_distant_exhausted")
)

const besuNonceTooDistantCode = -32000
const besuNonceTooDistantMessage = "Transaction nonce is too distant from current sender nonce"

// isExactNonceTooDistant matches only the typed JSON-RPC rejection the
// Besu node returned: code -32000 with the exact observed message. RPC
// data, transport bodies, other codes and formatted error text never
// qualify, because none of them prove this submission was rejected.
func isExactNonceTooDistant(err error) bool {
	var rpcErr *rpcErrorBody
	if err == nil || !errors.As(err, &rpcErr) || rpcErr == nil {
		return false
	}
	return rpcErr.Code == besuNonceTooDistantCode && rpcErr.Message == besuNonceTooDistantMessage
}

// safeSendCause renders a warmup diagnostic from allowlisted local
// identifiers only: a fixed operation name, numeric RPC code and the
// local exhausted cause. Backend message/body/data text is never emitted.
func safeSendCause(err error) string {
	op := "send_tx"
	switch {
	case errors.Is(err, errSeamNonceSeed):
		op = "nonce_seed"
	case errors.Is(err, errSeamGasPrice):
		op = "gas_price"
	case errors.Is(err, errSeamEstimate):
		op = "estimate_gas"
	case errors.Is(err, errSeamSign):
		op = "sign_tx"
	}
	s := "operation=" + op
	var rpcErr *rpcErrorBody
	if errors.As(err, &rpcErr) && rpcErr != nil {
		s += fmt.Sprintf(" rpc_code=%d", rpcErr.Code)
	}
	if errors.Is(err, errNonceExhausted) {
		if !strings.Contains(s, "rpc_code=") {
			s += fmt.Sprintf(" rpc_code=%d", besuNonceTooDistantCode)
		}
		s += " cause=nonce_too_distant_exhausted"
	}
	return s
}

func (r *runner) send(ctx context.Context, to ethcommon.Address, data []byte, minGas uint64, label string) (ethcommon.Hash, int64, error) {
	return r.sendInternal(ctx, to, data, minGas, label, false)
}

func (r *runner) sendInternal(ctx context.Context, to ethcommon.Address, data []byte, minGas uint64, label string, allowNonceRetry bool) (ethcommon.Hash, int64, error) {
	r.sendMu.Lock()
	defer r.sendMu.Unlock()

	callCtx, cancel := r.withTimeout(ctx, r.cfg.SubmitTimeout)
	defer cancel()
	if err := callCtx.Err(); err != nil {
		return ethcommon.Hash{}, 0, fmt.Errorf("%w for %s: %w", errSeamSend, label, err)
	}

	if !r.nonceSeeded {
		nonce, err := r.backend.PendingNonceAt(callCtx, r.owner)
		if err != nil {
			return ethcommon.Hash{}, 0, fmt.Errorf("%w for %s: %w", errSeamNonceSeed, label, err)
		}
		r.nonce = nonce
		r.nonceSeeded = true
	}
	nonce := r.nonce

	var gasPrice *big.Int
	if r.cfg.GasPolicy == GasPolicyZero {
		gasPrice = big.NewInt(0)
	} else {
		suggested, err := r.backend.SuggestGasPrice(callCtx)
		if err != nil {
			return ethcommon.Hash{}, 0, fmt.Errorf("%w for %s: %w", errSeamGasPrice, label, err)
		}
		if suggested == nil || suggested.Sign() < 0 {
			return ethcommon.Hash{}, 0, fmt.Errorf("%w for %s: invalid suggested price", errSeamGasPrice, label)
		}
		gasPrice = new(big.Int).Mul(suggested, big.NewInt(3))
		if gasPrice.Sign() == 0 {
			gasPrice = big.NewInt(1)
		}
	}

	gasLimit, err := r.backend.EstimateGas(callCtx, ethereum.CallMsg{
		From: r.owner,
		To:   &to,
		Data: data,
	})
	if err != nil {
		return ethcommon.Hash{}, 0, fmt.Errorf("%w for %s: %w", errSeamEstimate, label, err)
	}
	gasLimit = gasLimit * 3 / 2
	if gasLimit < minGas {
		gasLimit = minGas
	}

	tx := types.NewTransaction(nonce, to, big.NewInt(0), gasLimit, gasPrice, data)
	signed, err := types.SignTx(tx, types.NewEIP155Signer(r.chainID), r.cfg.OwnerKey)
	if err != nil {
		return ethcommon.Hash{}, 0, fmt.Errorf("%w for %s: %w", errSeamSign, label, err)
	}
	// One submit context covers estimation through any allowed retry; no
	// attempt gets a fresh deadline. Only the opt-in warmup path resends,
	// and only after the exact typed Besu rejection above, which proves
	// the pool refused this envelope (it was not accepted). The identical
	// signed bytes are resent, the nonce is not advanced until an attempt
	// is accepted, and no different envelope is ever created. Every other
	// error keeps the original single-attempt reconcile behavior.
	submitTsMs := r.nowMs()
	backoff := r.cfg.PollInterval
	if backoff <= 0 {
		backoff = 50 * time.Millisecond
	}
	for {
		sendErr := r.backend.SendTransaction(callCtx, signed)
		if sendErr == nil {
			r.nonce++
			return signed.Hash(), submitTsMs, nil
		}
		if !allowNonceRetry || !isExactNonceTooDistant(sendErr) {
			r.reconcileAfterSendError(ctx, nonce, sendErr)
			return signed.Hash(), submitTsMs, fmt.Errorf("%w for %s: %w", errSeamSend, label, sendErr)
		}
		select {
		case <-callCtx.Done():
			return signed.Hash(), 0, fmt.Errorf("%w: operation=send_tx rpc_code=%d cause=nonce_too_distant_exhausted", errNonceExhausted, besuNonceTooDistantCode)
		case <-time.After(backoff):
		}
		backoff *= 2
		if backoff > time.Second {
			backoff = time.Second
		}
	}
}

func (r *runner) reconcileAfterSendError(parent context.Context, attempted uint64, sendErr error) {
	msg := strings.ToLower(sendErr.Error())
	ctx, cancel := r.withTimeout(parent, r.cfg.SubmitTimeout)
	defer cancel()
	if strings.Contains(msg, "nonce too low") {
		if pending, err := r.backend.PendingNonceAt(ctx, r.owner); err == nil {
			r.nonce = pending
			r.nonceSeeded = true
		}
		return
	}
	if strings.Contains(msg, "already known") {
		if r.nonce == attempted {
			r.nonce = attempted + 1
		}
		return
	}
	if pending, err := r.backend.PendingNonceAt(ctx, r.owner); err == nil && pending > attempted {
		r.nonce = pending
		r.nonceSeeded = true
	}
}

func (r *runner) waitReceipt(ctx context.Context, txHash ethcommon.Hash, timeout time.Duration) (*types.Receipt, error) {
	return r.waitReceiptPooled(ctx, txHash, timeout, nil)
}

func (r *runner) waitReceiptPooled(ctx context.Context, txHash ethcommon.Hash, timeout time.Duration, sem chan struct{}) (*types.Receipt, error) {
	wctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	attemptBound := 4 * r.cfg.PollInterval
	if attemptBound < time.Second {
		attemptBound = time.Second
	}
	if attemptBound > 5*time.Second {
		attemptBound = 5 * time.Second
	}
	var lastErr error
	for {
		if sem != nil {
			select {
			case sem <- struct{}{}:
			case <-wctx.Done():
				return nil, fmt.Errorf("receipt timeout for %s: %w (last error: %v)", txHash.Hex(), context.DeadlineExceeded, lastErr)
			}
		}
		attemptCtx, attemptCancel := context.WithTimeout(wctx, attemptBound)
		receipt, err := r.backend.TransactionReceipt(attemptCtx, txHash)
		attemptCancel()
		if sem != nil {
			<-sem
		}
		if err == nil {
			return receipt, nil
		}
		lastErr = err
		if wctx.Err() != nil {
			return nil, fmt.Errorf("receipt timeout for %s: %w (last error: %v)", txHash.Hex(), context.DeadlineExceeded, lastErr)
		}
		if errors.Is(err, ethereum.NotFound) {
			lastErr = nil
		}
		select {
		case <-wctx.Done():
			return nil, fmt.Errorf("receipt timeout for %s: %w (last error: %v)", txHash.Hex(), context.DeadlineExceeded, lastErr)
		case <-time.After(r.cfg.PollInterval):
		}
	}
}

func (r *runner) callGetKey(ctx context.Context, keyID [32]byte) (common.GetKeyResult, error) {
	data, err := common.PackGetKey(keyID)
	if err != nil {
		return common.GetKeyResult{}, err
	}
	callCtx, cancel := r.withTimeout(ctx, r.cfg.SubmitTimeout)
	defer cancel()
	out, err := r.backend.CallContract(callCtx, ethereum.CallMsg{
		To:   &r.cfg.Registry,
		Data: data,
	}, nil)
	if err != nil {
		return common.GetKeyResult{}, fmt.Errorf("eth_call getKey(%s): %w", common.Hex32(keyID), err)
	}
	result, err := common.UnpackGetKey(out)
	if err != nil {
		return common.GetKeyResult{}, fmt.Errorf("decode getKey(%s): %w", common.Hex32(keyID), err)
	}
	return result, nil
}

func (r *runner) verifyKeys(ctx context.Context, keys []common.PublicKey, orgID string, stage string) error {
	orgBytes, err := common.ParseUUID(orgID)
	if err != nil {
		return fmt.Errorf("parse org_id: %w", err)
	}
	for _, key := range keys {
		keyID, err := common.ParseHex32(key.KeyID)
		if err != nil {
			return fmt.Errorf("parse key_id for %s: %w", key.Label, err)
		}
		got, err := r.callGetKey(ctx, keyID)
		if err != nil {
			return fmt.Errorf("%s: %w", stage, err)
		}
		if !got.Active {
			return fmt.Errorf("%s: key %s (%s) is not active", stage, key.Label, key.KeyID)
		}
		if got.OrgId != orgBytes {
			return fmt.Errorf("%s: key %s org mismatch: got %s want %s", stage, key.Label, common.FormatUUID(got.OrgId), orgID)
		}
		wantQx, err := common.ParseHex32(key.Qx)
		if err != nil {
			return fmt.Errorf("parse qx for %s: %w", key.Label, err)
		}
		wantQy, err := common.ParseHex32(key.Qy)
		if err != nil {
			return fmt.Errorf("parse qy for %s: %w", key.Label, err)
		}
		if got.Qx != wantQx || got.Qy != wantQy {
			return fmt.Errorf("%s: key %s coordinates mismatch", stage, key.Label)
		}
	}
	return nil
}

func loadBootstrap(traceDir string) (common.BootstrapFixture, error) {
	var fixture common.BootstrapFixture
	data, err := os.ReadFile(filepath.Join(traceDir, "bootstrap.json"))
	if err != nil {
		return fixture, err
	}
	if err := json.Unmarshal(data, &fixture); err != nil {
		return fixture, fmt.Errorf("parse bootstrap.json: %w", err)
	}
	return fixture, nil
}

func loadProbes(traceDir string) (common.ProbeFixtures, error) {
	var probes common.ProbeFixtures
	data, err := os.ReadFile(filepath.Join(traceDir, "probes.json"))
	if err != nil {
		return probes, err
	}
	if err := json.Unmarshal(data, &probes); err != nil {
		return probes, fmt.Errorf("parse probes.json: %w", err)
	}
	return probes, nil
}

func loadTraceFile(path string) ([]common.TraceAction, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var out []common.TraceAction
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		var action common.TraceAction
		if err := json.Unmarshal([]byte(line), &action); err != nil {
			return nil, fmt.Errorf("parse %s: %w", path, err)
		}
		out = append(out, action)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Seq < out[j].Seq })
	return out, nil
}

func writeFileAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmpPath := filepath.Join(dir, "."+filepath.Base(path)+fmt.Sprintf(".tmp-%d", os.Getpid()))
	if err := os.WriteFile(tmpPath, data, 0o644); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}

func (r *runner) checkOwner(fixture common.BootstrapFixture) error {
	if fixture.OwnerAddress == "" {
		return nil
	}
	want := ethcommon.HexToAddress(fixture.OwnerAddress)
	if want != r.owner {
		return fmt.Errorf("owner seed mismatch: derived %s want bootstrap owner %s", r.owner.Hex(), want.Hex())
	}
	return nil
}

func (r *runner) bootstrapAndProbe(ctx context.Context) error {
	fixture, err := loadBootstrap(r.cfg.TraceDir)
	if err != nil {
		return fmt.Errorf("load bootstrap.json: %w", err)
	}
	probes, err := loadProbes(r.cfg.TraceDir)
	if err != nil {
		return fmt.Errorf("load probes.json: %w", err)
	}
	if err := r.checkOwner(fixture); err != nil {
		return err
	}

	orgID, err := common.ParseUUID(fixture.OrgID)
	if err != nil {
		return fmt.Errorf("parse org_id: %w", err)
	}
	adminQx, err := common.ParseHex32(fixture.AdminKey.Qx)
	if err != nil {
		return fmt.Errorf("parse admin qx: %w", err)
	}
	adminQy, err := common.ParseHex32(fixture.AdminKey.Qy)
	if err != nil {
		return fmt.Errorf("parse admin qy: %w", err)
	}
	registerData, err := common.PackRegisterOrganization(orgID, fixture.OrgName, adminQx, adminQy)
	if err != nil {
		return fmt.Errorf("pack registerOrganization: %w", err)
	}
	registerHash, _, err := r.send(ctx, r.cfg.Registry, registerData, RegisterOrganizationGasFloor(), "registerOrganization")
	if err != nil {
		return err
	}
	receipt, err := r.waitReceipt(ctx, registerHash, r.cfg.DrainTimeout)
	if err != nil {
		return fmt.Errorf("registerOrganization: %w", err)
	}
	if receipt.Status != types.ReceiptStatusSuccessful {
		return fmt.Errorf("registerOrganization tx %s reverted (status=0)", registerHash.Hex())
	}

	keyData, err := common.PackApplyKeyActionsFromBootstrap(fixture.KeyRegisterActions)
	if err != nil {
		return fmt.Errorf("pack applyKeyActions: %w", err)
	}
	keyHash, _, err := r.send(ctx, r.cfg.Registry, keyData, KeyActionsGasFloor(len(fixture.KeyRegisterActions)), "applyKeyActions")
	if err != nil {
		return err
	}
	keyReceipt, err := r.waitReceipt(ctx, keyHash, r.cfg.DrainTimeout)
	if err != nil {
		return fmt.Errorf("applyKeyActions: %w", err)
	}
	if keyReceipt.Status != types.ReceiptStatusSuccessful {
		return fmt.Errorf("applyKeyActions tx %s reverted (status=0)", keyHash.Hex())
	}
	if rejected, reason := findRejected(keyReceipt, r.cfg.Registry, r.cfg.WMS, keyRegisterActionIDs(fixture)); rejected != "" {
		return fmt.Errorf("applyKeyActions rejected action %s reason=%d (%s)", rejected, reason, common.RejectReasonName(reason))
	}

	verifyList := append(append([]common.PublicKey{}, fixture.OperatorKeys...), fixture.ProbeKey)
	if len(verifyList) != 5 {
		return fmt.Errorf("bootstrap: want 4 operator keys + probe key, got %d keys", len(verifyList))
	}
	if err := r.verifyKeys(ctx, verifyList, fixture.OrgID, "bootstrap getKey check"); err != nil {
		return err
	}

	result := ProbeResult{}
	validOutcome, validErr := r.runProbe(ctx, probes.ValidReceive, true)
	result.ValidReceive = validOutcome
	if validErr != nil {
		result.Error = validErr.Error()
		_ = writeProbeResult(r.cfg.OutDir, result)
		return validErr
	}
	invalidOutcome, invalidErr := r.runProbe(ctx, probes.InvalidReceive, false)
	result.InvalidReceive = invalidOutcome
	if invalidErr != nil {
		result.Error = invalidErr.Error()
		_ = writeProbeResult(r.cfg.OutDir, result)
		return invalidErr
	}
	result.OK = true
	if err := writeProbeResult(r.cfg.OutDir, result); err != nil {
		return err
	}
	return nil
}

func keyRegisterActionIDs(fixture common.BootstrapFixture) map[string]bool {
	ids := map[string]bool{}
	for _, a := range fixture.KeyRegisterActions {
		ids[a.ActionID] = true
	}
	return ids
}

func writeProbeResult(outDir string, result ProbeResult) error {
	data, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return writeFileAtomic(filepath.Join(outDir, "probe-result.json"), data)
}

func findRejected(receipt *types.Receipt, registryAddr, wmsAddr ethcommon.Address, actionIDs map[string]bool) (string, uint8) {
	for _, lg := range receipt.Logs {
		decoded, err := common.DecodeLog(wmsAddr, registryAddr, *lg)
		if err != nil || decoded.Kind != "ActionRejected" {
			continue
		}
		id := common.FormatUUID(decoded.ActionID)
		if actionIDs == nil || actionIDs[id] {
			return id, decoded.Reason
		}
	}
	return "", 0
}

func (r *runner) runProbe(ctx context.Context, action common.TraceAction, expectApplied bool) (ProbeOutcome, error) {
	outcome := ProbeOutcome{ActionID: action.ActionID}
	data, err := common.PackApplyActionsFromTrace([]common.TraceAction{action})
	if err != nil {
		outcome.Status = StatusError
		outcome.Error = err.Error()
		return outcome, fmt.Errorf("probe %s pack: %w", action.ActionID, err)
	}
	label := "probe applyActions " + action.ActionID
	txHash, _, err := r.send(ctx, r.cfg.WMS, data, ApplyActionsGasFloor([]common.TraceAction{action}), label)
	if err != nil {
		outcome.Status = StatusError
		outcome.Error = err.Error()
		return outcome, fmt.Errorf("probe %s: %w", action.ActionID, err)
	}
	outcome.TxHash = txHash.Hex()
	receipt, err := r.waitReceipt(ctx, txHash, r.cfg.DrainTimeout)
	if err != nil {
		outcome.Status = StatusTimeout
		outcome.Error = err.Error()
		return outcome, fmt.Errorf("probe %s: %w", action.ActionID, err)
	}
	outcome.GasUsed = receipt.GasUsed
	if receipt.Status != types.ReceiptStatusSuccessful {
		outcome.Status = StatusError
		outcome.ErrorCodeTxReverted()
		return outcome, fmt.Errorf("probe %s tx %s reverted (status=0)", action.ActionID, txHash.Hex())
	}
	for _, lg := range receipt.Logs {
		decoded, derr := common.DecodeLog(r.cfg.WMS, r.cfg.Registry, *lg)
		if derr != nil {
			continue
		}
		if common.FormatUUID(decoded.ActionID) != action.ActionID {
			continue
		}
		switch decoded.Kind {
		case "ActionApplied":
			outcome.Status = StatusApplied
			if expectApplied {
				return outcome, nil
			}
			outcome.Error = "probe expected rejection but action was applied"
			return outcome, fmt.Errorf("probe %s: %s", action.ActionID, outcome.Error)
		case "ActionRejected":
			outcome.Status = StatusRejected
			outcome.RejectReason = decoded.Reason
			outcome.RejectReasonName = common.RejectReasonName(decoded.Reason)
			if !expectApplied {
				if decoded.Reason != common.RejectReasonBadSignature {
					outcome.Error = fmt.Sprintf("probe expected BadSignature(3), got reason %d (%s)", decoded.Reason, outcome.RejectReasonName)
					return outcome, fmt.Errorf("probe %s: %s", action.ActionID, outcome.Error)
				}
				return outcome, nil
			}
			outcome.Error = fmt.Sprintf("probe expected applied, got rejected reason %d (%s)", decoded.Reason, outcome.RejectReasonName)
			return outcome, fmt.Errorf("probe %s: %s", action.ActionID, outcome.Error)
		}
	}
	outcome.Status = StatusError
	outcome.Error = ErrorMissingLog
	return outcome, fmt.Errorf("probe %s: missing ActionApplied/ActionRejected log", action.ActionID)
}

func (o *ProbeOutcome) ErrorCodeTxReverted() {
	o.Error = ErrorTxReverted
}

type slot struct {
	mu        sync.Mutex
	done      bool
	event     common.RawEvent
	detail    string
	doneCh    chan struct{}
	submitMs  int64
	txHash    string
	submitted bool
}

type outcomeRegistry struct {
	mu       sync.Mutex
	slots    map[string]*slot
	statuses map[string]string
	order    []string
}

func newOutcomeRegistry(actions []common.TraceAction) *outcomeRegistry {
	reg := &outcomeRegistry{
		slots:    map[string]*slot{},
		statuses: map[string]string{},
	}
	for _, action := range actions {
		reg.slots[action.ActionID] = &slot{doneCh: make(chan struct{})}
		reg.order = append(reg.order, action.ActionID)
	}
	return reg
}

func (reg *outcomeRegistry) finalize(actionID string, ev common.RawEvent) {
	reg.finalizeDetail(actionID, ev, "")
}

func (reg *outcomeRegistry) finalizeDetail(actionID string, ev common.RawEvent, detail string) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return
	}
	s.mu.Lock()
	if s.done {
		s.mu.Unlock()
		return
	}
	s.done = true
	s.event = ev
	s.detail = sanitizeDetail(detail)
	s.mu.Unlock()
	reg.mu.Lock()
	reg.statuses[actionID] = ev.Status
	reg.mu.Unlock()
	close(s.doneCh)
}

func sanitizeDetail(s string) string {
	s = strings.Map(func(r rune) rune {
		if r == '\n' || r == '\r' || r == '\t' {
			return ' '
		}
		if r < 0x20 {
			return -1
		}
		return r
	}, s)
	s = strings.TrimSpace(s)
	if rs := []rune(s); len(rs) > 320 {
		s = string(rs[:320]) + "..."
	}
	return s
}

func (reg *outcomeRegistry) detailOf(actionID string) string {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return ""
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.detail
}

func (reg *outcomeRegistry) isFinal(actionID string) bool {
	reg.mu.Lock()
	defer reg.mu.Unlock()
	_, ok := reg.statuses[actionID]
	return ok
}

func (reg *outcomeRegistry) markExternal(actionID string, status string) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	if !ok {
		s = &slot{doneCh: make(chan struct{})}
		reg.slots[actionID] = s
	}
	reg.statuses[actionID] = status
	reg.mu.Unlock()
	s.mu.Lock()
	already := s.done
	s.done = true
	s.mu.Unlock()
	if !already {
		close(s.doneCh)
	}
}

func (reg *outcomeRegistry) waitFinal(ctx context.Context, actionID string) (string, bool) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return "", false
	}
	select {
	case <-s.doneCh:
		reg.mu.Lock()
		defer reg.mu.Unlock()
		return reg.statuses[actionID], true
	case <-ctx.Done():
		return "", false
	}
}

func (reg *outcomeRegistry) hasSlot(actionID string) bool {
	reg.mu.Lock()
	defer reg.mu.Unlock()
	_, ok := reg.slots[actionID]
	return ok
}

func (reg *outcomeRegistry) recordSubmission(actionID string, submitMs int64, txHash string) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return
	}
	s.mu.Lock()
	s.submitMs = submitMs
	s.txHash = txHash
	s.submitted = true
	s.mu.Unlock()
}

func (reg *outcomeRegistry) submission(actionID string) (int64, string, bool) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return 0, "", false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.submitMs, s.txHash, s.submitted
}

func windowDurationMs(cfgDurationMs int64, timed []common.TraceAction) int64 {
	if cfgDurationMs > 0 {
		return cfgDurationMs
	}
	seen := map[int64]bool{}
	var offsets []int64
	for _, action := range timed {
		off := action.ScheduledOffsetMs
		if off < 0 || seen[off] {
			continue
		}
		seen[off] = true
		offsets = append(offsets, off)
	}
	if len(offsets) == 0 {
		return 0
	}
	sort.Slice(offsets, func(i, j int) bool { return offsets[i] < offsets[j] })
	maxOffset := offsets[len(offsets)-1]
	if len(offsets) < 2 {
		return maxOffset
	}
	minGap := int64(-1)
	for i := 1; i < len(offsets); i++ {
		gap := offsets[i] - offsets[i-1]
		if gap > 0 && (minGap < 0 || gap < minGap) {
			minGap = gap
		}
	}
	if minGap <= 0 {
		return maxOffset
	}
	return maxOffset + minGap
}

func (reg *outcomeRegistry) finalizeUnfinished(makeEvent func(action common.TraceAction) common.RawEvent, actions []common.TraceAction) {
	for _, action := range actions {
		reg.mu.Lock()
		_, done := reg.statuses[action.ActionID]
		reg.mu.Unlock()
		if !done {
			reg.finalize(action.ActionID, makeEvent(action))
		}
	}
}

func (r *runner) replay(ctx context.Context) error {
	fixture, err := loadBootstrap(r.cfg.TraceDir)
	if err != nil {
		return fmt.Errorf("load bootstrap.json: %w", err)
	}
	if err := r.checkOwner(fixture); err != nil {
		return err
	}
	if err := r.verifyKeys(ctx, fixture.OperatorKeys, fixture.OrgID, "pre-trace getKey check"); err != nil {
		return err
	}
	warmup, err := loadTraceFile(filepath.Join(r.cfg.TraceDir, "warmup.jsonl"))
	if err != nil {
		return fmt.Errorf("load warmup.jsonl: %w", err)
	}
	timed, err := loadTraceFile(filepath.Join(r.cfg.TraceDir, "trace.jsonl"))
	if err != nil {
		return fmt.Errorf("load trace.jsonl: %w", err)
	}

	warmupStatuses, err := r.runWarmup(ctx, warmup)
	if err != nil {
		return err
	}

	startTime := r.cfg.Now()
	traceStartMs := startTime.UnixMilli()
	start := TraceStart{TraceStartTsMs: traceStartMs, PID: os.Getpid()}
	startData, err := json.Marshal(start)
	if err != nil {
		return err
	}
	startData = append(startData, '\n')
	if err := writeFileAtomic(filepath.Join(r.cfg.OutDir, "trace-start.json"), startData); err != nil {
		return fmt.Errorf("write trace-start.json: %w", err)
	}

	reg := newOutcomeRegistry(timed)
	for _, action := range warmup {
		reg.markExternal(action.ActionID, warmupStatuses[action.ActionID])
	}
	windowDurMs := windowDurationMs(r.cfg.DurationMs, timed)
	windowEndMs := traceStartMs + windowDurMs
	drainDeadline := startTime.Add(time.Duration(windowDurMs)*time.Millisecond + r.cfg.DrainTimeout)
	runCtx, cancel := context.WithDeadline(ctx, drainDeadline)
	defer cancel()

	sem := make(chan struct{}, r.cfg.Workers)
	var wg sync.WaitGroup
	for i := range timed {
		action := timed[i]
		wg.Add(1)
		go func() {
			defer wg.Done()
			r.runTimedAction(runCtx, reg, action, traceStartMs, windowEndMs, sem)
		}()
	}

	doneCh := make(chan struct{})
	go func() {
		wg.Wait()
		close(doneCh)
	}()
	select {
	case <-doneCh:
	case <-runCtx.Done():
		reg.finalizeUnfinished(func(action common.TraceAction) common.RawEvent {
			now := r.nowMs()
			submitMs, txHash, submitted := reg.submission(action.ActionID)
			if !submitted {
				submitMs = 0
				txHash = ""
			}
			return baseEvent(action, submitMs, now, StatusTimeout, ErrorReceiptTimeout, txHash, 0, traceStartMs, windowEndMs)
		}, timed)
	}
	<-doneCh

	var events []common.RawEvent
	for _, action := range timed {
		reg.mu.Lock()
		s := reg.slots[action.ActionID]
		reg.mu.Unlock()
		s.mu.Lock()
		events = append(events, s.event)
		s.mu.Unlock()
	}
	var buf strings.Builder
	enc := json.NewEncoder(&buf)
	for _, ev := range events {
		if err := enc.Encode(ev); err != nil {
			return err
		}
	}
	if err := writeFileAtomic(filepath.Join(r.cfg.OutDir, "raw-events.jsonl"), []byte(buf.String())); err != nil {
		return fmt.Errorf("write raw-events.jsonl: %w", err)
	}
	return nil
}

func baseEvent(action common.TraceAction, submitMs, observeMs int64, status, errorCode, txHash string, blockNumber int64, traceStartMs, windowEndMs int64) common.RawEvent {
	ev := common.RawEvent{
		SchemaVersion:     common.SchemaVersion,
		ActionID:          action.ActionID,
		ActionType:        action.ActionType,
		Phase:             common.PhaseTimed,
		ScheduledOffsetMs: action.ScheduledOffsetMs,
		SubmitTsMs:        submitMs,
		ObserveTsMs:       observeMs,
		TxHash:            txHash,
		BlockNumber:       blockNumber,
		Status:            status,
		ErrorCode:         errorCode,
		Window:            "pre",
	}
	if windowEndMs > 0 && observeMs >= windowEndMs {
		ev.Window = "drain"
	}
	if observeMs > 0 && submitMs > 0 {
		ev.ConfirmLatencyMs = observeMs - submitMs
	}
	if observeMs > 0 && traceStartMs > 0 {
		ev.E2EFromScheduleMs = observeMs - (traceStartMs + action.ScheduledOffsetMs)
	}
	return ev
}

func (r *runner) runWarmup(ctx context.Context, warmup []common.TraceAction) (map[string]string, error) {
	seqByID := map[string]int64{}
	for _, action := range warmup {
		if _, dup := seqByID[action.ActionID]; dup {
			return nil, fmt.Errorf("warmup seq=%d %s: duplicate action_id", action.Seq, action.ActionID)
		}
		seqByID[action.ActionID] = action.Seq
	}
	for _, action := range warmup {
		if action.DependsOnActionID == "" {
			continue
		}
		depSeq, ok := seqByID[action.DependsOnActionID]
		if !ok {
			return nil, fmt.Errorf("warmup seq=%d %s: dependency %s is not a known warmup action", action.Seq, action.ActionID, action.DependsOnActionID)
		}
		if depSeq >= action.Seq {
			return nil, fmt.Errorf("warmup seq=%d %s: dependency %s is not an earlier warmup action", action.Seq, action.ActionID, action.DependsOnActionID)
		}
	}
	reg := newOutcomeRegistry(warmup)
	// Terminal exhaustion of the opt-in warmup retry cancels queued
	// warmup work so reap stays within roughly one submit budget instead
	// of one budget per queued action; the originating diagnostic is
	// returned ahead of any cascade it caused.
	wctx, cancel := context.WithCancel(ctx)
	defer cancel()
	r.warmupMu.Lock()
	r.warmupCancel = cancel
	r.warmupMu.Unlock()
	defer func() {
		r.warmupMu.Lock()
		r.warmupCancel = nil
		r.warmupMu.Unlock()
	}()
	sem := make(chan struct{}, r.cfg.Workers)
	var wg sync.WaitGroup
	for i := range warmup {
		action := warmup[i]
		wg.Add(1)
		go func() {
			defer wg.Done()
			r.runWarmupAction(wctx, reg, action, sem)
		}()
	}
	wg.Wait()
	statuses := map[string]string{}
	for _, action := range warmup {
		status, _ := reg.statusOf(action.ActionID)
		statuses[action.ActionID] = status
	}
	r.warmupMu.Lock()
	term := r.warmupTerm
	r.warmupMu.Unlock()
	if term != "" {
		return statuses, errors.New(term)
	}
	for _, action := range warmup {
		if statuses[action.ActionID] != StatusApplied {
			return statuses, warmupFailureError(reg, action)
		}
	}
	return statuses, nil
}

// recordTerminalWarmup stores the first terminal warmup diagnostic and
// cancels queued warmup work. Later cascades never overwrite it.
func (r *runner) recordTerminalWarmup(diag string) {
	r.warmupMu.Lock()
	if r.warmupTerm == "" {
		r.warmupTerm = diag
	}
	cancel := r.warmupCancel
	r.warmupMu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func warmupFailureError(reg *outcomeRegistry, action common.TraceAction) error {
	reg.mu.Lock()
	s := reg.slots[action.ActionID]
	reg.mu.Unlock()
	ev := common.RawEvent{}
	if s != nil {
		s.mu.Lock()
		ev = s.event
		s.mu.Unlock()
	}
	var b strings.Builder
	fmt.Fprintf(&b, "warmup seq=%d %s finished with status %q", action.Seq, action.ActionID, ev.Status)
	if ev.ErrorCode != "" {
		fmt.Fprintf(&b, " error_code=%q", ev.ErrorCode)
	}
	if ev.RejectReason != 0 {
		fmt.Fprintf(&b, " reject_reason=%d (%s)", ev.RejectReason, common.RejectReasonName(ev.RejectReason))
	}
	if ev.TxHash != "" {
		fmt.Fprintf(&b, " tx_hash=%s", ev.TxHash)
	}
	if detail := reg.detailOf(action.ActionID); detail != "" {
		fmt.Fprintf(&b, " error=%q", detail)
	}
	return errors.New(b.String())
}

func (reg *outcomeRegistry) statusOf(actionID string) (string, bool) {
	reg.mu.Lock()
	defer reg.mu.Unlock()
	status, ok := reg.statuses[actionID]
	return status, ok
}

func warmupEvent(action common.TraceAction, status string) common.RawEvent {
	return common.RawEvent{
		SchemaVersion: common.SchemaVersion,
		ActionID:      action.ActionID,
		ActionType:    action.ActionType,
		Phase:         common.PhaseWarmup,
		Status:        status,
	}
}

func warmupFailEvent(action common.TraceAction, status, code, txHash string) common.RawEvent {
	ev := warmupEvent(action, status)
	ev.ErrorCode = code
	ev.TxHash = txHash
	return ev
}

func (r *runner) runWarmupAction(ctx context.Context, reg *outcomeRegistry, action common.TraceAction, sem chan struct{}) {
	if action.DependsOnActionID != "" {
		depStatus, ok := reg.waitFinal(ctx, action.DependsOnActionID)
		if !ok {
			reg.finalizeDetail(action.ActionID, warmupFailEvent(action, StatusTimeout, ErrorDependencyTimeout, ""),
				fmt.Sprintf("operation=dependency_wait cause=dependency_timeout dependency=%s", action.DependsOnActionID))
			return
		}
		if depStatus != StatusApplied {
			reg.finalizeDetail(action.ActionID, warmupFailEvent(action, StatusError, ErrorDependencyFailed, ""),
				fmt.Sprintf("operation=dependency_wait cause=dependency_failed dependency=%s dependency_status=%s", action.DependsOnActionID, depStatus))
			return
		}
	}
	data, err := common.PackApplyActionsFromTrace([]common.TraceAction{action})
	if err != nil {
		reg.finalizeDetail(action.ActionID, warmupFailEvent(action, StatusError, ErrorSubmit, ""), "operation=pack cause=pack_error")
		return
	}
	// The nonce-distance retry is opt-in warmup-only; timed submission
	// always takes the single-attempt path.
	txHash, submitMs, err := r.sendInternal(ctx, r.cfg.WMS, data, ApplyActionsGasFloor([]common.TraceAction{action}), "warmup applyActions "+action.ActionID, r.cfg.RetryNonceTooDistantWarmup)
	if err != nil {
		hashStr := ""
		if txHash != (ethcommon.Hash{}) {
			hashStr = txHash.Hex()
		}
		if errors.Is(err, errNonceExhausted) {
			// Never accepted: record no submission for this action. The
			// signed hash is a local computation and stays diagnostic-safe.
			detail := safeSendCause(err)
			reg.finalizeDetail(action.ActionID, warmupFailEvent(action, StatusError, ErrorSubmit, hashStr), detail)
			r.recordTerminalWarmup(fmt.Sprintf("warmup seq=%d %s finished with status %q error_code=%q tx_hash=%s error=%q",
				action.Seq, action.ActionID, StatusError, ErrorSubmit, hashStr, detail))
			return
		}
		if txHash != (ethcommon.Hash{}) {
			reg.recordSubmission(action.ActionID, submitMs, txHash.Hex())
		}
		reg.finalizeDetail(action.ActionID, warmupFailEvent(action, StatusError, ErrorSubmit, hashStr), safeSendCause(err))
		return
	}
	reg.recordSubmission(action.ActionID, submitMs, txHash.Hex())
	receipt, err := r.waitReceiptPooled(ctx, txHash, r.cfg.DrainTimeout, sem)
	if err != nil {
		reg.finalizeDetail(action.ActionID, warmupFailEvent(action, StatusTimeout, ErrorReceiptTimeout, txHash.Hex()), "operation=receipt_poll cause=receipt_timeout")
		return
	}
	if receipt.Status != types.ReceiptStatusSuccessful {
		reg.finalizeDetail(action.ActionID, warmupFailEvent(action, StatusError, ErrorTxReverted, txHash.Hex()),
			fmt.Sprintf("operation=receipt_status cause=tx_reverted block=%s", receipt.BlockNumber.String()))
		return
	}
	for _, lg := range receipt.Logs {
		decoded, derr := common.DecodeLog(r.cfg.WMS, r.cfg.Registry, *lg)
		if derr != nil {
			continue
		}
		if common.FormatUUID(decoded.ActionID) != action.ActionID {
			continue
		}
		if decoded.Kind == "ActionApplied" {
			reg.finalize(action.ActionID, warmupEvent(action, StatusApplied))
			return
		}
		if decoded.Kind == "ActionRejected" {
			ev := warmupEvent(action, StatusRejected)
			ev.TxHash = txHash.Hex()
			ev.RejectReason = decoded.Reason
			reg.finalizeDetail(action.ActionID, ev,
				fmt.Sprintf("operation=contract_reject cause=action_rejected reject_reason=%d", decoded.Reason))
			return
		}
	}
	reg.finalizeDetail(action.ActionID, warmupFailEvent(action, StatusError, ErrorMissingLog, txHash.Hex()),
		"operation=receipt_logs cause=missing_action_log")
}

func (r *runner) runTimedAction(ctx context.Context, reg *outcomeRegistry, action common.TraceAction, traceStartMs, windowEndMs int64, sem chan struct{}) {
	scheduledAtMs := traceStartMs + action.ScheduledOffsetMs
	waitMs := scheduledAtMs - r.nowMs()
	if waitMs > 0 {
		timer := time.NewTimer(time.Duration(waitMs) * time.Millisecond)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			now := r.nowMs()
			reg.finalize(action.ActionID, baseEvent(action, 0, now, StatusTimeout, ErrorDependencyTimeout, "", 0, traceStartMs, windowEndMs))
			return
		}
	}

	if action.DependsOnActionID != "" {
		if !reg.hasSlot(action.DependsOnActionID) {
			now := r.nowMs()
			reg.finalize(action.ActionID, baseEvent(action, 0, now, StatusError, ErrorDependencyFailed, "", 0, traceStartMs, windowEndMs))
			return
		}
		depStatus, ok := reg.waitFinal(ctx, action.DependsOnActionID)
		if !ok {
			now := r.nowMs()
			reg.finalize(action.ActionID, baseEvent(action, 0, now, StatusTimeout, ErrorDependencyTimeout, "", 0, traceStartMs, windowEndMs))
			return
		}
		if depStatus != StatusApplied {
			now := r.nowMs()
			reg.finalize(action.ActionID, baseEvent(action, 0, now, StatusError, ErrorDependencyFailed, "", 0, traceStartMs, windowEndMs))
			return
		}
	}

	data, err := common.PackApplyActionsFromTrace([]common.TraceAction{action})
	if err != nil {
		now := r.nowMs()
		reg.finalize(action.ActionID, baseEvent(action, 0, now, StatusError, ErrorSubmit, "", 0, traceStartMs, windowEndMs))
		return
	}
	txHash, submitMs, err := r.send(ctx, r.cfg.WMS, data, ApplyActionsGasFloor([]common.TraceAction{action}), "timed applyActions "+action.ActionID)
	if err != nil {
		now := r.nowMs()
		if txHash != (ethcommon.Hash{}) {
			reg.recordSubmission(action.ActionID, submitMs, txHash.Hex())
			reg.finalize(action.ActionID, baseEvent(action, submitMs, now, StatusError, ErrorSubmit, txHash.Hex(), 0, traceStartMs, windowEndMs))
		} else {
			reg.finalize(action.ActionID, baseEvent(action, 0, now, StatusError, ErrorSubmit, "", 0, traceStartMs, windowEndMs))
		}
		return
	}
	reg.recordSubmission(action.ActionID, submitMs, txHash.Hex())

	receipt, werr := r.waitReceiptPooled(ctx, txHash, time.Until(deadlineOf(ctx, r.cfg.Now)), sem)
	observeMs := r.nowMs()
	if werr != nil {
		reg.finalize(action.ActionID, baseEvent(action, submitMs, observeMs, StatusTimeout, ErrorReceiptTimeout, txHash.Hex(), 0, traceStartMs, windowEndMs))
		return
	}
	if receipt.Status != types.ReceiptStatusSuccessful {
		reg.finalize(action.ActionID, baseEvent(action, submitMs, observeMs, StatusError, ErrorTxReverted, txHash.Hex(), receipt.BlockNumber.Int64(), traceStartMs, windowEndMs))
		return
	}
	for _, lg := range receipt.Logs {
		decoded, derr := common.DecodeLog(r.cfg.WMS, r.cfg.Registry, *lg)
		if derr != nil {
			continue
		}
		if common.FormatUUID(decoded.ActionID) != action.ActionID {
			continue
		}
		if decoded.Kind == "ActionApplied" {
			reg.finalize(action.ActionID, baseEvent(action, submitMs, observeMs, StatusApplied, "", txHash.Hex(), receipt.BlockNumber.Int64(), traceStartMs, windowEndMs))
			return
		}
		if decoded.Kind == "ActionRejected" {
			ev := baseEvent(action, submitMs, observeMs, StatusRejected, "", txHash.Hex(), receipt.BlockNumber.Int64(), traceStartMs, windowEndMs)
			ev.RejectReason = decoded.Reason
			reg.finalize(action.ActionID, ev)
			return
		}
	}
	reg.finalize(action.ActionID, baseEvent(action, submitMs, observeMs, StatusError, ErrorMissingLog, txHash.Hex(), receipt.BlockNumber.Int64(), traceStartMs, windowEndMs))
}

func deadlineOf(ctx context.Context, nowFn func() time.Time) time.Time {
	if deadline, ok := ctx.Deadline(); ok {
		return deadline
	}
	return nowFn().Add(DefaultDrainTimeout)
}
