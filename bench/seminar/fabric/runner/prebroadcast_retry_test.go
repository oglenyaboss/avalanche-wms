package main

// Pre-broadcast discovery retry regressions (#124 fabric fixes).
//
// Only a positively identified pre-broadcast error may be retried, and
// only on the untimed BootstrapKeys/warmup path: a real Gateway SDK
// *client.EndorseError (typed) with codes.FailedPrecondition and the
// exact discovery-policy message. Endorse failures happen before any
// envelope is broadcast, so re-attempting the whole untimed call cannot
// create a second ordered envelope. Everything else - SubmitError /
// CommitStatusError even with the same status text, a bare gRPC status,
// other codes/messages, any error after onBroadcast fired, and ANY
// timed-path attempt - must never be retried/rebroadcast.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	client "github.com/hyperledger/fabric-gateway/pkg/client"
	gateway "github.com/hyperledger/fabric-protos-go-apiv2/gateway"
	"github.com/hyperledger/fabric-protos-go-apiv2/peer"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const discoveryPolicyText = "no combination of peers can be derived which satisfy the endorsement policy"

const payloadMismatchTopText = "failed to collect enough transaction endorsements, see attached details for more info"
const payloadMismatchDetailText = "ProposalResponsePayloads do not match"

// captureRealEndorseError produces a genuine SDK *client.EndorseError by
// driving the real gateway client against a stub whose Endorse RPC fails
// with the given status. The gatewayFabricClient wraps it in a phaseError
// exactly as in production; classification must see through that wrap.
func captureRealEndorseError(t *testing.T, code codes.Code, msg string) error {
	t.Helper()
	s := &gatewayStub{endorseFailAt: map[int]bool{1: true}, endorseErrCode: code, endorseErrMsg: msg}
	g, gw := newStubGateway(t, s, time.Second)
	defer gw.Close()
	_, err := g.SubmitAction(context.Background(), "{}", nil)
	if err == nil {
		t.Fatalf("stub endorse failure produced no error (code=%v msg=%q)", code, msg)
	}
	var ee *client.EndorseError
	if !errors.As(err, &ee) {
		t.Fatalf("stub endorse failure is %T (%v), want *client.EndorseError in chain", err, err)
	}
	return err
}

type errInvokeConn struct {
	grpc.ClientConnInterface
	err error
}

func (c errInvokeConn) Invoke(ctx context.Context, method string, in, out any, opts ...grpc.CallOption) error {
	return c.err
}

// captureRealEndorseErrorDetailOnly produces a genuine SDK *client.EndorseError
// whose top-level status message is unrelated while an SDK ErrorDetail quotes
// the discovery phrase. The formatted EndorseError.Error() therefore contains
// the phrase only in its Details section; classification must reject it.
func captureRealEndorseErrorDetailOnly(t *testing.T, topMsg string) error {
	t.Helper()
	st, err := status.New(codes.FailedPrecondition, topMsg).WithDetails(
		&gateway.ErrorDetail{Message: "prior diagnostic: " + discoveryPolicyText})
	if err != nil {
		t.Fatal(err)
	}
	gw, err := client.Connect(fakeID{},
		client.WithClientConnection(errInvokeConn{err: st.Err()}),
		client.WithSign(func([]byte) ([]byte, error) { return []byte("s"), nil }))
	if err != nil {
		t.Fatal(err)
	}
	defer gw.Close()
	g := &gatewayFabricClient{
		contract:      gw.GetNetwork("warehouse").GetContract("seminar"),
		submitTimeout: time.Second,
	}
	_, err = g.SubmitAction(context.Background(), "{}", nil)
	if err == nil {
		t.Fatal("detail-only stub failure produced no error")
	}
	var ee *client.EndorseError
	if !errors.As(err, &ee) {
		t.Fatalf("detail-only failure is %T (%v), want *client.EndorseError in chain", err, err)
	}
	if !strings.Contains(ee.Error(), discoveryPolicyText) {
		t.Fatalf("precondition: formatted EndorseError %q must quote the phrase in details", ee.Error())
	}
	return err
}

func detailedStatus(t *testing.T, code codes.Code, msg string, details ...*gateway.ErrorDetail) *status.Status {
	t.Helper()
	st := status.New(code, msg)
	var err error
	for _, d := range details {
		st, err = st.WithDetails(d)
		if err != nil {
			t.Fatal(err)
		}
	}
	return st
}

func captureRealEndorseErrorWithDetails(t *testing.T, code codes.Code, msg string, details ...*gateway.ErrorDetail) error {
	t.Helper()
	st := detailedStatus(t, code, msg, details...)
	gw, err := client.Connect(fakeID{},
		client.WithClientConnection(errInvokeConn{err: st.Err()}),
		client.WithSign(func([]byte) ([]byte, error) { return []byte("s"), nil }))
	if err != nil {
		t.Fatal(err)
	}
	defer gw.Close()
	g := &gatewayFabricClient{
		contract:      gw.GetNetwork("warehouse").GetContract("seminar"),
		submitTimeout: time.Second,
	}
	_, err = g.SubmitAction(context.Background(), "{}", nil)
	if err == nil {
		t.Fatal("detail stub failure produced no error")
	}
	var ee *client.EndorseError
	if !errors.As(err, &ee) {
		t.Fatalf("detail stub failure is %T (%v), want *client.EndorseError in chain", err, err)
	}
	return err
}

func captureRealPayloadMismatchError(t *testing.T) error {
	t.Helper()
	return captureRealEndorseErrorWithDetails(t, codes.Aborted, payloadMismatchTopText,
		&gateway.ErrorDetail{Address: "peer0.org2.example.com:7051", MspId: "Org2MSP", Message: payloadMismatchDetailText},
		&gateway.ErrorDetail{Address: "peer0.org3.example.com:7051", MspId: "Org3MSP", Message: payloadMismatchDetailText})
}

type failMethodConn struct {
	grpc.ClientConnInterface
	inner  grpc.ClientConnInterface
	method string
	err    error
}

func (c failMethodConn) Invoke(ctx context.Context, method string, in, out any, opts ...grpc.CallOption) error {
	if hasSuffix(method, c.method) {
		return c.err
	}
	return c.inner.Invoke(ctx, method, in, out, opts...)
}

func captureRealSubmitErrorWithDetails(t *testing.T, code codes.Code, msg string, details ...*gateway.ErrorDetail) error {
	t.Helper()
	st := detailedStatus(t, code, msg, details...)
	gw, err := client.Connect(fakeID{},
		client.WithClientConnection(failMethodConn{inner: &gatewayStub{}, method: "/Submit", err: st.Err()}),
		client.WithSign(func([]byte) ([]byte, error) { return []byte("s"), nil }))
	if err != nil {
		t.Fatal(err)
	}
	defer gw.Close()
	g := &gatewayFabricClient{
		contract:      gw.GetNetwork("warehouse").GetContract("seminar"),
		submitTimeout: time.Second,
	}
	_, err = g.SubmitAction(context.Background(), "{}", nil)
	if err == nil {
		t.Fatal("submit stub failure produced no error")
	}
	var se *client.SubmitError
	if !errors.As(err, &se) {
		t.Fatalf("submit stub failure is %T (%v), want *client.SubmitError in chain", err, err)
	}
	return err
}

func captureRealSubmitError(t *testing.T, code codes.Code, msg string) error {
	t.Helper()
	s := &gatewayStub{submitFail: true, submitErrCode: code, submitErrMsg: msg}
	g, gw := newStubGateway(t, s, time.Second)
	defer gw.Close()
	_, err := g.SubmitAction(context.Background(), "{}", nil)
	if err == nil {
		t.Fatalf("stub submit failure produced no error (code=%v msg=%q)", code, msg)
	}
	var se *client.SubmitError
	if !errors.As(err, &se) {
		t.Fatalf("stub submit failure is %T (%v), want *client.SubmitError in chain", err, err)
	}
	return err
}

func captureRealCommitStatusError(t *testing.T, code codes.Code, msg string) error {
	t.Helper()
	s := &gatewayStub{commitFail: true, commitErrCode: code, commitErrMsg: msg}
	g, gw := newStubGateway(t, s, time.Second)
	defer gw.Close()
	_, err := g.SubmitAction(context.Background(), "{}", nil)
	if err == nil {
		t.Fatalf("stub commit-status failure produced no error (code=%v msg=%q)", code, msg)
	}
	var ce *client.CommitStatusError
	if !errors.As(err, &ce) {
		t.Fatalf("stub commit-status failure is %T (%v), want *client.CommitStatusError in chain", err, err)
	}
	return err
}

func TestPreBroadcastDiscoveryClassification(t *testing.T) {
	discoveryErr := captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText)
	cases := []struct {
		name string
		err  error
		want bool
	}{
		{"real EndorseError FailedPrecondition exact discovery text", discoveryErr, true},
		{"real EndorseError archived shape (discovery text + colon suffix)",
			captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText+": no peer combination can satisfy the endorsement policy"), true},
		{"real EndorseError discovery phrase only in SDK detail (different top-level message)",
			captureRealEndorseErrorDetailOnly(t, "permanent endorsement failure"), false},
		{"real EndorseError FailedPrecondition discovery text with junk prefix",
			captureRealEndorseError(t, codes.FailedPrecondition, "prefix "+discoveryPolicyText), false},
		{"real EndorseError FailedPrecondition discovery text with trailing junk (no colon)",
			captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText+" trailing junk"), false},
		{"real EndorseError FailedPrecondition other text",
			captureRealEndorseError(t, codes.FailedPrecondition, "some other precondition failure"), false},
		{"real EndorseError Unavailable exact discovery text",
			captureRealEndorseError(t, codes.Unavailable, discoveryPolicyText), false},
		{"real EndorseError PermissionDenied exact discovery text",
			captureRealEndorseError(t, codes.PermissionDenied, discoveryPolicyText), false},
		{"real SubmitError FailedPrecondition exact discovery text (maybe broadcast)",
			captureRealSubmitError(t, codes.FailedPrecondition, discoveryPolicyText), false},
		{"real CommitStatusError FailedPrecondition exact discovery text (already broadcast)",
			captureRealCommitStatusError(t, codes.FailedPrecondition, discoveryPolicyText), false},
		{"bare gRPC FailedPrecondition exact discovery text (untyped)",
			status.Error(codes.FailedPrecondition, discoveryPolicyText), false},
		{"phaseError endorse wrapping bare status (untyped)",
			&phaseError{phase: "endorse", err: status.Error(codes.FailedPrecondition, discoveryPolicyText)}, false},
		{"generic error carrying discovery text only",
			fmt.Errorf("endorse error: rpc error: code = FailedPrecondition desc = %s", discoveryPolicyText), false},
		{"nil", nil, false},
	}
	for _, tc := range cases {
		if got := isPreBroadcastDiscoveryError(tc.err); got != tc.want {
			t.Errorf("%s: isPreBroadcastDiscoveryError=%v want %v (err=%v)", tc.name, got, tc.want, tc.err)
		}
	}
}

// preBroadcastClient is a fake FabricClient whose BootstrapKeys/SubmitAction
// return queued errors per call and record broadcasts. broadcastOnErr
// models "envelope was attempted": the client invokes onBroadcast first.
type preBroadcastClient struct {
	mu             sync.Mutex
	outDir         string
	bootstrapErrs  []error
	bootstrapN     int
	submitErrs     map[string][]error
	broadcastOnErr map[string]bool
	submitN        map[string]int
	broadcastN     map[string]int
}

func (f *preBroadcastClient) BootstrapKeys(ctx context.Context, keysJSON string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.bootstrapN++
	if len(f.bootstrapErrs) > 0 {
		err := f.bootstrapErrs[0]
		f.bootstrapErrs = f.bootstrapErrs[1:]
		return err
	}
	return nil
}

func (f *preBroadcastClient) SubmitAction(ctx context.Context, actionJSON string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error) {
	var a TraceAction
	_ = json.Unmarshal([]byte(actionJSON), &a)
	f.mu.Lock()
	if f.submitN == nil {
		f.submitN = map[string]int{}
	}
	if f.broadcastN == nil {
		f.broadcastN = map[string]int{}
	}
	f.submitN[a.ActionID]++
	var err error
	if q := f.submitErrs[a.ActionID]; len(q) > 0 {
		err = q[0]
		f.submitErrs[a.ActionID] = q[1:]
	}
	broadcastOnErr := f.broadcastOnErr[a.ActionID]
	f.mu.Unlock()
	if err != nil {
		if broadcastOnErr && onBroadcast != nil {
			onBroadcast("tx-"+a.ActionID, time.Now().UnixMilli())
			f.mu.Lock()
			f.broadcastN[a.ActionID]++
			f.mu.Unlock()
			return TxResult{TxID: "tx-" + a.ActionID, Broadcast: true, BroadcastTsMs: time.Now().UnixMilli()}, err
		}
		return TxResult{}, err
	}
	if onBroadcast != nil {
		onBroadcast("tx-"+a.ActionID, time.Now().UnixMilli())
		f.mu.Lock()
		f.broadcastN[a.ActionID]++
		f.mu.Unlock()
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

func (f *preBroadcastClient) Close() error { return nil }

func (f *preBroadcastClient) counts(actionID string) (submits, broadcasts int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.submitN[actionID], f.broadcastN[actionID]
}

func retryTestConfig(traceDir, outDir string) Config {
	// Production retry budget/backoff throughout: no test-only overrides.
	return Config{
		TraceDir:      traceDir,
		OutDir:        outDir,
		SubmitTimeout: 5 * time.Second,
		DrainTimeout:  5 * time.Second,
	}
}

func assertNoMarker(t *testing.T, outDir string) {
	t.Helper()
	if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("trace-start.json must be absent (stat err=%v)", err)
	}
}

func TestBootstrapDiscoveryEndorseErrorRetriedThenSucceeds(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	discoveryErr := captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText)
	fake := &preBroadcastClient{outDir: outDir, bootstrapErrs: []error{discoveryErr, discoveryErr}}
	if err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	fake.mu.Lock()
	n := fake.bootstrapN
	fake.mu.Unlock()
	if n != 3 {
		t.Fatalf("BootstrapKeys calls=%d want 3 (2 discovery failures + success)", n)
	}
	if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); err != nil {
		t.Fatalf("trace-start.json missing after bootstrap recovery: %v", err)
	}
}

func TestBootstrapNonDiscoveryErrorsNotRetried(t *testing.T) {
	cases := []struct {
		name string
		err  error
	}{
		{"EndorseError FailedPrecondition other text",
			captureRealEndorseError(t, codes.FailedPrecondition, "some other precondition failure")},
		{"EndorseError Unavailable discovery text",
			captureRealEndorseError(t, codes.Unavailable, discoveryPolicyText)},
		{"SubmitError FailedPrecondition discovery text (may have broadcast)",
			captureRealSubmitError(t, codes.FailedPrecondition, discoveryPolicyText)},
		{"bare FailedPrecondition discovery text",
			status.Error(codes.FailedPrecondition, discoveryPolicyText)},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
			writeTestTrace(t, traceDir)
			fake := &preBroadcastClient{outDir: outDir, bootstrapErrs: []error{tc.err, tc.err, tc.err}}
			err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake)
			if err == nil {
				t.Fatal("Run must fail on non-retryable BootstrapKeys error")
			}
			fake.mu.Lock()
			n := fake.bootstrapN
			fake.mu.Unlock()
			if n != 1 {
				t.Fatalf("BootstrapKeys calls=%d want exactly 1 (no retry)", n)
			}
			assertNoMarker(t, outDir)
		})
	}
}

func TestBootstrapDiscoveryPersistentTerminatesBounded(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	discoveryErr := captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText)
	fake := &preBroadcastClient{outDir: outDir,
		bootstrapErrs: []error{discoveryErr, discoveryErr, discoveryErr, discoveryErr, discoveryErr, discoveryErr}}
	err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake)
	if err == nil {
		t.Fatal("Run must fail when discovery error persists past the retry budget")
	}
	fake.mu.Lock()
	n := fake.bootstrapN
	fake.mu.Unlock()
	if n != preBroadcastRetryAttempts {
		t.Fatalf("BootstrapKeys calls=%d want exactly %d (production attempt budget)", n, preBroadcastRetryAttempts)
	}
	assertNoMarker(t, outDir)
}

func TestWarmupDiscoveryEndorseErrorRetriedWithoutBroadcast(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	discoveryErr := captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText)
	fake := &preBroadcastClient{outDir: outDir, submitErrs: map[string][]error{"w1": {discoveryErr}}}
	if err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	submits, broadcasts := fake.counts("w1")
	if submits != 2 {
		t.Fatalf("warmup w1 submits=%d want 2 (discovery failure + one retry)", submits)
	}
	if broadcasts != 1 {
		t.Fatalf("warmup w1 broadcasts=%d want exactly 1 (failed attempt never broadcast)", broadcasts)
	}
	if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); err != nil {
		t.Fatalf("trace-start.json missing after warmup recovery: %v", err)
	}
}

// F1: one drain deadline per warmup action spans the backoff waits and
// every attempt. With a 20ms drain budget the production backoff (200ms)
// cannot elapse before expiry: exactly one submit, phase preserved, no marker.
func TestWarmupDeadlineExpiresDuringBackoffNoMarker(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	discoveryErr := captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText)
	fake := &preBroadcastClient{outDir: outDir, submitErrs: map[string][]error{"w1": {discoveryErr}}}
	cfg := retryTestConfig(traceDir, outDir)
	cfg.DrainTimeout = 20 * time.Millisecond
	err := Run(context.Background(), cfg, fake)
	if err == nil {
		t.Fatal("Run must fail when the warmup deadline expires during backoff")
	}
	submits, _ := fake.counts("w1")
	if submits != 1 {
		t.Fatalf("warmup w1 submits=%d want exactly 1 (deadline expired before retry)", submits)
	}
	if !strings.Contains(err.Error(), "warmup seq=1 w1") || !strings.Contains(err.Error(), `error_code="endorse_error"`) {
		t.Fatalf("warmup error %q must preserve seq/action and endorse phase code", err)
	}
	assertNoMarker(t, outDir)
}

func TestWarmupDiscoveryErrorAfterBroadcastNotRetried(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	discoveryErr := captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText)
	fake := &preBroadcastClient{
		outDir:         outDir,
		submitErrs:     map[string][]error{"w1": {discoveryErr, discoveryErr}},
		broadcastOnErr: map[string]bool{"w1": true},
	}
	err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake)
	if err == nil {
		t.Fatal("Run must fail when warmup action errors after broadcast")
	}
	submits, broadcasts := fake.counts("w1")
	if submits != 1 || broadcasts != 1 {
		t.Fatalf("warmup w1 submits=%d broadcasts=%d want exactly 1/1 (no second envelope)", submits, broadcasts)
	}
	if !strings.Contains(err.Error(), `error_code="endorse_error"`) {
		t.Fatalf("warmup error %q must carry stable error_code endorse_error", err)
	}
	assertNoMarker(t, outDir)
}

func TestWarmupPermanentEndorseErrorSurfacedWithPhaseCode(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	const sentinel = "SENTINEL_SECRET_SHOULD_NOT_LEAK"
	permErr := captureRealEndorseError(t, codes.PermissionDenied, "denied "+sentinel)
	fake := &preBroadcastClient{outDir: outDir, submitErrs: map[string][]error{"w1": {permErr}}}
	err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake)
	if err == nil {
		t.Fatal("Run must fail when warmup action fails permanently")
	}
	submits, _ := fake.counts("w1")
	if submits != 1 {
		t.Fatalf("warmup w1 submits=%d want exactly 1 (permanent error not retried)", submits)
	}
	msg := err.Error()
	if !strings.Contains(msg, "warmup seq=1 w1") {
		t.Fatalf("warmup error %q must identify seq/action", msg)
	}
	if !strings.Contains(msg, `error_code="endorse_error"`) {
		t.Fatalf("warmup error %q must carry stable phase error_code", msg)
	}
	if !strings.Contains(msg, sentinel) {
		t.Fatalf("warmup error %q must preserve the full gRPC text (diagnostic contract: stderr/fabric-runner.log carries it)", msg)
	}
	assertNoMarker(t, outDir)
}

func TestTimedDiscoveryEndorseErrorNotRetried(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	discoveryErr := captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText)
	fake := &preBroadcastClient{outDir: outDir, submitErrs: map[string][]error{"t1": {discoveryErr, discoveryErr}}}
	if err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake); err != nil {
		t.Fatalf("Run: %v (timed failures are events, not Run errors)", err)
	}
	submits, broadcasts := fake.counts("t1")
	if submits != 1 {
		t.Fatalf("timed t1 submits=%d want exactly 1 (timed path never retries)", submits)
	}
	if broadcasts != 0 {
		t.Fatalf("timed t1 broadcasts=%d want 0 (endorse never completed)", broadcasts)
	}
	events := readRawEvents(t, outDir)
	byID := map[string]RawEvent{}
	for _, ev := range events {
		byID[ev.ActionID] = ev
	}
	t1 := byID["t1"]
	if t1.Status != StatusError || t1.ErrorCode != "endorse_error" {
		t.Fatalf("t1 outcome=%+v want error/endorse_error", t1)
	}
	if t1.SubmitTsMs != 0 || t1.TxHash != "" {
		t.Fatalf("t1 endorse failure must carry no submit evidence: %+v", t1)
	}
	if n, _ := fake.counts("t2"); n != 0 {
		t.Fatalf("dependent t2 submits=%d want 0 (dependency failed)", n)
	}
}

// TestRealGatewayBootstrapArchivedSuffixShapeRetried pins the exact
// live k2 failure shape (2026-12-10 stand): BootstrapKeys via the real
// SDK SubmitWithContext returning "submit: endorse error: rpc error:
// code = FailedPrecondition desc = <discovery text>: no peer
// combination can satisfy the endorsement policy". The typed
// *client.EndorseError survives BootstrapKeys' phaseError wrap, the
// existing classifier accepts the archived colon suffix, and Run
// retries the untimed bootstrap call to success - proving the SDK
// path does not lose its type. (Whether the fixed 5-attempt budget
// outlasts live gateway discovery forming three endorsers is a
// separate, unobserved timing question; see payload D3.)
func TestRealGatewayBootstrapArchivedSuffixShapeRetried(t *testing.T) {
	suffixMsg := discoveryPolicyText + ": no peer combination can satisfy the endorsement policy"
	// Direct shape check through the production BootstrapKeys wrapper.
	s0 := &gatewayStub{endorseFailAt: map[int]bool{1: true},
		endorseErrCode: codes.FailedPrecondition, endorseErrMsg: suffixMsg}
	g0, gw0 := newStubGateway(t, s0, time.Second)
	err := g0.BootstrapKeys(context.Background(), "{}")
	gw0.Close()
	if err == nil {
		t.Fatal("BootstrapKeys stub failure produced no error")
	}
	if !strings.HasPrefix(err.Error(), "submit: endorse error: rpc error: code = FailedPrecondition desc = "+suffixMsg) {
		t.Fatalf("BootstrapKeys error shape=%q; want exact live archived shape", err)
	}
	if !isPreBroadcastDiscoveryError(err) {
		t.Fatalf("live archived shape not classified retryable: %v", err)
	}
	// And through Run(): one discovery failure at bootstrap, then success.
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	s := &gatewayStub{
		endorseFailAt:  map[int]bool{1: true},
		endorseErrCode: codes.FailedPrecondition,
		endorseErrMsg:  suffixMsg,
		endorsePayload: []byte(`{"status":"applied","result":"bootstrapped"}`),
	}
	g, gw := newStubGateway(t, s, 5*time.Second)
	defer gw.Close()
	if err := Run(context.Background(), retryTestConfig(traceDir, outDir), g); err != nil {
		t.Fatalf("Run: %v", err)
	}
	s.mu.Lock()
	endorseCalls := s.endorseCalls
	ids := append([]string(nil), s.ids...)
	s.mu.Unlock()
	if endorseCalls != 5 {
		t.Fatalf("endorse calls=%d want 5 (bootstrap fail+retry, warmup, 2 timed)", endorseCalls)
	}
	if len(ids) != 4 {
		t.Fatalf("submit RPCs=%d want exactly 4 (one per endorsed envelope), ids=%v", len(ids), ids)
	}
	if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); err != nil {
		t.Fatalf("trace-start.json missing: %v", err)
	}
}

// TestRealGatewayBootstrapAndWarmupDiscoveryRetry drives the real SDK
// client through Run(): the stub fails the BootstrapKeys endorse once
// and the first warmup endorse once with the discovery FailedPrecondition;
// the untimed retry must complete both without any second broadcast.
func TestRealGatewayBootstrapAndWarmupDiscoveryRetry(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	// Endorse call order: 1=BootstrapKeys (fail), 2=BootstrapKeys retry,
	// 3=warmup w1 (fail), 4=warmup retry, 5..=timed.
	s := &gatewayStub{
		endorseFailAt:  map[int]bool{1: true, 3: true},
		endorseErrCode: codes.FailedPrecondition,
		endorseErrMsg:  discoveryPolicyText,
		endorsePayload: []byte(`{"status":"applied","result":"bootstrapped"}`),
	}
	g, gw := newStubGateway(t, s, 5*time.Second)
	defer gw.Close()
	cfg := retryTestConfig(traceDir, outDir)
	if err := Run(context.Background(), cfg, g); err != nil {
		t.Fatalf("Run: %v", err)
	}
	s.mu.Lock()
	endorseCalls := s.endorseCalls
	ids := append([]string(nil), s.ids...)
	s.mu.Unlock()
	if endorseCalls != 6 {
		t.Fatalf("endorse calls=%d want 6 (bootstrap fail+ok, warmup fail+ok, 2 timed)", endorseCalls)
	}
	// Exactly one Submit RPC per successful endorsement:
	// bootstrap, warmup, t1, t2. The two discovery failures never submitted.
	if len(ids) != 4 {
		t.Fatalf("submit RPCs=%d want exactly 4 (one per endorsed envelope), ids=%v", len(ids), ids)
	}
	if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); err != nil {
		t.Fatalf("trace-start.json missing: %v", err)
	}
	for _, ev := range readRawEvents(t, outDir) {
		if ev.Status != StatusApplied {
			t.Fatalf("event=%+v want applied", ev)
		}
	}
}

func TestWarmupPayloadMismatchRetriedBeforeBroadcast(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	mismatchErr := captureRealPayloadMismatchError(t)
	var ee *client.EndorseError
	if !errors.As(mismatchErr, &ee) {
		t.Fatalf("precondition: %T (%v), want *client.EndorseError", mismatchErr, mismatchErr)
	}
	st := ee.GRPCStatus()
	if st == nil || st.Code() != codes.Aborted || st.Message() != payloadMismatchTopText {
		t.Fatalf("precondition: status=%v want Aborted %q", st, payloadMismatchTopText)
	}
	foundDetail := false
	for _, d := range ee.Details() {
		if d.GetMessage() == payloadMismatchDetailText {
			foundDetail = true
		}
	}
	if !foundDetail {
		t.Fatalf("precondition: details=%v want typed detail %q", ee.Details(), payloadMismatchDetailText)
	}
	fake := &preBroadcastClient{outDir: outDir, submitErrs: map[string][]error{"w1": {mismatchErr}}}
	if err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake); err != nil {
		t.Fatalf("Run: %v", err)
	}
	submits, broadcasts := fake.counts("w1")
	if submits != 2 {
		t.Fatalf("warmup w1 submits=%d want 2 (payload mismatch failure + one retry)", submits)
	}
	if broadcasts != 1 {
		t.Fatalf("warmup w1 broadcasts=%d want exactly 1 (failed attempt never broadcast)", broadcasts)
	}
	if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); err != nil {
		t.Fatalf("trace-start.json missing after warmup recovery: %v", err)
	}
}

func TestPreBroadcastPayloadMismatchClassification(t *testing.T) {
	exactDetail := &gateway.ErrorDetail{Address: "peer0.org2.example.com:7051", MspId: "Org2MSP", Message: payloadMismatchDetailText}
	bare := detailedStatus(t, codes.Aborted, payloadMismatchTopText, exactDetail).Err()
	cases := []struct {
		name string
		err  error
		want bool
	}{
		{"real EndorseError Aborted exact desc and exact detail", captureRealPayloadMismatchError(t), true},
		{"real EndorseError exact detail as second detail",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, payloadMismatchTopText,
				&gateway.ErrorDetail{Address: "peer0.org1.example.com:7051", MspId: "Org1MSP", Message: "some other detail"}, exactDetail), true},
		{"real EndorseError Aborted exact desc other detail",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, payloadMismatchTopText,
				&gateway.ErrorDetail{Address: "peer0.org2.example.com:7051", MspId: "Org2MSP", Message: "some other detail"}), false},
		{"real EndorseError Aborted exact desc no details",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, payloadMismatchTopText), false},
		{"real EndorseError Aborted exact desc detail trailing space",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, payloadMismatchTopText,
				&gateway.ErrorDetail{Message: payloadMismatchDetailText + " "}), false},
		{"real EndorseError Aborted exact desc detail prefixed",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, payloadMismatchTopText,
				&gateway.ErrorDetail{Message: "Message: " + payloadMismatchDetailText}), false},
		{"real EndorseError FailedPrecondition exact desc and detail",
			captureRealEndorseErrorWithDetails(t, codes.FailedPrecondition, payloadMismatchTopText, exactDetail), false},
		{"real EndorseError Unavailable exact desc and detail",
			captureRealEndorseErrorWithDetails(t, codes.Unavailable, payloadMismatchTopText, exactDetail), false},
		{"real EndorseError Aborted prefix-only desc and exact detail",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, "failed to collect enough transaction endorsements", exactDetail), false},
		{"real EndorseError Aborted exact desc plus suffix and exact detail",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, payloadMismatchTopText+": extra", exactDetail), false},
		{"real EndorseError Aborted detail phrase only in top message",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, "endorse failed: "+payloadMismatchDetailText,
				&gateway.ErrorDetail{Message: "some other detail"}), false},
		{"real SubmitError Aborted exact desc and detail",
			captureRealSubmitErrorWithDetails(t, codes.Aborted, payloadMismatchTopText, exactDetail), false},
		{"bare gRPC Aborted exact desc and detail (untyped)", bare, false},
		{"phaseError endorse wrapping bare status (untyped)", &phaseError{phase: "endorse", err: bare}, false},
		{"generic error carrying formatted live text only",
			fmt.Errorf("endorse error: rpc error: code = Aborted desc = %s\nDetails:\n  - Message: %s", payloadMismatchTopText, payloadMismatchDetailText), false},
		{"real discovery EndorseError", captureRealEndorseError(t, codes.FailedPrecondition, discoveryPolicyText), false},
		{"nil", nil, false},
	}
	for _, tc := range cases {
		if got := isPreBroadcastPayloadMismatchError(tc.err); got != tc.want {
			t.Errorf("%s: isPreBroadcastPayloadMismatchError=%v want %v (err=%v)", tc.name, got, tc.want, tc.err)
		}
	}
	if isPreBroadcastDiscoveryError(captureRealPayloadMismatchError(t)) {
		t.Error("payload mismatch error must not classify as discovery error")
	}
}

func TestWarmupPayloadMismatchPersistentBounded(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	mismatchErr := captureRealPayloadMismatchError(t)
	queue := []error{mismatchErr, mismatchErr, mismatchErr, mismatchErr, mismatchErr, mismatchErr}
	fake := &preBroadcastClient{outDir: outDir, submitErrs: map[string][]error{"w1": queue}}
	err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake)
	if err == nil {
		t.Fatal("Run must fail when payload mismatch persists past the retry budget")
	}
	submits, broadcasts := fake.counts("w1")
	if submits != 5 {
		t.Fatalf("warmup w1 submits=%d want exactly 5", submits)
	}
	if broadcasts != 0 {
		t.Fatalf("warmup w1 broadcasts=%d want 0 (failed attempts never broadcast)", broadcasts)
	}
	if !strings.Contains(err.Error(), "endorse_error") || !strings.Contains(err.Error(), payloadMismatchDetailText) {
		t.Fatalf("warmup error %q must carry endorse_error and the payload mismatch detail", err)
	}
	assertNoMarker(t, outDir)
}

func TestWarmupPayloadMismatchAfterBroadcastNotRetried(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	mismatchErr := captureRealPayloadMismatchError(t)
	fake := &preBroadcastClient{
		outDir:         outDir,
		submitErrs:     map[string][]error{"w1": {mismatchErr, mismatchErr}},
		broadcastOnErr: map[string]bool{"w1": true},
	}
	err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake)
	if err == nil {
		t.Fatal("Run must fail when warmup action errors after broadcast")
	}
	submits, broadcasts := fake.counts("w1")
	if submits != 1 || broadcasts != 1 {
		t.Fatalf("warmup w1 submits=%d broadcasts=%d want exactly 1/1 (no second envelope)", submits, broadcasts)
	}
	if !strings.Contains(err.Error(), `error_code="endorse_error"`) {
		t.Fatalf("warmup error %q must carry stable error_code endorse_error", err)
	}
	assertNoMarker(t, outDir)
}

func TestWarmupPayloadMismatchNearMissesNotRetried(t *testing.T) {
	exactDetail := &gateway.ErrorDetail{Address: "peer0.org2.example.com:7051", MspId: "Org2MSP", Message: payloadMismatchDetailText}
	cases := []struct {
		name string
		err  error
	}{
		{"Aborted exact desc other detail",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, payloadMismatchTopText,
				&gateway.ErrorDetail{Message: "some other detail"})},
		{"FailedPrecondition exact desc and detail",
			captureRealEndorseErrorWithDetails(t, codes.FailedPrecondition, payloadMismatchTopText, exactDetail)},
		{"Aborted prefix-only desc and exact detail",
			captureRealEndorseErrorWithDetails(t, codes.Aborted, "failed to collect enough transaction endorsements", exactDetail)},
		{"SubmitError Aborted exact desc and detail",
			captureRealSubmitErrorWithDetails(t, codes.Aborted, payloadMismatchTopText, exactDetail)},
		{"bare Aborted exact desc and detail",
			detailedStatus(t, codes.Aborted, payloadMismatchTopText, exactDetail).Err()},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
			writeTestTrace(t, traceDir)
			fake := &preBroadcastClient{outDir: outDir, submitErrs: map[string][]error{"w1": {tc.err, tc.err}}}
			err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake)
			if err == nil {
				t.Fatal("Run must fail on non-retryable warmup error")
			}
			submits, broadcasts := fake.counts("w1")
			if submits != 1 || broadcasts != 0 {
				t.Fatalf("warmup w1 submits=%d broadcasts=%d want exactly 1/0 (no retry)", submits, broadcasts)
			}
			assertNoMarker(t, outDir)
		})
	}
}

func TestTimedPayloadMismatchNotRetried(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	mismatchErr := captureRealPayloadMismatchError(t)
	fake := &preBroadcastClient{outDir: outDir, submitErrs: map[string][]error{"t1": {mismatchErr, mismatchErr}}}
	if err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake); err != nil {
		t.Fatalf("Run: %v (timed failures are events, not Run errors)", err)
	}
	submits, broadcasts := fake.counts("t1")
	if submits != 1 {
		t.Fatalf("timed t1 submits=%d want exactly 1 (timed path never retries)", submits)
	}
	if broadcasts != 0 {
		t.Fatalf("timed t1 broadcasts=%d want 0 (endorse never completed)", broadcasts)
	}
	byID := map[string]RawEvent{}
	for _, ev := range readRawEvents(t, outDir) {
		byID[ev.ActionID] = ev
	}
	t1 := byID["t1"]
	if t1.Status != StatusError || t1.ErrorCode != "endorse_error" {
		t.Fatalf("t1 outcome=%+v want error/endorse_error", t1)
	}
	if !strings.Contains(t1.ErrorMessage, payloadMismatchDetailText) {
		t.Fatalf("t1 error_message=%q must preserve payload mismatch detail", t1.ErrorMessage)
	}
	if t1.SubmitTsMs != 0 || t1.TxHash != "" {
		t.Fatalf("t1 endorse failure must carry no submit evidence: %+v", t1)
	}
	if n, _ := fake.counts("t2"); n != 0 {
		t.Fatalf("dependent t2 submits=%d want 0 (dependency failed)", n)
	}
}

func TestBootstrapPayloadMismatchNotRetried(t *testing.T) {
	dir := t.TempDir()
	traceDir, outDir := filepath.Join(dir, "trace"), filepath.Join(dir, "out")
	writeTestTrace(t, traceDir)
	mismatchErr := captureRealPayloadMismatchError(t)
	fake := &preBroadcastClient{outDir: outDir, bootstrapErrs: []error{mismatchErr, mismatchErr, mismatchErr}}
	err := Run(context.Background(), retryTestConfig(traceDir, outDir), fake)
	if err == nil {
		t.Fatal("Run must fail on BootstrapKeys payload mismatch (warmup-only retry)")
	}
	fake.mu.Lock()
	n := fake.bootstrapN
	fake.mu.Unlock()
	if n != 1 {
		t.Fatalf("BootstrapKeys calls=%d want exactly 1 (no retry)", n)
	}
	assertNoMarker(t, outDir)
}
