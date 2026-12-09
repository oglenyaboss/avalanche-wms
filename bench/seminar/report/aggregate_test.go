package report

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"bench/seminar/common"
)

func floatPtrAgg(v float64) *float64 { return &v }

func aggPlanFor(t *testing.T, preset, fabricInitial, fabricReason string, includeFabric bool) *RunPlan {
	t.Helper()
	return aggPlanForRepeats(t, preset, fabricInitial, fabricReason, includeFabric, 3)
}

func aggPlanForRepeats(t *testing.T, preset, fabricInitial, fabricReason string, includeFabric bool, repeats int) *RunPlan {
	t.Helper()
	plan := &RunPlan{
		SchemaVersion:        common.SchemaVersion,
		Preset:               preset,
		ExpectedRepeats:      repeats,
		ExpectedTimedActions: 720,
		FaultOffsetSec:       60,
		FaultDurationSec:     60,
		TraceSha256:          strings.Repeat("a", 64),
		WarmupSha256:         strings.Repeat("b", 64),
		FabricInitialStatus:  fabricInitial,
		FabricInitialReason:  fabricReason,
	}
	if preset == "smoke" {
		plan.ExpectedTimedActions = 80
		plan.FaultOffsetSec = 6
		plan.FaultDurationSec = 6
	}
	profiles := []string{"avalanche-snow32", "avalanche-snow43", "besu-qbft"}
	if includeFabric {
		profiles = append(profiles, "fabric-raft", "fabric-smartbft")
	}
	for _, profile := range profiles {
		for _, mode := range presetModes {
			for repeat := 1; repeat <= repeats; repeat++ {
				plan.Cells = append(plan.Cells, CellRef{Profile: profile, Mode: mode, Repeat: repeat})
			}
		}
	}
	if err := plan.Validate(); err != nil {
		t.Fatal(err)
	}
	return plan
}

func writePlanFile(t *testing.T, dir string, plan *RunPlan) string {
	t.Helper()
	data, err := json.Marshal(plan)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "run-plan.json")
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

type aggMutate func(m *common.RunManifest, s *common.RunSummary)

func writeAggCell(t *testing.T, runsDir string, plan *RunPlan, ref CellRef, mutate aggMutate) {
	t.Helper()
	dir := filepath.Join(runsDir, ref.Profile, ref.Mode, fmt.Sprintf("repeat-%d", ref.Repeat))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	traceStart := int64(1000000)
	manifest := common.RunManifest{
		SchemaVersion:        common.SchemaVersion,
		Profile:              ref.Profile,
		Mode:                 ref.Mode,
		Repeat:               ref.Repeat,
		Preset:               plan.Preset,
		TraceSha256:          plan.TraceSha256,
		WarmupSha256:         plan.WarmupSha256,
		ExpectedTimedActions: plan.ExpectedTimedActions,
		ActionsPerTx:         1,
		TraceStartTsMs:       int64ptr(traceStart),
		StageStatus:          common.StageOK,
	}
	if ref.Mode == "kill1" {
		stop := traceStart + int64(plan.FaultOffsetSec)*1000
		start := stop + int64(plan.FaultDurationSec)*1000
		faultType := "kill1-val4"
		targetNode := "val4"
		targetRole := "validator"
		if IsFabricProfile(ref.Profile) {
			faultType = "kill1-leader"
			targetNode = "orderer1"
			targetRole = "leader"
		}
		manifest.Fault = &common.FaultRecord{
			FaultType:        faultType,
			TargetNode:       targetNode,
			TargetRole:       targetRole,
			SignalTsMs:       stop,
			ActualStopTsMs:   int64ptr(stop),
			ObservedLossTsMs: int64ptr(stop + 500),
			ActualStartTsMs:  int64ptr(start),
			ResyncTsMs:       int64ptr(start + 1000),
		}
	}
	submitP50 := float64(100 + ref.Repeat*10)
	summary := common.RunSummary{
		SchemaVersion:   common.SchemaVersion,
		Profile:         ref.Profile,
		Mode:            ref.Mode,
		Repeat:          ref.Repeat,
		Valid:           true,
		InvalidReasons:  []string{},
		ExpectedActions: plan.ExpectedTimedActions,
		Applied:         plan.ExpectedTimedActions,
		LatencySubmitToObserveMs: &common.Percentiles{
			P50: floatPtrAgg(submitP50),
			P95: floatPtrAgg(submitP50 + 50),
			P99: floatPtrAgg(submitP50 + 60),
		},
		LatencyScheduleToObserveMs: &common.Percentiles{
			P50: floatPtrAgg(submitP50 + 5),
			P95: floatPtrAgg(submitP50 + 55),
			P99: floatPtrAgg(submitP50 + 65),
		},
		MaxBlockStallSec: floatPtrAgg(1.5),
		DrainSec:         floatPtrAgg(2.5),
		PollsPerBlock:    floatPtrAgg(12),
		WindowBreakdown:  map[string]common.WindowBreakdownEntry{},
	}
	if mutate != nil {
		mutate(&manifest, &summary)
	}
	manifestData, err := json.Marshal(manifest)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "manifest.json"), manifestData, 0o644); err != nil {
		t.Fatal(err)
	}
	summaryData, err := json.Marshal(summary)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "run-summary.json"), summaryData, 0o644); err != nil {
		t.Fatal(err)
	}
	writeMetrics(t, filepath.Join(dir, "node-metrics.csv"), growingMetrics(traceStart, 10, 1000))
	if err := os.WriteFile(filepath.Join(dir, "raw-events.jsonl"), []byte("{\"action_id\":\"x\"}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

func writeAggMatrix(t *testing.T, runsDir string, plan *RunPlan, skip func(CellRef) bool, mutate func(CellRef, *common.RunManifest, *common.RunSummary)) {
	t.Helper()
	for _, ref := range plan.Cells {
		if skip != nil && skip(ref) {
			continue
		}
		var m aggMutate
		if mutate != nil {
			r := ref
			m = func(manifest *common.RunManifest, summary *common.RunSummary) {
				mutate(r, manifest, summary)
			}
		}
		writeAggCell(t, runsDir, plan, ref, m)
	}
}

func findPair(t *testing.T, sum *AggregateSummary, profile, mode string) PairAggregate {
	t.Helper()
	for _, p := range sum.Pairs {
		if p.Profile == profile && p.Mode == mode {
			return p
		}
	}
	t.Fatalf("pair %s/%s not found", profile, mode)
	return PairAggregate{}
}

func findInvalid(sum *AggregateSummary, profile, mode string, repeat int) *InvalidCell {
	for i := range sum.InvalidCells {
		c := &sum.InvalidCells[i]
		if c.Profile == profile && c.Mode == mode && c.Repeat == repeat {
			return c
		}
	}
	return nil
}

func runAggregateFixture(t *testing.T, plan *RunPlan, runsDir string) (*AggregateSummary, string, error) {
	t.Helper()
	base := t.TempDir()
	planPath := writePlanFile(t, base, plan)
	outDir := filepath.Join(base, "out")
	sum, err := Aggregate(AggregateOptions{PlanPath: planPath, RunsDir: runsDir, OutDir: outDir, MaxTrackedKB: 450})
	return sum, outDir, err
}

func TestAggregateFullMatrixComplete(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	sum, outDir, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	if !sum.MatrixComplete {
		t.Fatalf("want matrix_complete, missing=%v invalid=%v fabric=%s", sum.MissingCells, sum.InvalidCells, sum.FabricStatus)
	}
	if sum.FabricStatus != "ready" {
		t.Fatalf("fabric_status=%s want ready", sum.FabricStatus)
	}
	if len(sum.Pairs) != 20 {
		t.Fatalf("pairs=%d want 20", len(sum.Pairs))
	}
	pair := findPair(t, sum, "avalanche-snow32", "baseline")
	if !pair.Complete || len(pair.ValidRepeats) != 3 {
		t.Fatalf("pair incomplete: %+v", pair)
	}
	med := pair.SubmitToObserveMs.P50.Median
	if med == nil || *med != 120 {
		t.Fatalf("p50 median=%v want 120", med)
	}
	if pair.SubmitToObserveMs.P50.Min == nil || *pair.SubmitToObserveMs.P50.Min != 110 || pair.SubmitToObserveMs.P50.Max == nil || *pair.SubmitToObserveMs.P50.Max != 130 {
		t.Fatalf("p50 min-max mismatch: %+v", pair.SubmitToObserveMs.P50)
	}
	if len(pair.SubmitToObserveMs.P50.Values) != 3 {
		t.Fatalf("raw values missing: %+v", pair.SubmitToObserveMs.P50.Values)
	}
	data, err := os.ReadFile(filepath.Join(outDir, "summary.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"matrix_complete": true`) {
		t.Fatalf("summary.json missing matrix_complete: %s", data)
	}
	md, err := os.ReadFile(filepath.Join(outDir, "summary.md"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(md), "доверительный интервал") || strings.Contains(strings.ToLower(string(md)), "confidence interval") {
		t.Fatalf("summary.md contains forbidden phrase")
	}
	for _, name := range []string{"snow-kill1-height.svg", "latency-by-mode.svg", "kill1-stall-drain.svg"} {
		info, err := os.Stat(filepath.Join(outDir, "charts", name))
		if err != nil {
			t.Fatal(err)
		}
		if info.Size() >= 450*1024 {
			t.Fatalf("%s too large: %d", name, info.Size())
		}
	}
	digestsData, err := os.ReadFile(filepath.Join(outDir, "raw-digests.json"))
	if err != nil {
		t.Fatal(err)
	}
	var digests RawDigests
	if err := json.Unmarshal(digestsData, &digests); err != nil {
		t.Fatal(err)
	}
	if len(digests.Cells) != 60 || digests.Cells[0].RawEventsSha256 == nil {
		t.Fatalf("raw-digests mismatch: %+v", digests)
	}
}

func TestAggregateSmokeCellsAgainstFullPlanRejected(t *testing.T) {
	fullPlan := aggPlanFor(t, "full", "ready", "", true)
	smokePlan := aggPlanFor(t, "smoke", "ready", "", true)
	// Digests differ between presets in this fixture to model a different trace.
	smokePlan.TraceSha256 = strings.Repeat("c", 64)
	smokePlan.WarmupSha256 = strings.Repeat("d", 64)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, smokePlan, nil, nil)
	sum, _, err := runAggregateFixture(t, fullPlan, runsDir)
	if err == nil {
		t.Fatal("want non-nil error: 36 smoke cells must not pass a full plan")
	}
	if sum == nil {
		t.Fatal("want summary written alongside error")
	}
	if sum.MatrixComplete {
		t.Fatal("smoke against full plan must not be matrix_complete")
	}
	if len(sum.InvalidCells) != 60 {
		t.Fatalf("invalid cells=%d want 60", len(sum.InvalidCells))
	}
}

func TestAggregateMissingOneEVMCell(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	missing := CellRef{Profile: "avalanche-snow32", Mode: "baseline", Repeat: 2}
	writeAggMatrix(t, runsDir, plan, func(ref CellRef) bool { return ref == missing }, nil)
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want non-nil error for missing cell")
	}
	if sum.MatrixComplete {
		t.Fatal("want matrix_complete=false")
	}
	found := false
	for _, c := range sum.MissingCells {
		if c == missing {
			found = true
		}
	}
	if !found {
		t.Fatalf("missing_cells=%v want %v", sum.MissingCells, missing)
	}
	pair := findPair(t, sum, "avalanche-snow32", "baseline")
	if pair.Complete {
		t.Fatal("pair must be incomplete")
	}
	if pair.SubmitToObserveMs.P50.Median != nil {
		t.Fatalf("pair median must be null, got %v", *pair.SubmitToObserveMs.P50.Median)
	}
	if len(pair.ValidRepeats) != 2 {
		t.Fatalf("valid_repeats=%v want 2 entries", pair.ValidRepeats)
	}
}

func TestAggregateTraceDigestTampered(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	target := CellRef{Profile: "besu-qbft", Mode: "rtt50", Repeat: 1}
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref == target {
			m.TraceSha256 = strings.Repeat("e", 64)
		}
	})
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want non-nil error for tampered trace_sha256")
	}
	invalid := findInvalid(sum, target.Profile, target.Mode, target.Repeat)
	if invalid == nil {
		t.Fatalf("tampered cell not in invalid_cells: %v", sum.InvalidCells)
	}
	has := false
	for _, r := range invalid.Reasons {
		if r == "trace_sha256_mismatch" {
			has = true
		}
	}
	if !has {
		t.Fatalf("reasons=%v want trace_sha256_mismatch", invalid.Reasons)
	}
}

func TestAggregateFabricUnavailable(t *testing.T) {
	plan := aggPlanFor(t, "full", "unavailable", "fabric arm64 image incompatible", false)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	sum, outDir, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	if !sum.MatrixComplete {
		t.Fatal("want matrix_complete with unavailable fabric")
	}
	if sum.FabricStatus != "unavailable" {
		t.Fatalf("fabric_status=%s", sum.FabricStatus)
	}
	if sum.FabricReason != "fabric arm64 image incompatible" {
		t.Fatalf("fabric_reason=%q", sum.FabricReason)
	}
	latency, err := os.ReadFile(filepath.Join(outDir, "charts", "latency-by-mode.svg"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(latency), "fabric-raft") || strings.Contains(string(latency), "fabric-smartbft") {
		t.Fatal("latency chart must not fabricate fabric series")
	}
	for _, name := range []string{"snow-kill1-height.svg", "latency-by-mode.svg", "kill1-stall-drain.svg"} {
		if _, err := os.Stat(filepath.Join(outDir, "charts", name)); err != nil {
			t.Fatal(err)
		}
	}
}

func TestAggregateFabricMeasurementFailedPriority(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	measured := CellRef{Profile: "fabric-raft", Mode: "baseline", Repeat: 1}
	infra := CellRef{Profile: "fabric-smartbft", Mode: "baseline", Repeat: 1}
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref == measured {
			m.StageStatus = common.StageFailedMeasurement
			m.StageReason = "invoke timeout"
			s.Valid = false
			s.InvalidReasons = []string{"stage_status_not_ok"}
		}
		if ref == infra {
			m.StageStatus = common.StageFailedPreflight
			m.StageReason = "chaincode deploy failed"
			s.Valid = false
			s.InvalidReasons = []string{"stage_status_not_ok"}
		}
	})
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	if sum.FabricStatus != "measurement_failed" {
		t.Fatalf("fabric_status=%s want measurement_failed, reason=%s", sum.FabricStatus, sum.FabricReason)
	}
	if findInvalid(sum, measured.Profile, measured.Mode, measured.Repeat) == nil {
		t.Fatal("measured cell must be in invalid_cells")
	}
	if findInvalid(sum, infra.Profile, infra.Mode, infra.Repeat) == nil {
		t.Fatal("infra cell must be in invalid_cells")
	}
	if !sum.MatrixComplete {
		t.Fatal("all cells accounted for and EVM valid: matrix_complete must be true with fabric measurement_failed")
	}
	pair := findPair(t, sum, "fabric-raft", "baseline")
	if pair.SubmitToObserveMs.P50.Median != nil {
		t.Fatal("fabric pair with failed repeat must have null median")
	}
}

func TestAggregateFabricPartialInfraFailed(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	target := CellRef{Profile: "fabric-raft", Mode: "kill1", Repeat: 2}
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref == target {
			m.StageStatus = common.StageFailedPreflight
			s.Valid = false
			s.InvalidReasons = []string{"stage_status_not_ok"}
		}
	})
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	if sum.FabricStatus != "partial_infra_failed" {
		t.Fatalf("fabric_status=%s want partial_infra_failed", sum.FabricStatus)
	}
}

func TestAggregateFabricSkippedByRequest(t *testing.T) {
	plan := aggPlanFor(t, "full", "skipped_by_request", "", false)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	if sum.FabricStatus != "skipped_by_request" {
		t.Fatalf("fabric_status=%s want skipped_by_request", sum.FabricStatus)
	}
	if !sum.MatrixComplete {
		t.Fatal("want matrix_complete with skipped fabric")
	}
}

func TestAggregateFaultDurationMismatchInvalid(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	target := CellRef{Profile: "avalanche-snow32", Mode: "kill1", Repeat: 1}
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref == target && m.Fault != nil && m.Fault.ActualStartTsMs != nil {
			*m.Fault.ActualStartTsMs = *m.Fault.ActualStopTsMs + 1000
		}
	})
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want error: fault duration mismatch is a plan mismatch")
	}
	invalid := findInvalid(sum, target.Profile, target.Mode, target.Repeat)
	if invalid == nil {
		t.Fatalf("cell not invalid: %v", sum.InvalidCells)
	}
	has := false
	for _, r := range invalid.Reasons {
		if r == "fault_duration_mismatch" {
			has = true
		}
	}
	if !has {
		t.Fatalf("reasons=%v want fault_duration_mismatch", invalid.Reasons)
	}
}

func TestAggregatePlanSubsetRejected(t *testing.T) {
	plan := aggPlanFor(t, "full", "unavailable", "no fabric", false)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	plan.Cells = []CellRef{
		{Profile: "avalanche-snow32", Mode: "baseline", Repeat: 1},
		{Profile: "avalanche-snow32", Mode: "baseline", Repeat: 2},
		{Profile: "avalanche-snow32", Mode: "baseline", Repeat: 3},
	}
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil || sum != nil {
		t.Fatalf("subset plan must be rejected at load: sum=%v err=%v", sum, err)
	}
}

func TestAggregateMislabeledFullPlanRejected(t *testing.T) {
	t.Run("80 actions labelled full", func(t *testing.T) {
		plan := aggPlanFor(t, "full", "unavailable", "no fabric", false)
		plan.ExpectedTimedActions = 80
		plan.FaultOffsetSec = 6
		plan.FaultDurationSec = 6
		runsDir := t.TempDir()
		writeAggMatrix(t, runsDir, plan, nil, nil)
		sum, _, err := runAggregateFixture(t, plan, runsDir)
		if err == nil || sum != nil {
			t.Fatalf("mislabeled full plan must be rejected: sum=%v err=%v", sum, err)
		}
	})
	t.Run("placeholder digests", func(t *testing.T) {
		plan := aggPlanFor(t, "full", "unavailable", "no fabric", false)
		plan.TraceSha256 = "unknown"
		plan.WarmupSha256 = "unknown"
		runsDir := t.TempDir()
		writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
			m.TraceSha256 = "unknown"
			m.WarmupSha256 = "unknown"
		})
		sum, _, err := runAggregateFixture(t, plan, runsDir)
		if err == nil || sum != nil {
			t.Fatalf("placeholder digests must be rejected: sum=%v err=%v", sum, err)
		}
	})
}

func TestAggregateFullRepeatsOneNotPublishableComplete(t *testing.T) {
	plan := aggPlanForRepeats(t, "full", "skipped_by_request", "", false, 1)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("full publication with repeats=1 must not exit 0")
	}
	if sum == nil || sum.MatrixComplete {
		t.Fatalf("full repeats=1 must not be matrix_complete: %+v", sum)
	}
	if sum.FabricStatus != "skipped_by_request" {
		t.Fatalf("fabric_status=%s", sum.FabricStatus)
	}
}

func TestAggregateFabricMissingCellNotComplete(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	missing := CellRef{Profile: "fabric-smartbft", Mode: "kill1", Repeat: 3}
	writeAggMatrix(t, runsDir, plan, func(ref CellRef) bool { return ref == missing }, nil)
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want error for missing fabric cell")
	}
	if sum.MatrixComplete {
		t.Fatal("missing fabric cell must block matrix_complete even with a terminal status")
	}
	if sum.FabricStatus != "incomplete" {
		t.Fatalf("fabric_status=%s want incomplete (no recorded failure)", sum.FabricStatus)
	}
	found := false
	for _, c := range sum.MissingCells {
		if c == missing {
			found = true
		}
	}
	if !found {
		t.Fatalf("missing_cells=%v want %v", sum.MissingCells, missing)
	}
}

func TestAggregateFabricPartialWithMissingCellNotComplete(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	missing := CellRef{Profile: "fabric-raft", Mode: "baseline", Repeat: 2}
	infra := CellRef{Profile: "fabric-smartbft", Mode: "baseline", Repeat: 1}
	writeAggMatrix(t, runsDir, plan, func(ref CellRef) bool { return ref == missing }, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref == infra {
			m.StageStatus = common.StageFailedPreflight
			s.Valid = false
			s.InvalidReasons = []string{"stage_status_not_ok"}
		}
	})
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want error")
	}
	if sum.FabricStatus != "partial_infra_failed" {
		t.Fatalf("fabric_status=%s want partial_infra_failed (recorded failure wins)", sum.FabricStatus)
	}
	if sum.MatrixComplete {
		t.Fatal("unfinished fabric matrix must not be matrix_complete")
	}
}

func TestAggregateFabricUnverifiedEvidenceNotFailure(t *testing.T) {
	t.Run("missing summary on ok fabric cell", func(t *testing.T) {
		plan := aggPlanFor(t, "full", "ready", "", true)
		runsDir := t.TempDir()
		writeAggMatrix(t, runsDir, plan, nil, nil)
		target := filepath.Join(runsDir, "fabric-raft", "baseline", "repeat-1", "run-summary.json")
		if err := os.Remove(target); err != nil {
			t.Fatal(err)
		}
		sum, _, err := runAggregateFixture(t, plan, runsDir)
		if err == nil {
			t.Fatal("want error")
		}
		if sum.FabricStatus != "incomplete" {
			t.Fatalf("fabric_status=%s want incomplete, not measurement_failed", sum.FabricStatus)
		}
		if sum.MatrixComplete {
			t.Fatal("want matrix_complete=false")
		}
	})
	t.Run("missing manifest with valid summary", func(t *testing.T) {
		plan := aggPlanFor(t, "full", "ready", "", true)
		runsDir := t.TempDir()
		writeAggMatrix(t, runsDir, plan, nil, nil)
		target := filepath.Join(runsDir, "fabric-raft", "baseline", "repeat-1", "manifest.json")
		if err := os.Remove(target); err != nil {
			t.Fatal(err)
		}
		sum, _, err := runAggregateFixture(t, plan, runsDir)
		if err == nil {
			t.Fatal("want error")
		}
		if sum.FabricStatus != "incomplete" {
			t.Fatalf("fabric_status=%s want incomplete, not partial_infra_failed", sum.FabricStatus)
		}
	})
}

func TestAggregateDuplicateCellInvalidatesPair(t *testing.T) {
	plan := aggPlanFor(t, "full", "unavailable", "no fabric", false)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	src := filepath.Join(runsDir, "besu-qbft", "baseline", "repeat-1")
	dst := filepath.Join(runsDir, "duplicate-copy")
	data, err := os.ReadFile(filepath.Join(src, "manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dst, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"manifest.json", "run-summary.json", "node-metrics.csv"} {
		content, err := os.ReadFile(filepath.Join(src, name))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dst, name), content, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	_ = data
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want error for duplicate evidence")
	}
	if sum.MatrixComplete {
		t.Fatal("duplicate must block matrix_complete")
	}
	pair := findPair(t, sum, "besu-qbft", "baseline")
	if pair.Complete || pair.SubmitToObserveMs.P50.Median != nil {
		t.Fatalf("duplicate must invalidate pair median: complete=%v median=%v", pair.Complete, pair.SubmitToObserveMs.P50.Median)
	}
	if findInvalid(sum, "besu-qbft", "baseline", 1) == nil {
		t.Fatal("duplicated cell must be in invalid_cells")
	}
}

func TestAggregateKill1MissingFaultInvalid(t *testing.T) {
	plan := aggPlanFor(t, "full", "unavailable", "no fabric", false)
	runsDir := t.TempDir()
	target := CellRef{Profile: "avalanche-snow32", Mode: "kill1", Repeat: 1}
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref == target {
			m.Fault = nil
		}
	})
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want error")
	}
	invalid := findInvalid(sum, target.Profile, target.Mode, target.Repeat)
	if invalid == nil {
		t.Fatalf("cell not invalid: %v", sum.InvalidCells)
	}
	has := false
	for _, r := range invalid.Reasons {
		if r == "fault_record_missing" {
			has = true
		}
	}
	if !has {
		t.Fatalf("reasons=%v want fault_record_missing", invalid.Reasons)
	}
}

func TestAggregateMissingNodeMetricsInvalid(t *testing.T) {
	plan := aggPlanFor(t, "full", "unavailable", "no fabric", false)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	if err := os.Remove(filepath.Join(runsDir, "besu-qbft", "baseline", "repeat-2", "node-metrics.csv")); err != nil {
		t.Fatal(err)
	}
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want error")
	}
	invalid := findInvalid(sum, "besu-qbft", "baseline", 2)
	if invalid == nil {
		t.Fatalf("cell without metrics must be invalid: %v", sum.InvalidCells)
	}
	has := false
	for _, r := range invalid.Reasons {
		if r == "missing_node_metrics" {
			has = true
		}
	}
	if !has {
		t.Fatalf("reasons=%v want missing_node_metrics", invalid.Reasons)
	}
}

func TestAggregateContradictorySummaryInvalid(t *testing.T) {
	plan := aggPlanFor(t, "full", "unavailable", "no fabric", false)
	runsDir := t.TempDir()
	target := CellRef{Profile: "avalanche-snow43", Mode: "rtt50", Repeat: 3}
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref == target {
			s.Applied = 0
			s.InvalidReasons = []string{"applied_count_mismatch"}
		}
	})
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want error")
	}
	invalid := findInvalid(sum, target.Profile, target.Mode, target.Repeat)
	if invalid == nil || invalid.Valid {
		t.Fatalf("contradictory summary must be invalid: %+v", invalid)
	}
}

func TestAggregateProfilesMapReferencesPairs(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	sum, outDir, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	if len(sum.Pairs) != 20 {
		t.Fatalf("pairs=%d want 20 (preserved for #125)", len(sum.Pairs))
	}
	for _, profile := range []string{"avalanche-snow32", "avalanche-snow43", "besu-qbft", "fabric-raft", "fabric-smartbft"} {
		pm, ok := sum.Profiles[profile]
		if !ok {
			t.Fatalf("profiles[%s] missing", profile)
		}
		if len(pm.Modes) != 4 {
			t.Fatalf("profiles[%s] modes=%d want 4", profile, len(pm.Modes))
		}
		for mode, ref := range pm.Modes {
			pair := sum.Pairs[ref.PairIndex]
			if pair.Profile != profile || pair.Mode != mode {
				t.Fatalf("profile ref mismatch: %s/%s -> pair %+v", profile, mode, pair)
			}
		}
	}
	data, err := os.ReadFile(filepath.Join(outDir, "summary.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"profiles"`) || !strings.Contains(string(data), `"pair_index"`) {
		t.Fatal("summary.json must contain compact profiles map")
	}
}
