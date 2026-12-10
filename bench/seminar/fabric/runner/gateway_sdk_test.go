package main

// Real Gateway SDK regressions (adapted from the #123 review overlay
// rv123_test.go) against an in-process gRPC stand-in. These pin the
// single-broadcast contract: once the envelope may have been submitted,
// a slow/failed commit-status wait polls the original txID only.

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	client "github.com/hyperledger/fabric-gateway/pkg/client"
	common "github.com/hyperledger/fabric-protos-go-apiv2/common"
	gateway "github.com/hyperledger/fabric-protos-go-apiv2/gateway"
	peer "github.com/hyperledger/fabric-protos-go-apiv2/peer"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
)

type fakeID struct{}

func (fakeID) MspID() string { return "Org1" }
func (fakeID) Credentials() []byte {
	return []byte("fake")
}

type gatewayStub struct {
	grpc.ClientConnInterface
	mu             sync.Mutex
	mode           string
	ids            []string
	gstatus        int
	endorseCalls   int
	endorseFailAt  map[int]bool
	endorseErrCode codes.Code
	endorseErrMsg  string
	endorsePayload []byte
	submitFail     bool
	submitErrCode  codes.Code
	submitErrMsg   string
	commitFail     bool
	commitErrCode  codes.Code
	commitErrMsg   string
}

func stubPack(m proto.Message) []byte {
	b, e := proto.Marshal(m)
	if e != nil {
		panic(e)
	}
	return b
}

func (s *gatewayStub) Invoke(ctx context.Context, method string, in, out any, opts ...grpc.CallOption) error {
	switch {
	case hasSuffix(method, "/Endorse"):
		s.mu.Lock()
		s.endorseCalls++
		call := s.endorseCalls
		failAt := s.endorseFailAt[call]
		code, msg, payload := s.endorseErrCode, s.endorseErrMsg, s.endorsePayload
		mode := s.mode
		s.mu.Unlock()
		if failAt {
			return status.Error(code, msg)
		}
		if mode == "endorse-deadline" {
			return status.Error(codes.DeadlineExceeded, "endorse expired")
		}
		if len(payload) == 0 {
			payload = []byte(`{"status":"applied"}`)
		}
		r := stubPack(&peer.ChaincodeAction{Response: &peer.Response{Payload: payload}})
		a := stubPack(&peer.ChaincodeActionPayload{Action: &peer.ChaincodeEndorsedAction{ProposalResponsePayload: stubPack(&peer.ProposalResponsePayload{Extension: r})}})
		d := stubPack(&peer.Transaction{Actions: []*peer.TransactionAction{{Payload: a}}})
		out.(*gateway.EndorseResponse).PreparedTransaction = &common.Envelope{Payload: stubPack(&common.Payload{Data: d})}
	case hasSuffix(method, "/Submit"):
		s.mu.Lock()
		s.ids = append(s.ids, in.(*gateway.SubmitRequest).TransactionId)
		submitFail, scode, smsg, mode := s.submitFail, s.submitErrCode, s.submitErrMsg, s.mode
		s.mu.Unlock()
		if submitFail {
			return status.Error(scode, smsg)
		}
		if mode == "small-budget" {
			<-ctx.Done()
			return status.Error(codes.DeadlineExceeded, "submit expired")
		}
	case hasSuffix(method, "/CommitStatus"):
		s.mu.Lock()
		s.gstatus++
		gs := s.gstatus
		commitFail, ccode, cmsg, mode := s.commitFail, s.commitErrCode, s.commitErrMsg, s.mode
		s.mu.Unlock()
		if commitFail {
			return status.Error(ccode, cmsg)
		}
		if mode == "deny" {
			return status.Error(codes.PermissionDenied, "forbidden")
		}
		if mode == "slow" && gs == 1 {
			return status.Error(codes.DeadlineExceeded, "late status")
		}
		if mode == "unavailable-then-block" {
			if gs == 1 {
				return status.Error(codes.Unavailable, "peer down transient")
			}
			<-ctx.Done()
			return status.Error(codes.DeadlineExceeded, "status call expired")
		}
		out.(*gateway.CommitStatusResponse).Result = peer.TxValidationCode_VALID
	}
	return nil
}

func hasSuffix(s, suffix string) bool {
	return len(s) >= len(suffix) && s[len(s)-len(suffix):] == suffix
}

func newStubGateway(t *testing.T, s *gatewayStub, submitTimeout time.Duration) (*gatewayFabricClient, *client.Gateway) {
	t.Helper()
	gw, e := client.Connect(fakeID{}, client.WithClientConnection(s), client.WithSign(func([]byte) ([]byte, error) { return []byte("s"), nil }))
	if e != nil {
		t.Fatal(e)
	}
	return &gatewayFabricClient{
		contract:      gw.GetNetwork("warehouse").GetContract("seminar"),
		submitTimeout: submitTimeout,
	}, gw
}

// F1: a delayed first commit status must NOT rebroadcast; the same txID
// is re-polled and the single broadcast is reported once, applied.
func TestGatewaySlowStatusSingleBroadcast(t *testing.T) {
	s := &gatewayStub{mode: "slow"}
	g, gw := newStubGateway(t, s, time.Second)
	defer gw.Close()
	var broadcasts int
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	res, err := g.SubmitAction(ctx, "{}", func(txID string, ts int64) { broadcasts++ })
	if broadcasts != 1 {
		t.Fatalf("broadcasts=%d want exactly 1", broadcasts)
	}
	if len(s.ids) != 1 {
		t.Fatalf("submit RPCs=%d want exactly 1 (ids=%v)", len(s.ids), s.ids)
	}
	out := mapTxResult(res, err)
	if out.Status != "applied" {
		t.Fatalf("outcome=%+v err=%v want applied", out, err)
	}
	if !res.Broadcast || res.BroadcastTsMs <= 0 || res.TxID == "" {
		t.Fatalf("broadcast evidence missing: %+v", res)
	}
}

// F9: a permanent (PermissionDenied) commit-status error returns at once
// as error/commit_status_error with exactly one broadcast, no retry loop.
func TestGatewayStatusPermissionDeniedNoRetry(t *testing.T) {
	s := &gatewayStub{mode: "deny"}
	g, gw := newStubGateway(t, s, time.Second)
	defer gw.Close()
	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	res, err := g.SubmitAction(ctx, "{}", nil)
	elapsed := time.Since(start)
	if len(s.ids) != 1 {
		t.Fatalf("submit RPCs=%d want 1", len(s.ids))
	}
	out := mapTxResult(res, err)
	if out.Status != "error" || out.ErrorCode != "commit_status_error" {
		t.Fatalf("outcome=%+v want error/commit_status_error (err=%v)", out, err)
	}
	if elapsed > 2*time.Second {
		t.Fatalf("definitive status error took %v; must return immediately", elapsed)
	}
	if !res.Broadcast {
		t.Fatalf("broadcast evidence missing: %+v", res)
	}
}

// F11 (real SDK): a gRPC DeadlineExceeded from Endorse maps to timeout,
// with zero broadcasts (nothing was submitted).
func TestGatewayEndorseGRPCDeadlineIsTimeoutNoBroadcast(t *testing.T) {
	s := &gatewayStub{mode: "endorse-deadline"}
	g, gw := newStubGateway(t, s, time.Second)
	defer gw.Close()
	res, err := g.SubmitAction(context.Background(), "{}", nil)
	out := mapTxResult(res, err)
	if out.Status != "timeout" || out.ErrorCode != "endorse_timeout" {
		t.Fatalf("outcome=%+v want timeout/endorse_timeout (err=%v)", out, err)
	}
	if len(s.ids) != 0 || res.Broadcast {
		t.Fatalf("endorse failure must not count as broadcast: ids=%v res=%+v", s.ids, res)
	}
}

// F12: --submit-timeout (1ms here) bounds the single Submit RPC; the call
// returns promptly as submit_timeout with the broadcast attempt counted.
func TestGatewaySubmitTimeoutBoundsBroadcast(t *testing.T) {
	s := &gatewayStub{mode: "small-budget"}
	g, gw := newStubGateway(t, s, time.Millisecond)
	defer gw.Close()
	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	res, err := g.SubmitAction(ctx, "{}", nil)
	elapsed := time.Since(start)
	out := mapTxResult(res, err)
	if out.Status != "timeout" || out.ErrorCode != "submit_timeout" {
		t.Fatalf("outcome=%+v want timeout/submit_timeout (err=%v)", out, err)
	}
	if len(s.ids) != 1 {
		t.Fatalf("submit RPCs=%d want exactly 1 broadcast attempt", len(s.ids))
	}
	if elapsed > 5*time.Second {
		t.Fatalf("submit timeout not honored: elapsed=%v", elapsed)
	}
}

// Transient commit-status gRPC error followed by context deadline: the
// returned phaseError must preserve the transient gRPC text (not just
// ctx.Err()) and mapTxResult must keep commit_status_timeout.
func TestGatewayCommitStatusTransientPreservedOnContextDeadline(t *testing.T) {
	s := &gatewayStub{commitFail: true, commitErrCode: codes.Unavailable, commitErrMsg: "peer down transient"}
	g, gw := newStubGateway(t, s, time.Second)
	defer gw.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 450*time.Millisecond)
	defer cancel()
	res, err := g.SubmitAction(ctx, "{}", nil)
	if err == nil {
		t.Fatal("want error")
	}
	if !strings.Contains(err.Error(), "peer down transient") {
		t.Fatalf("transient gRPC text lost: err=%v", err)
	}
	if !strings.Contains(err.Error(), "context deadline exceeded") {
		t.Fatalf("context deadline missing: err=%v", err)
	}
	out := mapTxResult(res, err)
	if out.ErrorCode != "commit_status_timeout" {
		t.Fatalf("outcome=%+v want commit_status_timeout (err=%v)", out, err)
	}
	if !strings.Contains(out.ErrorMessage, "peer down transient") {
		t.Fatalf("outcome message lost transient: %+v", out)
	}
	if !res.Broadcast {
		t.Fatalf("broadcast evidence missing: %+v", res)
	}
}

// Regression: one Unavailable commit-status, then a blocked status call
// that expires with the caller context. The earlier actionable
// Unavailable must survive (not be overwritten by the later deadline),
// the error_code stays commit_status_timeout, and no rebroadcast occurs.
func TestGatewayCommitStatusUnavailablePreservedWhenLaterCallExpires(t *testing.T) {
	s := &gatewayStub{mode: "unavailable-then-block"}
	g, gw := newStubGateway(t, s, time.Second)
	defer gw.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 600*time.Millisecond)
	defer cancel()
	res, err := g.SubmitAction(ctx, "{}", nil)
	if err == nil {
		t.Fatal("want error")
	}
	if !strings.Contains(err.Error(), "peer down transient") {
		t.Fatalf("earlier Unavailable lost: err=%v", err)
	}
	if !strings.Contains(err.Error(), "status call expired") && !strings.Contains(err.Error(), "context deadline exceeded") {
		t.Fatalf("later expiry context missing: err=%v", err)
	}
	out := mapTxResult(res, err)
	if out.ErrorCode != "commit_status_timeout" {
		t.Fatalf("outcome=%+v want commit_status_timeout (err=%v)", out, err)
	}
	if !strings.Contains(out.ErrorMessage, "peer down transient") {
		t.Fatalf("outcome message lost earlier Unavailable: %+v", out)
	}
	if len(s.ids) != 1 {
		t.Fatalf("submit RPCs=%d want exactly 1 (no rebroadcast)", len(s.ids))
	}
}

type canceledAfterUnavailableStub struct {
	gatewayStub
	cancel   context.CancelFunc
	polls    int
	firstErr error // nil => Unavailable "peer down"
}

func (s *canceledAfterUnavailableStub) Invoke(ctx context.Context, method string, in, out any, opts ...grpc.CallOption) error {
	if hasSuffix(method, "/CommitStatus") {
		s.polls++
		if s.polls == 1 {
			if s.firstErr != nil {
				return s.firstErr
			}
			return status.Error(codes.Unavailable, "peer down")
		}
		s.cancel()
		return status.Error(codes.Canceled, "call canceled")
	}
	return s.gatewayStub.Invoke(ctx, method, in, out, opts...)
}

// Caller cancellation during a later commit-status RPC must preserve
// the preceding transient Unavailable (like the deadline case), keep
// the stable commit_status phase/code, and retain the cancel context.
func TestGatewayCommitStatusTransientPreservedOnCallerCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &canceledAfterUnavailableStub{cancel: cancel}
	realGw, err := client.Connect(fakeID{}, client.WithClientConnection(s), client.WithSign(func([]byte) ([]byte, error) { return []byte("s"), nil }))
	if err != nil {
		t.Fatal(err)
	}
	defer realGw.Close()
	g := &gatewayFabricClient{contract: realGw.GetNetwork("warehouse").GetContract("seminar"), submitTimeout: time.Second}
	res, err := g.SubmitAction(ctx, "{}", nil)
	if err == nil {
		t.Fatal("want error")
	}
	if !strings.Contains(err.Error(), "peer down") {
		t.Fatalf("got %v; want last transient preserved", err)
	}
	if !strings.Contains(err.Error(), "context canceled") {
		t.Fatalf("got %v; want context canceled preserved", err)
	}
	out := mapTxResult(res, err)
	if out.ErrorCode != "commit_status_error" {
		t.Fatalf("outcome=%+v want commit_status_error (err=%v)", out, err)
	}
	if !strings.Contains(out.ErrorMessage, "peer down") {
		t.Fatalf("outcome message lost transient: %+v", out)
	}
}

// D2: a server-side DeadlineExceeded transient followed by caller
// cancellation must keep the deadline TEXT as diagnostic only, while
// classification follows the terminal cancel cause:
// error/commit_status_error, never commit_status_timeout. The caller
// deadline case above (TestGatewayCommitStatusTransientPreservedOn-
// ContextDeadline) must still yield commit_status_timeout.
func TestGatewayCommitStatusServerDeadlineThenCallerCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &canceledAfterUnavailableStub{cancel: cancel,
		firstErr: status.Error(codes.DeadlineExceeded, "upstream read timed out")}
	realGw, err := client.Connect(fakeID{}, client.WithClientConnection(s), client.WithSign(func([]byte) ([]byte, error) { return []byte("s"), nil }))
	if err != nil {
		t.Fatal(err)
	}
	defer realGw.Close()
	g := &gatewayFabricClient{contract: realGw.GetNetwork("warehouse").GetContract("seminar"), submitTimeout: time.Second}
	res, err := g.SubmitAction(ctx, "{}", nil)
	if err == nil {
		t.Fatal("want error")
	}
	if !strings.Contains(err.Error(), "upstream read timed out") {
		t.Fatalf("got %v; want historical deadline text preserved", err)
	}
	if !strings.Contains(err.Error(), "context canceled") {
		t.Fatalf("got %v; want context canceled preserved", err)
	}
	out := mapTxResult(res, err)
	if out.Status != StatusError || out.ErrorCode != "commit_status_error" {
		t.Fatalf("outcome=%+v want error/commit_status_error (err=%v)", out, err)
	}
	if !strings.Contains(out.ErrorMessage, "upstream read timed out") || !strings.Contains(out.ErrorMessage, "context canceled") {
		t.Fatalf("outcome message=%q must retain deadline text and cancel cause", out.ErrorMessage)
	}
}
