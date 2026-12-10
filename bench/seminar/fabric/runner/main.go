package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/hyperledger/fabric-gateway/pkg/client"
	"github.com/hyperledger/fabric-gateway/pkg/identity"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/status"
)

type options struct {
	traceDir      string
	outDir        string
	endpoint      string
	portsFile     string
	serverName    string
	tlsCAFile     string
	clientCert    string
	clientKey     string
	mspID         string
	channel       string
	chaincode     string
	submitTimeout time.Duration
	drainTimeout  time.Duration
	durationMs    int64
}

func parseOptions(args []string) (options, error) {
	var opts options
	fs := flag.NewFlagSet("fabric-runner", flag.ContinueOnError)
	fs.StringVar(&opts.traceDir, "trace-dir", ".", "directory with bootstrap.json, warmup.jsonl, trace.jsonl")
	fs.StringVar(&opts.outDir, "out-dir", "", "output directory for trace-start.json, raw-events.jsonl")
	fs.StringVar(&opts.endpoint, "peer-endpoint", "", "gateway peer endpoint host:port (default: Org1 from --ports-file)")
	fs.StringVar(&opts.portsFile, "ports-file", "", "fabric_up ports.json (used when --peer-endpoint is empty)")
	fs.StringVar(&opts.serverName, "peer-server-name", "peer0.org1.example.com", "TLS server name for the gateway peer")
	fs.StringVar(&opts.tlsCAFile, "tls-ca-file", "", "PEM file with the gateway peer TLS root CA")
	fs.StringVar(&opts.clientCert, "client-cert-file", "", "PEM file with the client X.509 certificate")
	fs.StringVar(&opts.clientKey, "client-key-file", "", "PEM file with the client private key")
	fs.StringVar(&opts.mspID, "msp-id", "Org1MSP", "client MSP ID")
	fs.StringVar(&opts.channel, "channel", "warehouse", "channel ID")
	fs.StringVar(&opts.chaincode, "chaincode", "seminar", "chaincode name")
	fs.DurationVar(&opts.submitTimeout, "submit-timeout", DefaultSubmitTimeout, "per-transaction endorse/submit timeout")
	fs.DurationVar(&opts.drainTimeout, "drain-timeout", DefaultDrainTimeout, "post-window drain timeout for commit status")
	fs.Int64Var(&opts.durationMs, "duration-ms", 0, "timed window duration in ms (0 = infer from trace offsets)")
	if err := fs.Parse(args); err != nil {
		return opts, err
	}
	if opts.outDir == "" {
		return opts, fmt.Errorf("--out-dir is required")
	}
	if opts.tlsCAFile == "" || opts.clientCert == "" || opts.clientKey == "" {
		return opts, fmt.Errorf("--tls-ca-file, --client-cert-file and --client-key-file are required")
	}
	if opts.endpoint == "" {
		if opts.portsFile == "" {
			return opts, fmt.Errorf("--peer-endpoint is required (or --ports-file)")
		}
		endpoint, err := endpointFromPortsFile(opts.portsFile)
		if err != nil {
			return opts, err
		}
		opts.endpoint = endpoint
	}
	return opts, nil
}

func endpointFromPortsFile(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("read ports file: %w", err)
	}
	var ports struct {
		Peers map[string]struct {
			Host string `json:"host"`
			Port int    `json:"port"`
		} `json:"peers"`
	}
	if err := json.Unmarshal(data, &ports); err != nil {
		return "", fmt.Errorf("parse ports file: %w", err)
	}
	peer, ok := ports.Peers["Org1"]
	if !ok || peer.Port == 0 {
		return "", fmt.Errorf("ports file %s has no Org1 peer port", path)
	}
	host := peer.Host
	if host == "" {
		host = "127.0.0.1"
	}
	return fmt.Sprintf("%s:%d", host, peer.Port), nil
}

// gatewayFabricClient implements FabricClient over the peer Gateway service.
// The gateway peer performs discovery, endorsement gathering (OutOf(3,...))
// and orderer submission inside the Fabric network; this client only talks
// to the one gateway peer endpoint from the host.
type gatewayFabricClient struct {
	gw            *client.Gateway
	contract      *client.Contract
	conn          *grpc.ClientConn
	submitTimeout time.Duration
}

// Commit-status polling after the single broadcast: the original txID is
// re-polled with bounded backoff while the caller's drain context lives.
// A definitive RPC failure (auth/validation class) is returned at once;
// a server-side deadline or transient unavailability retries the STATUS
// query only - never a rebroadcast of the envelope (see SubmitAction).
const (
	commitStatusBackoffInitial = 100 * time.Millisecond
	commitStatusBackoffMax     = 2 * time.Second
)

func isCanceledErr(err error) bool {
	if errors.Is(err, context.Canceled) {
		return true
	}
	st, ok := status.FromError(err)
	return ok && st.Code() == codes.Canceled
}

func isDefinitiveStatusErr(err error) bool {
	st, ok := status.FromError(err)
	if !ok {
		return false
	}
	switch st.Code() {
	case codes.PermissionDenied, codes.Unauthenticated, codes.InvalidArgument,
		codes.FailedPrecondition, codes.NotFound, codes.AlreadyExists, codes.OutOfRange:
		return true
	}
	return false
}

func connectGateway(opts options) (*gatewayFabricClient, error) {
	caPEM, err := os.ReadFile(opts.tlsCAFile)
	if err != nil {
		return nil, fmt.Errorf("read TLS CA: %w", err)
	}
	certPool := x509.NewCertPool()
	if !certPool.AppendCertsFromPEM(caPEM) {
		return nil, fmt.Errorf("TLS CA file %s contains no certificates", opts.tlsCAFile)
	}
	certPEM, err := os.ReadFile(opts.clientCert)
	if err != nil {
		return nil, fmt.Errorf("read client certificate: %w", err)
	}
	keyPEM, err := os.ReadFile(opts.clientKey)
	if err != nil {
		return nil, fmt.Errorf("read client key: %w", err)
	}
	x509Cert, err := identity.CertificateFromPEM(certPEM)
	if err != nil {
		return nil, fmt.Errorf("parse client certificate: %w", err)
	}
	id, err := identity.NewX509Identity(opts.mspID, x509Cert)
	if err != nil {
		return nil, fmt.Errorf("create identity: %w", err)
	}
	priv, err := identity.PrivateKeyFromPEM(keyPEM)
	if err != nil {
		return nil, fmt.Errorf("parse client key: %w", err)
	}
	sign, err := identity.NewPrivateKeySign(priv)
	if err != nil {
		return nil, fmt.Errorf("create signer: %w", err)
	}
	pair, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return nil, fmt.Errorf("client TLS key pair: %w", err)
	}
	tlsCfg := &tls.Config{
		RootCAs:      certPool,
		Certificates: []tls.Certificate{pair},
		ServerName:   opts.serverName,
		MinVersion:   tls.VersionTLS12,
	}
	target := opts.endpoint
	if !strings.Contains(target, "://") {
		target = "dns:///" + target
	}
	conn, err := grpc.NewClient(target, grpc.WithTransportCredentials(credentials.NewTLS(tlsCfg)))
	if err != nil {
		return nil, fmt.Errorf("create gRPC connection: %w", err)
	}
	gw, err := client.Connect(id,
		client.WithSign(sign),
		client.WithClientConnection(conn),
		client.WithEndorseTimeout(opts.submitTimeout),
		client.WithSubmitTimeout(opts.submitTimeout),
		client.WithCommitStatusTimeout(opts.drainTimeout),
	)
	if err != nil {
		conn.Close()
		return nil, fmt.Errorf("connect gateway: %w", err)
	}
	contract := gw.GetNetwork(opts.channel).GetContract(opts.chaincode)
	return &gatewayFabricClient{gw: gw, contract: contract, conn: conn, submitTimeout: opts.submitTimeout}, nil
}

func (g *gatewayFabricClient) Close() error {
	if g.gw != nil {
		_ = g.gw.Close()
	}
	if g.conn != nil {
		return g.conn.Close()
	}
	return nil
}

func (g *gatewayFabricClient) BootstrapKeys(ctx context.Context, keysJSON string) error {
	payload, err := g.contract.SubmitWithContext(ctx, "BootstrapKeys", client.WithArguments(keysJSON))
	if err != nil {
		return &phaseError{phase: "submit", err: err}
	}
	if !strings.Contains(string(payload), "bootstrapped") {
		return &phaseError{phase: "submit", err: fmt.Errorf("unexpected BootstrapKeys payload: %s", payload)}
	}
	return nil
}

// SubmitAction runs exactly one Fabric transaction (1 action = 1 tx):
// create proposal, endorse, then broadcast EXACTLY ONCE (one Submit RPC
// for one endorsed envelope = one ordered envelope), then poll that same
// txID's commit status under the caller's drain context.
//
// Once the envelope may have been submitted it is NEVER rebroadcast: a
// commit-status timeout, a lost/ambiguous acknowledgement or any other
// ambiguous outcome polls the original txID again (bounded backoff) or
// surfaces the failure - it does not broadcast a second envelope that
// Fabric would order and validate as a duplicate entry. A definitive
// commit-status RPC error (e.g. PermissionDenied) returns immediately as
// an error. If the transaction never commits (e.g. its broadcast was
// accepted by a leader killed before raft replication), the caller's
// drain deadline ends the poll and the action is reported as a timeout:
// a truthful measured failure, not a hidden rebroadcast.
//
// --submit-timeout bounds the endorse RPC and the single Submit RPC;
// the commit-status wait is bounded by the caller's drain context.
// onBroadcast fires at the actual broadcast moment (just before the
// Submit RPC) with the txID, so submit_ts_ms/tx_hash in raw events
// represent the broadcast, never dispatch or endorsement.
func (g *gatewayFabricClient) SubmitAction(ctx context.Context, actionJSON string, onBroadcast func(txID string, broadcastTsMs int64)) (TxResult, error) {
	var res TxResult
	proposal, err := g.contract.NewProposal("SubmitAction", client.WithArguments(actionJSON))
	if err != nil {
		return res, &phaseError{phase: "endorse", err: err}
	}

	endorseCtx, cancel := context.WithTimeout(ctx, g.submitTimeout)
	endorsed, err := proposal.EndorseWithContext(endorseCtx)
	cancel()
	if err != nil {
		return res, &phaseError{phase: "endorse", err: err}
	}
	res.Payload = endorsed.Result()
	txID := endorsed.TransactionID()

	// Actual broadcast moment: record evidence, then issue the one Submit.
	broadcastTsMs := time.Now().UnixMilli()
	res.Broadcast = true
	res.BroadcastTsMs = broadcastTsMs
	res.TxID = txID
	if onBroadcast != nil {
		onBroadcast(txID, broadcastTsMs)
	}
	submitCtx, cancel := context.WithTimeout(ctx, g.submitTimeout)
	commit, err := endorsed.SubmitWithContext(submitCtx)
	cancel()
	if err != nil {
		return res, &phaseError{phase: "submit", err: err}
	}
	if commit.TransactionID() != "" {
		res.TxID = commit.TransactionID()
	}

	backoff := commitStatusBackoffInitial
	// firstTransient is the earliest actionable transient status. A later
	// StatusWithContext call that itself expires with the caller context
	// must not overwrite it with a bare deadline: the earlier status
	// (e.g. Unavailable because the peer went down) is the evidence.
	var firstTransient error
	commitCtxErr := func(current error) error {
		cerr := ctx.Err()
		// Caller cancellation is terminal: the historical transient is
		// preserved as diagnostic TEXT only (%s, not %w) so it cannot
		// participate in status/code classification. The current RPC
		// error and the context cause stay wrapped, so a server-side
		// DeadlineExceeded followed by caller cancellation classifies
		// from the cancel (commit_status_error), while a caller
		// deadline keeps wrapping everything (commit_status_timeout).
		callerCanceled := cerr != nil && errors.Is(cerr, context.Canceled)
		historicalIsCurrent := current != nil && current == firstTransient
		switch {
		case firstTransient != nil && cerr != nil && current != nil && current != firstTransient:
			if callerCanceled {
				return fmt.Errorf("%s; %w; %w", firstTransient, current, cerr)
			}
			return fmt.Errorf("%w; %w; %w", firstTransient, current, cerr)
		case firstTransient != nil && cerr != nil:
			if callerCanceled && !historicalIsCurrent {
				return fmt.Errorf("%s; %w", firstTransient, cerr)
			}
			return fmt.Errorf("%w; %w", firstTransient, cerr)
		case firstTransient != nil:
			return firstTransient
		case current != nil && cerr != nil:
			return fmt.Errorf("%w; %w", current, cerr)
		case current != nil:
			return current
		default:
			return cerr
		}
	}
	for {
		status, serr := commit.StatusWithContext(ctx)
		if serr == nil {
			res.Code = status.Code
			res.BlockNumber = status.BlockNumber
			if status.TransactionID != "" {
				res.TxID = status.TransactionID
			}
			return res, nil
		}
		if isDefinitiveStatusErr(serr) {
			return res, &phaseError{phase: "commit_status", err: serr}
		}
		// A status call expiring together with the caller context carries
		// no new information: keep the earlier transient as evidence and
		// attach this call's error only as context. Caller-induced
		// cancellation (gRPC Canceled / context.Canceled) is the same
		// class as a caller-induced deadline and must not replace the
		// saved transient either; a later non-context error still does.
		expiredWithCtx := ctx.Err() != nil && (isTimeoutErr(serr) || isCanceledErr(serr))
		if firstTransient == nil || !expiredWithCtx {
			firstTransient = serr
		}
		if ctx.Err() != nil {
			return res, &phaseError{phase: "commit_status", err: commitCtxErr(serr)}
		}
		// Transient (server-side deadline while the tx is still pending,
		// Unavailable while a peer/orderer recovers, ...): re-poll the SAME
		// txID after bounded backoff. Never rebroadcast.
		select {
		case <-ctx.Done():
			return res, &phaseError{phase: "commit_status", err: commitCtxErr(nil)}
		case <-time.After(backoff):
		}
		backoff *= 2
		if backoff > commitStatusBackoffMax {
			backoff = commitStatusBackoffMax
		}
	}
}

func main() {
	opts, err := parseOptions(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	fc, err := connectGateway(opts)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	defer fc.Close()
	cfg := Config{
		TraceDir:      opts.traceDir,
		OutDir:        opts.outDir,
		SubmitTimeout: opts.submitTimeout,
		DrainTimeout:  opts.drainTimeout,
		DurationMs:    opts.durationMs,
	}
	if err := Run(context.Background(), cfg, fc); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
