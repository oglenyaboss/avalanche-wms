package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/hyperledger/fabric-chaincode-go/v2/pkg/cid"
	"github.com/hyperledger/fabric-chaincode-go/v2/shim"
)

// mockStub is an in-memory mock of shim.ChaincodeStubInterface (the
// fabric-chaincode-go v2 module no longer ships shimtest). Only GetState /
// PutState are implemented; any other stub call panics via the nil embedded
// interface, which keeps accidental reliance on wider APIs loud.
type mockStub struct {
	shim.ChaincodeStubInterface
	state   map[string][]byte
	failGet map[string]bool
}

func (m *mockStub) GetState(key string) ([]byte, error) {
	if m.failGet != nil && m.failGet[key] {
		return nil, errors.New("injected GetState failure for " + key)
	}
	v, ok := m.state[key]
	if !ok {
		return nil, nil
	}
	out := make([]byte, len(v))
	copy(out, v)
	return out, nil
}

func (m *mockStub) PutState(key string, value []byte) error {
	cp := make([]byte, len(value))
	copy(cp, value)
	m.state[key] = cp
	return nil
}

type fakeCtx struct{ stub *mockStub }

func (f *fakeCtx) GetStub() shim.ChaincodeStubInterface  { return f.stub }
func (f *fakeCtx) GetClientIdentity() cid.ClientIdentity { return nil }

type testHarness struct {
	stub     *mockStub
	ctx      *fakeCtx
	contract *SeminarContract
}

func newStub() *testHarness {
	st := &mockStub{state: map[string][]byte{}}
	return &testHarness{stub: st, ctx: &fakeCtx{stub: st}, contract: &SeminarContract{}}
}

func invoke(t *testing.T, stub *testHarness, fn string, arg string) (string, int) {
	t.Helper()
	var payload string
	var err error
	switch fn {
	case "BootstrapKeys":
		payload, err = stub.contract.BootstrapKeys(stub.ctx, arg)
	case "SubmitAction":
		payload, err = stub.contract.SubmitAction(stub.ctx, arg)
	case "GetItem":
		payload, err = stub.contract.GetItem(stub.ctx, arg)
	case "GetKey":
		payload, err = stub.contract.GetKey(stub.ctx, arg)
	case "GetAction":
		payload, err = stub.contract.GetAction(stub.ctx, arg)
	default:
		t.Fatalf("unknown fn %s", fn)
	}
	if err != nil {
		return err.Error(), 500
	}
	return payload, 200
}

func genKey(t *testing.T) *ecdsa.PrivateKey {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return priv
}

func pubHex(priv *ecdsa.PrivateKey) (qxHex, qyHex, keyIDHex string) {
	var qx, qy [32]byte
	priv.X.FillBytes(qx[:])
	priv.Y.FillBytes(qy[:])
	return hex32(qx), hex32(qy), hex32(keyIDOf(qx, qy))
}

const testOrgID = "01929c5e-6f00-7000-8000-0000000000a1"

func bootstrapJSON(qx, qy, keyID, orgID, label, role string) string {
	b, _ := json.Marshal([]map[string]string{{
		"key_id": keyID, "org_id": orgID, "qx": qx, "qy": qy, "role": role, "label": label,
	}})
	return string(b)
}

type signedAction struct {
	ActionID, ActionType, OrgID, KeyID string
	ItemIDs                            []string
	DetailsHash                        string
	Challenge                          string
	AuthData                           []byte
	ClientDataJSON                     string
	ChallengeIndex, TypeIndex          int
	R, S                               [32]byte
}

func signAction(t *testing.T, priv *ecdsa.PrivateKey, actionID string, actionType int, itemIDs []string, detailsHash string, orgID, keyID string, flags byte) signedAction {
	t.Helper()
	id, err := parseUUID(actionID)
	if err != nil {
		t.Fatal(err)
	}
	items := make([][32]byte, len(itemIDs))
	for i, s := range itemIDs {
		v, err := parseHex32(s)
		if err != nil {
			t.Fatal(err)
		}
		items[i] = v
	}
	dh, err := parseHex32(detailsHash)
	if err != nil {
		t.Fatal(err)
	}
	challenge := challengeFor(id, uint8(actionType), itemsHashOf(items), dh)
	clientDataJSON := `{"type":"webauthn.get","challenge":"` +
		base64.RawURLEncoding.EncodeToString(challenge[:]) +
		`","origin":"http://localhost:5173","crossOrigin":false}`
	rpHash := sha256.Sum256([]byte("localhost"))
	authData := make([]byte, 0, 37)
	authData = append(authData, rpHash[:]...)
	authData = append(authData, flags)
	authData = binary.BigEndian.AppendUint32(authData, 1)
	clientHash := sha256.Sum256([]byte(clientDataJSON))
	h := sha256.New()
	h.Write(authData)
	h.Write(clientHash[:])
	digest := h.Sum(nil)
	r, s, err := ecdsa.Sign(rand.Reader, priv, digest)
	if err != nil {
		t.Fatal(err)
	}
	half := new(big.Int).Rsh(elliptic.P256().Params().N, 1)
	if s.Cmp(half) > 0 {
		s.Sub(elliptic.P256().Params().N, s)
	}
	var r32, s32 [32]byte
	r.FillBytes(r32[:])
	s.FillBytes(s32[:])
	return signedAction{
		ActionID: actionID, ActionType: actionTypeName(actionType), OrgID: orgID, KeyID: keyID,
		ItemIDs: itemIDs, DetailsHash: detailsHash, Challenge: hex32(challenge),
		AuthData: authData, ClientDataJSON: clientDataJSON,
		ChallengeIndex: strings.Index(clientDataJSON, `"challenge":"`),
		TypeIndex:      strings.Index(clientDataJSON, `"type":"webauthn.get"`),
		R:              r32, S: s32,
	}
}

func actionTypeName(code int) string {
	return map[int]string{1: "Receive", 2: "PutAway", 3: "Pick", 4: "Ship"}[code]
}

func (a signedAction) json(t *testing.T) string {
	t.Helper()
	typeNum := map[string]int{"Receive": 1, "PutAway": 2, "Pick": 3, "Ship": 4}[a.ActionType]
	m := map[string]interface{}{
		"action_id": a.ActionID, "action_type": typeNum, "org_id": a.OrgID, "key_id": a.KeyID,
		"item_ids": a.ItemIDs, "details_hash": a.DetailsHash, "challenge": a.Challenge,
		"authenticator_data": "0x" + hex.EncodeToString(a.AuthData),
		"client_data_json":   a.ClientDataJSON,
		"challenge_index":    a.ChallengeIndex, "type_index": a.TypeIndex,
		"sig_r": hex32(a.R), "sig_s": hex32(a.S),
	}
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func bareVerify(priv *ecdsa.PrivateKey, a signedAction) bool {
	clientHash := sha256.Sum256([]byte(a.ClientDataJSON))
	h := sha256.New()
	h.Write(a.AuthData)
	h.Write(clientHash[:])
	return ecdsa.Verify(&priv.PublicKey, h.Sum(nil), new(big.Int).SetBytes(a.R[:]), new(big.Int).SetBytes(a.S[:]))
}

func submitResult(t *testing.T, stub *testHarness, actionJSON string) actionResult {
	t.Helper()
	payload, status := invoke(t, stub, "SubmitAction", actionJSON)
	if status != 200 {
		t.Fatalf("SubmitAction tx status %d payload %s", status, payload)
	}
	var r actionResult
	if err := json.Unmarshal([]byte(payload), &r); err != nil {
		t.Fatalf("decode SubmitAction result %q: %v", payload, err)
	}
	return r
}

func TestFullFSMCycleAndIdempotency(t *testing.T) {
	priv := genKey(t)
	qx, qy, keyID := pubHex(priv)
	stub := newStub()
	payload, status := invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op"))
	if status != 200 || !strings.Contains(payload, `"bootstrapped"`) {
		t.Fatalf("BootstrapKeys: status=%d payload=%s", status, payload)
	}
	item := "0x" + strings.Repeat("ab", 32)
	steps := []struct {
		actionID string
		typ      int
		details  string
	}{
		{"01929c5e-6f00-7000-8000-000000002001", 1, "0x" + strings.Repeat("11", 32)},
		{"01929c5e-6f00-7000-8000-000000002002", 2, "0x" + strings.Repeat("22", 32)},
		{"01929c5e-6f00-7000-8000-000000002003", 3, "0x" + strings.Repeat("33", 32)},
		{"01929c5e-6f00-7000-8000-000000002004", 4, "0x" + strings.Repeat("44", 32)},
	}
	var firstReceive string
	for i, st := range steps {
		a := signAction(t, priv, st.actionID, st.typ, []string{item}, st.details, testOrgID, keyID, flagUP|flagUV)
		if i == 0 {
			firstReceive = a.json(t)
		}
		r := submitResult(t, stub, a.json(t))
		if r.Status != "applied" {
			t.Fatalf("step %d (%s): got %+v", i, st.actionID, r)
		}
	}
	payload, status = invoke(t, stub, "GetItem", item)
	if status != 200 || !strings.Contains(payload, `"Shipped"`) {
		t.Fatalf("GetItem after Ship: status=%d payload=%s", status, payload)
	}
	// Idempotent replay of the Receive actionId must not re-apply the FSM.
	r := submitResult(t, stub, firstReceive)
	if r.Status != "applied" || !r.Idempotent {
		t.Fatalf("idempotent replay: got %+v", r)
	}
	payload, _ = invoke(t, stub, "GetItem", item)
	if !strings.Contains(payload, `"Shipped"`) {
		t.Fatalf("item status disturbed by replay: %s", payload)
	}
}

func TestWrongStatusAndMutatedSignature(t *testing.T) {
	priv := genKey(t)
	qx, qy, keyID := pubHex(priv)
	stub := newStub()
	invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "op-1", "operator"))
	item := "0x" + strings.Repeat("cd", 32)

	// Ship before Receive -> WrongItemStatus (12).
	a := signAction(t, priv, "01929c5e-6f00-7000-8000-000000002101", 4, []string{item}, "0x"+strings.Repeat("55", 32), testOrgID, keyID, flagUP|flagUV)
	r := submitResult(t, stub, a.json(t))
	if r.Status != "rejected" || r.RejectReason != reasonWrongItemStatus {
		t.Fatalf("ship-first: got %+v", r)
	}

	// Mutated signature byte -> BadSignature (3).
	recv := signAction(t, priv, "01929c5e-6f00-7000-8000-000000002102", 1, []string{item}, "0x"+strings.Repeat("66", 32), testOrgID, keyID, flagUP|flagUV)
	mutated := recv
	mutated.R[0] ^= 0xff
	if bareVerify(priv, mutated) {
		t.Fatal("mutated fixture must fail bare ECDSA")
	}
	r = submitResult(t, stub, mutated.json(t))
	if r.Status != "rejected" || r.RejectReason != reasonBadSignature {
		t.Fatalf("mutated sig: got %+v", r)
	}

	// Unknown key -> 1.
	r = submitResult(t, stub, recv.json(t)) // key known; sanity below uses fresh stub
	if r.Status != "applied" {
		t.Fatalf("valid receive after rejects: got %+v", r)
	}
	fresh := newStub()
	r = submitResult(t, fresh, recv.json(t))
	if r.Status != "rejected" || r.RejectReason != reasonUnknownKey {
		t.Fatalf("unknown key: got %+v", r)
	}
}

func TestBackupFlagRejectedDespiteValidSignature(t *testing.T) {
	priv := genKey(t)
	qx, qy, keyID := pubHex(priv)
	stub := newStub()
	invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op"))
	item := "0x" + strings.Repeat("ef", 32)

	// BS=1, BE=0: bare ECDSA signature is valid, chaincode must reject (3).
	a := signAction(t, priv, "01929c5e-6f00-7000-8000-000000002201", 1, []string{item}, "0x"+strings.Repeat("77", 32), testOrgID, keyID, flagUP|flagUV|flagBS)
	if !bareVerify(priv, a) {
		t.Fatal("BS-without-BE fixture must have a bare-valid ECDSA signature")
	}
	r := submitResult(t, stub, a.json(t))
	if r.Status != "rejected" || r.RejectReason != reasonBadSignature || !strings.Contains(r.RejectDetail, "backed up") {
		t.Fatalf("BS=1,BE=0 must be rejected with reason 3: got %+v", r)
	}

	// UP|UV|BE|BS passes the same checks.
	ok := signAction(t, priv, "01929c5e-6f00-7000-8000-000000002202", 1, []string{item}, "0x"+strings.Repeat("88", 32), testOrgID, keyID, flagUP|flagUV|flagBE|flagBS)
	r = submitResult(t, stub, ok.json(t))
	if r.Status != "applied" {
		t.Fatalf("UP|UV|BE|BS must apply: got %+v", r)
	}
}

func TestBootstrapRejectsPrivateKeys(t *testing.T) {
	stub := newStub()
	priv := genKey(t)
	qx, qy, keyID := pubHex(priv)
	bad := `[{"key_id":"` + keyID + `","org_id":"` + testOrgID + `","qx":"` + qx + `","qy":"` + qy + `","private_key":"0xdead"}]`
	_, status := invoke(t, stub, "BootstrapKeys", bad)
	if status == 200 {
		t.Fatal("BootstrapKeys must reject private key material")
	}
	// bootstrap.json fixture shape ({admin_key, operator_keys, probe_key}) parses.
	fixture := `{"org_id":"` + testOrgID + `","admin_key":{"label":"org_admin","qx":"` + qx + `","qy":"` + qy + `","key_id":"` + keyID + `"}}`
	payload, status := invoke(t, stub, "BootstrapKeys", fixture)
	if status != 200 || !strings.Contains(payload, `"count":1`) {
		t.Fatalf("fixture bootstrap: status=%d payload=%s", status, payload)
	}
}

type goldenFile struct {
	Actions []struct {
		Name        string   `json:"name"`
		ActionID    string   `json:"actionId"`
		ActionType  int      `json:"actionType"`
		ItemIDs     []string `json:"itemIds"`
		DetailsHash string   `json:"detailsHash"`
		Challenge   string   `json:"challenge"`
		KeyID       string   `json:"keyId"`
		WebAuthn    struct {
			AuthenticatorData string `json:"authenticatorData"`
			ClientDataJSONHex string `json:"clientDataJSONHex"`
			ChallengeIndex    int    `json:"challengeIndex"`
			TypeIndex         int    `json:"typeIndex"`
			R                 string `json:"r"`
			S                 string `json:"s"`
		} `json:"webauthn"`
	} `json:"actions"`
	OrgID  string `json:"orgId"`
	Signer struct {
		Qx string `json:"qx"`
		Qy string `json:"qy"`
	} `json:"signer"`
}

func loadGolden(t *testing.T) goldenFile {
	t.Helper()
	path := filepath.Join("..", "..", "..", "..", "testdata", "signed-actions", "vectors.v1.json")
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

func TestGoldenVectors(t *testing.T) {
	gf := loadGolden(t)
	stub := newStub()
	_, qy := gf.Signer.Qx, gf.Signer.Qy
	qx32, _ := parseHex32(gf.Signer.Qx)
	qy32, _ := parseHex32(gf.Signer.Qy)
	_ = qy
	keyID := hex32(keyIDOf(qx32, qy32))
	payload, status := invoke(t, stub, "BootstrapKeys", bootstrapJSON(gf.Signer.Qx, gf.Signer.Qy, keyID, gf.OrgID, "org_admin", "org_admin"))
	if status != 200 {
		t.Fatalf("golden BootstrapKeys: status=%d payload=%s", status, payload)
	}
	// File order is keyRegister, receive, putAway, pick, ship, keyRevoke:
	// all six must pass challenge+WebAuthn authentication inside SubmitAction;
	// the four warehouse actions apply, key actions reject WrongType (4).
	wantApplied := map[string]bool{"receive": true, "putAway": true, "pick": true, "ship": true}
	for _, a := range gf.Actions {
		cdj, err := parseHexBytes(a.WebAuthn.ClientDataJSONHex)
		if err != nil {
			t.Fatal(err)
		}
		m := map[string]interface{}{
			"action_id": a.ActionID, "action_type": a.ActionType, "org_id": gf.OrgID,
			"key_id": a.KeyID, "item_ids": a.ItemIDs, "details_hash": a.DetailsHash,
			"challenge": a.Challenge, "authenticator_data": a.WebAuthn.AuthenticatorData,
			"client_data_json": string(cdj), "challenge_index": a.WebAuthn.ChallengeIndex,
			"type_index": a.WebAuthn.TypeIndex, "sig_r": a.WebAuthn.R, "sig_s": a.WebAuthn.S,
		}
		b, _ := json.Marshal(m)
		r := submitResult(t, stub, string(b))
		if wantApplied[a.Name] {
			if r.Status != "applied" {
				t.Fatalf("golden %s: got %+v", a.Name, r)
			}
		} else if r.Status != "rejected" || r.RejectReason != reasonWrongType {
			t.Fatalf("golden %s: want WrongType reject (signature valid): got %+v", a.Name, r)
		}
	}
	// Mutated golden signature -> reason 3 (fresh stub, same bootstrap).
	stub2 := newStub()
	invoke(t, stub2, "BootstrapKeys", bootstrapJSON(gf.Signer.Qx, gf.Signer.Qy, keyID, gf.OrgID, "org_admin", "org_admin"))
	recv := gf.Actions[1]
	cdj, _ := parseHexBytes(recv.WebAuthn.ClientDataJSONHex)
	rBytes, _ := parseHex32(recv.WebAuthn.R)
	rBytes[0] ^= 0xff
	m := map[string]interface{}{
		"action_id": recv.ActionID, "action_type": recv.ActionType, "org_id": gf.OrgID,
		"key_id": recv.KeyID, "item_ids": recv.ItemIDs, "details_hash": recv.DetailsHash,
		"challenge": recv.Challenge, "authenticator_data": recv.WebAuthn.AuthenticatorData,
		"client_data_json": string(cdj), "challenge_index": recv.WebAuthn.ChallengeIndex,
		"type_index": recv.WebAuthn.TypeIndex, "sig_r": hex32(rBytes), "sig_s": recv.WebAuthn.S,
	}
	b, _ := json.Marshal(m)
	r := submitResult(t, stub2, string(b))
	if r.Status != "rejected" || r.RejectReason != reasonBadSignature {
		t.Fatalf("mutated golden signature: got %+v", r)
	}
}
