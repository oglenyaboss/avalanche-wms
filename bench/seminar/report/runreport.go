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
	FaultOutPath             string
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
	var series []common.NodeMetricRow
	for _, row := range rows {
		if row.Role != "validator" && row.Role != "orderer" {
			continue
		}
		if row.Height == nil {
			continue
		}
		series = append(series, row)
	}
	if len(series) < 2 {
		return 0, false
	}
	sort.SliceStable(series, func(i, j int) bool { return series[i].TsMs < series[j].TsMs })
	if series[len(series)-1].TsMs == series[0].TsMs {
		return 0, false
	}
	var best int64
	var curMax int64
	var lastGrowthTs int64
	started := false
	for _, row := range series {
		h := *row.Height
		if !started {
			curMax = h
			lastGrowthTs = row.TsMs
			started = true
			continue
		}
		if h > curMax {
			if cand := row.TsMs - lastGrowthTs; cand > best {
				best = cand
			}
			curMax = h
			lastGrowthTs = row.TsMs
		}
	}
	if cand := series[len(series)-1].TsMs - lastGrowthTs; cand > best {
		best = cand
	}
	return best, true
}

func maxBlockStallMsWindowed(rows []common.NodeMetricRow, windowStartMs, windowEndMs int64) (int64, bool) {
	var series []common.NodeMetricRow
	for _, row := range rows {
		if row.Role != "validator" && row.Role != "orderer" {
			continue
		}
		if row.Height == nil {
			continue
		}
		series = append(series, row)
	}
	if len(series) < 2 {
		return 0, false
	}
	sort.SliceStable(series, func(i, j int) bool { return series[i].TsMs < series[j].TsMs })
	firstTs := series[0].TsMs
	lastTs := series[len(series)-1].TsMs
	if lastTs < windowStartMs || firstTs > windowEndMs {
		return 0, false
	}
	clip := func(startMs, endMs int64) int64 {
		s := startMs
		if s < windowStartMs {
			s = windowStartMs
		}
		e := endMs
		if e > windowEndMs {
			e = windowEndMs
		}
		if e > s {
			return e - s
		}
		return 0
	}
	var best int64
	var curMax int64
	var lastGrowthTs int64
	started := false
	grewInWindow := false
	for _, row := range series {
		h := *row.Height
		if !started {
			curMax = h
			lastGrowthTs = row.TsMs
			started = true
			continue
		}
		if h > curMax {
			if cand := clip(lastGrowthTs, row.TsMs); cand > best {
				best = cand
			}
			if row.TsMs >= windowStartMs && row.TsMs <= windowEndMs {
				grewInWindow = true
			}
			curMax = h
			lastGrowthTs = row.TsMs
		}
	}
	if cand := clip(lastGrowthTs, lastTs); cand > best {
		best = cand
	}
	if !grewInWindow {
		return clip(firstTs, lastTs), true
	}
	return best, true
}

func MaxBlockStallSecWindowed(rows []common.NodeMetricRow, windowStartMs, windowEndMs int64) *float64 {
	stallMs, ok := maxBlockStallMsWindowed(rows, windowStartMs, windowEndMs)
	if !ok {
		return nil
	}
	v := float64(stallMs) / 1000
	return &v
}

func validatorSeriesMeasurable(rows []common.NodeMetricRow, traceStartMs *int64, windowEndMs int64) bool {
	if traceStartMs != nil && windowEndMs > 0 {
		if MaxBlockStallSecWindowed(rows, *traceStartMs, windowEndMs) == nil {
			return false
		}
	} else if MaxBlockStallSec(rows) == nil {
		return false
	}
	if traceStartMs == nil {
		return true
	}
	var firstTs, lastTs int64
	found := false
	for _, row := range rows {
		if row.Role != "validator" && row.Role != "orderer" {
			continue
		}
		if !found || row.TsMs < firstTs {
			firstTs = row.TsMs
		}
		if !found || row.TsMs > lastTs {
			lastTs = row.TsMs
		}
		found = true
	}
	if !found {
		return false
	}
	if windowEndMs <= 0 {
		return true
	}
	return lastTs >= *traceStartMs && firstTs <= windowEndMs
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

func parseUintPtr(s string) (*uint64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, nil
	}
	v, err := strconv.ParseUint(s, 10, 64)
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
		netRx, err := parseUintPtr(field(rec, "net_rx_bytes"))
		if err != nil {
			return nil, fmt.Errorf("parse %s net_rx_bytes: %w", path, err)
		}
		netTx, err := parseUintPtr(field(rec, "net_tx_bytes"))
		if err != nil {
			return nil, fmt.Errorf("parse %s net_tx_bytes: %w", path, err)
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
			NetRxBytes:          netRx,
			NetTxBytes:          netTx,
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
	case "mech90":
		return 90000, true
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
	case "mech90":
		return 120
	case "smoke":
		return 30
	default:
		return 180
	}
}

type Result struct {
	Summary        common.RunSummary
	Fault          *common.FaultRecord
	OverlapTxCount int64
	HasFault       bool
}

func ComputeFaultOverlap(fault *common.FaultRecord, raw []common.RawEvent) int64 {
	if fault == nil || fault.ActualStopTsMs == nil || fault.ActualStartTsMs == nil {
		return 0
	}
	stopMs := *fault.ActualStopTsMs
	startMs := *fault.ActualStartTsMs
	var overlap int64
	for _, ev := range raw {
		if ev.Phase != "" && ev.Phase != common.PhaseTimed {
			continue
		}
		if ev.SubmitTsMs >= stopMs && ev.SubmitTsMs <= startMs {
			overlap++
		}
	}
	return overlap
}

const scheduleSkewMs = 1000

func eventTimelineValid(ev common.RawEvent, action common.TraceAction, traceStartMs *int64) bool {
	if ev.Status == "" {
		return false
	}
	switch ev.Status {
	case "applied", "rejected", "invalid_mvcc":
		if ev.SubmitTsMs <= 0 || ev.ObserveTsMs < ev.SubmitTsMs {
			return false
		}
	default:
		if ev.SubmitTsMs > 0 && ev.ObserveTsMs < ev.SubmitTsMs {
			return false
		}
	}
	if traceStartMs != nil {
		scheduledAt := *traceStartMs + action.ScheduledOffsetMs
		if ev.SubmitTsMs > 0 && ev.SubmitTsMs < scheduledAt-scheduleSkewMs {
			return false
		}
		if ev.ObserveTsMs > 0 && ev.ObserveTsMs < scheduledAt-scheduleSkewMs {
			return false
		}
	}
	return true
}

func classifyWindow(ev common.RawEvent, traceStartMs *int64, windowEndMs int64, fault *common.FaultRecord) string {
	anchor := ev.SubmitTsMs
	if anchor == 0 {
		anchor = ev.ObserveTsMs
	}
	if traceStartMs == nil {
		if ev.Window != "" && ev.Window != "timed" {
			return ev.Window
		}
		return "pre"
	}
	if fault != nil && fault.ActualStopTsMs != nil && fault.ActualStartTsMs != nil {
		stopMs := *fault.ActualStopTsMs
		startMs := *fault.ActualStartTsMs
		isKill2Window := fault.FaultType == "kill2" && fault.ResyncTsMs != nil
		postBoundaryMs := startMs
		if isKill2Window {
			postBoundaryMs = *fault.ResyncTsMs
		}
		switch {
		case anchor < stopMs:
			return "pre"
		case isKill2Window && anchor < postBoundaryMs:
			return "fault"
		case !isKill2Window && anchor <= postBoundaryMs:
			return "fault"
		case windowEndMs > 0 && anchor >= windowEndMs:
			return "drain"
		default:
			return "post"
		}
	}
	if windowEndMs > 0 && anchor >= windowEndMs {
		return "drain"
	}
	return "pre"
}

func kill2OutageWindow(fault *common.FaultRecord) (int64, int64, bool) {
	if fault == nil || fault.ActualStopTsMs == nil || fault.ActualStartTsMs == nil {
		return 0, 0, false
	}
	lo := *fault.ActualStopTsMs - 2000
	hi := *fault.ActualStartTsMs + 5000
	if fault.ResyncTsMs != nil {
		hi = *fault.ResyncTsMs + 5000
	}
	return lo, hi, true
}

func kill2TimelineExempt(ev common.RawEvent, action common.TraceAction, traceStartMs *int64, fault *common.FaultRecord, isKill2 bool) bool {
	if !isKill2 || traceStartMs == nil {
		return false
	}
	if ev.Status != "timeout" && ev.Status != "error" {
		return false
	}
	lo, hi, ok := kill2OutageWindow(fault)
	if !ok {
		return false
	}
	scheduled := *traceStartMs + action.ScheduledOffsetMs
	return scheduled >= lo && scheduled <= hi
}

func Compute(opts Options) (common.RunSummary, error) {
	result, err := ComputeDetailed(opts)
	return result.Summary, err
}

func ComputeDetailed(opts Options) (Result, error) {
	var reasons []string
	addReason := func(reason string) {
		for _, existing := range reasons {
			if existing == reason {
				return
			}
		}
		reasons = append(reasons, reason)
	}

	trace, traceErr := readTraceActions(opts.TracePath)
	if traceErr != nil {
		if os.IsNotExist(traceErr) {
			addReason("missing_trace")
		} else {
			addReason("invalid_trace")
		}
		trace = nil
	}
	raw, rawErr := readRawEvents(opts.RawPath)
	if rawErr != nil {
		if os.IsNotExist(rawErr) {
			addReason("missing_raw_events")
		} else {
			addReason("invalid_raw_events")
		}
		raw = nil
	} else if len(raw) == 0 {
		addReason("empty_raw_events")
	}
	manifest, manifestErr := readManifest(opts.ManifestPath)
	manifestPresent := manifestErr == nil
	if manifestErr != nil {
		if os.IsNotExist(manifestErr) {
			addReason("missing_manifest")
		} else {
			addReason("invalid_manifest")
		}
		manifest = common.RunManifest{}
	}
	var metricRows []common.NodeMetricRow
	metricsMissing := opts.MetricsPath == ""
	if opts.MetricsPath != "" {
		if rows, rerr := readNodeMetrics(opts.MetricsPath); rerr == nil {
			metricRows = rows
		} else if os.IsNotExist(rerr) {
			metricsMissing = true
		} else {
			metricsMissing = true
			addReason("invalid_node_metrics")
		}
	}
	var fault *common.FaultRecord
	if opts.FaultPath != "" {
		data, ferr := os.ReadFile(opts.FaultPath)
		if ferr == nil {
			var fr common.FaultRecord
			if uerr := json.Unmarshal(data, &fr); uerr != nil {
				addReason("invalid_fault_record")
			} else {
				fault = &fr
			}
		} else if !os.IsNotExist(ferr) {
			addReason("invalid_fault_record")
		}
	}
	if fault == nil {
		fault = manifest.Fault
	}

	faultTypeEarly := ""
	if fault != nil {
		faultTypeEarly = fault.FaultType
	}
	modeKill2 := manifest.Mode == "kill2"
	faultKill2 := faultTypeEarly == "kill2"
	isKill2 := modeKill2 && faultKill2
	if modeKill2 != faultKill2 {
		addReason("kill2_mode_fault_mismatch")
	}
	isKill1 := !isKill2 && (manifest.Mode == "kill1" || faultTypeEarly == "kill1" || opts.ExpectedFaultOffsetSec > 0 || opts.ExpectedFaultDurationSec > 0)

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
	var windowEndMs int64
	if manifest.TraceStartTsMs != nil {
		windowEndMs = *manifest.TraceStartTsMs + durationMs
	}

	summary := common.RunSummary{
		SchemaVersion:   common.SchemaVersion,
		Profile:         manifest.Profile,
		Mode:            manifest.Mode,
		Repeat:          manifest.Repeat,
		DrainCutoffSec:  drainCutoffSec,
		WindowBreakdown: map[string]common.WindowBreakdownEntry{},
	}

	if manifestPresent && manifest.StageStatus != common.StageOK {
		addReason("stage_status_not_ok")
	}
	if traceErr == nil && len(trace) == 0 {
		addReason("empty_trace")
	}
	traceByID := map[string]common.TraceAction{}
	timedTraceByID := map[string]common.TraceAction{}
	for _, action := range trace {
		if _, dup := traceByID[action.ActionID]; dup {
			addReason("duplicate_trace_action_ids")
		}
		traceByID[action.ActionID] = action
		if action.Phase == "" || action.Phase == common.PhaseTimed {
			timedTraceByID[action.ActionID] = action
		}
	}

	if manifestPresent && manifest.ExpectedTimedActions > 0 {
		summary.ExpectedActions = manifest.ExpectedTimedActions
		if manifest.ExpectedTimedActions != len(timedTraceByID) && len(timedTraceByID) > 0 {
			addReason("expected_timed_actions_mismatch")
		}
		if len(timedTraceByID) == 0 && traceErr == nil {
			addReason("expected_timed_actions_mismatch")
		}
	} else {
		addReason("invalid_expected_timed_actions")
		summary.ExpectedActions = len(timedTraceByID)
	}

	rawTimedCountByID := map[string]int{}
	submittedIDs := map[string]bool{}
	for _, ev := range raw {
		if ev.Phase == "" || ev.Phase == common.PhaseTimed {
			rawTimedCountByID[ev.ActionID]++
		}
	}
	missing := false
	for id := range timedTraceByID {
		if rawTimedCountByID[id] == 0 {
			missing = true
			break
		}
	}
	if missing {
		addReason("missing_action_ids")
	}
	for _, count := range rawTimedCountByID {
		if count > 1 {
			addReason("duplicate_action_ids")
			break
		}
	}
	unknown := false
	for id := range rawTimedCountByID {
		if _, ok := timedTraceByID[id]; !ok {
			if _, inTrace := traceByID[id]; !inTrace {
				unknown = true
				break
			}
		}
	}
	if unknown {
		addReason("unknown_action_ids")
	}

	var submitSamples []float64
	var scheduleSamples []float64
	var maxObserveMs int64
	hasObserve := false
	for _, ev := range raw {
		action, inTimedTrace := timedTraceByID[ev.ActionID]
		_, inTrace := traceByID[ev.ActionID]
		if !inTimedTrace && !inTrace {
			continue
		}
		counted := false
		switch {
		case !inTimedTrace:
			addReason("non_timed_raw_events")
		case ev.Phase != "" && ev.Phase != common.PhaseTimed:
			addReason("non_timed_raw_events")
		case !eventTimelineValid(ev, action, manifest.TraceStartTsMs) && !kill2TimelineExempt(ev, action, manifest.TraceStartTsMs, fault, isKill2):
			addReason("invalid_event_timeline")
		default:
			counted = true
		}
		window := classifyWindow(ev, manifest.TraceStartTsMs, windowEndMs, fault)
		entry := summary.WindowBreakdown[window]
		if counted {
			statusBucket(&entry, ev.Status)
			if ev.SubmitTsMs > 0 {
				submittedIDs[ev.ActionID] = true
			}
			switch ev.Status {
			case "applied":
				summary.Applied++
				submitSamples = append(submitSamples, float64(ev.ObserveTsMs-ev.SubmitTsMs))
				if manifest.TraceStartTsMs != nil {
					scheduled := *manifest.TraceStartTsMs + action.ScheduledOffsetMs
					scheduleSamples = append(scheduleSamples, float64(ev.ObserveTsMs-scheduled))
					if ev.SubmitTsMs < scheduled {
						summary.ScheduleSkewCount++
					}
				}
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
			if (ev.Status == "applied" || ev.Status == "rejected" || ev.Status == "invalid_mvcc") && ev.ObserveTsMs > 0 {
				if !hasObserve || ev.ObserveTsMs > maxObserveMs {
					maxObserveMs = ev.ObserveTsMs
					hasObserve = true
				}
			}
		} else {
			statusBucket(&entry, "error")
			summary.Errors++
		}
		summary.WindowBreakdown[window] = entry
	}
	summary.UniqueSubmitted = len(submittedIDs)
	if !isKill2 && summary.Applied != summary.ExpectedActions {
		addReason("applied_count_mismatch")
	}
	summary.LatencySubmitToObserveMs = percentilesOf(submitSamples)
	summary.LatencyScheduleToObserveMs = percentilesOf(scheduleSamples)

	if isKill1 || isKill2 {
		postApplied := int64(summary.WindowBreakdown["post"].Applied)
		summary.PostRecoveryApplied = &postApplied
	}
	if isKill2 {
		totalTimedRaw := 0
		for _, count := range rawTimedCountByID {
			totalTimedRaw += count
		}
		if summary.ExpectedActions > 0 && totalTimedRaw != summary.ExpectedActions {
			addReason("kill2_total_events_mismatch")
		}
		if summary.WindowBreakdown["pre"].Applied == 0 {
			addReason("kill2_pre_applied_zero")
		}
		if summary.WindowBreakdown["post"].Applied == 0 {
			addReason("kill2_post_applied_zero")
		}
		var lost int64
		if lo, hi, ok := kill2OutageWindow(fault); ok && manifest.TraceStartTsMs != nil {
			for _, ev := range raw {
				action, inTimed := timedTraceByID[ev.ActionID]
				if !inTimed {
					continue
				}
				if ev.Phase != "" && ev.Phase != common.PhaseTimed {
					continue
				}
				if ev.Status == "applied" {
					continue
				}
				scheduled := *manifest.TraceStartTsMs + action.ScheduledOffsetMs
				switch {
				case scheduled < lo:
					addReason("kill2_pre_outage_errors")
				case scheduled > hi:
					addReason("kill2_post_outage_errors")
				default:
					lost++
				}
			}
		}
		summary.OutageLostCount = &lost
		delta, stall, observed, qualified := kill2OutageMetrics(metricRows, raw, fault)
		if observed != nil {
			summary.ObservedInOutageCount = observed
		}
		if qualified {
			summary.OutageHeightDelta = delta
			summary.OutageStallObserved = stall
		} else if fault != nil && fault.ActualStopTsMs != nil && fault.ActualStartTsMs != nil {
			addReason("insufficient_outage_samples")
		}
	}

	if manifest.TraceStartTsMs == nil {
		addReason("missing_trace_start_ts_ms")
	} else if hasObserve {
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
		if manifest.TraceStartTsMs != nil && windowEndMs > 0 {
			summary.MaxBlockStallSec = MaxBlockStallSecWindowed(metricRows, *manifest.TraceStartTsMs, windowEndMs)
		} else {
			summary.MaxBlockStallSec = MaxBlockStallSec(metricRows)
		}
		if !validatorSeriesMeasurable(metricRows, manifest.TraceStartTsMs, windowEndMs) {
			summary.MaxBlockStallSec = nil
			addReason("missing_validator_metrics")
		}
	}
	intervalStart, intervalEnd := pollsInterval(metricRows, manifest, fault, durationMs)
	summary.PollsPerBlock = pollsPerBlock(metricRows, intervalStart, intervalEnd)

	expectedOffset := opts.ExpectedFaultOffsetSec
	expectedDuration := opts.ExpectedFaultDurationSec
	overlap := ComputeFaultOverlap(fault, raw)
	if isKill1 || isKill2 {
		if expectedOffset <= 0 && expectedDuration <= 0 {
			switch preset {
			case "full":
				expectedOffset, expectedDuration = 60, 60
			case "mech90":
				expectedOffset, expectedDuration = 30, 30
			case "smoke":
				expectedOffset, expectedDuration = 6, 6
			}
		}
		if isKill2 {
			kill2Overlap := overlap
			if fault != nil && fault.ActualStopTsMs != nil && fault.ActualStartTsMs != nil && manifest.TraceStartTsMs != nil {
				var planned int64
				for _, action := range timedTraceByID {
					scheduled := *manifest.TraceStartTsMs + action.ScheduledOffsetMs
					if scheduled >= *fault.ActualStopTsMs && scheduled <= *fault.ActualStartTsMs {
						planned++
					}
				}
				if planned > kill2Overlap {
					kill2Overlap = planned
				}
			}
			checkKill2Fault(fault, manifest, kill2Overlap, expectedOffset, expectedDuration, opts, addReason)
		}
		if isKill1 {
			checkKill1Fault(fault, manifest, overlap, expectedOffset, expectedDuration, opts, addReason)
		}
	}

	summary.InvalidReasons = reasons
	if summary.InvalidReasons == nil {
		summary.InvalidReasons = []string{}
	}
	summary.Valid = len(summary.InvalidReasons) == 0

	result := Result{
		Summary:        summary,
		OverlapTxCount: overlap,
		HasFault:       fault != nil,
	}
	if fault != nil {
		faultCopy := *fault
		faultCopy.OverlapTxCount = &overlap
		result.Fault = &faultCopy
	}
	return result, nil
}

func pollsInterval(rows []common.NodeMetricRow, manifest common.RunManifest, fault *common.FaultRecord, durationMs int64) (int64, int64) {
	if fault != nil && fault.ActualStopTsMs != nil && fault.ActualStartTsMs != nil {
		return *fault.ActualStopTsMs, *fault.ActualStartTsMs
	}
	if manifest.TraceStartTsMs != nil {
		return *manifest.TraceStartTsMs, *manifest.TraceStartTsMs + durationMs
	}
	if len(rows) == 0 {
		return 0, 0
	}
	lo, hi := rows[0].TsMs, rows[0].TsMs
	for _, row := range rows {
		if row.TsMs < lo {
			lo = row.TsMs
		}
		if row.TsMs > hi {
			hi = row.TsMs
		}
	}
	return lo, hi
}

func pollsPerBlock(rows []common.NodeMetricRow, intervalStartMs, intervalEndMs int64) *float64 {
	type candidate struct {
		rows          []common.NodeMetricRow
		acceptedDelta int64
		pollsDelta    int64
	}
	byNode := map[string][]common.NodeMetricRow{}
	for _, row := range rows {
		if row.Role != "validator" && row.Role != "orderer" {
			continue
		}
		if row.PollsTotal == nil || row.AcceptedBlocksTotal == nil {
			continue
		}
		if intervalEndMs > 0 && (row.TsMs < intervalStartMs || row.TsMs > intervalEndMs) {
			continue
		}
		key := row.Role + "|" + row.NodeID
		byNode[key] = append(byNode[key], row)
	}
	var best *candidate
	for _, series := range byNode {
		if len(series) == 0 {
			continue
		}
		sort.SliceStable(series, func(i, j int) bool { return series[i].TsMs < series[j].TsMs })
		first := series[0]
		last := series[len(series)-1]
		cand := &candidate{
			rows:          series,
			acceptedDelta: *last.AcceptedBlocksTotal - *first.AcceptedBlocksTotal,
			pollsDelta:    *last.PollsTotal - *first.PollsTotal,
		}
		if best == nil || len(cand.rows) > len(best.rows) || (len(cand.rows) == len(best.rows) && cand.acceptedDelta > best.acceptedDelta) {
			best = cand
		}
	}
	if best == nil || best.acceptedDelta <= 0 {
		return nil
	}
	v := float64(best.pollsDelta) / float64(best.acceptedDelta)
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return nil
	}
	return &v
}

func kill2OutageMetrics(rows []common.NodeMetricRow, raw []common.RawEvent, fault *common.FaultRecord) (*int64, *bool, *int64, bool) {
	if fault == nil || fault.ActualStopTsMs == nil || fault.ActualStartTsMs == nil {
		return nil, nil, nil, false
	}
	stopMs := *fault.ActualStopTsMs
	startMs := *fault.ActualStartTsMs
	var observed int64
	for _, ev := range raw {
		if ev.Phase != "" && ev.Phase != common.PhaseTimed {
			continue
		}
		if ev.ObserveTsMs >= stopMs && ev.ObserveTsMs <= startMs {
			observed++
		}
	}
	observedPtr := observed
	targets := map[string]bool{}
	for _, node := range fault.TargetNodes {
		targets[node] = true
	}
	byNode := map[string][]common.NodeMetricRow{}
	for _, row := range rows {
		if row.Role != "validator" && row.Role != "orderer" {
			continue
		}
		if targets[row.NodeID] {
			continue
		}
		if !row.HealthOK || row.Height == nil {
			continue
		}
		if row.TsMs < stopMs || row.TsMs > startMs {
			continue
		}
		byNode[row.NodeID] = append(byNode[row.NodeID], row)
	}
	var bestDelta int64
	qualified := false
	for _, series := range byNode {
		if len(series) < 2 {
			continue
		}
		sort.SliceStable(series, func(i, j int) bool { return series[i].TsMs < series[j].TsMs })
		first := series[0]
		last := series[len(series)-1]
		if last.TsMs <= first.TsMs {
			continue
		}
		delta := *last.Height - *first.Height
		if !qualified || delta > bestDelta {
			bestDelta = delta
		}
		qualified = true
	}
	if !qualified {
		return nil, nil, &observedPtr, false
	}
	stall := bestDelta <= 1
	return &bestDelta, &stall, &observedPtr, true
}

func checkKill2Fault(fault *common.FaultRecord, manifest common.RunManifest, overlap int64, expectedOffsetSec, expectedDurationSec float64, opts Options, addReason func(string)) {
	if fault == nil {
		addReason("fault_record_missing")
		return
	}
	if len(fault.TargetNodes) != 2 {
		addReason("kill2_target_nodes_invalid")
	} else if fault.TargetNodes[0] == fault.TargetNodes[1] {
		addReason("kill2_target_nodes_duplicate")
	}
	if len(fault.RestartedNodes) != 1 {
		addReason("kill2_restarted_nodes_invalid")
	}
	if len(fault.KeptDownNodes) != 1 {
		addReason("kill2_kept_down_nodes_invalid")
	}
	if len(fault.TargetNodes) == 2 && len(fault.RestartedNodes) == 1 && len(fault.KeptDownNodes) == 1 {
		restarted := fault.RestartedNodes[0]
		keptDown := fault.KeptDownNodes[0]
		inTargets := func(node string) bool {
			return node == fault.TargetNodes[0] || node == fault.TargetNodes[1]
		}
		if restarted == keptDown || !inTargets(restarted) || !inTargets(keptDown) {
			addReason("kill2_target_partition_mismatch")
		}
	}
	if fault.KeptDownConfirmed == nil || !*fault.KeptDownConfirmed {
		addReason("kill2_kept_down_unconfirmed")
	}
	if len(fault.TargetErrors) > 0 {
		addReason("kill2_target_errors")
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
	if fault.ActualStopTsMs != nil && fault.ActualStartTsMs != nil && fault.ObservedLossTsMs != nil && fault.ResyncTsMs != nil {
		stopMs := *fault.ActualStopTsMs
		lossMs := *fault.ObservedLossTsMs
		startMs := *fault.ActualStartTsMs
		resyncMs := *fault.ResyncTsMs
		if !(stopMs <= lossMs && lossMs <= startMs && startMs <= resyncMs) {
			addReason("fault_timestamps_out_of_order")
		}
		if startMs <= stopMs {
			addReason("fault_overlap_zero")
		}
		if overlap == 0 {
			addReason("fault_overlap_tx_count_zero")
		}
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
}

func checkKill1Fault(fault *common.FaultRecord, manifest common.RunManifest, overlap int64, expectedOffsetSec, expectedDurationSec float64, opts Options, addReason func(string)) {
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
	if fault.ActualStopTsMs != nil && fault.ActualStartTsMs != nil {
		stopMs := *fault.ActualStopTsMs
		startMs := *fault.ActualStartTsMs
		if fault.ObservedLossTsMs != nil && (*fault.ObservedLossTsMs < stopMs || *fault.ObservedLossTsMs > startMs) {
			addReason("fault_loss_out_of_range")
		}
		if fault.ResyncTsMs != nil && *fault.ResyncTsMs < startMs {
			addReason("fault_resync_before_start")
		}
		if overlap == 0 {
			addReason("fault_overlap_tx_count_zero")
		}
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
}

func Write(opts Options, outPath string) (common.RunSummary, error) {
	result, err := ComputeDetailed(opts)
	if err != nil {
		return result.Summary, err
	}
	summary := result.Summary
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
	if opts.FaultOutPath != "" && result.Fault != nil {
		faultData, ferr := json.MarshalIndent(result.Fault, "", "  ")
		if ferr != nil {
			return summary, ferr
		}
		faultData = append(faultData, '\n')
		if ferr := writeFileAtomic(filepath.Dir(opts.FaultOutPath), opts.FaultOutPath, faultData); ferr != nil {
			return summary, ferr
		}
	}
	return summary, nil
}

func writeFileAtomic(dir, path string, data []byte) error {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmpPath := path + ".tmp"
	if err := os.WriteFile(tmpPath, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmpPath, path)
}
