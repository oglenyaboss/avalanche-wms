package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/hyperledger/fabric-protos-go-apiv2/peer"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestMapTxResultValidApplied(t *testing.T) {
	out := mapTxResult(TxResult{
		Code:    peer.TxValidationCode_VALID,
		Payload: []byte(`{"status":"applied","action_id":"x","item_count":2}`),
	}, nil)
	if out.Status != "applied" {
		t.Fatalf("status=%q want applied (outcome=%+v)", out.Status, out)
	}
}

func TestMapTxResultValidRejected(t *testing.T) {
	out := mapTxResult(TxResult{
		Code:    peer.TxValidationCode_VALID,
		Payload: []byte(`{"status":"rejected","reject_reason":12,"action_id":"x"}`),
	}, nil)
	if out.Status != "rejected" || out.RejectReason != 12 {
		t.Fatalf("outcome=%+v want rejected reason=12", out)
	}
}

func TestMapTxResultMVCC(t *testing.T) {
	out := mapTxResult(TxResult{Code: peer.TxValidationCode_MVCC_READ_CONFLICT}, nil)
	if out.Status != "invalid_mvcc" {
		t.Fatalf("status=%q want invalid_mvcc (outcome=%+v)", out.Status, out)
	}
	if out.ErrorCode != "MVCC_READ_CONFLICT" {
		t.Fatalf("error_code=%q want MVCC_READ_CONFLICT", out.ErrorCode)
	}
}

func TestMapTxResultEndorsementPolicyFailureIsErrorNotMVCC(t *testing.T) {
	out := mapTxResult(TxResult{Code: peer.TxValidationCode_ENDORSEMENT_POLICY_FAILURE}, nil)
	if out.Status == "invalid_mvcc" {
		t.Fatalf("ENDORSEMENT_POLICY_FAILURE must never map to invalid_mvcc")
	}
	if out.Status != "error" || out.ErrorCode != "ENDORSEMENT_POLICY_FAILURE" {
		t.Fatalf("outcome=%+v want error/ENDORSEMENT_POLICY_FAILURE", out)
	}
}

func TestMapTxResultOtherCodeKeepsExactName(t *testing.T) {
	out := mapTxResult(TxResult{Code: peer.TxValidationCode_DUPLICATE_TXID}, nil)
	if out.Status != "error" || out.ErrorCode != "DUPLICATE_TXID" {
		t.Fatalf("outcome=%+v want error/DUPLICATE_TXID", out)
	}
}

func TestMapTxResultCommitStatusDeadlineIsTimeout(t *testing.T) {
	err := fmt.Errorf("commit status: %w", &phaseError{phase: "commit_status", err: context.DeadlineExceeded})
	out := mapTxResult(TxResult{}, err)
	if out.Status != "timeout" {
		t.Fatalf("status=%q want timeout (outcome=%+v)", out.Status, out)
	}
	if out.ErrorCode != "commit_status_timeout" {
		t.Fatalf("error_code=%q want commit_status_timeout", out.ErrorCode)
	}
}

func TestMapTxResultSubmitError(t *testing.T) {
	err := &phaseError{phase: "submit", err: fmt.Errorf("ordering unavailable")}
	out := mapTxResult(TxResult{}, err)
	if out.Status != "error" || out.ErrorCode != "submit_error" {
		t.Fatalf("outcome=%+v want error/submit_error", out)
	}
}

func TestMapTxResultGRPCDeadlineIsTimeout(t *testing.T) {
	err := &phaseError{phase: "endorse", err: fmt.Errorf("endorse: %w", status.Error(codes.DeadlineExceeded, "endorse expired"))}
	out := mapTxResult(TxResult{}, err)
	if out.Status != "timeout" || out.ErrorCode != "endorse_timeout" {
		t.Fatalf("outcome=%+v want timeout/endorse_timeout", out)
	}
}

type fakeClient struct {
	mu               sync.Mutex
	bootstrapped     bool
	order            []string
	traceStartSeen   []bool
	warmupMarkerSeen []bool
	outDir           string
	submitCalls      []string
}

func (f *fakeClient) BootstrapKeys(ctx context.Context, keysJSON string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.order = append(f.order, "bootstrap")
	f.bootstrapped = true
	return nil
}

func (f *fakeClient) SubmitAction(ctx context.Context, actionJSON string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error) {
	var a struct {
		ActionID string `json:"action_id"`
		Phase    string `json:"phase"`
	}
	_ = json.Unmarshal([]byte(actionJSON), &a)
	_, statErr := os.Stat(filepath.Join(f.outDir, "trace-start.json"))
	if onBroadcast != nil {
		onBroadcast("tx-"+a.ActionID, time.Now().UnixMilli())
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.submitCalls = append(f.submitCalls, actionJSON)
	if a.Phase == "timed" {
		f.order = append(f.order, "timed:"+a.ActionID)
		f.traceStartSeen = append(f.traceStartSeen, statErr == nil)
	} else {
		f.order = append(f.order, "warmup:"+a.ActionID)
		f.warmupMarkerSeen = append(f.warmupMarkerSeen, statErr == nil)
	}
	return TxResult{
		Code:          peer.TxValidationCode_VALID,
		Payload:       []byte(`{"status":"applied","action_id":"` + a.ActionID + `"}`),
		BlockNumber:   7,
		TxID:          "tx-" + a.ActionID,
		Broadcast:     true,
		BroadcastTsMs: time.Now().UnixMilli(),
	}, nil
}

func (f *fakeClient) Close() error { return nil }

func writeTestTrace(t *testing.T, dir string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "bootstrap.json"), []byte(`{"org_id":"org"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	warmup := []map[string]any{
		{"schema_version": "v1", "phase": "warmup", "seq": 1, "action_id": "w1", "action_type": "Receive",
			"scheduled_offset_ms": -10000, "depends_on_action_id": "", "org_id": "org"},
	}
	timed := []map[string]any{
		{"schema_version": "v1", "phase": "timed", "seq": 2, "action_id": "t1", "action_type": "Receive",
			"scheduled_offset_ms": 0, "depends_on_action_id": "w1", "org_id": "org"},
		{"schema_version": "v1", "phase": "timed", "seq": 3, "action_id": "t2", "action_type": "PutAway",
			"scheduled_offset_ms": 10, "depends_on_action_id": "t1", "org_id": "org"},
	}
	writeJSONL := func(name string, rows []map[string]any) {
		var b strings.Builder
		for _, r := range rows {
			data, _ := json.Marshal(r)
			b.Write(data)
			b.WriteByte('\n')
		}
		if err := os.WriteFile(filepath.Join(dir, name), []byte(b.String()), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	writeJSONL("warmup.jsonl", warmup)
	writeJSONL("trace.jsonl", timed)
}

func TestTraceStartWrittenAfterWarmupBeforeTimed(t *testing.T) {
	dir := t.TempDir()
	traceDir := filepath.Join(dir, "trace")
	outDir := filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	fake := &fakeClient{outDir: outDir}
	cfg := Config{
		TraceDir:      traceDir,
		OutDir:        outDir,
		SubmitTimeout: 5 * time.Second,
		DrainTimeout:  5 * time.Second,
	}
	if err := Run(context.Background(), cfg, fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	if !fake.bootstrapped {
		t.Fatal("BootstrapKeys was not called")
	}
	// Warmup must precede any timed call.
	seenTimed := false
	for _, step := range fake.order {
		if strings.HasPrefix(step, "timed:") {
			seenTimed = true
		}
		if strings.HasPrefix(step, "warmup:") && seenTimed {
			t.Fatalf("warmup after timed: order=%v", fake.order)
		}
	}
	if len(fake.traceStartSeen) != 2 {
		t.Fatalf("timed calls=%d want 2 (order=%v)", len(fake.traceStartSeen), fake.order)
	}
	for i, seen := range fake.traceStartSeen {
		if !seen {
			t.Fatalf("timed call %d happened before trace-start.json existed (order=%v)", i, fake.order)
		}
	}
	// F23: the marker must be ABSENT for every warmup submit as well.
	if len(fake.warmupMarkerSeen) != 1 {
		t.Fatalf("warmup calls=%d want 1 (order=%v)", len(fake.warmupMarkerSeen), fake.order)
	}
	for i, seen := range fake.warmupMarkerSeen {
		if seen {
			t.Fatalf("warmup call %d happened after trace-start.json existed; marker must be written only after applied warmup", i)
		}
	}
	// trace-start.json content shape.
	data, err := os.ReadFile(filepath.Join(outDir, "trace-start.json"))
	if err != nil {
		t.Fatal(err)
	}
	var start TraceStart
	if err := json.Unmarshal(data, &start); err != nil {
		t.Fatal(err)
	}
	if start.TraceStartTsMs <= 0 {
		t.Fatalf("trace_start_ts_ms=%d", start.TraceStartTsMs)
	}
	// Exactly one raw event per timed action, all applied.
	raw, err := os.ReadFile(filepath.Join(outDir, "raw-events.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if len(lines) != 2 {
		t.Fatalf("raw lines=%d want 2: %s", len(lines), raw)
	}
	for _, line := range lines {
		var ev RawEvent
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			t.Fatal(err)
		}
		if ev.Status != "applied" || ev.Phase != "timed" {
			t.Fatalf("event=%+v", ev)
		}
		if ev.ScheduledOffsetMs < 0 {
			t.Fatalf("event scheduled=%d", ev.ScheduledOffsetMs)
		}
	}
}

func TestActionsPerTxIsOne(t *testing.T) {
	if ActionsPerTx != 1 {
		t.Fatalf("ActionsPerTx=%d want 1", ActionsPerTx)
	}
	dir := t.TempDir()
	traceDir := filepath.Join(dir, "trace")
	outDir := filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	fake := &fakeClient{outDir: outDir}
	cfg := Config{TraceDir: traceDir, OutDir: outDir, SubmitTimeout: 5 * time.Second, DrainTimeout: 5 * time.Second}
	if err := Run(context.Background(), cfg, fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	// Every submit call must carry exactly one action object (never a batch).
	for _, call := range fake.submitCalls {
		var single map[string]any
		if err := json.Unmarshal([]byte(call), &single); err != nil {
			t.Fatalf("submit arg not a single action object: %v (%s)", err, call)
		}
		if _, ok := single["action_id"]; !ok {
			t.Fatalf("submit arg missing action_id: %s", call)
		}
		if strings.Contains(call, "[{") {
			t.Fatalf("submit arg looks like a batch array: %s", call)
		}
	}
	if len(fake.submitCalls) != 3 {
		t.Fatalf("submit calls=%d want 3 (1 warmup + 2 timed)", len(fake.submitCalls))
	}
}

// drainBlockClient broadcasts the first timed action (invoking the real
// onBroadcast callback) and then blocks until the run context expires.
type drainBlockClient struct {
	fakeClient
}

func (d *drainBlockClient) SubmitAction(ctx context.Context, input string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error) {
	var a TraceAction
	_ = json.Unmarshal([]byte(input), &a)
	if a.Phase != "timed" {
		return d.fakeClient.SubmitAction(ctx, input, onBroadcast)
	}
	if onBroadcast != nil {
		onBroadcast("already-sent-"+a.ActionID, time.Now().UnixMilli())
	}
	<-ctx.Done()
	time.Sleep(20 * time.Millisecond)
	return TxResult{TxID: "already-sent-" + a.ActionID, Broadcast: true, BroadcastTsMs: time.Now().UnixMilli()}, &phaseError{phase: "commit_status", err: ctx.Err()}
}

// F4: drain expiry must preserve the sent transaction's submit evidence
// and label the never-dispatched dependent as dependency_timeout.
func TestDrainExpiryPreservesBroadcastAndLabelsDependent(t *testing.T) {
	dir := t.TempDir()
	traceDir := filepath.Join(dir, "trace")
	outDir := filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	fake := &drainBlockClient{fakeClient{outDir: outDir}}
	cfg := Config{TraceDir: traceDir, OutDir: outDir, DrainTimeout: 30 * time.Millisecond}
	if err := Run(context.Background(), cfg, fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	events := readRawEvents(t, outDir)
	byID := map[string]RawEvent{}
	for _, ev := range events {
		byID[ev.ActionID] = ev
	}
	t1, ok := byID["t1"]
	if !ok {
		t.Fatalf("missing t1 event in %v", events)
	}
	if t1.SubmitTsMs <= 0 || t1.TxHash != "already-sent-t1" {
		t.Fatalf("t1 broadcast evidence lost at drain expiry: %+v", t1)
	}
	if t1.Status != "timeout" || t1.ErrorCode != "commit_status_timeout" {
		t.Fatalf("t1 outcome=%+v want timeout/commit_status_timeout", t1)
	}
	t2, ok := byID["t2"]
	if !ok {
		t.Fatalf("missing t2 event in %v", events)
	}
	if t2.SubmitTsMs != 0 || t2.TxHash != "" {
		t.Fatalf("t2 was never broadcast but carries submit evidence: %+v", t2)
	}
	if t2.Status != "timeout" || t2.ErrorCode != "dependency_timeout" {
		t.Fatalf("t2 outcome=%+v want timeout/dependency_timeout", t2)
	}
}

// endorseFailClient fails endorsement for timed actions and must never
// invoke onBroadcast (nothing was submitted to the orderer).
type endorseFailClient struct {
	fakeClient
}

func (f *endorseFailClient) SubmitAction(ctx context.Context, input string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error) {
	var a TraceAction
	_ = json.Unmarshal([]byte(input), &a)
	if a.Phase == "timed" {
		return TxResult{}, &phaseError{phase: "endorse", err: status.Error(codes.PermissionDenied, "forbidden")}
	}
	return f.fakeClient.SubmitAction(ctx, input, onBroadcast)
}

// F3: an endorsement failure is not a submission: submit_ts_ms stays 0
// and no tx hash is reported, even though a proposal ID existed.
func TestEndorseFailureIsNotSubmitted(t *testing.T) {
	dir := t.TempDir()
	traceDir := filepath.Join(dir, "trace")
	outDir := filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	fake := &endorseFailClient{fakeClient{outDir: outDir}}
	cfg := Config{TraceDir: traceDir, OutDir: outDir, SubmitTimeout: 5 * time.Second, DrainTimeout: 5 * time.Second}
	if err := Run(context.Background(), cfg, fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	for _, ev := range readRawEvents(t, outDir) {
		if ev.SubmitTsMs != 0 || ev.TxHash != "" {
			t.Fatalf("%s endorsement failure counted as submitted: %+v", ev.ActionID, ev)
		}
		if ev.ActionID == "t1" && (ev.Status != "error" || ev.ErrorCode != "endorse_error") {
			t.Fatalf("t1 outcome=%+v want error/endorse_error", ev)
		}
	}
}

// blockingWarmupClient blocks inside warmup until released, recording
// whether trace-start.json existed at that moment (F23 at runtime).
type blockingWarmupClient struct {
	fakeClient
	entered chan struct{}
	release chan struct{}
	once    sync.Once
}

func (b *blockingWarmupClient) SubmitAction(ctx context.Context, input string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error) {
	var a TraceAction
	_ = json.Unmarshal([]byte(input), &a)
	if a.Phase == "warmup" {
		b.once.Do(func() { close(b.entered) })
		<-b.release
	}
	return b.fakeClient.SubmitAction(ctx, input, onBroadcast)
}

// F23: while warmup is still blocked (not applied), the marker must NOT
// exist; it appears only after warmup completes, before timed dispatch.
func TestMarkerAbsentWhileWarmupBlocked(t *testing.T) {
	dir := t.TempDir()
	traceDir := filepath.Join(dir, "trace")
	outDir := filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	fake := &blockingWarmupClient{
		fakeClient: fakeClient{outDir: outDir},
		entered:    make(chan struct{}),
		release:    make(chan struct{}),
	}
	done := make(chan error, 1)
	go func() {
		done <- Run(context.Background(), Config{TraceDir: traceDir, OutDir: outDir, SubmitTimeout: 5 * time.Second, DrainTimeout: 5 * time.Second}, fake)
	}()
	select {
	case <-fake.entered:
	case <-time.After(5 * time.Second):
		t.Fatal("warmup never entered SubmitAction")
	}
	// Warmup is blocked mid-flight: marker must be absent now.
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); err == nil {
			t.Fatal("trace-start.json appeared while warmup was blocked")
		}
		time.Sleep(10 * time.Millisecond)
	}
	close(fake.release)
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("Run did not finish after warmup release")
	}
	if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); err != nil {
		t.Fatalf("trace-start.json missing after run: %v", err)
	}
	fake.fakeClient.mu.Lock()
	defer fake.fakeClient.mu.Unlock()
	for i, seen := range fake.warmupMarkerSeen {
		if seen {
			t.Fatalf("warmup call %d saw trace-start.json", i)
		}
	}
	for i, seen := range fake.traceStartSeen {
		if !seen {
			t.Fatalf("timed call %d did not see trace-start.json", i)
		}
	}
}

func readRawEvents(t *testing.T, outDir string) []RawEvent {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(outDir, "raw-events.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	var events []RawEvent
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		var ev RawEvent
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			t.Fatal(err)
		}
		events = append(events, ev)
	}
	return events
}

// grpcErrClient fails one phase with a full gRPC error string.
type grpcErrClient struct {
	fakeClient
	failPhase string
	err       error
}

func (c *grpcErrClient) SubmitAction(ctx context.Context, input string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error) {
	var a TraceAction
	_ = json.Unmarshal([]byte(input), &a)
	if a.Phase == c.failPhase {
		return TxResult{}, c.err
	}
	return c.fakeClient.SubmitAction(ctx, input, onBroadcast)
}

func TestWarmupGRPCErrorPreservedNoRawEvents(t *testing.T) {
	dir := t.TempDir()
	traceDir := filepath.Join(dir, "trace")
	outDir := filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	grpcErr := &phaseError{phase: "endorse", err: fmt.Errorf("rpc error: code = Unavailable desc = peer down")}
	fake := &grpcErrClient{fakeClient: fakeClient{outDir: outDir}, failPhase: "warmup", err: grpcErr}
	cfg := Config{TraceDir: traceDir, OutDir: outDir, SubmitTimeout: 5 * time.Second, DrainTimeout: 5 * time.Second}
	err := Run(context.Background(), cfg, fake)
	if err == nil || !strings.Contains(err.Error(), "peer down") {
		t.Fatalf("warmup error must preserve full gRPC text, got %v", err)
	}
	if !strings.Contains(err.Error(), "endorse_error") {
		t.Fatalf("warmup error must keep stable error_code endorse_error, got %v", err)
	}
	outcome := mapTxResult(TxResult{}, grpcErr)
	if outcome.ErrorCode != "endorse_error" || !strings.Contains(outcome.ErrorMessage, "peer down") {
		t.Fatalf("outcome=%+v want endorse_error with peer down message", outcome)
	}
	if _, serr := os.Stat(filepath.Join(outDir, "raw-events.jsonl")); !os.IsNotExist(serr) {
		t.Fatalf("warmup failure must not create raw-events.jsonl (stat err=%v)", serr)
	}
}

func TestTimedGRPCErrorInRawEvents(t *testing.T) {
	dir := t.TempDir()
	traceDir := filepath.Join(dir, "trace")
	outDir := filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	grpcErr := &phaseError{phase: "endorse", err: fmt.Errorf("rpc error: code = Unavailable desc = peer down")}
	fake := &grpcErrClient{fakeClient: fakeClient{outDir: outDir}, failPhase: "timed", err: grpcErr}
	cfg := Config{TraceDir: traceDir, OutDir: outDir, SubmitTimeout: 5 * time.Second, DrainTimeout: 5 * time.Second}
	if err := Run(context.Background(), cfg, fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	byID := map[string]RawEvent{}
	for _, ev := range readRawEvents(t, outDir) {
		byID[ev.ActionID] = ev
	}
	t1, ok := byID["t1"]
	if !ok {
		t.Fatalf("missing t1 in %v", byID)
	}
	if t1.ErrorCode != "endorse_error" || !strings.Contains(t1.ErrorMessage, "peer down") {
		t.Fatalf("t1=%+v want endorse_error + peer down error_message", t1)
	}
}

// drainTransientClient broadcasts, waits for the drain context to
// expire (giving the sweep time to finalize), then reports its actual
// transient gRPC error. The sweep's generic ctx message must not win.
type drainTransientClient struct {
	fakeClient
}

func (d *drainTransientClient) SubmitAction(ctx context.Context, input string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error) {
	var a TraceAction
	_ = json.Unmarshal([]byte(input), &a)
	if a.Phase != "timed" {
		return d.fakeClient.SubmitAction(ctx, input, onBroadcast)
	}
	if onBroadcast != nil {
		onBroadcast("already-sent-"+a.ActionID, time.Now().UnixMilli())
	}
	<-ctx.Done()
	time.Sleep(50 * time.Millisecond)
	return TxResult{TxID: "already-sent-" + a.ActionID, Broadcast: true, BroadcastTsMs: time.Now().UnixMilli()},
		&phaseError{phase: "commit_status", err: fmt.Errorf("%w; %w", status.Error(codes.Unavailable, "peer down transient"), ctx.Err())}
}

func TestDrainSweepPreservesWorkerTransientMessage(t *testing.T) {
	dir := t.TempDir()
	traceDir := filepath.Join(dir, "trace")
	outDir := filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	fake := &drainTransientClient{fakeClient{outDir: outDir}}
	cfg := Config{TraceDir: traceDir, OutDir: outDir, DrainTimeout: 30 * time.Millisecond}
	if err := Run(context.Background(), cfg, fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	byID := map[string]RawEvent{}
	for _, ev := range readRawEvents(t, outDir) {
		byID[ev.ActionID] = ev
	}
	t1, ok := byID["t1"]
	if !ok {
		t.Fatalf("missing t1 in %v", byID)
	}
	if t1.ErrorCode != "commit_status_timeout" {
		t.Fatalf("t1 outcome=%+v want commit_status_timeout", t1)
	}
	if !strings.Contains(t1.ErrorMessage, "peer down transient") {
		t.Fatalf("t1 error_message=%q lost worker transient (sweep generic won)", t1.ErrorMessage)
	}
	if t1.SubmitTsMs <= 0 || t1.TxHash != "already-sent-t1" {
		t.Fatalf("t1 broadcast evidence lost: %+v", t1)
	}
}

// Worker wins the race against the sweep's finalize call: the sweep
// event (generic deadline) must be discarded, not treated as a late
// worker overwriting the real gRPC diagnostic.
func TestSweepDoesNotOverwriteWorkerDiagnosticWhenWorkerWins(t *testing.T) {
	actions := []parsedAction{{action: TraceAction{ActionID: "a"}}}
	reg := newOutcomeRegistry(actions)
	reg.finalizeUnfinished(func(a TraceAction, sub submissionInfo) RawEvent {
		reg.recordLastError("a", "peer down")
		reg.finalize("a", RawEvent{Status: StatusTimeout, ErrorCode: ErrorCommitStatus, ErrorMessage: "peer down"})
		return RawEvent{Status: StatusTimeout, ErrorCode: ErrorCommitStatus, ErrorMessage: context.DeadlineExceeded.Error()}
	}, actions)
	ev, _ := reg.eventOf("a")
	if ev.ErrorMessage != "peer down" {
		t.Fatalf("got %q; want worker message", ev.ErrorMessage)
	}
}

// Sweep wins finalization: a later worker error updates only the
// diagnostic message of the sweep-produced event, preserving its
// timeout status and stable error_code.
func TestSweepWinThenWorkerUpdatesDiagnosticOnly(t *testing.T) {
	actions := []parsedAction{{action: TraceAction{ActionID: "a"}}}
	reg := newOutcomeRegistry(actions)
	reg.finalizeUnfinished(func(a TraceAction, sub submissionInfo) RawEvent {
		return RawEvent{Status: StatusTimeout, ErrorCode: ErrorCommitStatus, ErrorMessage: context.DeadlineExceeded.Error()}
	}, actions)
	reg.finalize("a", RawEvent{Status: StatusError, ErrorCode: "commit_status_error", ErrorMessage: "peer down"})
	ev, _ := reg.eventOf("a")
	if ev.ErrorMessage != "peer down" {
		t.Fatalf("got %q; want worker message", ev.ErrorMessage)
	}
	if ev.Status != StatusTimeout || ev.ErrorCode != ErrorCommitStatus {
		t.Fatalf("sweep status/code replaced: %+v", ev)
	}
}
