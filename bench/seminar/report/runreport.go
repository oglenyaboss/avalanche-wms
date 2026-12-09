package report

import (
	"encoding/csv"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"bench/seminar/common"
)

type Options struct {
	TracePath                string
	RawPath                  string
	ManifestPath             string
	MetricsPath              string
	FaultPath                string
	ExpectedFaultOffsetSec   float64
	ExpectedFaultDurationSec float64
	FaultOffsetTolSec        *float64
	FaultDurationMinSec      *float64
	FaultDurationMaxSec      *float64
	DrainCutoffSec           float64
	DurationMs               int64
}

func TolerancesFor(expectedOffsetSec, expectedDurationSec float64) (offsetTolSec, durationMinSec, durationMaxSec float64) {
	if expectedOffsetSec == 60 && expectedDurationSec == 60 {
		return 3, 57, 66
	}
	if expectedOffsetSec == 6 && expectedDurationSec == 6 {
		return 2, 5, 9
	}
	if expectedOffsetSec >= 30 {
		offsetTolSec = 3
	} else {
		offsetTolSec = 2
	}
	if expectedDurationSec >= 30 {
		durationMinSec = expectedDurationSec - 3
		durationMaxSec = expectedDurationSec + 6
	} else {
		durationMinSec = expectedDurationSec - 1
		if durationMinSec < 0 {
			durationMinSec = 0
		}
		durationMaxSec = expectedDurationSec + 3
	}
	return offsetTolSec, durationMinSec, durationMaxSec
}

func Percentile(samples []float64, p float64) *float64 {
	if len(samples) == 0 {
		return nil
	}
	sorted := append([]float64(nil), samples...)
	sort.Float64s(sorted)
	rank := int(math.Ceil(p / 100 * float64(len(sorted))))
	if rank < 1 {
		rank = 1
	}
	if rank > len(sorted) {
		rank = len(sorted)
	}
	v := sorted[rank-1]
	return &v
}

func percentilesOf(samples []float64) *common.Percentiles {
	if len(samples) == 0 {
		return nil
	}
	return &common.Percentiles{
		P50: Percentile(samples, 50),
		P95: Percentile(samples, 95),
		P99: Percentile(samples, 99),
	}
}

func MaxBlockStallSec(rows []common.NodeMetricRow) *float64 {
	stallMs, ok := maxBlockStallMs(rows)
	if !ok {
		return nil
	}
	v := float64(stallMs) / 1000
	return &v
}

func maxBlockStallMs(rows []common.NodeMetricRow) (int64, bool) {
	seriesByKey := map[string][]common.NodeMetricRow{}
	for _, row := range rows {
		if row.Role != "validator" && row.Role != "orderer" {
			continue
		}
		if row.Height == nil {
			continue
		}
		key := row.Role + "|" + row.NodeID
		seriesByKey[key] = append(seriesByKey[key], row)
	}
	if len(seriesByKey) == 0 {
		return 0, false
	}
	var best int64
	found := false
	for _, series := range seriesByKey {
		sort.SliceStable(series, func(i, j int) bool { return series[i].TsMs < series[j].TsMs })
		for i := 0; i < len(series); {
			j := i
			for j+1 < len(series) && *series[j+1].Height == *series[i].Height {
				j++
			}
			var candidate int64
			if j+1 < len(series) {
				candidate = series[j+1].TsMs - series[i].TsMs
			} else {
				candidate = series[j].TsMs - series[i].TsMs
			}
			if candidate < 0 {
				candidate = 0
			}
			if !found || candidate > best {
				best = candidate
				found = true
			}
			i = j + 1
		}
	}
	return best, found
}

func readTraceActions(path string) ([]common.TraceAction, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var out []common.TraceAction
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		var action common.TraceAction
		if err := json.Unmarshal([]byte(line), &action); err != nil {
			return nil, fmt.Errorf("parse %s: %w", path, err)
		}
		out = append(out, action)
	}
	return out, nil
}

func readRawEvents(path string) ([]common.RawEvent, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var out []common.RawEvent
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		var ev common.RawEvent
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			return nil, fmt.Errorf("parse %s: %w", path, err)
		}
		out = append(out, ev)
	}
	return out, nil
}

func readManifest(path string) (common.RunManifest, error) {
	var manifest common.RunManifest
	data, err := os.ReadFile(path)
	if err != nil {
		return manifest, err
	}
	if err := json.Unmarshal(data, &manifest); err != nil {
		return manifest, fmt.Errorf("parse %s: %w", path, err)
	}
	return manifest, nil
}

func parseIntPtr(s string) (*int64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, nil
	}
	v, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		return nil, err
	}
	return &v, nil
}

func parseFloatPtr(s string) (*float64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, nil
	}
	v, err := strconv.ParseFloat(s, 64)
	if err != nil {
		return nil, err
	}
	return &v, nil
}

func readNodeMetrics(path string) ([]common.NodeMetricRow, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	reader := csv.NewReader(f)
	reader.TrimLeadingSpace = true
	records, err := reader.ReadAll()
	if err != nil {
		return nil, fmt.Errorf("parse %s: %w", path, err)
	}
	if len(records) == 0 {
		return nil, nil
	}
	header := records[0]
	index := map[string]int{}
	for i, name := range header {
		index[strings.TrimSpace(name)] = i
	}
	field := func(rec []string, name string) string {
		i, ok := index[name]
		if !ok || i >= len(rec) {
			return ""
		}
		return rec[i]
	}
	var rows []common.NodeMetricRow
	for _, rec := range records[1:] {
		if len(rec) == 0 {
			continue
		}
		empty := true
		for _, v := range rec {
			if strings.TrimSpace(v) != "" {
				empty = false
				break
			}
		}
		if empty {
			continue
		}
		tsMs, err := strconv.ParseInt(strings.TrimSpace(field(rec, "ts_ms")), 10, 64)
		if err != nil {
			return nil, fmt.Errorf("parse %s ts_ms: %w", path, err)
		}
		height, err := parseIntPtr(field(rec, "height"))
		if err != nil {
			return nil, fmt.Errorf("parse %s height: %w", path, err)
		}
		connected, err := parseFloatPtr(field(rec, "connected_weight_pct"))
		if err != nil {
			return nil, fmt.Errorf("parse %s connected_weight_pct: %w", path, err)
		}
		peers, err := parseIntPtr(field(rec, "peers"))
		if err != nil {
			return nil, fmt.Errorf("parse %s peers: %w", path, err)
		}
		polls, err := parseIntPtr(field(rec, "polls_total"))
		if err != nil {
			return nil, fmt.Errorf("parse %s polls_total: %w", path, err)
		}
		accepted, err := parseIntPtr(field(rec, "accepted_blocks_total"))
		if err != nil {
			return nil, fmt.Errorf("parse %s accepted_blocks_total: %w", path, err)
		}
		cpu, err := parseFloatPtr(field(rec, "cpu_pct"))
		if err != nil {
			return nil, fmt.Errorf("parse %s cpu_pct: %w", path, err)
		}
		mem, err := parseFloatPtr(field(rec, "mem_mb"))
		if err != nil {
			return nil, fmt.Errorf("parse %s mem_mb: %w", path, err)
		}
		healthOK, _ := strconv.ParseBool(strings.TrimSpace(field(rec, "health_ok")))
		rows = append(rows, common.NodeMetricRow{
			TsMs:                tsMs,
			NodeID:              field(rec, "node_id"),
			Role:                field(rec, "role"),
			Height:              height,
			ConnectedWeightPct:  connected,
			HealthOK:            healthOK,
			Peers:               peers,
			PollsTotal:          polls,
			AcceptedBlocksTotal: accepted,
			CPUPct:              cpu,
			MemMB:               mem,
			LeaderID:            field(rec, "leader_id"),
		})
	}
	return rows, nil
}

func statusBucket(entry *common.WindowBreakdownEntry, status string) {
	switch status {
	case "applied":
		entry.Applied++
	case "rejected":
		entry.Rejected++
	case "invalid_mvcc":
		entry.InvalidMvcc++
	case "timeout":
		entry.Timeouts++
	default:
		entry.Errors++
	}
}

func presetDurationMs(preset string) (int64, bool) {
	switch preset {
	case "full":
		return 180000, true
	case "smoke":
		return 20000, true
	default:
		return 0, false
	}
}

func presetDrainCutoffSec(preset string) float64 {
	switch preset {
	case "full":
		return 180
	case "smoke":
		return 30
	default:
		return 180
	}
}

func Compute(opts Options) (common.RunSummary, error) {
	trace, err := readTraceActions(opts.TracePath)
	if err != nil {
		return common.RunSummary{}, err
	}
	raw, err := readRawEvents(opts.RawPath)
	if err != nil {
		return common.RunSummary{}, err
	}
	manifest, err := readManifest(opts.ManifestPath)
	if err != nil {
		return common.RunSummary{}, err
	}
	var metricRows []common.NodeMetricRow
	metricsMissing := opts.MetricsPath == ""
	if opts.MetricsPath != "" {
		if rows, rerr := readNodeMetrics(opts.MetricsPath); rerr == nil {
			metricRows = rows
		} else if os.IsNotExist(rerr) {
			metricsMissing = true
		} else {
			return common.RunSummary{}, rerr
		}
	}
	var fault *common.FaultRecord
	if opts.FaultPath != "" {
		data, ferr := os.ReadFile(opts.FaultPath)
		if ferr == nil {
			var fr common.FaultRecord
			if uerr := json.Unmarshal(data, &fr); uerr != nil {
				return common.RunSummary{}, fmt.Errorf("parse %s: %w", opts.FaultPath, uerr)
			}
			fault = &fr
		} else if !os.IsNotExist(ferr) {
			return common.RunSummary{}, ferr
		}
	}
	if fault == nil {
		fault = manifest.Fault
	}

	preset := manifest.Preset
	if preset == "" {
		preset = manifest.Profile
	}
	durationMs := opts.DurationMs
	if durationMs <= 0 {
		if d, ok := presetDurationMs(preset); ok {
			durationMs = d
		} else {
			for _, action := range trace {
				if action.ScheduledOffsetMs > durationMs {
					durationMs = action.ScheduledOffsetMs
				}
			}
		}
	}
	drainCutoffSec := opts.DrainCutoffSec
	if drainCutoffSec <= 0 {
		drainCutoffSec = presetDrainCutoffSec(preset)
	}

	summary := common.RunSummary{
		SchemaVersion:   common.SchemaVersion,
		Profile:         manifest.Profile,
		Mode:            manifest.Mode,
		Repeat:          manifest.Repeat,
		DrainCutoffSec:  drainCutoffSec,
		WindowBreakdown: map[string]common.WindowBreakdownEntry{},
	}
	var reasons []string
	addReason := func(reason string) {
		for _, existing := range reasons {
			if existing == reason {
				return
			}
		}
		reasons = append(reasons, reason)
	}

	if manifest.StageStatus != common.StageOK {
		addReason("stage_status_not_ok")
	}
	if len(trace) == 0 {
		addReason("empty_trace")
	}
	traceIDs := map[string]int{}
	for _, action := range trace {
		traceIDs[action.ActionID]++
	}
	for id, count := range traceIDs {
		_ = id
		if count > 1 {
			addReason("duplicate_trace_action_ids")
			break
		}
	}

	summary.ExpectedActions = len(trace)
	if manifest.ExpectedTimedActions > 0 {
		if manifest.ExpectedTimedActions != len(trace) {
			addReason("expected_timed_actions_mismatch")
		}
		summary.ExpectedActions = manifest.ExpectedTimedActions
	}

	if len(raw) == 0 {
		addReason("empty_raw_events")
	}
	rawCountByID := map[string]int{}
	submittedIDs := map[string]bool{}
	for _, ev := range raw {
		rawCountByID[ev.ActionID]++
		if ev.SubmitTsMs > 0 {
			submittedIDs[ev.ActionID] = true
		}
	}
	missing := false
	for _, action := range trace {
		if rawCountByID[action.ActionID] == 0 {
			missing = true
			break
		}
	}
	if missing {
		addReason("missing_action_ids")
	}
	for _, count := range rawCountByID {
		if count > 1 {
			addReason("duplicate_action_ids")
			break
		}
	}
	unknown := false
	for id := range rawCountByID {
		if _, ok := traceIDs[id]; !ok {
			unknown = true
			break
		}
	}
	if unknown {
		addReason("unknown_action_ids")
	}
	summary.UniqueSubmitted = len(submittedIDs)

	var submitSamples []float64
	var scheduleSamples []float64
	var maxObserveMs int64
	hasObserve := false
	for _, ev := range raw {
		window := ev.Window
		if window == "" {
			if ev.Phase != "" {
				window = ev.Phase
			} else {
				window = "timed"
			}
		}
		entry := summary.WindowBreakdown[window]
		statusBucket(&entry, ev.Status)
		summary.WindowBreakdown[window] = entry
		switch ev.Status {
		case "applied":
			summary.Applied++
		case "rejected":
			summary.Rejected++
		case "invalid_mvcc":
			summary.InvalidMvcc++
		case "timeout":
			summary.Timeouts++
		case "error":
			summary.Errors++
		default:
			summary.Errors++
			addReason("unknown_raw_status")
		}
		if ev.Status == "applied" {
			if ev.ObserveTsMs > 0 && ev.SubmitTsMs > 0 && ev.ObserveTsMs >= ev.SubmitTsMs {
				submitSamples = append(submitSamples, float64(ev.ObserveTsMs-ev.SubmitTsMs))
			} else if ev.ConfirmLatencyMs > 0 {
				submitSamples = append(submitSamples, float64(ev.ConfirmLatencyMs))
			}
			if manifest.TraceStartTsMs != nil && ev.ObserveTsMs > 0 {
				scheduled := *manifest.TraceStartTsMs + ev.ScheduledOffsetMs
				if ev.ObserveTsMs >= scheduled {
					scheduleSamples = append(scheduleSamples, float64(ev.ObserveTsMs-scheduled))
				} else if ev.E2EFromScheduleMs > 0 {
					scheduleSamples = append(scheduleSamples, float64(ev.E2EFromScheduleMs))
				}
			} else if ev.E2EFromScheduleMs > 0 {
				scheduleSamples = append(scheduleSamples, float64(ev.E2EFromScheduleMs))
			}
			if ev.ObserveTsMs > 0 && (!hasObserve || ev.ObserveTsMs > maxObserveMs) {
				maxObserveMs = ev.ObserveTsMs
				hasObserve = true
			}
		}
	}
	if summary.Applied != summary.ExpectedActions {
		addReason("applied_count_mismatch")
	}
	summary.LatencySubmitToObserveMs = percentilesOf(submitSamples)
	summary.LatencyScheduleToObserveMs = percentilesOf(scheduleSamples)

	if manifest.TraceStartTsMs == nil {
		addReason("missing_trace_start_ts_ms")
	} else if hasObserve {
		windowEndMs := *manifest.TraceStartTsMs + durationMs
		var drainMs int64
		if maxObserveMs > windowEndMs {
			drainMs = maxObserveMs - windowEndMs
		}
		drainSec := float64(drainMs) / 1000
		summary.DrainSec = &drainSec
		if drainSec > drainCutoffSec {
			addReason("drain_cutoff_exceeded")
		}
	}

	if metricsMissing || len(metricRows) == 0 {
		addReason("missing_validator_metrics")
	} else {
		summary.MaxBlockStallSec = MaxBlockStallSec(metricRows)
		if summary.MaxBlockStallSec == nil {
			addReason("missing_validator_metrics")
		}
	}
	summary.PollsPerBlock = pollsPerBlock(metricRows)

	expectedOffset := opts.ExpectedFaultOffsetSec
	expectedDuration := opts.ExpectedFaultDurationSec
	faultType := ""
	if fault != nil {
		faultType = fault.FaultType
	}
	isKill1 := manifest.Mode == "kill1" || faultType == "kill1" || expectedOffset > 0 || expectedDuration > 0
	if isKill1 {
		if expectedOffset <= 0 && expectedDuration <= 0 {
			switch preset {
			case "full":
				expectedOffset, expectedDuration = 60, 60
			case "smoke":
				expectedOffset, expectedDuration = 6, 6
			}
		}
		checkKill1Fault(fault, manifest, raw, expectedOffset, expectedDuration, opts, addReason)
	}

	summary.InvalidReasons = reasons
	if summary.InvalidReasons == nil {
		summary.InvalidReasons = []string{}
	}
	summary.Valid = len(summary.InvalidReasons) == 0
	return summary, nil
}

func pollsPerBlock(rows []common.NodeMetricRow) *float64 {
	var minHeight, maxHeight int64
	hasHeight := false
	var minPolls, maxPolls int64
	hasPolls := false
	for _, row := range rows {
		if (row.Role == "validator" || row.Role == "orderer") && row.Height != nil {
			if !hasHeight || *row.Height < minHeight {
				minHeight = *row.Height
			}
			if !hasHeight || *row.Height > maxHeight {
				maxHeight = *row.Height
			}
			hasHeight = true
		}
		if row.PollsTotal != nil {
			if !hasPolls || *row.PollsTotal < minPolls {
				minPolls = *row.PollsTotal
			}
			if !hasPolls || *row.PollsTotal > maxPolls {
				maxPolls = *row.PollsTotal
			}
			hasPolls = true
		}
	}
	if !hasHeight || !hasPolls {
		return nil
	}
	deltaBlocks := maxHeight - minHeight
	if deltaBlocks == 0 {
		return nil
	}
	deltaPolls := maxPolls - minPolls
	v := float64(deltaPolls) / float64(deltaBlocks)
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return nil
	}
	return &v
}

func checkKill1Fault(fault *common.FaultRecord, manifest common.RunManifest, raw []common.RawEvent, expectedOffsetSec, expectedDurationSec float64, opts Options, addReason func(string)) {
	if fault == nil {
		addReason("fault_record_missing")
		return
	}
	if fault.ObservedLossTsMs == nil {
		addReason("fault_observed_loss_missing")
	}
	if fault.ResyncTsMs == nil {
		addReason("fault_resync_missing")
	}
	if fault.ActualStopTsMs == nil {
		addReason("fault_stop_missing")
	}
	if fault.ActualStartTsMs == nil {
		addReason("fault_start_missing")
	}
	if fault.ActualStopTsMs == nil || fault.ActualStartTsMs == nil {
		return
	}
	stopMs := *fault.ActualStopTsMs
	startMs := *fault.ActualStartTsMs
	if expectedOffsetSec > 0 || expectedDurationSec > 0 {
		offsetTol := opts.FaultOffsetTolSec
		durationMin := opts.FaultDurationMinSec
		durationMax := opts.FaultDurationMaxSec
		if offsetTol == nil || durationMin == nil || durationMax == nil {
			tol, dmin, dmax := TolerancesFor(expectedOffsetSec, expectedDurationSec)
			if offsetTol == nil {
				offsetTol = &tol
			}
			if durationMin == nil {
				durationMin = &dmin
			}
			if durationMax == nil {
				durationMax = &dmax
			}
		}
		if manifest.TraceStartTsMs != nil && expectedOffsetSec > 0 {
			actualOffsetSec := float64(stopMs-*manifest.TraceStartTsMs) / 1000
			if math.Abs(actualOffsetSec-expectedOffsetSec) > *offsetTol {
				addReason("fault_offset_mismatch")
			}
		}
		if expectedDurationSec > 0 {
			actualDurationSec := float64(startMs-stopMs) / 1000
			if actualDurationSec < *durationMin || actualDurationSec > *durationMax {
				addReason("fault_duration_mismatch")
			}
		}
	}
	var overlap int64
	for _, ev := range raw {
		if ev.Phase != "" && ev.Phase != common.PhaseTimed {
			continue
		}
		if ev.SubmitTsMs >= stopMs && ev.SubmitTsMs <= startMs {
			overlap++
		}
	}
	if overlap == 0 {
		addReason("fault_overlap_tx_count_zero")
	}
}

func Write(opts Options, outPath string) (common.RunSummary, error) {
	summary, err := Compute(opts)
	if err != nil {
		return summary, err
	}
	data, err := json.MarshalIndent(summary, "", "  ")
	if err != nil {
		return summary, err
	}
	data = append(data, '\n')
	dir := filepath.Dir(outPath)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return summary, err
	}
	tmpPath := outPath + ".tmp"
	if err := os.WriteFile(tmpPath, data, 0o644); err != nil {
		return summary, err
	}
	if err := os.Rename(tmpPath, outPath); err != nil {
		return summary, err
	}
	return summary, nil
}
