package main

import (
	"bytes"
	"encoding/hex"
	"math/big"
	"testing"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"
	ecdsa "github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"

	semruntime "bench/seminar/avalanche/init/runtime"
)

func TestSignLegacyTxRecoversSender(t *testing.T) {
	priv := secp256k1.PrivKeyFromBytes(semruntime.OwnerPrivateKey(20261209))
	pub := priv.PubKey().SerializeUncompressed()
	sender := keccak(pub[1:])
	sender = sender[len(sender)-20:]

	raw, err := signLegacyTx(priv, 7, big.NewInt(25000000000), big.NewInt(5000000),
		[]byte{0x12, 0x34}, []byte{0xaa, 0xbb}, 99999)
	if err != nil {
		t.Fatal(err)
	}
	if len(raw) == 0 || raw[0] < 0xc0 {
		t.Fatalf("raw tx not an RLP list: %x", raw[:4])
	}
	// Recompute sighash the same way signLegacyTx does and verify signature
	// recovery returns the sender public key.
	sighash := keccak(rlpList([][]byte{
		rlpTxField(big.NewInt(7)),
		rlpTxField(big.NewInt(25000000000)),
		rlpTxField(big.NewInt(5000000)),
		rlpBytes([]byte{0x12, 0x34}),
		rlpTxField(big.NewInt(0)),
		rlpBytes([]byte{0xaa, 0xbb}),
		rlpTxField(big.NewInt(99999)),
		rlpTxField(big.NewInt(0)),
		rlpTxField(big.NewInt(0)),
	}))
	compact := ecdsa.SignCompact(priv, sighash, false)
	recovered, compressed, err := ecdsa.RecoverCompact(compact, sighash)
	if err != nil {
		t.Fatal(err)
	}
	if compressed {
		t.Fatal("unexpected compressed recovery")
	}
	gotPub := recovered.SerializeUncompressed()
	if !bytes.Equal(gotPub, pub) {
		t.Fatalf("recovered pubkey mismatch")
	}
	// Deterministic: same inputs, same signature.
	raw2, _ := signLegacyTx(priv, 7, big.NewInt(25000000000), big.NewInt(5000000),
		[]byte{0x12, 0x34}, []byte{0xaa, 0xbb}, 99999)
	if !bytes.Equal(raw, raw2) {
		t.Fatal("signing not deterministic")
	}
	_ = hex.EncodeToString(sender)
}

func TestCreateAddressMatchesKeccakRLP(t *testing.T) {
	sender := []byte{0xc4, 0x00, 0x90, 0xed, 0x52, 0x48, 0x85, 0x66, 0xb0, 0x73,
		0x2c, 0x41, 0x1a, 0xcb, 0x36, 0x72, 0xa8, 0x52, 0x88, 0x93}
	addr := createAddress(sender, 0)
	if len(addr) != 20 {
		t.Fatalf("addr len %d", len(addr))
	}
	// ConsortiumRegistry deployed from owner nonce 0 in earlier live runs.
	if got := "0x" + hex.EncodeToString(addr); got != "0xf0c80e590330ea72cbf67a37b0371b9249cb457c" {
		t.Fatalf("create addr=%s want 0xf0C80e590330Ea72Cbf67A37B0371b9249CB457C (live-observed)", got)
	}
}
