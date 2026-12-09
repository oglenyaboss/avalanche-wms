package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/hyperledger/fabric-gateway/pkg/client"
	"github.com/hyperledger/fabric-gateway/pkg/identity"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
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
	// commitAttemptTimeout bounds one commit-status wait before the same
	// endorsed envelope is re-submitted (see SubmitAction).
	commitAttemptTimeout time.Duration
}

const (
	defaultCommitAttemptTimeout = 10 * time.Second
	// submitRetryBudget bounds resubmission of one endorsed envelope whose
	// broadcast keeps failing (e.g. no orderer leader during kill1).
	submitRetryBudget = 60 * time.Second
)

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
	return &gatewayFabricClient{gw: gw, contract: contract, conn: conn, submitTimeout: opts.submitTimeout, commitAttemptTimeout: defaultCommitAttemptTimeout}, nil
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
// create proposal, endorse, submit to the orderer, then wait for the commit
// status with the caller's context via StatusWithContext.
//
// Recovery: a broadcast accepted by an orderer leader that is then killed
// before raft replication can lose the transaction - it never commits and
// StatusWithContext blocks. The endorsed envelope (same txID) is therefore
// re-submitted after each bounded commit-status attempt times out, and a
// failed broadcast is retried for a bounded budget. Re-submitting the SAME
// envelope cannot create a second ledger transaction for the action: the
// orderer deduplicates by txID and CommitStatus resolves the txID to the
// single committed copy. Loops are bounded by the caller's context (the
// run/drain deadline), so a genuinely lost transaction still surfaces as
// timeout/error instead of hanging forever.
func (g *gatewayFabricClient) SubmitAction(ctx context.Context, actionJSON string) (TxResult, error) {
	var res TxResult
	proposal, err := g.contract.NewProposal("SubmitAction", client.WithArguments(actionJSON))
	if err != nil {
		return res, &phaseError{phase: "endorse", err: err}
	}
	res.TxID = proposal.TransactionID()

	endorseCtx, cancel := context.WithTimeout(ctx, g.submitTimeout)
	endorsed, err := proposal.EndorseWithContext(endorseCtx)
	cancel()
	if err != nil {
		return res, &phaseError{phase: "endorse", err: err}
	}
	res.Payload = endorsed.Result()

	commit, err := g.submitWithRetry(ctx, endorsed)
	if err != nil {
		return res, &phaseError{phase: "submit", err: err}
	}
	if commit.TransactionID() != "" {
		res.TxID = commit.TransactionID()
	}

	for {
		attemptCtx, cancel := context.WithTimeout(ctx, g.commitAttemptTimeout)
		status, serr := commit.StatusWithContext(attemptCtx)
		cancel()
		if serr == nil {
			res.Code = status.Code
			res.BlockNumber = status.BlockNumber
			if status.TransactionID != "" {
				res.TxID = status.TransactionID
			}
			return res, nil
		}
		if ctx.Err() != nil {
			return res, &phaseError{phase: "commit_status", err: ctx.Err()}
		}
		// Commit not observed within one attempt (ordering stalled or the
		// submitting leader was lost): re-submit the same endorsed envelope
		// so the txID can commit under the new leader, then wait again.
		if retryCommit, rerr := g.submitOnce(ctx, endorsed); rerr == nil && retryCommit != nil {
			commit = retryCommit
		}
	}
}

func (g *gatewayFabricClient) submitOnce(ctx context.Context, endorsed *client.Transaction) (*client.Commit, error) {
	submitCtx, cancel := context.WithTimeout(ctx, g.commitAttemptTimeout)
	defer cancel()
	return endorsed.SubmitWithContext(submitCtx)
}

func (g *gatewayFabricClient) submitWithRetry(ctx context.Context, endorsed *client.Transaction) (*client.Commit, error) {
	deadline := time.Now().Add(submitRetryBudget)
	var lastErr error
	for {
		commit, err := g.submitOnce(ctx, endorsed)
		if err == nil {
			return commit, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if !time.Now().Before(deadline) {
			return nil, lastErr
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Second):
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
