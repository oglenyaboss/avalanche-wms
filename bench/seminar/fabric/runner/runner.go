package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/hyperledger/fabric-gateway/pkg/client"
	"github.com/hyperledger/fabric-protos-go-apiv2/peer"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const ActionsPerTx = 1

const (
	preBroadcastRetryAttempts = 5
	preBroadcastRetryBackoff  = 200 * time.Millisecond
	preBroadcastBackoffMax    = 2 * time.Second
)

const discoveryPolicyMessage = "no combination of peers can be derived which satisfy the endorsement policy"

const payloadMismatchTopMessage = "failed to collect enough transaction endorsements, see attached details for more info"
const payloadMismatchDetailMessage = "ProposalResponsePayloads do not match"

const (
	DefaultSubmitTimeout = 120 * time.Second
	DefaultDrainTimeout  = 180 * time.Second

	StatusApplied     = "applied"
	StatusRejected    = "rejected"
	StatusInvalidMVCC = "invalid_mvcc"
	StatusTimeout     = "timeout"
	StatusError       = "error"

	ErrorDependencyFailed  = "dependency_failed"
	ErrorDependencyTimeout = "dependency_timeout"
	ErrorMissingResult     = "missing_action_result"
	ErrorCommitStatus      = "commit_status_timeout"
	ErrorEndorseTimeout    = "endorse_timeout"
)

type Config struct {
	TraceDir      string
	OutDir        string
	SubmitTimeout time.Duration
	DrainTimeout  time.Duration
	DurationMs    int64
	Now           func() time.Time
}

type TraceStart struct {
	TraceStartTsMs int64 `json:"trace_start_ts_ms"`
	PID            int   `json:"pid"`
}

type TraceAction struct {
	SchemaVersion     string `json:"schema_version"`
	Phase             string `json:"phase"`
	Seq               int64  `json:"seq"`
	ActionID          string `json:"action_id"`
	ActionType        string `json:"action_type"`
	ScheduledOffsetMs int64  `json:"scheduled_offset_ms"`
	DependsOnActionID string `json:"depends_on_action_id"`
}

type RawEvent struct {
	SchemaVersion     string `json:"schema_version"`
	ActionID          string `json:"action_id"`
	ActionType        string `json:"action_type"`
	Phase             string `json:"phase"`
	ScheduledOffsetMs int64  `json:"scheduled_offset_ms"`
	SubmitTsMs        int64  `json:"submit_ts_ms"`
	ObserveTsMs       int64  `json:"observe_ts_ms"`
	ConfirmLatencyMs  int64  `json:"confirm_latency_ms"`
	E2EFromScheduleMs int64  `json:"e2e_from_schedule_ms"`
	TxHash            string `json:"tx_hash"`
	BlockNumber       int64  `json:"block_number"`
	Status            string `json:"status"`
	ErrorCode         string `json:"error_code"`
	RejectReason      uint8  `json:"reject_reason"`
	Window            string `json:"window"`
	ErrorMessage      string `json:"error_message,omitempty"`
}

type parsedAction struct {
	action TraceAction
	raw    string
}

// TxResult is the outcome of one Fabric transaction: the chaincode result
// payload plus the commit validation code. Code is meaningful only when the
// returned error is nil (the transaction committed, valid or not).
// Broadcast/BroadcastTsMs/TxID describe the actual orderer broadcast
// attempt (the Submit RPC), never proposal creation or endorsement: they
// are set only once the broadcast is attempted, and BroadcastTsMs is taken
// at that moment inside the client (see the onBroadcast callback).
type TxResult struct {
	Payload       []byte
	Code          peer.TxValidationCode
	BlockNumber   uint64
	TxID          string
	Broadcast     bool
	BroadcastTsMs int64
}

// phaseError tags a failure with the gateway phase that produced it so the
// mapper can emit a stable error_code (endorse_error, submit_error,
// commit_status_timeout, ...).
type phaseError struct {
	phase string
	err   error
}

func (e *phaseError) Error() string { return e.phase + ": " + e.err.Error() }
func (e *phaseError) Unwrap() error { return e.err }

type FabricClient interface {
	BootstrapKeys(ctx context.Context, keysJSON string) error
	// SubmitAction executes exactly one action as one transaction. The
	// onBroadcast callback (may be nil) is invoked at the actual broadcast
	// moment with the transaction ID and timestamp, before the Submit RPC
	// is issued, so the runner can preserve submit evidence even if the
	// caller's drain deadline expires while the client is still waiting.
	SubmitAction(ctx context.Context, actionJSON string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error)
	Close() error
}

type Outcome struct {
	Status       string
	ErrorCode    string
	RejectReason uint8
	ErrorMessage string
}

// isTimeoutErr recognizes both a local context deadline and a gRPC
// DeadlineExceeded status (the Gateway SDK wraps RPC failures in
// EndorseError/SubmitError/CommitStatusError, whose GRPCStatus carries
// the code; the Go context sentinel alone misses those).
func isTimeoutErr(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	st, ok := status.FromError(err)
	return ok && st.Code() == codes.DeadlineExceeded
}

// isPreBroadcastDiscoveryError is the single classification seam for
// pre-broadcast retries: only a typed Gateway SDK EndorseError carrying
// FailedPrecondition and the exact discovery-policy message proves that
// no envelope was broadcast. Submit/commit-status errors (even with the
// same status text) and bare gRPC statuses never qualify.
func isPreBroadcastDiscoveryError(err error) bool {
	if err == nil {
		return false
	}
	var ee *client.EndorseError
	if !errors.As(err, &ee) {
		return false
	}
	st := ee.GRPCStatus()
	if st == nil || st.Code() != codes.FailedPrecondition {
		return false
	}
	msg := st.Message()
	return msg == discoveryPolicyMessage || strings.HasPrefix(msg, discoveryPolicyMessage+":")
}

func isPreBroadcastPayloadMismatchError(err error) bool {
	if err == nil {
		return false
	}
	var ee *client.EndorseError
	if !errors.As(err, &ee) || ee == nil {
		return false
	}
	st := ee.GRPCStatus()
	if st == nil || st.Code() != codes.Aborted || st.Message() != payloadMismatchTopMessage {
		return false
	}
	for _, detail := range ee.Details() {
		if detail.GetMessage() == payloadMismatchDetailMessage {
			return true
		}
	}
	return false
}

func preBroadcastBackoff(base time.Duration, attempt int) time.Duration {
	d := base
	for i := 1; i < attempt && d < preBroadcastBackoffMax; i++ {
		d *= 2
	}
	if d > preBroadcastBackoffMax {
		return preBroadcastBackoffMax
	}
	return d
}

func waitPreBroadcastRetry(ctx context.Context, d time.Duration) bool {
	if d <= 0 {
		select {
		case <-ctx.Done():
			return false
		default:
			return true
		}
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}

// mapTxResult is the single pure mapping from a Fabric transaction result to
// a RawEvent status. VALID + applied -> applied; VALID + rejected ->
// rejected; MVCC_READ_CONFLICT (11) -> invalid_mvcc; every other non-VALID
// code -> error with the exact code name (never masked as MVCC); a deadline
// in any gateway phase -> timeout.
func mapTxResult(res TxResult, err error) Outcome {
	if err != nil {
		phase := "submit"
		var pe *phaseError
		if errors.As(err, &pe) {
			phase = pe.phase
		}
		if isTimeoutErr(err) {
			return Outcome{Status: StatusTimeout, ErrorCode: phase + "_timeout", ErrorMessage: err.Error()}
		}
		return Outcome{Status: StatusError, ErrorCode: phase + "_error", ErrorMessage: err.Error()}
	}
	if res.Code == peer.TxValidationCode_VALID {
		var payload struct {
			Status       string `json:"status"`
			RejectReason uint8  `json:"reject_reason"`
		}
		if len(res.Payload) == 0 || json.Unmarshal(res.Payload, &payload) != nil {
			return Outcome{Status: StatusError, ErrorCode: ErrorMissingResult}
		}
		switch payload.Status {
		case StatusApplied:
			return Outcome{Status: StatusApplied}
		case StatusRejected:
			return Outcome{Status: StatusRejected, RejectReason: payload.RejectReason}
		default:
			return Outcome{Status: StatusError, ErrorCode: ErrorMissingResult}
		}
	}
	if res.Code == peer.TxValidationCode_MVCC_READ_CONFLICT {
		return Outcome{Status: StatusInvalidMVCC, ErrorCode: peer.TxValidationCode_MVCC_READ_CONFLICT.String()}
	}
	return Outcome{Status: StatusError, ErrorCode: res.Code.String()}
}

func (c *Config) normalize() {
	if c.SubmitTimeout <= 0 {
		c.SubmitTimeout = DefaultSubmitTimeout
	}
	if c.DrainTimeout <= 0 {
		c.DrainTimeout = DefaultDrainTimeout
	}
	if c.Now == nil {
		c.Now = time.Now
	}
}

func (c *Config) nowMs() int64 { return c.Now().UnixMilli() }

func loadTraceFile(path string) ([]parsedAction, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var out []parsedAction
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		var action TraceAction
		if err := json.Unmarshal([]byte(line), &action); err != nil {
			return nil, fmt.Errorf("parse %s: %w", path, err)
		}
		out = append(out, parsedAction{action: action, raw: line})
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].action.Seq < out[j].action.Seq })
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

type slot struct {
	mu        sync.Mutex
	done      bool
	event     RawEvent
	doneCh    chan struct{}
	status    string
	hasStatus bool
	// dispatchState tracks submission evidence independently of the final
	// event so a drain-expiry sweep cannot erase a real broadcast:
	// pending (not yet past the dependency gate) -> dispatching (client
	// call in flight, no broadcast yet) -> broadcast (onBroadcast fired).
	dispatchState string
	submitMs      int64
	txID          string
	swept         bool
	lastErrMsg    string
}

type submissionInfo struct {
	state      string
	submitMs   int64
	txID       string
	lastErrMsg string
}

type outcomeRegistry struct {
	mu    sync.Mutex
	slots map[string]*slot
	order []string
}

func newOutcomeRegistry(actions []parsedAction) *outcomeRegistry {
	reg := &outcomeRegistry{slots: map[string]*slot{}}
	for _, pa := range actions {
		reg.slots[pa.action.ActionID] = &slot{doneCh: make(chan struct{})}
		reg.order = append(reg.order, pa.action.ActionID)
	}
	return reg
}

func (reg *outcomeRegistry) finalize(actionID string, ev RawEvent) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return
	}
	s.mu.Lock()
	if s.done {
		// Only a slot the sweep actually finalized may receive a late
		// worker diagnostic; status, error_code and evidence timestamps
		// stay as swept. A slot the worker finalized itself keeps its
		// own event untouched.
		if s.swept && ev.ErrorMessage != "" {
			s.event.ErrorMessage = ev.ErrorMessage
		}
		s.mu.Unlock()
		return
	}
	s.done = true
	s.event = ev
	s.status = ev.Status
	s.hasStatus = true
	s.mu.Unlock()
	close(s.doneCh)
}

// finalizeSwept atomically wins finalization for the drain sweep: it
// marks the slot swept only when the sweep records the event itself.
// If the worker finalized first, the sweep event is discarded and the
// slot is not marked swept, so no later finalize can treat the sweep
// as a late worker and overwrite the real diagnostic.
func (reg *outcomeRegistry) finalizeSwept(actionID string, ev RawEvent) {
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
	s.swept = true
	s.event = ev
	s.status = ev.Status
	s.hasStatus = true
	s.mu.Unlock()
	close(s.doneCh)
}

func (reg *outcomeRegistry) markExternal(actionID, status string) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	if !ok {
		s = &slot{doneCh: make(chan struct{})}
		reg.slots[actionID] = s
	}
	reg.mu.Unlock()
	s.mu.Lock()
	already := s.done
	if !already {
		s.done = true
		s.event = RawEvent{ActionID: actionID, Status: status}
		s.status = status
		s.hasStatus = true
	}
	s.mu.Unlock()
	if !already {
		close(s.doneCh)
	}
}

func (reg *outcomeRegistry) hasSlot(actionID string) bool {
	reg.mu.Lock()
	defer reg.mu.Unlock()
	_, ok := reg.slots[actionID]
	return ok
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
		s.mu.Lock()
		defer s.mu.Unlock()
		return s.status, s.hasStatus
	case <-ctx.Done():
		return "", false
	}
}

func (reg *outcomeRegistry) statusOf(actionID string) (string, bool) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return "", false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.status, s.hasStatus
}

func (reg *outcomeRegistry) eventOf(actionID string) (RawEvent, bool) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return RawEvent{}, false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.event, s.done
}

func (reg *outcomeRegistry) markDispatching(actionID string) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return
	}
	s.mu.Lock()
	if s.dispatchState == "" {
		s.dispatchState = "dispatching"
	}
	s.mu.Unlock()
}

func (reg *outcomeRegistry) recordBroadcast(actionID, txID string, submitMs int64) func(string, int64) {
	return func(cbTxID string, cbSubmitMs int64) {
		id := txID
		if cbTxID != "" {
			id = cbTxID
		}
		ts := submitMs
		if cbSubmitMs > 0 {
			ts = cbSubmitMs
		}
		reg.mu.Lock()
		s, ok := reg.slots[actionID]
		reg.mu.Unlock()
		if !ok {
			return
		}
		s.mu.Lock()
		s.dispatchState = "broadcast"
		s.txID = id
		s.submitMs = ts
		s.mu.Unlock()
	}
}

func (reg *outcomeRegistry) submission(actionID string) submissionInfo {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok {
		return submissionInfo{state: "pending"}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	state := s.dispatchState
	if state == "" {
		state = "pending"
	}
	return submissionInfo{state: state, submitMs: s.submitMs, txID: s.txID, lastErrMsg: s.lastErrMsg}
}

func (reg *outcomeRegistry) recordLastError(actionID, msg string) {
	reg.mu.Lock()
	s, ok := reg.slots[actionID]
	reg.mu.Unlock()
	if !ok || msg == "" {
		return
	}
	s.mu.Lock()
	s.lastErrMsg = msg
	s.mu.Unlock()
}

func (reg *outcomeRegistry) finalizeUnfinished(makeEvent func(action TraceAction, sub submissionInfo) RawEvent, actions []parsedAction) {
	for _, pa := range actions {
		if _, ok := reg.statusOf(pa.action.ActionID); !ok {
			reg.finalizeSwept(pa.action.ActionID, makeEvent(pa.action, reg.submission(pa.action.ActionID)))
		}
	}
}

func windowDurationMs(cfgDurationMs int64, timed []parsedAction) int64 {
	if cfgDurationMs > 0 {
		return cfgDurationMs
	}
	seen := map[int64]bool{}
	var offsets []int64
	for _, pa := range timed {
		off := pa.action.ScheduledOffsetMs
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

func baseEvent(action TraceAction, submitMs, observeMs int64, status, errorCode, txHash string, blockNumber int64, rejectReason uint8, traceStartMs, windowEndMs int64) RawEvent {
	ev := RawEvent{
		SchemaVersion:     "v1",
		ActionID:          action.ActionID,
		ActionType:        action.ActionType,
		Phase:             "timed",
		ScheduledOffsetMs: action.ScheduledOffsetMs,
		SubmitTsMs:        submitMs,
		ObserveTsMs:       observeMs,
		TxHash:            txHash,
		BlockNumber:       blockNumber,
		Status:            status,
		ErrorCode:         errorCode,
		RejectReason:      rejectReason,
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

type runner struct {
	cfg Config
	fc  FabricClient
}

// Run executes BootstrapKeys, the untimed warmup, atomically writes
// trace-start.json, then replays the timed trace open-loop with a
// per-item readiness gate on depends_on_action_id (1 action = 1 tx).
func Run(ctx context.Context, cfg Config, fc FabricClient) error {
	if fc == nil {
		return fmt.Errorf("fabric runner: client is nil")
	}
	if cfg.TraceDir == "" {
		return fmt.Errorf("fabric runner: trace dir is required")
	}
	if cfg.OutDir == "" {
		return fmt.Errorf("fabric runner: out dir is required")
	}
	cfg.normalize()
	if err := os.MkdirAll(cfg.OutDir, 0o755); err != nil {
		return err
	}
	r := &runner{cfg: cfg, fc: fc}
	return r.run(ctx)
}

func (r *runner) run(ctx context.Context) error {
	bootstrapData, err := os.ReadFile(filepath.Join(r.cfg.TraceDir, "bootstrap.json"))
	if err != nil {
		return fmt.Errorf("load bootstrap.json: %w", err)
	}
	warmup, err := loadTraceFile(filepath.Join(r.cfg.TraceDir, "warmup.jsonl"))
	if err != nil {
		return fmt.Errorf("load warmup.jsonl: %w", err)
	}
	timed, err := loadTraceFile(filepath.Join(r.cfg.TraceDir, "trace.jsonl"))
	if err != nil {
		return fmt.Errorf("load trace.jsonl: %w", err)
	}

	bootCtx, bootCancel := context.WithTimeout(ctx, r.cfg.DrainTimeout)
	for attempt := 1; ; attempt++ {
		err = r.fc.BootstrapKeys(bootCtx, string(bootstrapData))
		if err == nil {
			break
		}
		if attempt >= preBroadcastRetryAttempts || !isPreBroadcastDiscoveryError(err) {
			break
		}
		if !waitPreBroadcastRetry(bootCtx, preBroadcastBackoff(preBroadcastRetryBackoff, attempt)) {
			break
		}
	}
	bootCancel()
	if err != nil {
		return fmt.Errorf("BootstrapKeys: %w", err)
	}

	warmupStatuses, err := r.runWarmup(ctx, warmup)
	if err != nil {
		return err
	}

	startTime := r.cfg.Now()
	traceStartMs := startTime.UnixMilli()
	startData, err := json.Marshal(TraceStart{TraceStartTsMs: traceStartMs, PID: os.Getpid()})
	if err != nil {
		return err
	}
	startData = append(startData, '\n')
	if err := writeFileAtomic(filepath.Join(r.cfg.OutDir, "trace-start.json"), startData); err != nil {
		return fmt.Errorf("write trace-start.json: %w", err)
	}

	reg := newOutcomeRegistry(timed)
	for _, pa := range warmup {
		reg.markExternal(pa.action.ActionID, warmupStatuses[pa.action.ActionID])
	}
	windowDurMs := windowDurationMs(r.cfg.DurationMs, timed)
	windowEndMs := traceStartMs + windowDurMs
	drainDeadline := startTime.Add(time.Duration(windowDurMs)*time.Millisecond + r.cfg.DrainTimeout)
	runCtx, cancel := context.WithDeadline(ctx, drainDeadline)
	defer cancel()

	var wg sync.WaitGroup
	for i := range timed {
		pa := timed[i]
		wg.Add(1)
		go func() {
			defer wg.Done()
			r.runTimedAction(runCtx, reg, pa, traceStartMs, windowEndMs)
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
		// Preserve actual submission evidence: a broadcast transaction keeps
		// its txID/timestamp as commit_status_timeout, a transaction still
		// endorsing is endorse_timeout with no submit evidence, and one
		// that never passed its dependency gate is dependency_timeout.
		reg.finalizeUnfinished(func(action TraceAction, sub submissionInfo) RawEvent {
			now := r.cfg.nowMs()
			msg := sub.lastErrMsg
			if msg == "" {
				if cerr := runCtx.Err(); cerr != nil {
					msg = cerr.Error()
				}
			}
			var ev RawEvent
			switch sub.state {
			case "broadcast":
				ev = baseEvent(action, sub.submitMs, now, StatusTimeout, ErrorCommitStatus, sub.txID, 0, 0, traceStartMs, windowEndMs)
			case "dispatching":
				ev = baseEvent(action, 0, now, StatusTimeout, ErrorEndorseTimeout, "", 0, 0, traceStartMs, windowEndMs)
			default:
				ev = baseEvent(action, 0, now, StatusTimeout, ErrorDependencyTimeout, "", 0, 0, traceStartMs, windowEndMs)
			}
			ev.ErrorMessage = msg
			return ev
		}, timed)
	}
	<-doneCh

	var events []RawEvent
	for _, pa := range timed {
		reg.mu.Lock()
		s := reg.slots[pa.action.ActionID]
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

func (r *runner) runWarmup(ctx context.Context, warmup []parsedAction) (map[string]string, error) {
	seqByID := map[string]int64{}
	for _, pa := range warmup {
		if _, dup := seqByID[pa.action.ActionID]; dup {
			return nil, fmt.Errorf("warmup seq=%d %s: duplicate action_id", pa.action.Seq, pa.action.ActionID)
		}
		seqByID[pa.action.ActionID] = pa.action.Seq
	}
	for _, pa := range warmup {
		if pa.action.DependsOnActionID == "" {
			continue
		}
		depSeq, ok := seqByID[pa.action.DependsOnActionID]
		if !ok {
			return nil, fmt.Errorf("warmup seq=%d %s: dependency %s is not a known warmup action", pa.action.Seq, pa.action.ActionID, pa.action.DependsOnActionID)
		}
		if depSeq >= pa.action.Seq {
			return nil, fmt.Errorf("warmup seq=%d %s: dependency %s is not an earlier warmup action", pa.action.Seq, pa.action.ActionID, pa.action.DependsOnActionID)
		}
	}
	reg := newOutcomeRegistry(warmup)
	var wg sync.WaitGroup
	for i := range warmup {
		pa := warmup[i]
		wg.Add(1)
		go func() {
			defer wg.Done()
			r.runWarmupAction(ctx, reg, pa)
		}()
	}
	wg.Wait()
	statuses := map[string]string{}
	errorsByID := map[string]string{}
	messagesByID := map[string]string{}
	for _, pa := range warmup {
		status, _ := reg.statusOf(pa.action.ActionID)
		statuses[pa.action.ActionID] = status
		if ev, ok := reg.eventOf(pa.action.ActionID); ok {
			errorsByID[pa.action.ActionID] = ev.ErrorCode
			messagesByID[pa.action.ActionID] = ev.ErrorMessage
		}
	}
	for _, pa := range warmup {
		if statuses[pa.action.ActionID] != StatusApplied {
			msg := messagesByID[pa.action.ActionID]
			if msg != "" {
				fmt.Fprintf(os.Stderr, "warmup action %s status=%s error_code=%s error_message=%s\n", pa.action.ActionID, statuses[pa.action.ActionID], errorsByID[pa.action.ActionID], msg)
			}
			return statuses, fmt.Errorf("warmup seq=%d %s finished with status %q error_code=%q error_message=%q", pa.action.Seq, pa.action.ActionID, statuses[pa.action.ActionID], errorsByID[pa.action.ActionID], msg)
		}
	}
	return statuses, nil
}

func warmupEvent(action TraceAction, status, errorCode string, msg ...string) RawEvent {
	ev := RawEvent{
		SchemaVersion: "v1",
		ActionID:      action.ActionID,
		ActionType:    action.ActionType,
		Phase:         "warmup",
		Status:        status,
		ErrorCode:     errorCode,
	}
	if len(msg) > 0 {
		ev.ErrorMessage = msg[0]
	}
	return ev
}

func (r *runner) runWarmupAction(ctx context.Context, reg *outcomeRegistry, pa parsedAction) {
	action := pa.action
	if action.DependsOnActionID != "" {
		depStatus, ok := reg.waitFinal(ctx, action.DependsOnActionID)
		if !ok {
			msg := ""
			if cerr := ctx.Err(); cerr != nil {
				msg = cerr.Error()
			}
			reg.finalize(action.ActionID, warmupEvent(action, StatusTimeout, ErrorDependencyTimeout, msg))
			return
		}
		if depStatus != StatusApplied {
			reg.finalize(action.ActionID, warmupEvent(action, StatusError, ErrorDependencyFailed, fmt.Sprintf("dependency %s finished with status %s", action.DependsOnActionID, depStatus)))
			return
		}
	}
	reg.markDispatching(action.ActionID)
	// One drain deadline per warmup action, created after dependency
	// resolution and shared by every attempt and backoff wait: an action
	// that expires during backoff never gets a fresh budget or a retry.
	txCtx, cancel := context.WithTimeout(ctx, r.cfg.DrainTimeout)
	defer cancel()
	var res TxResult
	var err error
	for attempt := 1; ; attempt++ {
		broadcastFired := false
		cb := func(txID string, ts int64) {
			broadcastFired = true
			reg.recordBroadcast(action.ActionID, "", 0)(txID, ts)
		}
		res, err = r.fc.SubmitAction(txCtx, pa.raw, cb)
		if err == nil || broadcastFired || res.Broadcast {
			break
		}
		if attempt >= preBroadcastRetryAttempts || !(isPreBroadcastDiscoveryError(err) || isPreBroadcastPayloadMismatchError(err)) {
			break
		}
		if !waitPreBroadcastRetry(txCtx, preBroadcastBackoff(preBroadcastRetryBackoff, attempt)) {
			break
		}
	}
	outcome := mapTxResult(res, err)
	reg.finalize(action.ActionID, warmupEvent(action, outcome.Status, outcome.ErrorCode, outcome.ErrorMessage))
}

func (r *runner) runTimedAction(ctx context.Context, reg *outcomeRegistry, pa parsedAction, traceStartMs, windowEndMs int64) {
	action := pa.action
	scheduledAtMs := traceStartMs + action.ScheduledOffsetMs
	if waitMs := scheduledAtMs - r.cfg.nowMs(); waitMs > 0 {
		timer := time.NewTimer(time.Duration(waitMs) * time.Millisecond)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			now := r.cfg.nowMs()
			ev := baseEvent(action, 0, now, StatusTimeout, ErrorDependencyTimeout, "", 0, 0, traceStartMs, windowEndMs)
			if cerr := ctx.Err(); cerr != nil {
				ev.ErrorMessage = cerr.Error()
			}
			reg.finalize(action.ActionID, ev)
			return
		}
	}

	if action.DependsOnActionID != "" {
		if !reg.hasSlot(action.DependsOnActionID) {
			now := r.cfg.nowMs()
			ev := baseEvent(action, 0, now, StatusError, ErrorDependencyFailed, "", 0, 0, traceStartMs, windowEndMs)
			ev.ErrorMessage = fmt.Sprintf("dependency %s is not a timed action", action.DependsOnActionID)
			reg.finalize(action.ActionID, ev)
			return
		}
		depStatus, ok := reg.waitFinal(ctx, action.DependsOnActionID)
		if !ok {
			now := r.cfg.nowMs()
			ev := baseEvent(action, 0, now, StatusTimeout, ErrorDependencyTimeout, "", 0, 0, traceStartMs, windowEndMs)
			if cerr := ctx.Err(); cerr != nil {
				ev.ErrorMessage = cerr.Error()
			}
			reg.finalize(action.ActionID, ev)
			return
		}
		if depStatus != StatusApplied {
			now := r.cfg.nowMs()
			ev := baseEvent(action, 0, now, StatusError, ErrorDependencyFailed, "", 0, 0, traceStartMs, windowEndMs)
			ev.ErrorMessage = fmt.Sprintf("dependency %s finished with status %s", action.DependsOnActionID, depStatus)
			reg.finalize(action.ActionID, ev)
			return
		}
	}

	reg.markDispatching(action.ActionID)
	res, err := r.fc.SubmitAction(ctx, pa.raw, reg.recordBroadcast(action.ActionID, "", 0))
	observeMs := r.cfg.nowMs()
	outcome := mapTxResult(res, err)
	// Submit evidence comes from the actual broadcast moment recorded by
	// the client callback; fall back to the returned TxResult only for
	// clients that report Broadcast without invoking the callback.
	sub := reg.submission(action.ActionID)
	submitMs := sub.submitMs
	txHash := sub.txID
	if submitMs == 0 && res.Broadcast {
		submitMs = res.BroadcastTsMs
	}
	if txHash == "" && res.Broadcast {
		txHash = res.TxID
	}
	if sub.state != "broadcast" && !res.Broadcast {
		submitMs = 0
		txHash = ""
	}
	ev := baseEvent(action, submitMs, observeMs, outcome.Status, outcome.ErrorCode, txHash, int64(res.BlockNumber), outcome.RejectReason, traceStartMs, windowEndMs)
	ev.ErrorMessage = outcome.ErrorMessage
	if outcome.ErrorMessage != "" {
		reg.recordLastError(action.ActionID, outcome.ErrorMessage)
		fmt.Fprintf(os.Stderr, "timed action %s status=%s error_code=%s error_message=%s\n", action.ActionID, outcome.Status, outcome.ErrorCode, outcome.ErrorMessage)
	}
	reg.finalize(action.ActionID, ev)
}
