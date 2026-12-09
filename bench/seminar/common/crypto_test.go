package common

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type goldenFile struct {
	Actions []struct {
		Name        string          `json:"name"`
		ActionID    string          `json:"actionId"`
		ActionType  int             `json:"actionType"`
		ItemIDs     []string        `json:"itemIds"`
		ItemsHash   string          `json:"itemsHash"`
		DetailsHash string          `json:"detailsHash"`
		Challenge   string          `json:"challenge"`
		KeyID       string          `json:"keyId"`
		Details     json.RawMessage `json:"details"`
		WebAuthn    struct {
			AuthenticatorData string `json:"authenticatorData"`
			ClientDataJSONHex string `json:"clientDataJSONHex"`
			ChallengeIndex    int    `json:"challengeIndex"`
			TypeIndex         int    `json:"typeIndex"`
			R                 string `json:"r"`
			S                 string `json:"s"`
		} `json:"webauthn"`
	} `json:"actions"`
	Signer struct {
		Qx string `json:"qx"`
		Qy string `json:"qy"`
	} `json:"signer"`
	Typehash string `json:"typehash"`
}

func loadGolden(t *testing.T) goldenFile {
	t.Helper()
	// Package dir: bench/seminar/common -> repo root is ../../../
	path := filepath.Join("..", "..", "..", "testdata", "signed-actions", "vectors.v1.json")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var gf goldenFile
	if err := json.Unmarshal(data, &gf); err != nil {
		t.Fatal(err)
	}
	if len(gf.Actions) != 6 {
		t.Fatalf("want 6 golden actions got %d", len(gf.Actions))
	}
	return gf
}

func mustUUID(t *testing.T, s string) [16]byte {
	t.Helper()
	id, err := ParseUUID(s)
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func mustHex32(t *testing.T, s string) [32]byte {
	t.Helper()
	v, err := ParseHex32(s)
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func goldenDetailsHash(t *testing.T, actionType int, raw json.RawMessage) [32]byte {
	t.Helper()
	switch actionType {
	case 1:
		var d struct {
			Salt         string `json:"salt"`
			CargoplaceID string `json:"cargoplaceId"`
			OperatorID   string `json:"operatorId"`
			OccurredAtMs uint64 `json:"occurredAtMs"`
		}
		if err := json.Unmarshal(raw, &d); err != nil {
			t.Fatal(err)
		}
		return ReceiveDetailsHash(mustHex32(t, d.Salt), mustUUID(t, d.CargoplaceID), mustUUID(t, d.OperatorID), d.OccurredAtMs)
	case 2:
		var d struct {
			Salt         string `json:"salt"`
			StorageBinID string `json:"storageBinId"`
			OperatorID   string `json:"operatorId"`
			OccurredAtMs uint64 `json:"occurredAtMs"`
		}
		if err := json.Unmarshal(raw, &d); err != nil {
			t.Fatal(err)
		}
		return PutAwayDetailsHash(mustHex32(t, d.Salt), mustUUID(t, d.StorageBinID), mustUUID(t, d.OperatorID), d.OccurredAtMs)
	case 3:
		var d struct {
			Salt                string   `json:"salt"`
			ShippingBufferBinID string   `json:"shippingBufferBinId"`
			OrderIDs            []string `json:"orderIds"`
			OperatorID          string   `json:"operatorId"`
			OccurredAtMs        uint64   `json:"occurredAtMs"`
		}
		if err := json.Unmarshal(raw, &d); err != nil {
			t.Fatal(err)
		}
		orders := make([][16]byte, len(d.OrderIDs))
		for i, s := range d.OrderIDs {
			orders[i] = mustUUID(t, s)
		}
		return PickDetailsHash(mustHex32(t, d.Salt), mustUUID(t, d.ShippingBufferBinID), orders, mustUUID(t, d.OperatorID), d.OccurredAtMs)
	case 4:
		var d struct {
			Salt                string   `json:"salt"`
			DispatchID          string   `json:"dispatchId"`
			ShippingBufferBinID string   `json:"shippingBufferBinId"`
			OrderIDs            []string `json:"orderIds"`
			OperatorID          string   `json:"operatorId"`
			OccurredAtMs        uint64   `json:"occurredAtMs"`
		}
		if err := json.Unmarshal(raw, &d); err != nil {
			t.Fatal(err)
		}
		orders := make([][16]byte, len(d.OrderIDs))
		for i, s := range d.OrderIDs {
			orders[i] = mustUUID(t, s)
		}
		return ShipDetailsHash(mustHex32(t, d.Salt), mustUUID(t, d.DispatchID), mustUUID(t, d.ShippingBufferBinID), orders, mustUUID(t, d.OperatorID), d.OccurredAtMs)
	case 5, 6:
		var d struct {
			Qx string `json:"qx"`
			Qy string `json:"qy"`
		}
		if err := json.Unmarshal(raw, &d); err != nil {
			t.Fatal(err)
		}
		return KeyDetailsHash(mustHex32(t, d.Qx), mustHex32(t, d.Qy))
	default:
		t.Fatalf("unknown golden action type %d", actionType)
		return [32]byte{}
	}
}

func TestGoldenVectorsChallengeAndWebAuthn(t *testing.T) {
	gf := loadGolden(t)
	if TypeHash != mustHex32(t, gf.Typehash) {
		t.Fatalf("typehash mismatch %x vs %s", TypeHash, gf.Typehash)
	}
	signerQx := mustHex32(t, gf.Signer.Qx)
	signerQy := mustHex32(t, gf.Signer.Qy)
	if Hex32(KeyID(signerQx, signerQy)) != gf.Actions[0].KeyID {
		t.Fatalf("signer keyId mismatch")
	}
	for _, action := range gf.Actions {
		items := make([][32]byte, len(action.ItemIDs))
		for i, s := range action.ItemIDs {
			items[i] = mustHex32(t, s)
		}
		if got := ItemsHash(items); got != mustHex32(t, action.ItemsHash) {
			t.Fatalf("%s itemsHash %x want %s", action.Name, got, action.ItemsHash)
		}
		detailsHash := goldenDetailsHash(t, action.ActionType, action.Details)
		if got := Hex32(detailsHash); got != action.DetailsHash {
			t.Fatalf("%s detailsHash %s want %s", action.Name, got, action.DetailsHash)
		}
		challenge := Challenge(mustUUID(t, action.ActionID), uint8(action.ActionType), ItemsHash(items), detailsHash)
		if got := Hex32(challenge); got != action.Challenge {
			t.Fatalf("%s challenge %s want %s", action.Name, got, action.Challenge)
		}
		cdj, err := hexDecode(action.WebAuthn.ClientDataJSONHex)
		if err != nil {
			t.Fatal(err)
		}
		authData, err := ParseHex(action.WebAuthn.AuthenticatorData)
		if err != nil {
			t.Fatal(err)
		}
		auth := WebAuthnAuth{
			AuthenticatorData: authData,
			ClientDataJSON:    string(cdj),
			ChallengeIndex:    action.WebAuthn.ChallengeIndex,
			TypeIndex:         action.WebAuthn.TypeIndex,
			R:                 mustHex32(t, action.WebAuthn.R),
			S:                 mustHex32(t, action.WebAuthn.S),
		}
		if err := VerifyWebAuthn(auth, challenge, signerQx, signerQy); err != nil {
			t.Fatalf("%s verify: %v", action.Name, err)
		}
	}
}

func hexDecode(s string) ([]byte, error) { return ParseHex(s) }

func bareVerify(t *testing.T, priv *ecdsa.PrivateKey, auth WebAuthnAuth, qx, qy [32]byte) bool {
	t.Helper()
	pub := &ecdsa.PublicKey{Curve: elliptic.P256(), X: new(big.Int).SetBytes(qx[:]), Y: new(big.Int).SetBytes(qy[:])}
	digest := WebAuthnDigest(auth.AuthenticatorData, auth.ClientDataJSON)
	return ecdsa.Verify(pub, digest, new(big.Int).SetBytes(auth.R[:]), new(big.Int).SetBytes(auth.S[:]))
}

func TestWebAuthnBackupEligibilityParity(t *testing.T) {
	priv := DeriveP256Key(20261209, "test/parity")
	qx, qy := PublicCoordinates(priv)
	var challenge [32]byte
	copy(challenge[:], []byte("parity-challenge-0123456789ab"))

	valid := mustSign(t, priv, challenge, FlagUP|FlagUV|FlagBE|FlagBS)
	if err := VerifyWebAuthn(valid, challenge, qx, qy); err != nil {
		t.Fatalf("UP|UV|BE|BS should pass: %v", err)
	}

	bsWithoutBE := mustSign(t, priv, challenge, FlagUP|FlagUV|FlagBS)
	if !bareVerify(t, priv, bsWithoutBE, qx, qy) {
		t.Fatal("BS without BE fixture must have a bare-valid ECDSA signature")
	}
	err := VerifyWebAuthn(bsWithoutBE, challenge, qx, qy)
	if err == nil {
		t.Fatal("BS=1,BE=0 must be rejected")
	}
	if !errors.Is(err, ErrInvalidAssertion) || !strings.Contains(err.Error(), "backup") {
		t.Fatalf("expected backup-eligibility rejection, got %v", err)
	}

	noUV := mustSign(t, priv, challenge, FlagUP)
	if bareVerify(t, priv, noUV, qx, qy) != true {
		t.Fatal("no-UV fixture signature should be bare-valid")
	}
	if err := VerifyWebAuthn(noUV, challenge, qx, qy); err == nil || !strings.Contains(err.Error(), "user verification") {
		t.Fatalf("UV=0 must be rejected, got %v", err)
	}

	mutated := valid
	mutated.R[0] ^= 0xff
	if err := VerifyWebAuthn(mutated, challenge, qx, qy); err == nil {
		t.Fatal("mutated signature byte must be rejected")
	}

	highS := valid
	n := elliptic.P256().Params().N
	sVal := new(big.Int).SetBytes(highS.S[:])
	sVal.Sub(n, sVal)
	sVal.FillBytes(highS.S[:])
	if !bareVerify(t, priv, highS, qx, qy) {
		t.Fatal("high-s fixture should be bare-valid ECDSA")
	}
	if err := VerifyWebAuthn(highS, challenge, qx, qy); err == nil || !strings.Contains(err.Error(), "high-s") {
		t.Fatalf("high-s must be rejected, got %v", err)
	}
}

func mustSign(t *testing.T, priv *ecdsa.PrivateKey, challenge [32]byte, flags byte) WebAuthnAuth {
	t.Helper()
	auth, err := SignWebAuthn(priv, challenge, flags)
	if err != nil {
		t.Fatal(err)
	}
	return auth
}

func TestRFC6979MatchesStdlibVector(t *testing.T) {
	priv := DeriveP256Key(20261209, "test/rfc6979-vector")
	digest := sha256.Sum256([]byte("sample"))

	r, s, err := SignRFC6979LowS(priv, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	wantR := mustHex32(t, "0x0ce087a9297a3c74b3905e6bfee05d98d465e5db448c17dd6e3b0d8b9973a5d7")
	wantS := mustHex32(t, "0x68aa8b22a641e447b9e06a7d1dae960d2bfcc8f81a44fd53c88ee3132d8c2750")
	if r != wantR || s != wantS {
		t.Fatalf("RFC6979 mismatch r=%x s=%x want %x / %x", r, s, wantR, wantS)
	}

	r2, s2, err := SignRFC6979LowS(priv, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	if r != r2 || s != s2 {
		t.Fatal("RFC6979 signing must be deterministic")
	}
}

func TestSignRFC6979RejectsNon32ByteDigest(t *testing.T) {
	priv := DeriveP256Key(20261209, "test/rfc6979-vector")
	for _, n := range []int{0, 31, 33, 64} {
		digest := make([]byte, n)
		for i := range digest {
			digest[i] = byte(i + 1)
		}
		if _, _, err := SignRFC6979LowS(priv, digest); err == nil {
			t.Fatalf("digest length %d must be rejected", n)
		}
	}
	digest := sha256.Sum256([]byte("sample"))
	if _, _, err := SignRFC6979LowS(priv, digest[:]); err != nil {
		t.Fatalf("32-byte digest must sign: %v", err)
	}
}

func TestVerifyTraceActionRejectsMismatchedKeyID(t *testing.T) {
	priv := DeriveP256Key(20261209, "test/verify-trace-action")
	qx, qy := PublicCoordinates(priv)
	other := DeriveP256Key(20261209, "test/other-key")
	otherQx, otherQy := PublicCoordinates(other)

	actionID := DeterministicUUID(20261209, "verify-trace-action")
	var itemID [32]byte
	itemID[31] = 9
	var detailsHash [32]byte
	copy(detailsHash[:], []byte{1, 2, 3})
	challenge := Challenge(actionID, TypeReceive, ItemsHash([][32]byte{itemID}), detailsHash)
	auth := mustSign(t, priv, challenge, FlagUP|FlagUV)

	build := func(keyID [32]byte) TraceAction {
		return TraceAction{
			SchemaVersion: SchemaVersion, Phase: PhaseTimed, Seq: 1,
			ActionID: FormatUUID(actionID), ActionType: ActionReceive,
			OrgID: FormatUUID(DeterministicUUID(20261209, "org/main")),
			KeyID: Hex32(keyID), ItemIDs: []string{Hex32(itemID)},
			DetailsHash: Hex32(detailsHash), Challenge: Hex32(challenge),
			AuthenticatorData: HexString(auth.AuthenticatorData), ClientDataJSON: auth.ClientDataJSON,
			ChallengeIndex: auth.ChallengeIndex, TypeIndex: auth.TypeIndex,
			SigR: Hex32(auth.R), SigS: Hex32(auth.S),
		}
	}

	if err := VerifyTraceAction(build(KeyID(qx, qy)), qx, qy); err != nil {
		t.Fatalf("matching key_id must verify: %v", err)
	}
	var zeroKeyID [32]byte
	for name, rowKeyID := range map[string][32]byte{
		"zero": zeroKeyID, "other-key": KeyID(otherQx, otherQy),
	} {
		err := VerifyTraceAction(build(rowKeyID), qx, qy)
		if err == nil || !strings.Contains(err.Error(), "key_id") {
			t.Fatalf("%s key_id must be rejected, got %v", name, err)
		}
	}
}

func TestGeneratedSignaturesAreLowS(t *testing.T) {
	half := new(big.Int).Rsh(elliptic.P256().Params().N, 1)
	for i := 0; i < 16; i++ {
		priv := DeriveP256Key(20261209, "low-s-test")
		var challenge [32]byte
		challenge[31] = byte(i)
		auth := mustSign(t, priv, challenge, FlagUP|FlagUV)
		if new(big.Int).SetBytes(auth.S[:]).Cmp(half) > 0 {
			t.Fatalf("iteration %d produced high-s", i)
		}
	}
}

func TestDeterministicKeyDerivation(t *testing.T) {
	a := DeriveP256Key(20261209, "org_admin")
	b := DeriveP256Key(20261209, "org_admin")
	if a.X.Cmp(b.X) != 0 || a.Y.Cmp(b.Y) != 0 || !bytes.Equal(a.D.Bytes(), b.D.Bytes()) {
		t.Fatal("same seed+label must derive the same key")
	}
	c := DeriveP256Key(20261209, "probe_op")
	if a.X.Cmp(c.X) == 0 {
		t.Fatal("different labels must derive different keys")
	}
	addr1, addr2 := OwnerAddress(20261209), OwnerAddress(20261209)
	if addr1 != addr2 || len(addr1) != 42 || !strings.HasPrefix(addr1, "0x") {
		t.Fatalf("owner address unstable or malformed: %q vs %q", addr1, addr2)
	}
}
