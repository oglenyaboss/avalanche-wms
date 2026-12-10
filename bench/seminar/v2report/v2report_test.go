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

func writeJSON(t *testing.T, path string, v any) {
	t.Helper()
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, append(data, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
}

func f64p(v float64) *float64 { return &v }
func i64p(v int64) *int64     { return &v }
func u64p(v uint64) *uint64   { return &v }

const metricsHeader14 = "ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes"

func writeValidCell(t *testing.T, v2Dir, relDir, rawProfile, mode string, rep int, traceStart int64, applied int, p95 float64, stage string, valid bool, nodes []string) {
	t.Helper()
	dir := filepath.Join(v2Dir, "runs", filepath.FromSlash(relDir))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	man := common.RunManifest{
		SchemaVersion:        "v1",
		Profile:              rawProfile,
		Mode:                 mode,
		Repeat:               rep,
		Preset:               "mech90",
		ExpectedTimedActions: applied,
		TraceStartTsMs:       &traceStart,
		StageStatus:          stage,
		PlatformMeta:         map[string]string{},
	}
	writeJSON(t, filepath.Join(dir, "manifest.json"), man)
	perc := func(v float64) *float64 { return &v }
	sum := common.RunSummary{
		SchemaVersion:   "v1",
		Profile:         rawProfile,
		Mode:            mode,
		Repeat:          rep,
		Valid:           valid,
		InvalidReasons:  []string{},
		ExpectedActions: applied,
		Applied:         applied,
		WindowBreakdown: map[string]common.WindowBreakdownEntry{},
	}
	if !valid {
		sum.InvalidReasons = []string{"stage_status_not_ok"}
	}
	sum.LatencySubmitToObserveMs = &common.Percentiles{P50: perc(p95 / 2), P95: perc(p95), P99: perc(p95 * 1.5)}
	sum.LatencyScheduleToObserveMs = &common.Percentiles{P50: perc(p95 / 2), P95: perc(p95), P99: perc(p95 * 1.5)}
	writeJSON(t, filepath.Join(dir, "run-summary.json"), sum)
	var b strings.Builder
	b.WriteString(metricsHeader14 + "\n")
	for _, n := range nodes {
		role := "validator"
		if strings.HasPrefix(n, "orderer") {
			role = "orderer"
		}
		if strings.HasPrefix(n, "obs") {
			role = "observer"
		}
		if strings.HasPrefix(n, "peer") {
			role = "peer"
		}
		fmt.Fprintf(&b, "%d,%s,%s,1,,true,,,1,10,20,,1000,1000\n", traceStart, n, role)
		fmt.Fprintf(&b, "%d,%s,%s,2,,true,,,2,12,22,,3000,3000\n", traceStart+1000, n, role)
	}
	if err := os.WriteFile(filepath.Join(dir, "node-metrics.csv"), []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
}

// canonical #142 fixture: short profile names, 1 failed_measurement,
// 1 skipped_guard, 1 skipped_cutoff (no manifest/summary), only_exp A.

// resignPlan recomputes the #142 digest for a fixture plan exactly as
// the producer does (full body, sorted keys, compact, no plan_sha256).
func resignPlan(t *testing.T, plan *PlanV2) string {
	t.Helper()
	plan.PlanSHA256 = strings.Repeat("0", 64)
	raw, err := json.Marshal(plan)
	if err != nil {
		t.Fatal(err)
	}
	sha, err := computePlanSHA256(raw)
	if err != nil {
		t.Fatal(err)
	}
	plan.PlanSHA256 = sha
	return sha
}

func buildV2Fixture(t *testing.T) (v2Dir, v1Dir string) {
	t.Helper()
	root := t.TempDir()
	v2Dir = filepath.Join(root, "v2")
	v1Dir = filepath.Join(root, "v1")
	if err := os.MkdirAll(v2Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(v1Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeJSON(t, filepath.Join(v1Dir, "raw-digests.json"), map[string]any{
		"schema_version": "v1", "cells": []any{},
	})
	plan := PlanV2{
		SchemaVersion: 2, PlanSHA256: strings.Repeat("a", 64), RunID: "fixture", Preset: "mech90",
		Repeats: 1, OnlyExp: "A",
		Cells: []PlanCell{
			{CellID: "a-raft-1", Exp: "exp_a", Profile: "raft", Nodes: 4, BatchTimeout: "200ms", Mode: "baseline", Repeat: 1, RelDir: "exp_a/fabric-raft/baseline/rep-1"},
			{CellID: "a-raft-2", Exp: "exp_a", Profile: "fabric-raft", Nodes: 4, BatchTimeout: "200ms", Mode: "baseline", Repeat: 2, RelDir: "exp_a/fabric-raft/baseline/rep-2"},
			{CellID: "a-besu-1", Exp: "exp_a", Profile: "besu", Nodes: 4, BatchTimeout: "na", Mode: "baseline", Repeat: 1, RelDir: "exp_a/besu-qbft/baseline/rep-1"},
			{CellID: "a-snow43-1", Exp: "exp_a", Profile: "snow43", Nodes: 4, BatchTimeout: "na", Mode: "baseline", Repeat: 1, RelDir: "exp_a/avalanche-snow43/baseline/rep-1"},
			{CellID: "a-smartbft-1", Exp: "exp_a", Profile: "smartbft", Nodes: 4, BatchTimeout: "200ms", Mode: "baseline", Repeat: 1, RelDir: "exp_a/fabric-smartbft/baseline/rep-1"},
			{CellID: "a-besu-2", Exp: "exp_a", Profile: "besu-qbft", Nodes: 4, BatchTimeout: "na", Mode: "baseline", Repeat: 2, RelDir: "exp_a/besu-qbft/baseline/rep-2"},
		},
	}
	resignPlan(t, &plan)
	writeJSON(t, filepath.Join(v2Dir, "run-plan.json"), plan)
	writeJSON(t, filepath.Join(v2Dir, "host-info.json"), map[string]any{"hostname": "fixture"})
	writeJSON(t, filepath.Join(v2Dir, "n10-guard.json"), map[string]any{
		"schema_version": 2, "plan_sha256": plan.PlanSHA256, "decision": "not_applicable",
		"n7_expected_cells": 0, "n7_cells_with_samples": 0, "n7_preflight_failures": 0,
		"peak_host_cpu_pct": nil, "swap_baseline_kb": nil, "swap_peak_kb": nil, "swap_delta_mib": nil,
		"cpu_threshold_pct": 85.0, "swap_threshold_mib": 512.0,
	})
	writeJSON(t, filepath.Join(v2Dir, "cutoff-state.json"), map[string]any{
		"schema_version": 2, "plan_sha256": plan.PlanSHA256, "cutoff_reached": false,
		"deadline_local_rfc3339": "2030-01-01T00:00:00Z", "deadline_unix": 1893456000,
		"triggered_at_unix": nil, "interrupted_cell_id": nil, "skipped_cell_ids": []string{"a-besu-2"},
	})
	ts := int64(1000000)
	writeValidCell(t, v2Dir, "exp_a/fabric-raft/baseline/rep-1", "raft", "baseline", 1, ts, 10, 200, "ok", true, []string{"orderer1", "orderer2", "orderer3", "orderer4"})
	writeValidCell(t, v2Dir, "exp_a/fabric-raft/baseline/rep-2", "fabric-raft", "baseline", 2, ts, 10, 99999, "failed_measurement", false, []string{"orderer1", "orderer2", "orderer3", "orderer4"})
	writeValidCell(t, v2Dir, "exp_a/besu-qbft/baseline/rep-1", "besu", "baseline", 1, ts, 0, 123, "failed_measurement", false, []string{"val1", "val2", "val3", "val4"})
	writeValidCell(t, v2Dir, "exp_a/avalanche-snow43/baseline/rep-1", "snow43", "baseline", 1, ts, 10, 300, "ok", true, []string{"val1", "val2", "val3", "val4", "obs1"})
	// skipped_guard: cell-state only, reason = guard decision tag.
	writeJSON(t, filepath.Join(v2Dir, "runs/exp_a/fabric-smartbft/baseline/rep-1/cell-state.json"), CellState{
		CellID: "a-smartbft-1", Status: "skipped_guard", Reason: "skipped_host_cpu_bound", InterruptedInFlight: false, UpdatedAtUnix: 1700000000,
	})
	// skipped_cutoff: cell-state only, no manifest/summary/fault.
	writeJSON(t, filepath.Join(v2Dir, "runs/exp_a/besu-qbft/baseline/rep-2/cell-state.json"), CellState{
		CellID: "a-besu-2", Status: "skipped_cutoff", Reason: "cutoff", InterruptedInFlight: true, UpdatedAtUnix: 1700000001,
	})
	return v2Dir, v1Dir
}

func TestR1SetEqualityShortProfilesAndSkippedCells(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	out := filepath.Join(t.TempDir(), "out")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out}); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(out, "summary-v2.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), "NaN") || strings.Contains(string(data), "Inf") {
		t.Fatalf("summary contains NaN/Inf: %s", data)
	}
	var sum SummaryV2
	if err := json.Unmarshal(data, &sum); err != nil {
		t.Fatal(err)
	}
	if !sum.PlanCompleteness.SetEqual {
		t.Fatalf("set_equal=false completeness=%+v", sum.PlanCompleteness)
	}
	if sum.N10Status != "not_applicable" {
		t.Fatalf("n10_status=%q want not_applicable (only_exp A)", sum.N10Status)
	}
	if sum.PlanCompleteness.SkippedGuard != 1 || sum.PlanCompleteness.SkippedCutoff != 1 || sum.PlanCompleteness.FailedMeasurement != 2 {
		t.Fatalf("counts=%+v", sum.PlanCompleteness)
	}
	// Canonical profiles present; short names normalized.
	allPairs := append(append(append([]PairResult(nil), sum.ExpA.Pairs...), sum.ExpB.Pairs...), sum.ExpC.Pairs...)
	found := map[string]bool{}
	for _, p := range allPairs {
		found[p.Profile] = true
	}
	for _, want := range []string{"besu-qbft", "avalanche-snow43", "fabric-raft", "fabric-smartbft"} {
		if !found[want] {
			t.Fatalf("canonical profile %s missing in pairs %v", want, found)
		}
	}
	// Raft pair: invalid rep2 (p95=99999) must not enter median of valid.
	for _, p := range allPairs {
		if p.Profile == "fabric-raft" && p.Mode == "baseline" {
			if p.P95Ms == nil || *p.P95Ms != 200 {
				t.Fatalf("raft p95 median=%v want 200 (invalid rep excluded)", p.P95Ms)
			}
			if p.Coverage != "partial" || len(p.ValidRepeats) != 1 || p.TotalRepeats != 2 {
				t.Fatalf("raft pair coverage=%s valid=%v total=%d", p.Coverage, p.ValidRepeats, p.TotalRepeats)
			}
		}
		if p.Profile == "besu-qbft" {
			if p.P95Ms != nil {
				t.Fatalf("besu pair has no valid repeats, median must be null, got %v", *p.P95Ms)
			}
			if p.Coverage != "failed" {
				t.Fatalf("besu coverage=%q want failed", p.Coverage)
			}
		}
	}
	// besu rep1 applied=0 -> zero_applied_actions, null per-action.
	for _, c := range sum.Cells {
		if c.CellID == "a-besu-1" {
			if c.NetIOStatus != "zero_applied_actions" || c.NetKbPerActionConsensusNode != nil {
				t.Fatalf("besu rep1 net status=%q perAction=%v", c.NetIOStatus, c.NetKbPerActionConsensusNode)
			}
		}
		if c.CellID == "a-smartbft-1" && c.Status != "skipped_guard" {
			t.Fatalf("smartbft status=%q", c.Status)
		}
		if c.CellID == "a-besu-2" && c.Status != "skipped_cutoff" {
			t.Fatalf("besu rep2 status=%q", c.Status)
		}
	}
}

func TestR1OutDirByteIdenticalAndVerifyReproducible(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	out1 := filepath.Join(t.TempDir(), "out1")
	out2 := filepath.Join(t.TempDir(), "out2")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out1}); err != nil {
		t.Fatal(err)
	}
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out2}); err != nil {
		t.Fatal(err)
	}
	for _, rel := range []string{"summary-v2.json", "summary-v2.md", "v1-mechanisms.json", "charts/kill1-mechanisms-timeline.svg", "charts/batch-control-raft-smartbft.svg", "charts/kill2-quorum-recovery.svg", "charts/scale-n4-n7-n10.svg"} {
		a, err := os.ReadFile(filepath.Join(out1, rel))
		if err != nil {
			t.Fatal(err)
		}
		b, err := os.ReadFile(filepath.Join(out2, rel))
		if err != nil {
			t.Fatal(err)
		}
		if string(a) != string(b) {
			t.Fatalf("%s differs between runs", rel)
		}
	}
	// Publish into v2Dir, verify clean, mutate 1 byte, verify must fail
	// and must not overwrite the mutated published file.
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir}); err != nil {
		t.Fatal(err)
	}
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, VerifyReproducible: true}); err != nil {
		t.Fatalf("verify clean: %v", err)
	}
	pub := filepath.Join(v2Dir, "summary-v2.json")
	data, err := os.ReadFile(pub)
	if err != nil {
		t.Fatal(err)
	}
	mutated := append([]byte(nil), data...)
	mutated[10] ^= 0x01
	if err := os.WriteFile(pub, mutated, 0o644); err != nil {
		t.Fatal(err)
	}
	err = Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, VerifyReproducible: true})
	if err == nil {
		t.Fatal("verify after 1-byte mutation must fail")
	}
	after, _ := os.ReadFile(pub)
	if string(after) != string(mutated) {
		t.Fatal("verify-reproducible overwrote the published file")
	}
}

func TestR1OutDirInsideV1RejectedWithoutWrites(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	// Direct and subdirectory.
	for _, out := range []string{v1Dir, filepath.Join(v1Dir, "sub-out")} {
		err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out})
		if err == nil {
			t.Fatalf("out=%s inside v1 must be rejected", out)
		}
		if _, serr := os.Stat(filepath.Join(v1Dir, "sub-out")); serr == nil {
			t.Fatal("files/dirs were written into v1 tree")
		}
		if _, serr := os.Stat(filepath.Join(v1Dir, "summary-v2.json")); serr == nil {
			t.Fatal("summary written into v1 tree")
		}
	}
	// Via symlink.
	linkRoot := t.TempDir()
	link := filepath.Join(linkRoot, "link-to-v1")
	if err := os.Symlink(v1Dir, link); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: filepath.Join(link, "sub-out")})
	if err == nil {
		t.Fatal("symlinked out-dir into v1 must be rejected")
	}
	if _, serr := os.Stat(filepath.Join(v1Dir, "sub-out")); serr == nil {
		t.Fatal("symlink out wrote into v1 tree")
	}
}

func TestNetIOIncarnationAndRoles(t *testing.T) {
	traceStart := int64(1000)
	windowEnd := int64(5000)
	// val4 restarted at 2500 (project name -> logical val4). Its first
	// sample after restart (3000) has curr > prev. A nil sample at 2500
	// must be skipped. val1 is a survivor: no restart reset at 2500.
	restarted := RestartedFromFault(&common.FaultRecord{
		FaultType:       "kill1",
		TargetNode:      "avalanche-snow43-kill1-rep1-val4",
		ActualStartTsMs: i64p(2500),
	})
	if len(restarted) != 1 {
		t.Fatalf("restarted=%v", restarted)
	}
	if _, ok := restarted["val4"]; !ok {
		t.Fatalf("logical val4 not matched: %v", restarted)
	}
	mk := func(ts int64, node, role string, rx, tx *uint64) common.NodeMetricRow {
		return common.NodeMetricRow{TsMs: ts, NodeID: node, Role: role, NetRxBytes: rx, NetTxBytes: tx}
	}
	rows := []common.NodeMetricRow{
		mk(1000, "val1", "validator", u64p(1000), u64p(1000)),
		mk(2000, "val1", "validator", u64p(3000), u64p(3000)),
		mk(3000, "val1", "validator", u64p(6000), u64p(6000)),
		mk(1000, "val4", "validator", u64p(1000), u64p(2000)),
		mk(2000, "val4", "validator", u64p(2000), u64p(3000)),
		mk(2500, "val4", "validator", nil, nil),
		mk(3000, "val4", "validator", u64p(2500), u64p(4500)),
		mk(4000, "val4", "validator", u64p(3500), u64p(5500)),
		// Auxiliary observer with large jumps: must not enter consensus totals.
		mk(1000, "obs1", "observer", u64p(999999), u64p(999999)),
		mk(3000, "obs1", "observer", u64p(1099999), u64p(1099999)),
	}
	net := ComputeNetIO(rows, traceStart, windowEnd, restarted)
	// val1: rx 5000, tx 5000. val4: rx 1000 + 2500(restart curr) + 1000 = 4500;
	// tx 1000 + 4500 + 1000 = 6500... wait tx pre-restart delta 1000, restart curr 4500, then 1000 => 6500.
	if net.RxBytesTotal != 9500 {
		t.Fatalf("rx consensus=%d want 9500", net.RxBytesTotal)
	}
	if net.TxBytesTotal != 11500 {
		t.Fatalf("tx consensus=%d want 11500", net.TxBytesTotal)
	}
	if net.ConsensusNodeCount != 2 || net.AuxiliaryNodeCount != 1 {
		t.Fatalf("nodes consensus=%d aux=%d", net.ConsensusNodeCount, net.AuxiliaryNodeCount)
	}
	if net.RxBytesTotalAuxiliary != 100000 {
		t.Fatalf("aux rx=%d want 100000 (separate)", net.RxBytesTotalAuxiliary)
	}
	status, perAction, perSec := NetIOStatusAndRates(net, 10, 4.0)
	if status != "ok" || perAction == nil || *perAction != 1.05 {
		// (9500+11500)/1000=21 KB /2 nodes /10 actions = 1.05
		t.Fatalf("status=%q perAction=%v want 1.05", status, perAction)
	}
	if perSec == nil || *perSec != 2.625 {
		t.Fatalf("perSec=%v want 2.625", perSec)
	}
	// curr < prev reset for a survivor (no fault record) also splits.
	rows2 := []common.NodeMetricRow{
		mk(1000, "val1", "validator", u64p(5000), u64p(5000)),
		mk(2000, "val1", "validator", u64p(100), u64p(100)),
		mk(3000, "val1", "validator", u64p(200), u64p(300)),
	}
	net2 := ComputeNetIO(rows2, traceStart, windowEnd, map[string]int64{})
	if net2.RxBytesTotal != 200 || net2.TxBytesTotal != 300 {
		t.Fatalf("reset deltas rx=%d tx=%d want 200/300", net2.RxBytesTotal, net2.TxBytesTotal)
	}
}

func TestNetIOZeroAppliedAndMissing(t *testing.T) {
	mk := func(ts int64, rx, tx *uint64) common.NodeMetricRow {
		return common.NodeMetricRow{TsMs: ts, NodeID: "val1", Role: "validator", NetRxBytes: rx, NetTxBytes: tx}
	}
	rows := []common.NodeMetricRow{
		mk(1000, u64p(1000), u64p(1000)),
		mk(2000, u64p(3000), u64p(3000)),
	}
	net := ComputeNetIO(rows, 1000, 5000, nil)
	status, perAction, perSec := NetIOStatusAndRates(net, 0, 4.0)
	if status != "zero_applied_actions" || perAction != nil || perSec != nil {
		t.Fatalf("zero applied: status=%q perAction=%v perSec=%v", status, perAction, perSec)
	}
	if net.RxBytesTotal != 2000 {
		t.Fatalf("raw totals must be preserved, rx=%d", net.RxBytesTotal)
	}
	// Missing NetIO (all nil), applied > 0.
	rowsNil := []common.NodeMetricRow{
		mk(1000, nil, nil),
		mk(2000, nil, nil),
	}
	netNil := ComputeNetIO(rowsNil, 1000, 5000, nil)
	status, perAction, _ = NetIOStatusAndRates(netNil, 10, 4.0)
	if status != "missing_net_io" || perAction != nil {
		t.Fatalf("missing: status=%q perAction=%v", status, perAction)
	}
	// JSON must marshal without NaN/Inf in both cases.
	type probe struct {
		V *float64 `json:"v"`
		S string   `json:"s"`
	}
	for _, p := range []probe{{perAction, status}} {
		data, err := json.Marshal(p)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(data), "NaN") {
			t.Fatal("NaN in JSON")
		}
	}
}
