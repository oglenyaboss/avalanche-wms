package v2report

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Known-answer vectors produced by the producer's Python formula
// (run-v2.sh: json.dumps(plan_without_plan_sha256, sort_keys=True,
// separators=(",",":")) with ensure_ascii default, SHA-256 hex).
func TestPlanDigestKnownAnswers(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want string
	}{
		{
			"mixed-types-unicode",
			`{"schema_version":2,"run_id":"täst-☃-𝄞","preset":"full","repeats":3,"only_exp":"all","deadline_unix":1893456000,"ratio":100.0,"small":0.00001,"big":1e16,"neg":-0.0,"arr":[1,1.5,true,null,"a\"b\\c\nd\u007f"],"nested":{"z":1,"a":2}}`,
			"4738946e991b213f21e2beee970dbd2c0e1f0198464739153a094f49fe016a9e",
		},
		{
			"plan-like",
			`{"schema_version":2,"run_id":"fixture","preset":"mech90","repeats":1,"only_exp":"A","deadline_local_rfc3339":"2030-01-01T00:00:00Z","deadline_unix":1893456000,"aggregation_reserve_sec":60,"cells":[{"cell_id":"a1","exp":"exp_a","profile":"raft","nodes":4,"batch_timeout":"200ms","mode":"baseline","repeat":1,"conditional_n10":false,"rel_dir":"exp_a/fabric-raft/baseline/rep-1"}]}`,
			"53e16ac82d4fa651d1bf746f30210b11bf112b636f3fddeed84324b5943d13f0",
		},
		{
			"additive-fields-typed-numbers",
			`{"plan_sha256":"0000000000000000000000000000000000000000000000000000000000000000","schema_version":2,"run_id":"x","extra_big":123456789012345678901234567890,"extra_float":100.0,"cells":[]}`,
			"eb89de16851606a5fed70ac0b0976f8e17b7ef8bd8ce4ad4c4aaa90d1a899c89",
		},
	}
	for _, tc := range cases {
		got, err := computePlanSHA256([]byte(tc.raw))
		if err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if got != tc.want {
			t.Fatalf("%s: got %s want %s", tc.name, got, tc.want)
		}
	}
}

func TestPlanDigestCanonicalBytes(t *testing.T) {
	// Serializer operates on UseNumber-decoded values; build them via decoder.
	dec := json.NewDecoder(bytes.NewReader([]byte(`{"b":1,"a":{"y":100.0,"x":[true,null,"\u2603"]}}`)))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		t.Fatal(err)
	}
	got, err := pythonJSONDumps(v)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"a":{"x":[true,null,"\u2603"],"y":100.0},"b":1}`
	if got != want {
		t.Fatalf("canon=%s want %s", got, want)
	}
}

func TestPlanBodyMutationRejected(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	// Change deadline_unix in the frozen plan file only; sha fields in
	// all three documents stay stale-equal to each other.
	p := filepath.Join(v2Dir, "run-plan.json")
	data := string(mustRead(t, p))
	var doc map[string]any
	if err := json.Unmarshal([]byte(data), &doc); err != nil {
		t.Fatal(err)
	}
	doc["deadline_unix"] = float64(1893456001)
	writeJSON(t, p, doc)
	out := filepath.Join(t.TempDir(), "out")
	err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out})
	if err == nil {
		t.Fatal("mutated plan body with stale digest must be rejected")
	}
	if !strings.Contains(err.Error(), "plan_sha256 mismatch") {
		t.Fatalf("error=%v", err)
	}
	if _, serr := os.Stat(filepath.Join(out, "summary-v2.json")); serr == nil {
		t.Fatal("published despite plan digest mismatch")
	}
}
