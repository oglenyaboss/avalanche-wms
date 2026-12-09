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

type fakeClient struct {
	mu              sync.Mutex
	bootstrapped    bool
	order           []string
	traceStartSeen  []bool
	outDir          string
	submitCalls     []string
}

func (f *fakeClient) BootstrapKeys(ctx context.Context, keysJSON string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.order = append(f.order, "bootstrap")
	f.bootstrapped = true
	return nil
}

func (f *fakeClient) SubmitAction(ctx context.Context, actionJSON string) (TxResult, error) {
	var a struct {
		ActionID string `json:"action_id"`
		Phase    string `json:"phase"`
	}
	_ = json.Unmarshal([]byte(actionJSON), &a)
	_, statErr := os.Stat(filepath.Join(f.outDir, "trace-start.json"))
	f.mu.Lock()
	defer f.mu.Unlock()
	f.submitCalls = append(f.submitCalls, actionJSON)
	if a.Phase == "timed" {
		f.order = append(f.order, "timed:"+a.ActionID)
		f.traceStartSeen = append(f.traceStartSeen, statErr == nil)
	} else {
		f.order = append(f.order, "warmup:"+a.ActionID)
	}
	return TxResult{
		Code:        peer.TxValidationCode_VALID,
		Payload:     []byte(`{"status":"applied","action_id":"` + a.ActionID + `"}`),
		BlockNumber: 7,
		TxID:        "tx-" + a.ActionID,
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
