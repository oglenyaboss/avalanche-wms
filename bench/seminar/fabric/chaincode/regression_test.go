package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// F11: BootstrapKeys must allowlist public DTO fields. Any private or
// unknown field (any spelling) at key-object or fixture level is rejected.
func TestBootstrapAllowlistRejectsUnknownAndPrivateFields(t *testing.T) {
	priv := genKey(t)
	qx, qy, keyID := pubHex(priv)
	cases := map[string]string{
		"unrecognized private field": `[{"key_id":"` + keyID + `","org_id":"` + testOrgID + `","qx":"` + qx + `","qy":"` + qy + `","role":"probe_op","label":"probe_op","privateKeyHex":"0xdeadbeef"}]`,
		"unknown benign field":       `[{"key_id":"` + keyID + `","org_id":"` + testOrgID + `","qx":"` + qx + `","qy":"` + qy + `","role":"probe_op","label":"probe_op","comment":"hi"}]`,
		"numeric qx":                 `[{"key_id":"` + keyID + `","org_id":"` + testOrgID + `","qx":123,"qy":"` + qy + `","role":"probe_op","label":"probe_op"}]`,
		"fixture key extra field":    `{"org_id":"` + testOrgID + `","admin_key":{"label":"org_admin","qx":"` + qx + `","qy":"` + qy + `","key_id":"` + keyID + `","seed":"0x1234"}}`,
		"fixture top extra field":    `{"org_id":"` + testOrgID + `","unexpected":true,"admin_key":{"label":"org_admin","qx":"` + qx + `","qy":"` + qy + `","key_id":"` + keyID + `"}}`,
		"keys wrapper extra field":   `{"keys":[{"key_id":"` + keyID + `","org_id":"` + testOrgID + `","qx":"` + qx + `","qy":"` + qy + `","role":"probe_op","label":"probe_op"}],"extra":1}`,
		"bogus role":                 `[{"key_id":"` + keyID + `","org_id":"` + testOrgID + `","qx":"` + qx + `","qy":"` + qy + `","role":"superuser","label":"probe_op"}]`,
	}
	for name, in := range cases {
		stub := newStub()
		if _, status := invoke(t, stub, "BootstrapKeys", in); status == 200 {
			t.Fatalf("%s: BootstrapKeys must reject (status 200): %s", name, in)
		}
	}
	// The documented forms still succeed.
	stub := newStub()
	if _, status := invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op")); status != 200 {
		t.Fatal("allowlisted array form must succeed")
	}
	fixture := `{"schema_version":"v1","org_id":"` + testOrgID + `","admin_key":{"label":"org_admin","qx":"` + qx + `","qy":"` + qy + `","key_id":"` + keyID + `"}}`
	stub2 := newStub()
	if _, status := invoke(t, stub2, "BootstrapKeys", fixture); status != 200 {
		t.Fatal("allowlisted fixture form must succeed")
	}
}

// F13: dashed and compact spellings of one signed UUID bytes16 must hit the
// same normalized idempotency record (SubmitAction and GetAction).
func TestActionUUIDSpellingNormalizedIdempotency(t *testing.T) {
	priv := genKey(t)
	qx, qy, keyID := pubHex(priv)
	stub := newStub()
	invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op"))
	item := "0x" + strings.Repeat("ab", 32)
	dashed := "01929c5e-6f00-7000-8000-000000003001"
	compact := "01929c5e6f0070008000000000003001"
	a := signAction(t, priv, dashed, 1, []string{item}, "0x"+strings.Repeat("11", 32), testOrgID, keyID, flagUP|flagUV)
	r := submitResult(t, stub, a.json(t))
	if r.Status != "applied" {
		t.Fatalf("dashed Receive: got %+v", r)
	}
	compactAction := a
	compactAction.ActionID = compact
	r = submitResult(t, stub, compactAction.json(t))
	if r.Status != "applied" || !r.Idempotent {
		t.Fatalf("compact spelling must be idempotent replay of same action: got %+v", r)
	}
	for _, spelling := range []string{dashed, compact} {
		payload, status := invoke(t, stub, "GetAction", spelling)
		if status != 200 || !strings.Contains(payload, `"applied"`) {
			t.Fatalf("GetAction(%s): status=%d payload=%s", spelling, status, payload)
		}
	}
	if _, status := invoke(t, stub, "GetAction", "not-a-uuid"); status == 200 {
		t.Fatal("GetAction with malformed UUID must error")
	}
}

// F14: numeric action types outside the Solidity enum (0..6), null, floats
// and bools must be rejected at parse time — never cast to uint8 for the
// challenge while the FSM consumes the raw int.
func TestActionTypeEnumValidation(t *testing.T) {
	for _, raw := range []string{"257", "-255", "7", "null", "1.5", "true", `"receive"`} {
		in := `{"action_id":"01929c5e-6f00-7000-8000-000000003101","action_type":` + raw + `,"org_id":"` + testOrgID + `","key_id":"0x` + strings.Repeat("00", 32) + `","item_ids":[],"details_hash":"0x` + strings.Repeat("11", 32) + `","authenticator_data":"0x","client_data_json":"","sig_r":"0x` + strings.Repeat("22", 32) + `","sig_s":"0x` + strings.Repeat("33", 32) + `"}`
		if _, err := parseAction([]byte(in)); err == nil {
			t.Fatalf("action_type %s must be rejected at parse", raw)
		}
	}
	for _, raw := range []string{"0", "1", "6", `"Receive"`, `"KeyRevoke"`} {
		in := `{"action_id":"01929c5e-6f00-7000-8000-000000003101","action_type":` + raw + `,"org_id":"` + testOrgID + `","key_id":"0x` + strings.Repeat("00", 32) + `","item_ids":[],"details_hash":"0x` + strings.Repeat("11", 32) + `","authenticator_data":"0x","client_data_json":"","sig_r":"0x` + strings.Repeat("22", 32) + `","sig_s":"0x` + strings.Repeat("33", 32) + `"}`
		if _, err := parseAction([]byte(in)); err != nil {
			t.Fatalf("action_type %s must parse: %v", raw, err)
		}
	}
	// End-to-end: out-of-enum type errors the tx instead of producing a
	// terminal WrongType business reject under a valid signed byte.
	priv := genKey(t)
	qx, qy, keyID := pubHex(priv)
	stub := newStub()
	invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op"))
	item := "0x" + strings.Repeat("cd", 32)
	a := signAction(t, priv, "01929c5e-6f00-7000-8000-000000003102", 1, []string{item}, "0x"+strings.Repeat("44", 32), testOrgID, keyID, flagUP|flagUV)
	var m map[string]interface{}
	if err := json.Unmarshal([]byte(a.json(t)), &m); err != nil {
		t.Fatal(err)
	}
	m["action_type"] = 257
	b, _ := json.Marshal(m)
	if _, status := invoke(t, stub, "SubmitAction", string(b)); status == 200 {
		t.Fatal("out-of-enum numeric action_type must error the transaction")
	}
}

// F15: ledger read failures and corrupt existing state must propagate as
// chaincode errors, never become canonical business rejects (UnknownKey,
// WrongItemStatus, silent replay fallthrough).
func TestStateReadFailuresPropagate(t *testing.T) {
	priv := genKey(t)
	qx, qy, keyID := pubHex(priv)
	item := "0x" + strings.Repeat("ef", 32)
	recv := signAction(t, priv, "01929c5e-6f00-7000-8000-000000003201", 1, []string{item}, "0x"+strings.Repeat("55", 32), testOrgID, keyID, flagUP|flagUV)

	// (a) key read failure -> tx error, not UnknownKey reject.
	stub := newStub()
	invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op"))
	stub.stub.failGet = map[string]bool{"key:" + keyID: true}
	if payload, status := invoke(t, stub, "SubmitAction", recv.json(t)); status == 200 {
		t.Fatalf("key read failure must error tx, got reject payload %s", payload)
	}

	// (b) corrupt stored key JSON -> tx error.
	stub = newStub()
	invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op"))
	stub.stub.state["key:"+keyID] = []byte("not-json")
	if payload, status := invoke(t, stub, "SubmitAction", recv.json(t)); status == 200 {
		t.Fatalf("corrupt key record must error tx, got %s", payload)
	}

	// (c) replay lookup read failure -> tx error (no fallthrough to re-apply).
	stub = newStub()
	invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op"))
	if r := submitResult(t, stub, recv.json(t)); r.Status != "applied" {
		t.Fatalf("setup Receive: %+v", r)
	}
	uuidBytes, _ := parseUUID(recv.ActionID)
	normalizedKey := "action:" + strings.ToLower(strings.ReplaceAll(strings.ToLower(recv.ActionID), "-", ""))
	_ = uuidBytes
	stub.stub.failGet = map[string]bool{normalizedKey: true}
	if payload, status := invoke(t, stub, "SubmitAction", recv.json(t)); status == 200 {
		t.Fatalf("replay read failure must error tx, got %s", payload)
	}

	// (d) corrupt stored item JSON -> tx error, not treated as None.
	stub = newStub()
	invoke(t, stub, "BootstrapKeys", bootstrapJSON(qx, qy, keyID, testOrgID, "probe_op", "probe_op"))
	if r := submitResult(t, stub, recv.json(t)); r.Status != "applied" {
		t.Fatalf("setup Receive: %+v", r)
	}
	stub.stub.state["item:"+item] = []byte("{broken")
	put := signAction(t, priv, "01929c5e-6f00-7000-8000-000000003202", 2, []string{item}, "0x"+strings.Repeat("66", 32), testOrgID, keyID, flagUP|flagUV)
	if payload, status := invoke(t, stub, "SubmitAction", put.json(t)); status == 200 {
		t.Fatalf("corrupt item record must error tx, got %s", payload)
	}
}
