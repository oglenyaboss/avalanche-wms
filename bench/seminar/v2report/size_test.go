package v2report

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"bench/seminar/common"
)

// TestR5Full70CellSummarySize builds a representative full-size offline
// fixture (70 plan cells, 360 applied actions each, dense node metrics)
// and measures summary-v2.json.
func TestR5Full70CellSummarySize(t *testing.T) {
	root := t.TempDir()
	v2Dir := filepath.Join(root, "v2")
	v1Dir := filepath.Join(root, "v1")
	if err := os.MkdirAll(v2Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(v1Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeJSON(t, filepath.Join(v1Dir, "raw-digests.json"), map[string]any{"schema_version": "v1", "cells": []any{}})

	sha := strings.Repeat("d", 64)
	type cellSpec struct {
		exp, profile string
		nodes        int
		bt, mode     string
		rep          int
		cond         bool
	}
	var specs []cellSpec
	profiles := []string{"besu-qbft", "avalanche-snow32", "avalanche-snow43", "fabric-raft", "fabric-smartbft"}
	btFor := func(p string) string {
		if p == "fabric-raft" || p == "fabric-smartbft" {
			return "200ms"
		}
		return "na"
	}
	for _, p := range profiles {
		for _, mode := range []string{"baseline", "kill1"} {
			for rep := 1; rep <= 3; rep++ {
				specs = append(specs, cellSpec{"exp_a", p, 4, btFor(p), mode, rep, false})
			}
		}
	}
	for _, p := range profiles {
		for rep := 1; rep <= 3; rep++ {
			specs = append(specs, cellSpec{"exp_b", p, 4, "na", "kill2", rep, false})
		}
	}
	evm := []string{"besu-qbft", "avalanche-snow32", "avalanche-snow43"}
	for _, p := range evm {
		for _, n := range []int{4, 7} {
			for rep := 1; rep <= 2; rep++ {
				specs = append(specs, cellSpec{"exp_c", p, n, "na", "rtt50", rep, false})
			}
		}
	}
	for _, p := range []string{"fabric-raft", "fabric-smartbft"} {
		for _, n := range []int{4, 7} {
			for rep := 1; rep <= 2; rep++ {
				specs = append(specs, cellSpec{"exp_c", p, n, btFor(p), "rtt50", rep, false})
			}
		}
	}
	for _, p := range evm {
		specs = append(specs, cellSpec{"exp_c", p, 10, "na", "rtt50", 1, true})
	}
	for _, n := range []int{4, 7} {
		specs = append(specs, cellSpec{"exp_c", "avalanche-snow43", n, "na", "kill1", 1, false})
	}
	if len(specs) != 70 {
		t.Fatalf("fixture has %d cells, want 70", len(specs))
	}

	plan := PlanV2{
		SchemaVersion: 2, PlanSHA256: sha, RunID: "full70", Preset: "mech90", Repeats: 3, OnlyExp: "all",
		DeadlineLocalRFC3339: "2030-01-01T00:00:00Z", DeadlineUnix: 1893456000, AggregationReserveSec: 60,
	}
	const traceStart = int64(1000000)
	for i, sp := range specs {
		relDir := fmt.Sprintf("%s/%s/n%d/%s/rep-%d", sp.exp, sp.profile, sp.nodes, sp.mode, sp.rep)
		plan.Cells = append(plan.Cells, PlanCell{
			CellID: fmt.Sprintf("cell-%02d", i), Exp: sp.exp, Profile: sp.profile, Nodes: sp.nodes,
			BatchTimeout: sp.bt, Mode: sp.mode, Repeat: sp.rep, ConditionalN10: sp.cond, RelDir: relDir,
		})
		dir := filepath.Join(v2Dir, "runs", filepath.FromSlash(relDir))
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		man := common.RunManifest{
			SchemaVersion: "v1", Profile: sp.profile, Mode: sp.mode, Repeat: sp.rep, Preset: "mech90",
			ExpectedTimedActions: 360, TraceStartTsMs: i64p(traceStart), StageStatus: "ok",
			PlatformMeta: map[string]string{},
		}
		if sp.mode == "kill1" || sp.mode == "kill2" {
			man.Fault = &common.FaultRecord{
				FaultType: sp.mode, TargetNode: "val3", SignalTsMs: traceStart + 30000,
				ActualStopTsMs: i64p(traceStart + 30100), ObservedLossTsMs: i64p(traceStart + 30200),
				ActualStartTsMs: i64p(traceStart + 60000), ResyncTsMs: i64p(traceStart + 61000),
			}
			if sp.mode == "kill2" {
				man.Fault.TargetNode = "val3"
				man.Fault.RestartedNodes = []string{"val3"}
			}
		}
		writeJSON(t, filepath.Join(dir, "manifest.json"), man)
		sum := common.RunSummary{
			SchemaVersion: "v1", Profile: sp.profile, Mode: sp.mode, Repeat: sp.rep, Valid: true,
			InvalidReasons: []string{}, ExpectedActions: 360, UniqueSubmitted: 360, Applied: 360,
			LatencySubmitToObserveMs:   &common.Percentiles{P50: f64p(900), P95: f64p(1800), P99: f64p(2400)},
			LatencyScheduleToObserveMs: &common.Percentiles{P50: f64p(950), P95: f64p(1900), P99: f64p(2500)},
			MaxBlockStallSec:           f64p(1.25), DrainSec: f64p(0.5), DrainCutoffSec: 180,
			WindowBreakdown: map[string]common.WindowBreakdownEntry{
				"pre":   {Applied: 180},
				"fault": {Applied: 30},
				"post":  {Applied: 150},
				"drain": {Applied: 0},
			},
			PollsPerBlock: f64p(42),
		}
		if sp.mode == "kill2" {
			sum.OutageHeightDelta = i64p(0)
			sum.OutageStallObserved = boolp(true)
			sum.ObservedInOutageCount = i64p(0)
			sum.OutageLostCount = i64p(12)
			sum.PostRecoveryApplied = i64p(150)
		}
		writeJSON(t, filepath.Join(dir, "run-summary.json"), sum)
		// Dense metrics: consensus nodes matching plan topology + auxiliaries.
		var b strings.Builder
		b.WriteString(metricsHeader14 + "\n")
		type nd struct{ id, role string }
		var nodes []nd
		if strings.HasPrefix(sp.profile, "fabric-") {
			for n := 1; n <= sp.nodes; n++ {
				nodes = append(nodes, nd{fmt.Sprintf("orderer%d", n), "orderer"})
			}
			nodes = append(nodes, nd{"peer1", "peer"}, nd{"peer2", "peer"})
		} else {
			for n := 1; n <= sp.nodes; n++ {
				nodes = append(nodes, nd{fmt.Sprintf("val%d", n), "validator"})
			}
			nodes = append(nodes, nd{"obs1", "observer"})
		}
		for _, node := range nodes {
			for s := 0; s < 60; s++ {
				ts := traceStart + int64(s)*1500
				rx := uint64(1000 + s*3000)
				tx := uint64(2000 + s*3100)
				if node.id == "val3" && sp.mode == "kill2" && ts >= traceStart+60000 {
					// Restarted node: fresh incarnation counters.
					rx = uint64(500 + (s-40)*3000)
					tx = uint64(700 + (s-40)*3100)
				}
				fmt.Fprintf(&b, "%d,%s,%s,%d,,true,,,10,%.2f,%.2f,,%d,%d\n", ts, node.id, node.role, s/10, 10.0, 20.0, rx, tx)
			}
		}
		if err := os.WriteFile(filepath.Join(dir, "node-metrics.csv"), []byte(b.String()), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	sha = resignPlan(t, &plan)
	writeJSON(t, filepath.Join(v2Dir, "run-plan.json"), plan)
	writeJSON(t, filepath.Join(v2Dir, "host-info.json"), map[string]any{"hostname": "fixture70"})
	writeJSON(t, filepath.Join(v2Dir, "n10-guard.json"), map[string]any{
		"schema_version": 2, "plan_sha256": sha, "decision": "allow",
		"n7_expected_cells": 10, "n7_cells_with_samples": 10, "n7_preflight_failures": 0,
		"peak_host_cpu_pct": 42.5, "swap_baseline_kb": 0, "swap_peak_kb": 128, "swap_delta_mib": 0.12,
		"cpu_threshold_pct": 85.0, "swap_threshold_mib": 512.0,
	})
	writeJSON(t, filepath.Join(v2Dir, "cutoff-state.json"), map[string]any{
		"schema_version": 2, "plan_sha256": sha, "cutoff_reached": false,
		"deadline_local_rfc3339": "2030-01-01T00:00:00Z", "deadline_unix": 1893456000,
		"triggered_at_unix": nil, "interrupted_cell_id": nil, "skipped_cell_ids": []any{},
	})

	out := filepath.Join(root, "out")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out}); err != nil {
		t.Fatal(err)
	}
	data := mustRead(t, filepath.Join(out, "summary-v2.json"))
	t.Logf("summary-v2.json bytes=%d (limit 460800)", len(data))
	if len(data) >= 460800 {
		t.Fatalf("summary-v2.json too large: %d bytes >= 460800", len(data))
	}
	// Typed-selector sanity (#144 style paths) on the compact encoding.
	var doc map[string]any
	if err := json.Unmarshal(data, &doc); err != nil {
		t.Fatal(err)
	}
	if doc["schema_version"].(float64) != 2 {
		t.Fatalf("schema_version=%v", doc["schema_version"])
	}
	pc := doc["plan_completeness"].(map[string]any)
	if pc["set_equal"] != true {
		t.Fatalf("set_equal=%v completeness=%v", pc["set_equal"], pc)
	}
	if doc["n10_status"] != "completed" {
		t.Fatalf("n10_status=%v", doc["n10_status"])
	}
	cells := doc["cells"].([]any)
	if len(cells) != 70 {
		t.Fatalf("cells=%d want 70", len(cells))
	}
	first := cells[0].(map[string]any)
	if first["applied"].(float64) != 360 || first["net_kb_per_action_consensus_node"] == nil {
		t.Fatalf("cell0 applied/net=%v/%v", first["applied"], first["net_kb_per_action_consensus_node"])
	}
	expA := doc["exp_a_batch_control"].(map[string]any)
	pairsA := expA["pairs"].([]any)
	if len(pairsA) == 0 || pairsA[0].(map[string]any)["p95_ms"] == nil {
		t.Fatal("exp_a pairs[0].p95_ms missing")
	}
	if _, present := doc["pairs"]; present {
		t.Fatal("top-level flat pairs must be absent (schema delta: pairs live in exp sections)")
	}
}
