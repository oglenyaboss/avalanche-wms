package v2report

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"bench/seminar/common"
)

func mutatePlan(t *testing.T, v2Dir string, fn func(*PlanV2)) {
	t.Helper()
	path := filepath.Join(v2Dir, "run-plan.json")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var plan PlanV2
	if err := json.Unmarshal(data, &plan); err != nil {
		t.Fatal(err)
	}
	fn(&plan)
	if isHex64(plan.PlanSHA256) {
		resignPlan(t, &plan)
		for _, sidecar := range []string{"n10-guard.json", "cutoff-state.json"} {
			sp := filepath.Join(v2Dir, sidecar)
			raw, rerr := os.ReadFile(sp)
			if rerr != nil {
				continue
			}
			var doc map[string]any
			if json.Unmarshal(raw, &doc) == nil {
				doc["plan_sha256"] = plan.PlanSHA256
				writeJSON(t, sp, doc)
			}
		}
	}
	writeJSON(t, path, plan)
}

func expectRunFailsNoPublication(t *testing.T, name, v2Dir, v1Dir string) {
	t.Helper()
	out := filepath.Join(t.TempDir(), "out")
	err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out})
	if err == nil {
		t.Fatalf("%s: expected nonzero failure", name)
	}
	if _, serr := os.Stat(filepath.Join(out, "summary-v2.json")); serr == nil {
		t.Fatalf("%s: summary-v2.json was published despite failure", name)
	}
}

func TestR2PlanValidationFailClosed(t *testing.T) {
	cases := []struct {
		name   string
		mutate func(*PlanV2)
	}{
		{"duplicate-cell-id", func(p *PlanV2) { p.Cells[1].CellID = p.Cells[0].CellID }},
		{"duplicate-normalized-key", func(p *PlanV2) {
			p.Cells[1].Profile = "raft"
			p.Cells[1].Repeat = 1
			p.Cells[1].RelDir = "exp_a/fabric-raft/baseline/rep-99"
		}},
		{"duplicate-rel-dir", func(p *PlanV2) { p.Cells[1].RelDir = p.Cells[0].RelDir }},
		{"unknown-profile", func(p *PlanV2) { p.Cells[0].Profile = "solana" }},
		{"traversal-rel-dir", func(p *PlanV2) { p.Cells[0].RelDir = "../evil" }},
		{"absolute-rel-dir", func(p *PlanV2) { p.Cells[0].RelDir = "/tmp/evil" }},
		{"wrong-plan-schema", func(p *PlanV2) { p.SchemaVersion = 1 }},
		{"plan-sha-not-hex", func(p *PlanV2) { p.PlanSHA256 = "xyz" }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			v2Dir, v1Dir := buildV2Fixture(t)
			mutatePlan(t, v2Dir, tc.mutate)
			expectRunFailsNoPublication(t, tc.name, v2Dir, v1Dir)
		})
	}
}

func TestR2RequiredDocsFailClosed(t *testing.T) {
	t.Run("missing-n10-guard", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		if err := os.Remove(filepath.Join(v2Dir, "n10-guard.json")); err != nil {
			t.Fatal(err)
		}
		expectRunFailsNoPublication(t, "missing-n10-guard", v2Dir, v1Dir)
	})
	t.Run("missing-cutoff", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		if err := os.Remove(filepath.Join(v2Dir, "cutoff-state.json")); err != nil {
			t.Fatal(err)
		}
		expectRunFailsNoPublication(t, "missing-cutoff", v2Dir, v1Dir)
	})
	t.Run("missing-host-info", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		if err := os.Remove(filepath.Join(v2Dir, "host-info.json")); err != nil {
			t.Fatal(err)
		}
		expectRunFailsNoPublication(t, "missing-host-info", v2Dir, v1Dir)
	})
	t.Run("guard-sha-mismatch", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		p := filepath.Join(v2Dir, "n10-guard.json")
		var g map[string]any
		data, _ := os.ReadFile(p)
		if err := json.Unmarshal(data, &g); err != nil {
			t.Fatal(err)
		}
		g["plan_sha256"] = strings.Repeat("b", 64)
		writeJSON(t, p, g)
		expectRunFailsNoPublication(t, "guard-sha-mismatch", v2Dir, v1Dir)
	})
	t.Run("guard-schema-wrong", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		p := filepath.Join(v2Dir, "n10-guard.json")
		var g map[string]any
		data, _ := os.ReadFile(p)
		if err := json.Unmarshal(data, &g); err != nil {
			t.Fatal(err)
		}
		g["schema_version"] = 1
		writeJSON(t, p, g)
		expectRunFailsNoPublication(t, "guard-schema-wrong", v2Dir, v1Dir)
	})
	t.Run("cutoff-sha-mismatch", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		p := filepath.Join(v2Dir, "cutoff-state.json")
		var g map[string]any
		data, _ := os.ReadFile(p)
		if err := json.Unmarshal(data, &g); err != nil {
			t.Fatal(err)
		}
		g["plan_sha256"] = strings.Repeat("c", 64)
		writeJSON(t, p, g)
		expectRunFailsNoPublication(t, "cutoff-sha-mismatch", v2Dir, v1Dir)
	})
	t.Run("guard-unparseable", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		if err := os.WriteFile(filepath.Join(v2Dir, "n10-guard.json"), []byte("{nope"), 0o644); err != nil {
			t.Fatal(err)
		}
		expectRunFailsNoPublication(t, "guard-unparseable", v2Dir, v1Dir)
	})
}

func TestR2CellStateAndIdentityFailClosed(t *testing.T) {
	t.Run("cell-state-wrong-id", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		p := filepath.Join(v2Dir, "runs/exp_a/fabric-smartbft/baseline/rep-1/cell-state.json")
		writeJSON(t, p, CellState{CellID: "nope", Status: "skipped_guard", Reason: "skipped_host_cpu_bound", UpdatedAtUnix: 1})
		expectRunFailsNoPublication(t, "cell-state-wrong-id", v2Dir, v1Dir)
	})
	t.Run("cell-state-unsupported-status", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		p := filepath.Join(v2Dir, "runs/exp_a/fabric-smartbft/baseline/rep-1/cell-state.json")
		writeJSON(t, p, CellState{CellID: "a-smartbft-1", Status: "done", Reason: "x", UpdatedAtUnix: 1})
		expectRunFailsNoPublication(t, "cell-state-unsupported-status", v2Dir, v1Dir)
	})
	t.Run("manifest-repeat-disagrees", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		p := filepath.Join(v2Dir, "runs/exp_a/fabric-raft/baseline/rep-1/manifest.json")
		data, _ := os.ReadFile(p)
		var m common.RunManifest
		if err := json.Unmarshal(data, &m); err != nil {
			t.Fatal(err)
		}
		m.Repeat = 9
		writeJSON(t, p, m)
		expectRunFailsNoPublication(t, "manifest-repeat-disagrees", v2Dir, v1Dir)
	})
	t.Run("summary-mode-disagrees", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		p := filepath.Join(v2Dir, "runs/exp_a/avalanche-snow43/baseline/rep-1/run-summary.json")
		data, _ := os.ReadFile(p)
		var s common.RunSummary
		if err := json.Unmarshal(data, &s); err != nil {
			t.Fatal(err)
		}
		s.Mode = "kill1"
		writeJSON(t, p, s)
		expectRunFailsNoPublication(t, "summary-mode-disagrees", v2Dir, v1Dir)
	})
	t.Run("manifest-topology-disagrees", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		p := filepath.Join(v2Dir, "runs/exp_a/fabric-raft/baseline/rep-1/manifest.json")
		data, _ := os.ReadFile(p)
		var m common.RunManifest
		if err := json.Unmarshal(data, &m); err != nil {
			t.Fatal(err)
		}
		if m.PlatformMeta == nil {
			m.PlatformMeta = map[string]string{}
		}
		m.PlatformMeta["orderer_count"] = "7"
		writeJSON(t, p, m)
		expectRunFailsNoPublication(t, "manifest-topology-disagrees", v2Dir, v1Dir)
	})
	t.Run("metrics-topology-disagrees-measurable", func(t *testing.T) {
		v2Dir, v1Dir := buildV2Fixture(t)
		// Raft rep-1 is stage=ok with plan nodes=4; drop orderer4 rows.
		p := filepath.Join(v2Dir, "runs/exp_a/fabric-raft/baseline/rep-1/node-metrics.csv")
		lines := strings.Split(string(mustRead(t, p)), "\n")
		var kept []string
		for _, ln := range lines {
			if !strings.Contains(ln, ",orderer4,") {
				kept = append(kept, ln)
			}
		}
		if err := os.WriteFile(p, []byte(strings.Join(kept, "\n")), 0o644); err != nil {
			t.Fatal(err)
		}
		expectRunFailsNoPublication(t, "metrics-topology-disagrees", v2Dir, v1Dir)
	})
}

func TestR2CanonicalSkippedPreserved(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	out := filepath.Join(t.TempDir(), "out")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out}); err != nil {
		t.Fatal(err)
	}
	var sum SummaryV2
	if err := json.Unmarshal(mustRead(t, filepath.Join(out, "summary-v2.json")), &sum); err != nil {
		t.Fatal(err)
	}
	for _, c := range sum.Cells {
		if c.CellID == "a-smartbft-1" {
			if c.Status != "skipped_guard" || c.SkipReason != "skipped_host_cpu_bound" {
				t.Fatalf("skipped_guard cell status=%q reason=%q", c.Status, c.SkipReason)
			}
		}
		if c.CellID == "a-besu-2" {
			if c.Status != "skipped_cutoff" {
				t.Fatalf("cutoff cell status=%q want skipped_cutoff distinct", c.Status)
			}
		}
	}
	// SmartBFT pair semantics in JSON.
	for _, p := range sum.ExpA.Pairs {
		if p.Profile == "fabric-smartbft" {
			if p.GenesisBatchTimeout != "2s" || p.EffectiveRequestBatchMaxInterval != "200ms" {
				t.Fatalf("smartbft genesis=%q effective=%q", p.GenesisBatchTimeout, p.EffectiveRequestBatchMaxInterval)
			}
			if strings.Contains(p.BatchTimeoutNote, "BatchTimeout=200ms") {
				t.Fatalf("smartbft note conflates genesis BatchTimeout with effective interval: %q", p.BatchTimeoutNote)
			}
			if !strings.Contains(p.BatchTimeoutNote, "RequestBatchMaxInterval=200ms") {
				t.Fatalf("smartbft note missing effective interval: %q", p.BatchTimeoutNote)
			}
		}
	}
}

func TestSmartBFTControlsSemantics(t *testing.T) {
	genesis, effective, note := smartbftControls("200ms", "", "")
	if genesis != "2s" || effective != "200ms" {
		t.Fatalf("bt=200ms genesis=%q effective=%q note=%q", genesis, effective, note)
	}
	if strings.Contains(note, "BatchTimeout=200ms") {
		t.Fatalf("note must not claim SmartBFT BatchTimeout=200ms: %q", note)
	}
	if !strings.Contains(note, "genesis BatchTimeout default 2s") || !strings.Contains(note, "RequestBatchMaxInterval=200ms") {
		t.Fatalf("note=%q", note)
	}
	genesis, effective, note = smartbftControls("2s", "", "")
	if genesis != "2s" || effective != "200ms" {
		t.Fatalf("bt=2s genesis=%q effective=%q note=%q", genesis, effective, note)
	}
	if !strings.Contains(note, "genesis BatchTimeout=2s (plan batch_timeout)") {
		t.Fatalf("bt=2s note=%q", note)
	}
	genesis, effective, note = smartbftControls("200ms", "3s", "150")
	if genesis != "3s" || effective != "150ms" {
		t.Fatalf("evidence genesis=%q effective=%q note=%q", genesis, effective, note)
	}
	if !strings.Contains(note, "verified stand genesis evidence") || !strings.Contains(note, "verified stand evidence") {
		t.Fatalf("evidence note=%q", note)
	}
	// Non-200ms stand effective from plan field must not be overridden by a hard-coded 200ms.
	_, effective, _ = smartbftControls("500ms", "", "")
	if effective != "500ms" {
		t.Fatalf("bt=500ms effective=%q want 500ms", effective)
	}
}
