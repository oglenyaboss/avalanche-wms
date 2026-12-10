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
		accepted := int64(i)
		out[i] = common.NodeMetricRow{
			TsMs:                startTs + int64(i)*stepMs,
			NodeID:              "v1",
			Role:                "validator",
			Height:              &height,
			PollsTotal:          &polls,
			AcceptedBlocksTotal: &accepted,
			HealthOK:            true,
		}
	}
	return out
}

func flatMetrics(startTs int64, rows int, stepMs int64) []common.NodeMetricRow {
	out := make([]common.NodeMetricRow, rows)
	for i := 0; i < rows; i++ {
		height := int64(7)
		polls := int64(i * 10)
		accepted := int64(7)
		out[i] = common.NodeMetricRow{
			TsMs:                startTs + int64(i)*stepMs,
			NodeID:              "v1",
			Role:                "validator",
			Height:              &height,
			PollsTotal:          &polls,
			AcceptedBlocksTotal: &accepted,
			HealthOK:            true,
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
	flatRows := flatMetrics(testTraceStart, 46, 1000)
	if whole := MaxBlockStallSec(flatRows); whole == nil || *whole < 45 {
		t.Fatalf("whole-series flat stall=%v want >=45", whole)
	}
	fx := validFixture(t)
	fx.metrics = flatRows
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.MaxBlockStallSec == nil || *summary.MaxBlockStallSec != 20.0 {
		t.Fatalf("windowed flat stall=%v want 20 (45s series clipped to smoke 20s window)", summary.MaxBlockStallSec)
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

func TestPreviousRunRawEventsRejected(t *testing.T) {
	fx := validFixture(t)
	for i := range fx.raw {
		fx.raw[i].SubmitTsMs -= 2000000
		fx.raw[i].ObserveTsMs -= 2000000
	}
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Valid {
		t.Fatal("want invalid for previous-run raw events")
	}
	assertReason(t, summary, "invalid_event_timeline")
	if summary.Applied != 0 {
		t.Fatalf("applied=%d want 0 (unvalidated rows must not count)", summary.Applied)
	}
}

func TestWarmupPhaseRawEventsRejected(t *testing.T) {
	fx := validFixture(t)
	for i := range fx.raw {
		fx.raw[i].Phase = common.PhaseWarmup
	}
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Valid {
		t.Fatal("want invalid for warmup-phase raw events")
	}
	assertReason(t, summary, "non_timed_raw_events")
	if summary.Applied != 0 || summary.UniqueSubmitted != 0 {
		t.Fatalf("applied=%d submitted=%d want 0/0", summary.Applied, summary.UniqueSubmitted)
	}
}

func TestMissingRawFileMaterializesSummary(t *testing.T) {
	fx := validFixture(t)
	fx.manifest.StageStatus = common.StageFailedPreflight
	opts := writeFixture(t, fx)
	opts.RawPath = filepath.Join(fx.dir, "absent-raw.jsonl")
	outPath := filepath.Join(fx.dir, "run-summary.json")
	summary, err := Write(opts, outPath)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Valid {
		t.Fatal("want invalid summary for missing raw evidence")
	}
	assertReason(t, summary, "stage_status_not_ok")
	assertReason(t, summary, "missing_raw_events")
	if _, err := os.Stat(outPath); err != nil {
		t.Fatalf("summary file must be written: %v", err)
	}
}

func TestKillValidatorNotStall(t *testing.T) {
	fx := validFixture(t)
	var rows []common.NodeMetricRow
	for i := 0; i < 70; i++ {
		for _, node := range []string{"v1", "v2", "v3"} {
			height := int64(i)
			polls := int64(i * 10)
			accepted := int64(i)
			rows = append(rows, common.NodeMetricRow{
				TsMs:                testTraceStart + int64(i)*1000,
				NodeID:              node,
				Role:                "validator",
				Height:              &height,
				PollsTotal:          &polls,
				AcceptedBlocksTotal: &accepted,
				HealthOK:            true,
			})
		}
		if i < 5 {
			height := int64(i)
			polls := int64(i * 10)
			accepted := int64(i)
			rows = append(rows, common.NodeMetricRow{
				TsMs:                testTraceStart + int64(i)*1000,
				NodeID:              "v4",
				Role:                "validator",
				Height:              &height,
				PollsTotal:          &polls,
				AcceptedBlocksTotal: &accepted,
				HealthOK:            true,
			})
		}
	}
	fx.metrics = rows
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.MaxBlockStallSec == nil || *summary.MaxBlockStallSec >= 5 {
		t.Fatalf("stall=%v want <5 with peers advancing", summary.MaxBlockStallSec)
	}
}

func TestPollsPerBlockIgnoresObserver(t *testing.T) {
	fx := validFixture(t)
	for i := 0; i < 5; i++ {
		height := int64(1000 + i)
		polls := int64(100000 + i*1000)
		accepted := int64(5000 + i)
		fx.metrics = append(fx.metrics, common.NodeMetricRow{
			TsMs:                testTraceStart + int64(i)*1000,
			NodeID:              "obs1",
			Role:                "observer",
			Height:              &height,
			PollsTotal:          &polls,
			AcceptedBlocksTotal: &accepted,
			HealthOK:            true,
		})
	}
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.PollsPerBlock == nil || *summary.PollsPerBlock != 10 {
		t.Fatalf("polls_per_block=%v want 10 from validator only", summary.PollsPerBlock)
	}
}

func TestPollsPerBlockDeterministicTie(t *testing.T) {
	makeSeries := func(nodeID, role string, samples int, pollsDelta, acceptedDelta int64) []common.NodeMetricRow {
		rows := make([]common.NodeMetricRow, samples)
		for i := 0; i < samples; i++ {
			step := int64(i)
			steps := int64(samples - 1)
			polls := 1000 + pollsDelta*step/steps
			accepted := 100 + acceptedDelta*step/steps
			height := accepted
			rows[i] = common.NodeMetricRow{
				TsMs:                testTraceStart + step*1000,
				NodeID:              nodeID,
				Role:                role,
				Height:              &height,
				PollsTotal:          &polls,
				AcceptedBlocksTotal: &accepted,
				HealthOK:            true,
			}
		}
		return rows
	}
	interleave := func(a, b []common.NodeMetricRow) []common.NodeMetricRow {
		rows := make([]common.NodeMetricRow, 0, len(a)+len(b))
		for i := 0; i < len(a) || i < len(b); i++ {
			if i < len(a) {
				rows = append(rows, a[i])
			}
			if i < len(b) {
				rows = append(rows, b[i])
			}
		}
		return rows
	}
	reversed := func(rows []common.NodeMetricRow) []common.NodeMetricRow {
		out := make([]common.NodeMetricRow, len(rows))
		for i, row := range rows {
			out[len(rows)-1-i] = row
		}
		return out
	}

	t.Run("tie on count and accepted delta picks lowest node key", func(t *testing.T) {
		val1 := makeSeries("val1", "validator", 4, 90, 9)
		val2 := makeSeries("val2", "validator", 4, 180, 9)
		for i := 0; i < 200; i++ {
			var rows []common.NodeMetricRow
			switch i % 4 {
			case 0:
				rows = append(append([]common.NodeMetricRow{}, val1...), val2...)
			case 1:
				rows = append(append([]common.NodeMetricRow{}, val2...), val1...)
			case 2:
				rows = interleave(val1, val2)
			case 3:
				rows = interleave(reversed(val2), reversed(val1))
			}
			got := pollsPerBlock(rows, testTraceStart, testTraceStart+3000)
			if got == nil || *got != 10 {
				t.Fatalf("iteration %d: pollsPerBlock=%v want 10", i, got)
			}
		}
	})

	t.Run("sample count priority overrides lower node key", func(t *testing.T) {
		val1 := makeSeries("val1", "validator", 3, 180, 18)
		val2 := makeSeries("val2", "validator", 4, 180, 9)
		for i := 0; i < 100; i++ {
			var rows []common.NodeMetricRow
			if i%2 == 0 {
				rows = append(append([]common.NodeMetricRow{}, val1...), val2...)
			} else {
				rows = interleave(val2, val1)
			}
			got := pollsPerBlock(rows, testTraceStart, testTraceStart+3000)
			if got == nil || *got != 20 {
				t.Fatalf("iteration %d: pollsPerBlock=%v want 20", i, got)
			}
		}
	})

	t.Run("accepted delta priority overrides lower node key", func(t *testing.T) {
		val1 := makeSeries("val1", "validator", 4, 90, 9)
		val2 := makeSeries("val2", "validator", 4, 360, 18)
		for i := 0; i < 100; i++ {
			var rows []common.NodeMetricRow
			if i%2 == 0 {
				rows = append(append([]common.NodeMetricRow{}, val2...), val1...)
			} else {
				rows = interleave(val1, val2)
			}
			got := pollsPerBlock(rows, testTraceStart, testTraceStart+3000)
			if got == nil || *got != 20 {
				t.Fatalf("iteration %d: pollsPerBlock=%v want 20", i, got)
			}
		}
	})

	t.Run("exclusions unchanged", func(t *testing.T) {
		val1 := makeSeries("val1", "validator", 3, 90, 9)
		observer := makeSeries("aaa0", "observer", 10, 9000, 9)
		var nilCounter []common.NodeMetricRow
		for i := 0; i < 5; i++ {
			accepted := int64(100 + i)
			height := accepted
			nilCounter = append(nilCounter, common.NodeMetricRow{
				TsMs:                testTraceStart + int64(i)*1000,
				NodeID:              "val0",
				Role:                "validator",
				Height:              &height,
				AcceptedBlocksTotal: &accepted,
				HealthOK:            true,
			})
		}
		var outside []common.NodeMetricRow
		for i := 0; i < 5; i++ {
			polls := int64(1000 + i*1000)
			accepted := int64(100 + i)
			height := accepted
			outside = append(outside, common.NodeMetricRow{
				TsMs:                testTraceStart - 5000 + int64(i)*1000,
				NodeID:              "val00",
				Role:                "validator",
				Height:              &height,
				PollsTotal:          &polls,
				AcceptedBlocksTotal: &accepted,
				HealthOK:            true,
			})
		}
		for i := 0; i < 100; i++ {
			rows := append(append(append(append([]common.NodeMetricRow{}, observer...), nilCounter...), outside...), val1...)
			if i%2 == 1 {
				rows = append(append([]common.NodeMetricRow{}, val1...), rows...)
			}
			got := pollsPerBlock(rows, testTraceStart, testTraceStart+9000)
			if got == nil || *got != 10 {
				t.Fatalf("iteration %d: pollsPerBlock=%v want 10", i, got)
			}
		}
	})
}

func TestPollsPerBlockFaultIntervalDeltaZero(t *testing.T) {
	fault := common.FaultRecord{
		FaultType:        "kill1",
		TargetNode:       "val4",
		ObservedLossTsMs: int64ptr(testTraceStart + 60500),
		ResyncTsMs:       int64ptr(testTraceStart + 121000),
	}
	fx := kill1Fixture(t, fault, common.StageOK)
	stopOffset := int64(60000)
	startOffset := int64(120000)
	var rows []common.NodeMetricRow
	for i := 0; i < 36; i++ {
		offset := int64(i * 5000)
		var accepted int64
		switch {
		case offset < stopOffset:
			accepted = offset / 5000
		case offset <= startOffset:
			accepted = stopOffset / 5000
		default:
			accepted = stopOffset/5000 + (offset-startOffset)/5000
		}
		height := accepted
		polls := int64(i * 10)
		acc := accepted
		rows = append(rows, common.NodeMetricRow{
			TsMs:                testTraceStart + offset,
			NodeID:              "v1",
			Role:                "validator",
			Height:              &height,
			PollsTotal:          &polls,
			AcceptedBlocksTotal: &acc,
			HealthOK:            true,
		})
	}
	fx.metrics = rows
	opts := writeFixture(t, fx)
	opts.ExpectedFaultOffsetSec = 60
	opts.ExpectedFaultDurationSec = 60
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.PollsPerBlock != nil {
		t.Fatalf("polls_per_block=%v want null (zero accepted delta inside fault interval)", *summary.PollsPerBlock)
	}
}

func TestKill1LossResyncOutOfRange(t *testing.T) {
	fault := common.FaultRecord{
		FaultType:        "kill1",
		TargetNode:       "val4",
		ObservedLossTsMs: int64ptr(1),
		ResyncTsMs:       int64ptr(2),
	}
	fx := kill1Fixture(t, fault, common.StageOK)
	opts := writeFixture(t, fx)
	opts.ExpectedFaultOffsetSec = 60
	opts.ExpectedFaultDurationSec = 60
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Valid {
		t.Fatal("want invalid for impossible loss/resync timestamps")
	}
	assertReason(t, summary, "fault_loss_out_of_range")
	assertReason(t, summary, "fault_resync_before_start")
}

func TestSingleMetricsSampleNotMeasurable(t *testing.T) {
	fx := validFixture(t)
	fx.metrics = growingMetrics(testTraceStart, 1, 1000)
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.MaxBlockStallSec != nil {
		t.Fatalf("stall=%v want nil for single sample", *summary.MaxBlockStallSec)
	}
	assertReason(t, summary, "missing_validator_metrics")
	if summary.Valid {
		t.Fatal("want invalid with single metrics sample")
	}
}

func TestSingleInstantMetricsNotMeasurable(t *testing.T) {
	fx := validFixture(t)
	fx.metrics = growingMetrics(testTraceStart, 4, 0)
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.MaxBlockStallSec != nil {
		t.Fatalf("stall=%v want nil for single-instant series", *summary.MaxBlockStallSec)
	}
	assertReason(t, summary, "missing_validator_metrics")
	if summary.Valid {
		t.Fatal("want invalid with single-instant metrics series")
	}
}

func TestKill2PostBoundaryAtRestartWithoutResync(t *testing.T) {
	stop := testTraceStart + 30000
	start := testTraceStart + 60000
	fault := &common.FaultRecord{
		FaultType:       "kill2",
		ActualStopTsMs:  int64ptr(stop),
		ActualStartTsMs: int64ptr(start),
	}
	ev := common.RawEvent{SubmitTsMs: start, ObserveTsMs: start + 10}
	if got := classifyWindow(ev, int64ptr(testTraceStart), testTraceStart+90000, fault); got != "post" {
		t.Fatalf("kill2 at restart without resync bucket=%q want post", got)
	}
	kill1Fault := &common.FaultRecord{
		FaultType:       "kill1",
		ActualStopTsMs:  int64ptr(stop),
		ActualStartTsMs: int64ptr(start),
	}
	if got := classifyWindow(ev, int64ptr(testTraceStart), testTraceStart+90000, kill1Fault); got != "fault" {
		t.Fatalf("kill1 at restart bucket=%q want fault", got)
	}
}

func TestRejectedExtendsDrain(t *testing.T) {
	fx := validFixture(t)
	windowEnd := testTraceStart + 20000
	fx.raw[4].Status = "rejected"
	fx.raw[4].RejectReason = 3
	fx.raw[4].ObserveTsMs = windowEnd + 2000
	summaryRaw := fx.raw[4]
	summaryRaw.ConfirmLatencyMs = summaryRaw.ObserveTsMs - summaryRaw.SubmitTsMs
	fx.raw[4] = summaryRaw
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Rejected != 1 {
		t.Fatalf("rejected=%d want 1", summary.Rejected)
	}
	if summary.DrainSec == nil || *summary.DrainSec != 2 {
		t.Fatalf("drain_sec=%v want 2 (rejected receipt extends drain)", summary.DrainSec)
	}
}

func TestFaultOutOverlapPersisted(t *testing.T) {
	fault := common.FaultRecord{
		FaultType:        "kill1",
		TargetNode:       "val4",
		ObservedLossTsMs: int64ptr(testTraceStart + 60500),
		ResyncTsMs:       int64ptr(testTraceStart + 121000),
	}
	fx := kill1Fixture(t, fault, common.StageOK)
	opts := writeFixture(t, fx)
	opts.ExpectedFaultOffsetSec = 60
	opts.ExpectedFaultDurationSec = 60
	if got := ComputeFaultOverlap(fx.fault, fx.raw); got != 2 {
		t.Fatalf("ComputeFaultOverlap=%d want 2", got)
	}
	opts.FaultOutPath = filepath.Join(fx.dir, "fault-final.json")
	if _, err := Write(opts, filepath.Join(fx.dir, "run-summary.json")); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(opts.FaultOutPath)
	if err != nil {
		t.Fatal(err)
	}
	var outFault common.FaultRecord
	if err := json.Unmarshal(data, &outFault); err != nil {
		t.Fatal(err)
	}
	if outFault.OverlapTxCount == nil || *outFault.OverlapTxCount != 2 {
		t.Fatalf("fault-out overlap=%v want 2", outFault.OverlapTxCount)
	}
}

func TestZeroExpectedActionsInvalid(t *testing.T) {
	fx := validFixture(t)
	fx.manifest.ExpectedTimedActions = 0
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Valid {
		t.Fatal("want invalid for zero manifest expectation")
	}
	assertReason(t, summary, "invalid_expected_timed_actions")
}

func TestWindowClassification(t *testing.T) {
	fault := common.FaultRecord{
		FaultType:        "kill1",
		TargetNode:       "val4",
		ObservedLossTsMs: int64ptr(testTraceStart + 60500),
		ResyncTsMs:       int64ptr(testTraceStart + 121000),
	}
	fx := kill1Fixture(t, fault, common.StageOK)
	offsets := []int64{1000, 31000, 61000, 130000, 190000}
	for i, offset := range offsets {
		fx.trace[i].ScheduledOffsetMs = offset
		submit := testTraceStart + offset + 5
		fx.raw[i].ScheduledOffsetMs = offset
		fx.raw[i].SubmitTsMs = submit
		fx.raw[i].ObserveTsMs = submit + 10
		fx.raw[i].ConfirmLatencyMs = 10
		fx.raw[i].E2EFromScheduleMs = 15
	}
	opts := writeFixture(t, fx)
	opts.ExpectedFaultOffsetSec = 60
	opts.ExpectedFaultDurationSec = 60
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	checks := map[string]int{"pre": 2, "fault": 1, "post": 1, "drain": 1}
	for window, want := range checks {
		entry, ok := summary.WindowBreakdown[window]
		if !ok || entry.Applied != want {
			t.Fatalf("window %s applied=%d (ok=%v) want %d; breakdown=%v", window, entry.Applied, ok, want, summary.WindowBreakdown)
		}
	}
	if _, bad := summary.WindowBreakdown["timed"]; bad {
		t.Fatalf("timed must not be a window bucket: %v", summary.WindowBreakdown)
	}
}

func kill2Fixture(t *testing.T) fixture {
	t.Helper()
	stop := testTraceStart + 30000
	start := testTraceStart + 60000
	fault := common.FaultRecord{
		FaultType:         "kill2",
		TargetNode:        "val3",
		SignalTsMs:        stop,
		ActualStopTsMs:    int64ptr(stop),
		ObservedLossTsMs:  int64ptr(stop + 500),
		ActualStartTsMs:   int64ptr(start),
		ResyncTsMs:        int64ptr(start + 5000),
		TargetNodes:       []string{"val3", "val4"},
		TargetContainers:  []string{"proj-val3", "proj-val4"},
		RestartedNodes:    []string{"val3"},
		KeptDownNodes:     []string{"val4"},
		RecoveryStartTsMs: int64ptr(start),
	}
	kept := true
	fault.KeptDownConfirmed = &kept
	offsets := []int64{1000, 5000, 31000, 35000, 70000, 80000}
	statuses := []string{"applied", "applied", "timeout", "error", "applied", "applied"}
	var trace []common.TraceAction
	var raw []common.RawEvent
	for i, offset := range offsets {
		id := fmt.Sprintf("00000000-0000-0000-0000-%012d", i+1)
		submit := testTraceStart + offset + 5
		observe := submit + 10
		if statuses[i] != "applied" {
			observe = submit + 1000
		}
		trace = append(trace, common.TraceAction{
			SchemaVersion: common.SchemaVersion, Phase: common.PhaseTimed, Seq: int64(i),
			ActionID: id, ActionType: common.ActionReceive, ScheduledOffsetMs: offset,
			OrgID: "22222222-2222-2222-2222-222222222222",
		})
		raw = append(raw, common.RawEvent{
			SchemaVersion: common.SchemaVersion, ActionID: id, ActionType: common.ActionReceive,
			Phase: common.PhaseTimed, ScheduledOffsetMs: offset, SubmitTsMs: submit, ObserveTsMs: observe,
			ConfirmLatencyMs: observe - submit, E2EFromScheduleMs: observe - (testTraceStart + offset),
			TxHash: "0xabc", BlockNumber: int64(i + 1), Status: statuses[i], Window: "timed",
		})
	}
	var metrics []common.NodeMetricRow
	addRow := func(node string, offsetMs, height int64) {
		polls := offsetMs / 100
		metrics = append(metrics, common.NodeMetricRow{
			TsMs: testTraceStart + offsetMs, NodeID: node, Role: "validator",
			Height: &height, PollsTotal: &polls, AcceptedBlocksTotal: &height, HealthOK: true,
		})
	}
	for _, node := range []string{"val1", "val2", "val3", "val4"} {
		for _, offset := range []int64{0, 10000, 20000} {
			addRow(node, offset, 90+offset/10000)
		}
		for _, offset := range []int64{70000, 80000, 90000} {
			addRow(node, offset, 110+(offset-70000)/10000)
		}
	}
	for _, offset := range []int64{30000, 40000, 50000, 60000} {
		addRow("val1", offset, 100)
		addRow("val2", offset, 103)
	}
	return fixture{
		dir: t.TempDir(), trace: trace, raw: raw, fault: &fault, metrics: metrics,
		manifest: common.RunManifest{
			SchemaVersion: common.SchemaVersion, Profile: "test", Mode: "kill2", Repeat: 1,
			Preset: "mech90", ExpectedTimedActions: 6, TraceStartTsMs: int64ptr(testTraceStart),
			StageStatus: common.StageOK,
		},
	}
}

func kill2OutageRow(node string, offsetMs, height int64) common.NodeMetricRow {
	polls := offsetMs / 100
	return common.NodeMetricRow{
		TsMs: testTraceStart + offsetMs, NodeID: node, Role: "validator",
		Height: &height, PollsTotal: &polls, AcceptedBlocksTotal: &height, HealthOK: true,
	}
}

func replaceKill2OutageSamples(fx *fixture, node string, samples []common.NodeMetricRow) {
	stop := testTraceStart + 30000
	start := testTraceStart + 60000
	var kept []common.NodeMetricRow
	for _, row := range fx.metrics {
		if row.NodeID == node && row.TsMs >= stop && row.TsMs <= start {
			continue
		}
		kept = append(kept, row)
	}
	fx.metrics = append(kept, samples...)
}

func TestKill2Validity(t *testing.T) {
	t.Run("valid kill2 with outage loss and post recovery", func(t *testing.T) {
		fx := kill2Fixture(t)
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if !summary.Valid {
			t.Fatalf("want valid kill2, reasons=%v", summary.InvalidReasons)
		}
		post := summary.WindowBreakdown["post"].Applied
		if summary.PostRecoveryApplied == nil || *summary.PostRecoveryApplied != int64(post) || *summary.PostRecoveryApplied <= 0 {
			t.Fatalf("post_recovery_applied=%v want breakdown post=%d >0", summary.PostRecoveryApplied, post)
		}
		if summary.OutageHeightDelta == nil || *summary.OutageHeightDelta != 0 {
			t.Fatalf("outage_height_delta=%v want 0 (per-survivor, not pooled 3)", summary.OutageHeightDelta)
		}
		if summary.OutageStallObserved == nil || !*summary.OutageStallObserved {
			t.Fatalf("outage_stall_observed=%v want true", summary.OutageStallObserved)
		}
		if summary.ObservedInOutageCount == nil || *summary.ObservedInOutageCount != 2 {
			t.Fatalf("observed_in_outage=%v want 2", summary.ObservedInOutageCount)
		}
		if summary.OutageLostCount == nil || *summary.OutageLostCount != 2 {
			t.Fatalf("outage_lost=%v want 2", summary.OutageLostCount)
		}
	})

	t.Run("frozen survivors at different heights give delta zero", func(t *testing.T) {
		fx := kill2Fixture(t)
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.OutageHeightDelta == nil || *summary.OutageHeightDelta != 0 {
			t.Fatalf("outage_height_delta=%v want 0, pooled max-min would be 3", summary.OutageHeightDelta)
		}
	})

	t.Run("reachable survivors fail health check during quorum loss", func(t *testing.T) {
		fx := kill2Fixture(t)
		for i := range fx.metrics {
			row := &fx.metrics[i]
			if row.TsMs >= *fx.fault.ActualStopTsMs && row.TsMs <= *fx.fault.ActualStartTsMs {
				row.HealthOK = false
			}
		}
		summary, err := Compute(writeFixture(t, fx))
		if err != nil {
			t.Fatal(err)
		}
		if !summary.Valid || summary.OutageHeightDelta == nil || *summary.OutageHeightDelta != 0 || summary.OutageStallObserved == nil || !*summary.OutageStallObserved {
			t.Fatalf("want valid frozen heights from reachable survivors, got reasons=%v delta=%v stall=%v", summary.InvalidReasons, summary.OutageHeightDelta, summary.OutageStallObserved)
		}
	})

	t.Run("same timestamp samples are insufficient", func(t *testing.T) {
		fx := kill2Fixture(t)
		replaceKill2OutageSamples(&fx, "val1", []common.NodeMetricRow{
			kill2OutageRow("val1", 40000, 100), kill2OutageRow("val1", 40000, 100),
		})
		replaceKill2OutageSamples(&fx, "val2", []common.NodeMetricRow{
			kill2OutageRow("val2", 40000, 103), kill2OutageRow("val2", 40000, 103),
		})
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for same-timestamp outage samples")
		}
		assertReason(t, summary, "insufficient_outage_samples")
	})

	t.Run("duplicate target nodes invalid", func(t *testing.T) {
		fx := kill2Fixture(t)
		fx.fault.TargetNodes = []string{"val3", "val3"}
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for duplicate target_nodes")
		}
	})

	t.Run("restarted non-target invalid", func(t *testing.T) {
		fx := kill2Fixture(t)
		fx.fault.RestartedNodes = []string{"val1"}
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid when restarted node is not a target")
		}
	})

	t.Run("missing loss resync or unconfirmed kept-down invalid", func(t *testing.T) {
		mutations := []func(f *common.FaultRecord){
			func(f *common.FaultRecord) { f.ObservedLossTsMs = nil },
			func(f *common.FaultRecord) { f.ResyncTsMs = nil },
			func(f *common.FaultRecord) { v := false; f.KeptDownConfirmed = &v },
		}
		for _, mutate := range mutations {
			fx := kill2Fixture(t)
			mutate(fx.fault)
			opts := writeFixture(t, fx)
			summary, err := Compute(opts)
			if err != nil {
				t.Fatal(err)
			}
			if summary.Valid {
				t.Fatalf("want invalid, reasons=%v", summary.InvalidReasons)
			}
		}
	})

	t.Run("kill2 fault on baseline manifest invalid", func(t *testing.T) {
		fx := kill2Fixture(t)
		fx.manifest.Mode = "baseline"
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for kill2 fault on baseline manifest")
		}
		assertReason(t, summary, "kill2_mode_fault_mismatch")
	})

	t.Run("unrelated pre and post errors invalid", func(t *testing.T) {
		fx := kill2Fixture(t)
		fx.raw[1].Status = "error"
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for unrelated pre error")
		}
		assertReason(t, summary, "kill2_pre_outage_errors")

		fx2 := kill2Fixture(t)
		fx2.raw[5].Status = "timeout"
		opts2 := writeFixture(t, fx2)
		summary2, err := Compute(opts2)
		if err != nil {
			t.Fatal(err)
		}
		if summary2.Valid {
			t.Fatal("want invalid for unrelated post error")
		}
		assertReason(t, summary2, "kill2_post_outage_errors")
	})

	t.Run("zero post applied invalid", func(t *testing.T) {
		fx := kill2Fixture(t)
		fx.raw[4].Status = "timeout"
		fx.raw[5].Status = "timeout"
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for zero post applied")
		}
		assertReason(t, summary, "kill2_post_applied_zero")
	})

	t.Run("zero overlap evidence invalid", func(t *testing.T) {
		fx := kill2Fixture(t)
		fx.raw[2].SubmitTsMs = testTraceStart + 72005
		fx.raw[2].ObserveTsMs = fx.raw[2].SubmitTsMs + 10
		fx.raw[3].SubmitTsMs = testTraceStart + 72015
		fx.raw[3].ObserveTsMs = fx.raw[3].SubmitTsMs + 10
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for scheduled-only overlap with zero actual submissions in fault window")
		}
		assertReason(t, summary, "fault_overlap_tx_count_zero")
	})

	t.Run("rejected and invalid_mvcc inside outage invalid", func(t *testing.T) {
		fx := kill2Fixture(t)
		fx.raw[2].Status = "invalid_mvcc"
		fx.raw[3].Status = "rejected"
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid when rejected/invalid_mvcc occur inside outage window")
		}
		assertReason(t, summary, "kill2_outage_disallowed_outcome")
	})

	t.Run("insufficient separated survivor samples invalid", func(t *testing.T) {
		fx := kill2Fixture(t)
		unavailable := kill2OutageRow("val1", 50000, 0)
		unavailable.Height = nil
		unavailable.HealthOK = false
		replaceKill2OutageSamples(&fx, "val1", []common.NodeMetricRow{kill2OutageRow("val1", 40000, 100), unavailable})
		replaceKill2OutageSamples(&fx, "val2", []common.NodeMetricRow{kill2OutageRow("val2", 45000, 103)})
		opts := writeFixture(t, fx)
		summary, err := Compute(opts)
		if err != nil {
			t.Fatal(err)
		}
		if summary.Valid {
			t.Fatal("want invalid for <2 separated outage samples per survivor")
		}
		if summary.OutageHeightDelta != nil || summary.OutageStallObserved != nil {
			t.Fatalf("missing height must not count as evidence: delta=%v stall=%v", summary.OutageHeightDelta, summary.OutageStallObserved)
		}
		assertReason(t, summary, "insufficient_outage_samples")
	})
}

func TestMaxBlockStallWindowed(t *testing.T) {
	mk := func(offsetMs, height int64) common.NodeMetricRow {
		return common.NodeMetricRow{
			TsMs: testTraceStart + offsetMs, NodeID: "v1", Role: "validator",
			Height: &height, HealthOK: true,
		}
	}
	rows := []common.NodeMetricRow{mk(0, 0), mk(89000, 1), mk(210000, 2)}
	if whole := MaxBlockStallSec(rows); whole == nil || *whole <= 90 {
		t.Fatalf("whole-series stall=%v want >90 (121) to show the drain-tail bug", whole)
	}
	stall := MaxBlockStallSecWindowed(rows, testTraceStart, testTraceStart+90000)
	if stall == nil || *stall > 90 || *stall != 89 {
		t.Fatalf("windowed stall=%v want 89 (<=90, not 121)", stall)
	}

	manifestData, err := os.ReadFile(filepath.Join("..", "results", "runs", "fabric-raft", "kill1", "rep-1", "manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	var manifest struct {
		TraceStartTsMs *int64 `json:"trace_start_ts_ms"`
	}
	if err := json.Unmarshal(manifestData, &manifest); err != nil || manifest.TraceStartTsMs == nil {
		t.Fatalf("fabric manifest trace start: %v %v", manifest.TraceStartTsMs, err)
	}
	fabricRows, err := readNodeMetrics(filepath.Join("..", "results", "runs", "fabric-raft", "kill1", "rep-1", "node-metrics.csv"))
	if err != nil {
		t.Fatal(err)
	}
	fabricStall := MaxBlockStallSecWindowed(fabricRows, *manifest.TraceStartTsMs, *manifest.TraceStartTsMs+180000)
	if fabricStall == nil || *fabricStall < 10 || *fabricStall > 14 {
		t.Fatalf("fabric windowed stall=%v want in [10,14] (~12.074)", fabricStall)
	}
}

func TestPlatformMetaProducerFormAndCSVCompat12And14(t *testing.T) {
	fx := validFixture(t)
	opts := writeFixture(t, fx)
	rawManifest := fmt.Sprintf(`{"schema_version":"v1","profile":"test","mode":"none","repeat":1,"preset":"smoke","expected_timed_actions":5,"trace_start_ts_ms":%d,"stage_status":"ok","platform_meta":{"node_count":"7"}}`, testTraceStart)
	if err := os.WriteFile(filepath.Join(fx.dir, "manifest.json"), []byte(rawManifest), 0o644); err != nil {
		t.Fatal(err)
	}
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if !summary.Valid {
		t.Fatalf("producer string platform_meta must decode without invalid_manifest, reasons=%v", summary.InvalidReasons)
	}

	var b12 strings.Builder
	b12.WriteString("ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id\n")
	for _, row := range growingMetrics(testTraceStart-1000, 10, 1000) {
		b12.WriteString(strings.Join(strings.Split(row.CSVLine(), ",")[:12], ",") + "\n")
	}
	path12 := filepath.Join(fx.dir, "metrics12.csv")
	if err := os.WriteFile(path12, []byte(b12.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	rows12, err := readNodeMetrics(path12)
	if err != nil {
		t.Fatal(err)
	}
	for _, row := range rows12 {
		if row.NetRxBytes != nil || row.NetTxBytes != nil {
			t.Fatalf("12-column v1 row must have nil NetIO, got %+v", row)
		}
	}
	opts.MetricsPath = path12
	summary12, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if !summary12.Valid {
		t.Fatalf("12-column v1 CSV must compute valid, reasons=%v", summary12.InvalidReasons)
	}

	rx := uint64(4242)
	tx := uint64(777)
	rows14 := growingMetrics(testTraceStart-1000, 10, 1000)
	for i := range rows14 {
		rows14[i].NetRxBytes = &rx
		rows14[i].NetTxBytes = &tx
	}
	path14 := filepath.Join(fx.dir, "metrics14.csv")
	writeMetrics(t, path14, rows14)
	rowsRead14, err := readNodeMetrics(path14)
	if err != nil {
		t.Fatal(err)
	}
	if len(rowsRead14) == 0 || rowsRead14[0].NetRxBytes == nil || *rowsRead14[0].NetRxBytes != 4242 || rowsRead14[0].NetTxBytes == nil || *rowsRead14[0].NetTxBytes != 777 {
		t.Fatalf("14-column NetIO=%v/%v want 4242/777", rowsRead14[0].NetRxBytes, rowsRead14[0].NetTxBytes)
	}
	opts.MetricsPath = path14
	summary14, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if !summary14.Valid {
		t.Fatalf("14-column v2 CSV must compute valid, reasons=%v", summary14.InvalidReasons)
	}
}

func TestScheduleSamplesMatchedSet(t *testing.T) {
	fx := validFixture(t)
	fx.trace = fx.trace[:1]
	fx.raw = fx.raw[:1]
	fx.manifest.ExpectedTimedActions = 1
	fx.raw[0].SubmitTsMs = testTraceStart - 500
	fx.raw[0].ObserveTsMs = testTraceStart - 250
	fx.raw[0].ConfirmLatencyMs = 250
	fx.raw[0].E2EFromScheduleMs = -250
	opts := writeFixture(t, fx)
	summary, err := Compute(opts)
	if err != nil {
		t.Fatal(err)
	}
	if !summary.Valid {
		t.Fatalf("want valid skewed fixture, reasons=%v", summary.InvalidReasons)
	}
	if summary.ScheduleSkewCount != 1 {
		t.Fatalf("schedule_skew_count=%d want 1", summary.ScheduleSkewCount)
	}
	if summary.LatencySubmitToObserveMs == nil || summary.LatencySubmitToObserveMs.P50 == nil || *summary.LatencySubmitToObserveMs.P50 != 250 {
		t.Fatalf("submit latency=%+v want p50 250", summary.LatencySubmitToObserveMs)
	}
	if summary.LatencyScheduleToObserveMs == nil || summary.LatencyScheduleToObserveMs.P50 == nil || *summary.LatencyScheduleToObserveMs.P50 != -250 {
		t.Fatalf("schedule latency=%+v want p50 -250 (same matched set as submit samples)", summary.LatencyScheduleToObserveMs)
	}
}
