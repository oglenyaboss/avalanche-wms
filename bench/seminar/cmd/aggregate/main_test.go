package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"bench/seminar/report"
)

func buildFixture(t *testing.T, drop string) (planPath, runsDir, outDir string) {
	t.Helper()
	base := t.TempDir()
	plan := &report.RunPlan{
		SchemaVersion:        "v1",
		Preset:               "smoke",
		ExpectedRepeats:      1,
		ExpectedTimedActions: 80,
		FaultOffsetSec:       6,
		FaultDurationSec:     6,
		TraceSha256:          strings.Repeat("a", 64),
		WarmupSha256:         strings.Repeat("b", 64),
		FabricInitialStatus:  "skipped_by_request",
	}
	profiles := []string{"avalanche-snow32", "avalanche-snow43", "besu-qbft"}
	for _, p := range profiles {
		for _, mode := range []string{"baseline", "rtt50", "slow200", "kill1"} {
			plan.Cells = append(plan.Cells, report.CellRef{Profile: p, Mode: mode, Repeat: 1})
		}
	}
	planData, err := json.Marshal(plan)
	if err != nil {
		t.Fatal(err)
	}
	planPath = filepath.Join(base, "run-plan.json")
	if err := os.WriteFile(planPath, planData, 0o644); err != nil {
		t.Fatal(err)
	}
	runsDir = filepath.Join(base, "runs")
	outDir = filepath.Join(base, "out")
	for _, ref := range plan.Cells {
		key := ref.Profile + "/" + ref.Mode
		if key == drop {
			continue
		}
		dir := filepath.Join(runsDir, ref.Profile, ref.Mode, "repeat-1")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		traceStart := int64(1000000)
		manifest := map[string]any{
			"schema_version":         "v1",
			"profile":                ref.Profile,
			"mode":                   ref.Mode,
			"repeat":                 1,
			"preset":                 "smoke",
			"trace_sha256":           plan.TraceSha256,
			"warmup_sha256":          plan.WarmupSha256,
			"expected_timed_actions": 80,
			"actions_per_tx":         1,
			"trace_start_ts_ms":      traceStart,
			"stage_status":           "ok",
			"stage_reason":           "",
			"platform_meta":          map[string]string{},
		}
		if ref.Mode == "kill1" {
			stop := traceStart + 6000
			start := stop + 6000
			manifest["fault"] = map[string]any{
				"fault_type": "kill1-val4", "target_node": "val4", "target_role": "validator",
				"signal_ts_ms": stop, "actual_stop_ts_ms": stop, "observed_loss_ts_ms": stop + 100,
				"actual_start_ts_ms": start, "resync_ts_ms": start + 100, "overlap_tx_count": 3,
			}
		}
		writeJSON(t, filepath.Join(dir, "manifest.json"), manifest)
		summary := map[string]any{
			"schema_version": "v1", "profile": ref.Profile, "mode": ref.Mode, "repeat": 1,
			"valid": true, "invalid_reasons": []string{}, "expected_actions": 80,
			"unique_submitted": 80, "applied": 80, "rejected": 0, "invalid_mvcc": 0,
			"timeouts": 0, "errors": 0,
			"latency_submit_to_observe_ms":   map[string]any{"p50": 10.0, "p95": 20.0, "p99": 30.0},
			"latency_schedule_to_observe_ms": map[string]any{"p50": 15.0, "p95": 25.0, "p99": 35.0},
			"max_block_stall_sec":            1.0, "drain_sec": 1.0, "drain_cutoff_sec": 30.0,
			"window_breakdown": map[string]any{}, "polls_per_block": 5.0,
		}
		writeJSON(t, filepath.Join(dir, "run-summary.json"), summary)
		metrics := "ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id\n"
		for i := 0; i < 5; i++ {
			metrics += "1000000,val1,validator," + itoa(i) + ",100,true,3," + itoa(i*10) + "," + itoa(i) + ",1,10,\n"
		}
		if err := os.WriteFile(filepath.Join(dir, "node-metrics.csv"), []byte(metrics), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return planPath, runsDir, outDir
}

func writeJSON(t *testing.T, path string, v any) {
	t.Helper()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
}

func itoa(v int) string {
	if v == 0 {
		return "0"
	}
	neg := v < 0
	if neg {
		v = -v
	}
	var b []byte
	for v > 0 {
		b = append([]byte{byte('0' + v%10)}, b...)
		v /= 10
	}
	if neg {
		b = append([]byte{'-'}, b...)
	}
	return string(b)
}

func TestRunFullMatrixExitZero(t *testing.T) {
	planPath, runsDir, outDir := buildFixture(t, "")
	code := run([]string{"--plan", planPath, "--runs-dir", runsDir, "--out-dir", outDir})
	if code != 0 {
		t.Fatalf("exit=%d want 0", code)
	}
	data, err := os.ReadFile(filepath.Join(outDir, "summary.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"matrix_complete": true`) {
		t.Fatalf("summary missing matrix_complete: %s", data)
	}
}

func TestRunMissingCellExitNonzero(t *testing.T) {
	planPath, runsDir, outDir := buildFixture(t, "besu-qbft/rtt50")
	code := run([]string{"--plan", planPath, "--runs-dir", runsDir, "--out-dir", outDir})
	if code == 0 {
		t.Fatal("want nonzero exit for missing cell")
	}
	data, err := os.ReadFile(filepath.Join(outDir, "summary.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"matrix_complete": false`) {
		t.Fatalf("summary must record matrix_complete=false: %s", data)
	}
	if !strings.Contains(string(data), `"besu-qbft"`) || !strings.Contains(string(data), `"rtt50"`) {
		t.Fatal("summary must list exact missing cell")
	}
}

func TestRunPlanRequired(t *testing.T) {
	if code := run([]string{"--runs-dir", t.TempDir()}); code != 2 {
		t.Fatalf("exit=%d want 2 without --plan", code)
	}
}
