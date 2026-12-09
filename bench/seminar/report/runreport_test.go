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

const testTraceStart int64 = 1000000

type fixture struct {
	dir      string
	trace    []common.TraceAction
	raw      []common.RawEvent
	manifest common.RunManifest
	metrics  []common.NodeMetricRow
	fault    *common.FaultRecord
}

func writeJSONL(t *testing.T, path string, items []any) {
	t.Helper()
	var b strings.Builder
	for _, item := range items {
		data, err := json.Marshal(item)
		if err != nil {
			t.Fatal(err)
		}
		b.Write(data)
		b.WriteByte('\n')
	}
	if err := os.WriteFile(path, []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
}

func writeMetrics(t *testing.T, path string, rows []common.NodeMetricRow) {
	t.Helper()
	var b strings.Builder
	b.WriteString(common.NodeMetricCSVHeader + "\n")
	for _, row := range rows {
		b.WriteString(row.CSVLine() + "\n")
	}
	if err := os.WriteFile(path, []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
}

func writeFixture(t *testing.T, fx fixture) Options {
	t.Helper()
	traceItems := make([]any, len(fx.trace))
	for i, a := range fx.trace {
		traceItems[i] = a
	}
	writeJSONL(t, filepath.Join(fx.dir, "trace.jsonl"), traceItems)
	rawItems := make([]any, len(fx.raw))
	for i, e := range fx.raw {
		rawItems[i] = e
	}
	writeJSONL(t, filepath.Join(fx.dir, "raw-events.jsonl"), rawItems)
	manifestData, err := json.Marshal(fx.manifest)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(fx.dir, "manifest.json"), manifestData, 0o644); err != nil {
		t.Fatal(err)
	}
	writeMetrics(t, filepath.Join(fx.dir, "node-metrics.csv"), fx.metrics)
	opts := Options{
		TracePath:    filepath.Join(fx.dir, "trace.jsonl"),
		RawPath:      filepath.Join(fx.dir, "raw-events.jsonl"),
		ManifestPath: filepath.Join(fx.dir, "manifest.json"),
		MetricsPath:  filepath.Join(fx.dir, "node-metrics.csv"),
	}
	if fx.fault != nil {
		faultData, err := json.Marshal(fx.fault)
		if err != nil {
			t.Fatal(err)
		}
		faultPath := filepath.Join(fx.dir, "fault.json")
		if err := os.WriteFile(faultPath, faultData, 0o644); err != nil {
			t.Fatal(err)
		}
		opts.FaultPath = faultPath
	}
	return opts
}

func int64ptr(v int64) *int64 { return &v }

func growingMetrics(startTs int64, rows int, stepMs int64) []common.NodeMetricRow {
	out := make([]common.NodeMetricRow, rows)
	for i := 0; i < rows; i++ {
		height := int64(i)
		polls := int64(i * 10)
		out[i] = common.NodeMetricRow{
			TsMs:       startTs + int64(i)*stepMs,
			NodeID:     "v1",
			Role:       "validator",
			Height:     &height,
			PollsTotal: &polls,
			HealthOK:   true,
		}
	}
	return out
}

func flatMetrics(startTs int64, rows int, stepMs int64) []common.NodeMetricRow {
	out := make([]common.NodeMetricRow, rows)
	for i := 0; i < rows; i++ {
		height := int64(7)
		polls := int64(i * 10)
		out[i] = common.NodeMetricRow{
			TsMs:       startTs + int64(i)*stepMs,
			NodeID:     "v1",
			Role:       "validator",
			Height:     &height,
			PollsTotal: &polls,
			HealthOK:   true,
		}
	}
	return out
}

func validFixture(t *testing.T) fixture {
	t.Helper()
	latencies := []int64{10, 20, 30, 40, 50}
	var trace []common.TraceAction
	var raw []common.RawEvent
	for i := 0; i < 5; i++ {
		id := fmt.Sprintf("00000000-0000-0000-0000-%012d", i+1)
		offset := int64(i * 1000)
		submit := testTraceStart + offset + 5
		observe := submit + latencies[i]
		trace = append(trace, common.TraceAction{
			SchemaVersion:     common.SchemaVersion,
			Phase:             common.PhaseTimed,
			Seq:               int64(i),
			ActionID:          id,
			ActionType:        common.ActionReceive,
			ScheduledOffsetMs: offset,
			OrgID:             "22222222-2222-2222-2222-222222222222",
		})
		raw = append(raw, common.RawEvent{
			SchemaVersion:     common.SchemaVersion,
			ActionID:          id,
			ActionType:        common.ActionReceive,
			Phase:             common.PhaseTimed,
			ScheduledOffsetMs: offset,
			SubmitTsMs:        submit,
			ObserveTsMs:       observe,
			ConfirmLatencyMs:  latencies[i],
			E2EFromScheduleMs: observe - (testTraceStart + offset),
			TxHash:            "0xabc",
			BlockNumber:       int64(i + 1),
			Status:            "applied",
			Window:            "timed",
		})
	}
	return fixture{
		dir:   t.TempDir(),
		trace: trace,
		raw:   raw,
		manifest: common.RunManifest{
			SchemaVersion:        common.SchemaVersion,
			Profile:              "test",
			Mode:                 "none",
			Repeat:               1,
			Preset:               "smoke",
			ExpectedTimedActions: 5,
			TraceStartTsMs:       int64ptr(testTraceStart),
			StageStatus:          common.StageOK,
		},
		metrics: growingMetrics(testTraceStart-1000, 10, 1000),
	}
}

func assertReason(t *testing.T, summary common.RunSummary, reason string) {
	t.Helper()
	for _, r := range summary.InvalidReasons {
		if r == reason {
			return
		}
	}
	t.Fatalf("expected invalid reason %q, got %v", reason, summary.InvalidReasons)
}

func TestValidRunExactPercentiles(t *testing.T) {
	fx := validFixture(t)
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if !summary.Valid {
		t.Fatalf("want valid, reasons=%v", summary.InvalidReasons)
	}
	if summary.Applied != 5 || summary.ExpectedActions != 5 || summary.UniqueSubmitted != 5 {
		t.Fatalf("unexpected counts %+v", summary)
	}
	if summary.LatencySubmitToObserveMs == nil || summary.LatencySubmitToObserveMs.P50 == nil || *summary.LatencySubmitToObserveMs.P50 != 30 {
		t.Fatalf("p50 mismatch %+v", summary.LatencySubmitToObserveMs)
	}
	if *summary.LatencySubmitToObserveMs.P95 != 50 || *summary.LatencySubmitToObserveMs.P99 != 50 {
		t.Fatalf("p95/p99 mismatch %+v", summary.LatencySubmitToObserveMs)
	}
	if summary.PollsPerBlock == nil || *summary.PollsPerBlock != 10 {
		t.Fatalf("polls_per_block=%v want 10", summary.PollsPerBlock)
	}
	if summary.MaxBlockStallSec == nil || *summary.MaxBlockStallSec >= 5 {
		t.Fatalf("stall=%v want <5", summary.MaxBlockStallSec)
	}
}

func TestMissingOneActionIDInvalid(t *testing.T) {
	fx := validFixture(t)
	fx.raw = fx.raw[:4]
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Valid {
		t.Fatalf("want invalid")
	}
	assertReason(t, summary, "missing_action_ids")
}

func TestEmptyRawEventsInvalid(t *testing.T) {
	fx := validFixture(t)
	fx.raw = nil
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Valid {
		t.Fatal("want invalid for empty raw-events")
	}
	assertReason(t, summary, "empty_raw_events")
}

func TestDuplicateActionIDInvalid(t *testing.T) {
	fx := validFixture(t)
	fx.raw = append(fx.raw, fx.raw[0])
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Valid {
		t.Fatal("want invalid for duplicate")
	}
	assertReason(t, summary, "duplicate_action_ids")
}

func TestMaxBlockStallFlatVsGrowing(t *testing.T) {
	fx := validFixture(t)
	fx.metrics = flatMetrics(testTraceStart, 46, 1000)
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.MaxBlockStallSec == nil || *summary.MaxBlockStallSec < 45 {
		t.Fatalf("flat stall=%v want >=45", summary.MaxBlockStallSec)
	}

	fx2 := validFixture(t)
	fx2.metrics = growingMetrics(testTraceStart, 46, 1000)
	opts2 := writeFixture(t, fx2)
	summary2, err := Compute(opts2)
	if err != nil {
		t.Fatal(err)
	}
	if summary2.MaxBlockStallSec == nil || *summary2.MaxBlockStallSec >= 5 {
		t.Fatalf("growing stall=%v want <5", summary2.MaxBlockStallSec)
	}
}

func TestZeroDeltaBlocksPollsPerBlockNull(t *testing.T) {
	fx := validFixture(t)
	fx.metrics = flatMetrics(testTraceStart, 3, 1000)
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.PollsPerBlock != nil {
		t.Fatalf("polls_per_block=%v want nil", *summary.PollsPerBlock)
	}
	data, err := json.Marshal(summary)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), "NaN") || strings.Contains(string(data), "Inf") {
		t.Fatalf("summary JSON must not contain NaN/Inf: %s", data)
	}
	if !strings.Contains(string(data), `"polls_per_block":null`) {
		t.Fatalf("want polls_per_block null in %s", data)
	}
}

func kill1Fixture(t *testing.T, fault common.FaultRecord, stageStatus string) fixture {
	t.Helper()
	fx := validFixture(t)
	fx.manifest.Mode = "kill1"
	fx.manifest.Preset = "full"
	fx.manifest.StageStatus = stageStatus
	stop := testTraceStart + 60000
	start := testTraceStart + 120000
	fault.ActualStopTsMs = int64ptr(stop)
	fault.ActualStartTsMs = int64ptr(start)
	fx.fault = &fault
	for i := range fx.trace {
		offset := int64(i*30000) + 1000
		if i == 2 {
			offset = 61000
		}
		if i == 4 {
			offset = 150000
		}
		fx.trace[i].ScheduledOffsetMs = offset
		submit := testTraceStart + offset + 5
		observe := submit + 10
		fx.raw[i].ScheduledOffsetMs = offset
		fx.raw[i].SubmitTsMs = submit
		fx.raw[i].ObserveTsMs = observe
		fx.raw[i].ConfirmLatencyMs = 10
		fx.raw[i].E2EFromScheduleMs = observe - (testTraceStart + offset)
	}
	fx.metrics = growingMetrics(testTraceStart, 20, 5000)
	return fx
}

func TestKill1InvalidCases(t *testing.T) {
	baseFault := func() common.FaultRecord {
		return common.FaultRecord{
			FaultType:        "kill1",
			TargetNode:       "val4",
			SignalTsMs:       testTraceStart + 60000,
			ObservedLossTsMs: int64ptr(testTraceStart + 60500),
			ResyncTsMs:       int64ptr(testTraceStart + 121000),
		}
	}

	t.Run("valid kill1", func(t *testing.T) {
		fx := kill1Fixture(t, baseFault(), common.StageOK)
		opts := writeFixture(t, fx)
		opts.ExpectedFaultOffsetSec = 60
		opts.ExpectedFaultDurationSec = 60
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if !summary.Valid {
			t.Fatalf("want valid kill1, reasons=%v", summary.InvalidReasons)
		}
	})

	t.Run("one second restart", func(t *testing.T) {
		fx := kill1Fixture(t, baseFault(), common.StageOK)
		*fx.fault.ActualStartTsMs = testTraceStart + 61000
		opts := writeFixture(t, fx)
		opts.ExpectedFaultOffsetSec = 60
		opts.ExpectedFaultDurationSec = 60
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for 1s restart")
		}
		assertReason(t, summary, "fault_duration_mismatch")
	})

	t.Run("missing resync", func(t *testing.T) {
		fault := baseFault()
		fault.ResyncTsMs = nil
		fx := kill1Fixture(t, fault, common.StageOK)
		opts := writeFixture(t, fx)
		opts.ExpectedFaultOffsetSec = 60
		opts.ExpectedFaultDurationSec = 60
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for missing resync")
		}
		assertReason(t, summary, "fault_resync_missing")
	})

	t.Run("zero overlap", func(t *testing.T) {
		fx := kill1Fixture(t, baseFault(), common.StageOK)
		for i := range fx.raw {
			fx.raw[i].SubmitTsMs = testTraceStart + 1000
		}
		opts := writeFixture(t, fx)
		opts.ExpectedFaultOffsetSec = 60
		opts.ExpectedFaultDurationSec = 60
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for zero overlap")
		}
		assertReason(t, summary, "fault_overlap_tx_count_zero")
	})

	t.Run("failed teardown stage", func(t *testing.T) {
		fx := kill1Fixture(t, baseFault(), common.StageFailedTeardown)
		opts := writeFixture(t, fx)
		opts.ExpectedFaultOffsetSec = 60
		opts.ExpectedFaultDurationSec = 60
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for failed_teardown")
		}
		assertReason(t, summary, "stage_status_not_ok")
	})
}
