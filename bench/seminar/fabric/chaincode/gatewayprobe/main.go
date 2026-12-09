// gatewayprobe evaluates one chaincode query through a real Fabric Gateway
// RPC connection (discovery-registered gateway service on the peer). It is
// a qualification probe only: exit 0 prints GATEWAY_OK, exit 2 any failure.
package main

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/hyperledger/fabric-gateway/pkg/client"
	"github.com/hyperledger/fabric-gateway/pkg/identity"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
)

func fail(format string, args ...interface{}) {
	fmt.Printf("GATEWAY_FAIL: "+format+"\n", args...)
	os.Exit(2)
}

func parseCert(path string) *x509.Certificate {
	data, err := os.ReadFile(path)
	if err != nil {
		fail("read cert: %v", err)
	}
	block, _ := pem.Decode(data)
	if block == nil {
		fail("no PEM block in cert %s", path)
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		fail("parse cert: %v", err)
	}
	return cert
}

func parseKey(path string) interface{} {
	data, err := os.ReadFile(path)
	if err != nil {
		fail("read key: %v", err)
	}
	block, _ := pem.Decode(data)
	if block == nil {
		fail("no PEM block in key %s", path)
	}
	if key, err := x509.ParseECPrivateKey(block.Bytes); err == nil {
		return key
	}
	key, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		fail("parse key: %v", err)
	}
	return key
}

func main() {
	endpoint := flag.String("endpoint", "", "host:port of peer gateway endpoint (dynamic loopback port)")
	serverName := flag.String("server-name", "", "TLS server name (peer DNS name)")
	tlsCA := flag.String("tls-ca", "", "PEM with peer TLS CA")
	mspID := flag.String("msp-id", "", "client MSP ID")
	certPath := flag.String("cert", "", "signing identity certificate PEM")
	keyPath := flag.String("key", "", "signing identity private key PEM")
	channel := flag.String("channel", "warehouse", "channel ID")
	chaincode := flag.String("chaincode", "seminar", "chaincode name")
	fn := flag.String("function", "GetItem", "transaction function")
	arg := flag.String("arg", "", "single transaction argument")
	expect := flag.String("expect", "", "expected substring in result")
	flag.Parse()

	cert := parseCert(*certPath)
	id, err := identity.NewX509Identity(*mspID, cert)
	if err != nil {
		fail("identity: %v", err)
	}
	sign, err := identity.NewPrivateKeySign(parseKey(*keyPath))
	if err != nil {
		fail("signer: %v", err)
	}
	caPEM, err := os.ReadFile(*tlsCA)
	if err != nil {
		fail("read tls ca: %v", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		fail("tls ca append failed")
	}
	tlsCfg := &tls.Config{RootCAs: pool, ServerName: *serverName, MinVersion: tls.VersionTLS12}
	conn, err := grpc.NewClient(*endpoint, grpc.WithTransportCredentials(credentials.NewTLS(tlsCfg)))
	if err != nil {
		fail("grpc client: %v", err)
	}
	defer conn.Close()

	gw, err := client.Connect(id,
		client.WithSign(sign),
		client.WithClientConnection(conn),
		client.WithEvaluateTimeout(30*time.Second),
	)
	if err != nil {
		fail("connect: %v", err)
	}
	defer gw.Close()

	contract := gw.GetNetwork(*channel).GetContract(*chaincode)
	result, err := contract.EvaluateTransaction(*fn, *arg)
	if err != nil {
		fail("evaluate %s: %v", *fn, err)
	}
	fmt.Printf("GATEWAY_RESULT: %s\n", string(result))
	if *expect != "" && !contains(string(result), *expect) {
		fail("result %s does not contain %q", string(result), *expect)
	}
	fmt.Println("GATEWAY_OK")
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}
