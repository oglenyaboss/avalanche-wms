package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"encoding/json"
	"math/big"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"bench/seminar/common"
)

func readTrace(t *testing.T, path string) []common.TraceAction {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var out []common.TraceAction
	for _, line := range strings.Split(strings.TrimSuffix(string(data), "\n"), "\n") {
		if line == "" {
			continue
		}
		var action common.TraceAction
		if err := json.Unmarshal([]byte(line), &action); err != nil {
			t.Fatal(err)
		}
		out = append(out, action)
	}
	return out
}

func generateTo(t *testing.T, presetName string) string {
	t.Helper()
	dir := t.TempDir()
	if err := generate(20261209, presetName, dir); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestGenerateSmokeCountsGapAndDependencies(t *testing.T) {
	dir := generateTo(t, "smoke")
	warmup := readTrace(t, filepath.Join(dir, "warmup.jsonl"))
	timed := readTrace(t, filepath.Join(dir, "trace.jsonl"))
	if len(timed) != 80 {
		t.Fatalf("timed=%d want 80", len(timed))
	}
	counts := map[string]int{}
	for _, action := range timed {
		counts[action.ActionType]++
		if len(action.ItemIDs) != 10 {
			t.Fatalf("action %s has %d items want 10", action.ActionID, len(action.ItemIDs))
		}
		if action.Phase != "timed" || action.SchemaVersion != "v1" {
			t.Fatalf("bad timed action header %+v", action)
		}
	}
	for _, kind := range []string{"Receive", "PutAway", "Pick", "Ship"} {
		if counts[kind] != 20 {
			t.Fatalf("%s=%d want 20", kind, counts[kind])
		}
	}
	for _, action := range warmup {
		if action.Phase != "warmup" {
			t.Fatalf("warmup action phase=%q", action.Phase)
		}
		if action.ScheduledOffsetMs >= 0 {
			t.Fatalf("warmup offset must be <0, got %d seq=%d", action.ScheduledOffsetMs, action.Seq)
		}
	}

	byID := map[string]common.TraceAction{}
	for _, action := range append(append([]common.TraceAction{}, warmup...), timed...) {
		byID[action.ActionID] = action
	}
	lastByItem := map[string]common.TraceAction{}
	all := append(append([]common.TraceAction{}, warmup...), timed...)
	for i, action := range all {
		if action.Seq != int64(i) {
			t.Fatalf("seq=%d at position %d", action.Seq, i)
		}
		if action.DependsOnActionID != "" {
			dep, ok := byID[action.DependsOnActionID]
			if !ok {
				t.Fatalf("action %s depends on missing %s", action.ActionID, action.DependsOnActionID)
			}
			if !equalStrings(dep.ItemIDs, action.ItemIDs) {
				t.Fatalf("action %s depends on %s with different items", action.ActionID, dep.ActionID)
			}
		}
		for _, item := range action.ItemIDs {
			if prev, ok := lastByItem[item]; ok {
				if action.ScheduledOffsetMs-prev.ScheduledOffsetMs < 5000 {
					t.Fatalf("gap violated for item %s: %d -> %d", item, prev.ScheduledOffsetMs, action.ScheduledOffsetMs)
				}
				if action.DependsOnActionID != prev.ActionID {
					t.Fatalf("item %s prev=%s depends=%s", item, prev.ActionID, action.DependsOnActionID)
				}
			}
			lastByItem[item] = action
		}
	}

	// All signatures verify against public material from bootstrap.json alone.
	bootstrap := readBootstrap(t, dir)
	pubByKeyID := map[string]common.PublicKey{}
	for _, key := range bootstrap.OperatorKeys {
		pubByKeyID[key.KeyID] = key
	}
	pubByKeyID[bootstrap.ProbeKey.KeyID] = bootstrap.ProbeKey
	for _, action := range all {
		pub, ok := pubByKeyID[action.KeyID]
		if !ok {
			t.Fatalf("unknown key_id %s", action.KeyID)
		}
		if err := common.VerifyTraceAction(action, mustPub32(t, pub.Qx), mustPub32(t, pub.Qy)); err != nil {
			t.Fatalf("seq %d verify: %v", action.Seq, err)
		}
	}
}

func TestGenerateFullCounts(t *testing.T) {
	dir := generateTo(t, "full")
	timed := readTrace(t, filepath.Join(dir, "trace.jsonl"))
	if len(timed) != 720 {
		t.Fatalf("timed=%d want 720", len(timed))
	}
	counts := map[string]int{}
	for _, action := range timed {
		counts[action.ActionType]++
	}
	for _, kind := range []string{"Receive", "PutAway", "Pick", "Ship"} {
		if counts[kind] != 180 {
			t.Fatalf("%s=%d want 180", kind, counts[kind])
		}
	}
}

func TestPackApplyActionsFromDeserializedTraceLine(t *testing.T) {
	dir := generateTo(t, "smoke")
	tracePath := filepath.Join(dir, "trace.jsonl")
	data, err := os.ReadFile(tracePath)
	if err != nil {
		t.Fatal(err)
	}
	firstLine := strings.Split(string(data), "\n")[0]
	var action common.TraceAction
	if err := json.Unmarshal([]byte(firstLine), &action); err != nil {
		t.Fatal(err)
	}
	calldata, err := common.PackApplyActionsFromTrace([]common.TraceAction{action})
	if err != nil {
		t.Fatal(err)
	}
	if len(calldata) < 4 {
		t.Fatal("calldata too short")
	}
	values, err := common.WMSABI().Methods["applyActions"].Inputs.Unpack(calldata[4:])
	if err != nil {
		t.Fatal(err)
	}
	if len(values) != 1 {
		t.Fatalf("unpack values=%d", len(values))
	}
	elem := reflect.ValueOf(values[0])
	if elem.Kind() != reflect.Slice || elem.Len() != 1 {
		t.Fatalf("unexpected unpacked shape %T", values[0])
	}
	row := elem.Index(0)
	gotID := row.FieldByName("ActionId").Interface()
	wantID := mustPub16(t, action.ActionID)
	if gotID != wantID {
		t.Fatalf("actionId unpacked %v want %v", gotID, wantID)
	}
	gotItems := row.FieldByName("ItemIds").Interface()
	itemsVal := reflect.ValueOf(gotItems)
	if itemsVal.Len() != len(action.ItemIDs) {
		t.Fatalf("unpacked items=%d want %d", itemsVal.Len(), len(action.ItemIDs))
	}
	for i := range action.ItemIDs {
		want := mustPub32(t, action.ItemIDs[i])
		gotBig, _ := itemsVal.Index(i).Interface().(*big.Int)
		if gotBig == nil || !bytes.Equal(gotBig.FillBytes(make([]byte, 32)), want[:]) {
			t.Fatalf("item %d mismatch", i)
		}
	}
	if row.FieldByName("DetailsHash").Interface() != mustPub32(t, action.DetailsHash) {
		t.Fatal("detailsHash mismatch after unpack")
	}
	if row.FieldByName("KeyId").Interface() != mustPub32(t, action.KeyID) {
		t.Fatal("keyId mismatch after unpack")
	}
	auth := row.FieldByName("Auth")
	if authFieldBig(auth.FieldByName("ChallengeIndex")) != int64(action.ChallengeIndex) {
		t.Fatal("challengeIndex mismatch after unpack")
	}
	if authFieldBig(auth.FieldByName("TypeIndex")) != int64(action.TypeIndex) {
		t.Fatal("typeIndex mismatch after unpack")
	}
}

func authFieldBig(v reflect.Value) int64 {
	bi, _ := v.Interface().(*big.Int)
	if bi == nil {
		return -1
	}
	return bi.Int64()
}

func TestBootstrapAndProbes(t *testing.T) {
	dir := generateTo(t, "smoke")
	bootstrap := readBootstrap(t, dir)
	if len(bootstrap.OperatorKeys) != 4 {
		t.Fatalf("operators=%d want 4", len(bootstrap.OperatorKeys))
	}
	if len(bootstrap.KeyRegisterActions) != 5 {
		t.Fatalf("key actions=%d want 5", len(bootstrap.KeyRegisterActions))
	}
	adminQx, adminQy := mustPub32(t, bootstrap.AdminKey.Qx), mustPub32(t, bootstrap.AdminKey.Qy)
	for _, action := range bootstrap.KeyRegisterActions {
		if action.SignerKeyID != bootstrap.AdminKey.KeyID {
			t.Fatalf("key action signer %s want admin %s", action.SignerKeyID, bootstrap.AdminKey.KeyID)
		}
		if action.TargetKeyID != common.Hex32(common.KeyID(mustPub32(t, action.Qx), mustPub32(t, action.Qy))) {
			t.Fatal("target key id mismatch")
		}
		code, _ := common.ActionTypeCode(action.ActionType)
		challenge := common.Challenge(mustPub16(t, action.ActionID), code, common.NoItemsHash, mustPub32(t, action.DetailsHash))
		if common.Hex32(challenge) != action.Challenge {
			t.Fatalf("key action challenge mismatch for %s", action.SubjectLabel)
		}
		authData, err := common.ParseHex(action.AuthenticatorData)
		if err != nil {
			t.Fatal(err)
		}
		auth := common.WebAuthnAuth{
			AuthenticatorData: authData, ClientDataJSON: action.ClientDataJSON,
			ChallengeIndex: action.ChallengeIndex, TypeIndex: action.TypeIndex,
			R: mustPub32(t, action.SigR), S: mustPub32(t, action.SigS),
		}
		if err := common.VerifyWebAuthn(auth, challenge, adminQx, adminQy); err != nil {
			t.Fatalf("key action %s verify: %v", action.SubjectLabel, err)
		}
		packed, err := common.PackApplyKeyActionsFromBootstrap([]common.KeyRegisterAction{action})
		if err != nil {
			t.Fatal(err)
		}
		if len(packed) < 4 {
			t.Fatal("empty key calldata")
		}
	}

	probes := readProbes(t, dir)
	if probes.ValidReceive.ActionID == probes.InvalidReceive.ActionID {
		t.Fatal("probe action ids must differ")
	}
	if len(probes.ValidReceive.ItemIDs) != 1 || len(probes.InvalidReceive.ItemIDs) != 1 {
		t.Fatal("probes must be 1-item")
	}
	probeQx, probeQy := mustPub32(t, bootstrap.ProbeKey.Qx), mustPub32(t, bootstrap.ProbeKey.Qy)
	if err := common.VerifyTraceAction(probes.ValidReceive, probeQx, probeQy); err != nil {
		t.Fatalf("valid probe must verify: %v", err)
	}
	wrongSigner := probes.ValidReceive
	wrongSigner.KeyID = "0x0000000000000000000000000000000000000000000000000000000000000000"
	if err := common.VerifyTraceAction(wrongSigner, probeQx, probeQy); err == nil || !strings.Contains(err.Error(), "key_id") {
		t.Fatalf("probe with zeroed key_id must be rejected as key_id mismatch, got %v", err)
	}
	if err := common.VerifyTraceAction(probes.InvalidReceive, probeQx, probeQy); err == nil {
		t.Fatal("invalid probe must not verify")
	}
	for name, raw := range map[string]common.RawP256Vector{"valid": probes.RawP256Valid, "invalid": probes.RawP256Invalid} {
		data, err := common.ParseHex(raw.Data)
		if err != nil {
			t.Fatal(err)
		}
		if len(data) != 160 {
			t.Fatalf("%s raw vector len=%d want 160", name, len(data))
		}
		hash := mustPub32(t, raw.Hash)
		rawR := mustPub32(t, raw.R)
		r := new(big.Int).SetBytes(rawR[:])
		rawS := mustPub32(t, raw.S)
		s := new(big.Int).SetBytes(rawS[:])
		rawQx := mustPub32(t, raw.Qx)
		rawQy := mustPub32(t, raw.Qy)
		pub := &ecdsa.PublicKey{Curve: elliptic.P256(), X: new(big.Int).SetBytes(rawQx[:]), Y: new(big.Int).SetBytes(rawQy[:])}
		ok := ecdsa.Verify(pub, hash[:], r, s)
		if name == "valid" && !ok {
			t.Fatal("raw valid vector must verify")
		}
		if name == "invalid" && ok {
			t.Fatal("raw invalid vector must not verify")
		}
	}
}

func TestDeterministicRegenerationAndNoPrivateKeys(t *testing.T) {
	dir1 := generateTo(t, "full")
	dir2 := generateTo(t, "full")
	for _, name := range []string{"warmup.jsonl", "trace.jsonl", "bootstrap.json", "probes.json", "trace.sha256", "warmup.sha256"} {
		a, err := os.ReadFile(filepath.Join(dir1, name))
		if err != nil {
			t.Fatal(err)
		}
		b, err := os.ReadFile(filepath.Join(dir2, name))
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(a, b) {
			t.Fatalf("%s differs between runs", name)
		}
		if bytes.Contains(a, []byte("PRIVATE"+" KEY")) {
			t.Fatalf("%s contains private-key marker", name)
		}
	}
}

func readBootstrap(t *testing.T, dir string) common.BootstrapFixture {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, "bootstrap.json"))
	if err != nil {
		t.Fatal(err)
	}
	var out common.BootstrapFixture
	if err := json.Unmarshal(data, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func readProbes(t *testing.T, dir string) common.ProbeFixtures {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, "probes.json"))
	if err != nil {
		t.Fatal(err)
	}
	var out common.ProbeFixtures
	if err := json.Unmarshal(data, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func mustPub32(t *testing.T, s string) [32]byte {
	t.Helper()
	v, err := common.ParseHex32(s)
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func mustPub16(t *testing.T, s string) [16]byte {
	t.Helper()
	v, err := common.ParseUUID(s)
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func equalStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func TestMech90PresetDeterministicCounts(t *testing.T) {
	dir1 := generateTo(t, "mech90")
	dir2 := generateTo(t, "mech90")
	timed := readTrace(t, filepath.Join(dir1, "trace.jsonl"))
	warmup := readTrace(t, filepath.Join(dir1, "warmup.jsonl"))
	if len(timed) != 360 {
		t.Fatalf("mech90 timed=%d want 360", len(timed))
	}
	if len(warmup) != 540 {
		t.Fatalf("mech90 warmup=%d want 540", len(warmup))
	}
	counts := map[string]int{}
	for _, action := range timed {
		counts[action.ActionType]++
	}
	for _, want := range []string{common.ActionReceive, common.ActionPutAway, common.ActionPick, common.ActionShip} {
		if counts[want] != 90 {
			t.Fatalf("mech90 %s=%d want 90", want, counts[want])
		}
	}
	for _, name := range []string{"trace.sha256", "warmup.sha256"} {
		b1, err := os.ReadFile(filepath.Join(dir1, name))
		if err != nil {
			t.Fatal(err)
		}
		b2, err := os.ReadFile(filepath.Join(dir2, name))
		if err != nil {
			t.Fatal(err)
		}
		if string(b1) != string(b2) {
			t.Fatalf("%s mismatch: %q vs %q", name, b1, b2)
		}
	}
}
