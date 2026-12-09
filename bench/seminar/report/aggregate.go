package report

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"bench/seminar/common"
)

const (
	FabricStatusReady              = "ready"
	FabricStatusUnavailable        = "unavailable"
	FabricStatusSkippedByRequest   = "skipped_by_request"
	FabricStatusMeasurementFailed  = "measurement_failed"
	FabricStatusPartialInfraFailed = "partial_infra_failed"
	FabricStatusIncomplete         = "incomplete"
)

var presetProfiles = []string{
	"avalanche-snow32",
	"avalanche-snow43",
	"besu-qbft",
	"fabric-raft",
	"fabric-smartbft",
}

var presetModes = []string{"baseline", "rtt50", "slow200", "kill1"}

func NormalizeProfile(profile string) string {
	p := strings.ToLower(strings.TrimSpace(profile))
	switch {
	case strings.Contains(p, "smartbft"):
		return "fabric-smartbft"
	case strings.Contains(p, "snow32"):
		return "avalanche-snow32"
	case strings.Contains(p, "snow43"):
		return "avalanche-snow43"
	case strings.Contains(p, "besu"):
		return "besu-qbft"
	case strings.Contains(p, "raft"):
		return "fabric-raft"
	default:
		return p
	}
}

func IsFabricProfile(profile string) bool {
	return strings.HasPrefix(NormalizeProfile(profile), "fabric-")
}

func profileOrder(profile string) int {
	for i, p := range presetProfiles {
		if p == profile {
			return i
		}
	}
	return len(presetProfiles)
}

func modeOrder(mode string) int {
	for i, m := range presetModes {
		if m == mode {
			return i
		}
	}
	return len(presetModes)
}

func sortCellRefs(cells []CellRef) {
	sort.Slice(cells, func(i, j int) bool {
		if profileOrder(cells[i].Profile) != profileOrder(cells[j].Profile) {
			return profileOrder(cells[i].Profile) < profileOrder(cells[j].Profile)
		}
		if cells[i].Profile != cells[j].Profile {
			return cells[i].Profile < cells[j].Profile
		}
		if modeOrder(cells[i].Mode) != modeOrder(cells[j].Mode) {
			return modeOrder(cells[i].Mode) < modeOrder(cells[j].Mode)
		}
		if cells[i].Mode != cells[j].Mode {
			return cells[i].Mode < cells[j].Mode
		}
		return cells[i].Repeat < cells[j].Repeat
	})
}

type CellRef struct {
	Profile string `json:"profile"`
	Mode    string `json:"mode"`
	Repeat  int    `json:"repeat"`
}

func (c CellRef) Key() string {
	return c.Profile + "|" + c.Mode + "|" + strconv.Itoa(c.Repeat)
}

func (c CellRef) String() string {
	return fmt.Sprintf("%s/%s/rep-%d", c.Profile, c.Mode, c.Repeat)
}

func isSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	for _, ch := range s {
		if (ch < '0' || ch > '9') && (ch < 'a' || ch > 'f') {
			return false
		}
	}
	return true
}

type RunPlan struct {
	SchemaVersion        string    `json:"schema_version"`
	Preset               string    `json:"preset"`
	ExpectedRepeats      int       `json:"expected_repeats"`
	ExpectedTimedActions int       `json:"expected_timed_actions"`
	FaultOffsetSec       float64   `json:"fault_offset_sec"`
	FaultDurationSec     float64   `json:"fault_duration_sec"`
	TraceSha256          string    `json:"trace_sha256"`
	WarmupSha256         string    `json:"warmup_sha256"`
	FabricInitialStatus  string    `json:"fabric_initial_status"`
	FabricInitialReason  string    `json:"fabric_initial_reason"`
	Cells                []CellRef `json:"cells"`
}

func LoadRunPlan(path string) (*RunPlan, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var plan RunPlan
	if err := json.Unmarshal(data, &plan); err != nil {
		return nil, fmt.Errorf("parse %s: %w", path, err)
	}
	if err := plan.Validate(); err != nil {
		return nil, err
	}
	return &plan, nil
}

func (p *RunPlan) Validate() error {
	canonicalActions := map[string]int{"full": 720, "smoke": 80}
	canonicalFault := map[string]float64{"full": 60, "smoke": 6}
	wantActions, ok := canonicalActions[p.Preset]
	if !ok {
		return fmt.Errorf("run-plan: preset %q must be full|smoke", p.Preset)
	}
	wantFault := canonicalFault[p.Preset]
	if p.ExpectedTimedActions != wantActions {
		return fmt.Errorf("run-plan: preset %s requires expected_timed_actions=%d, got %d", p.Preset, wantActions, p.ExpectedTimedActions)
	}
	if p.FaultOffsetSec != wantFault || p.FaultDurationSec != wantFault {
		return fmt.Errorf("run-plan: preset %s requires fault offset/duration=%v/%v, got %v/%v", p.Preset, wantFault, wantFault, p.FaultOffsetSec, p.FaultDurationSec)
	}
	if p.ExpectedRepeats < 1 {
		return fmt.Errorf("run-plan: expected_repeats must be >= 1")
	}
	if !isSHA256Hex(p.TraceSha256) {
		return fmt.Errorf("run-plan: trace_sha256 must be 64 lowercase hex chars")
	}
	if !isSHA256Hex(p.WarmupSha256) {
		return fmt.Errorf("run-plan: warmup_sha256 must be 64 lowercase hex chars")
	}
	switch p.FabricInitialStatus {
	case FabricStatusReady, FabricStatusUnavailable, FabricStatusSkippedByRequest:
	default:
		return fmt.Errorf("run-plan: fabric_initial_status %q must be ready|unavailable|skipped_by_request", p.FabricInitialStatus)
	}
	seen := map[string]bool{}
	for i := range p.Cells {
		p.Cells[i].Profile = NormalizeProfile(p.Cells[i].Profile)
		p.Cells[i].Mode = strings.TrimSpace(p.Cells[i].Mode)
		if p.Cells[i].Profile == "" || p.Cells[i].Mode == "" || p.Cells[i].Repeat < 1 {
			return fmt.Errorf("run-plan: invalid cell %+v", p.Cells[i])
		}
		key := p.Cells[i].Key()
		if seen[key] {
			return fmt.Errorf("run-plan: duplicate cell %s", key)
		}
		seen[key] = true
	}
	if len(p.Cells) == 0 {
		return fmt.Errorf("run-plan: cells must not be empty")
	}
	// Canonical coverage is required independently of the supplied list:
	// exactly the preset profiles x modes x repeats 1..expected_repeats.
	// Fabric profiles are frozen only when fabric_initial_status == ready;
	// plan cells for fabric under unavailable/skipped are rejected, never
	// silently filtered.
	profiles := []string{"avalanche-snow32", "avalanche-snow43", "besu-qbft"}
	if p.FabricInitialStatus == FabricStatusReady {
		profiles = append(profiles, "fabric-raft", "fabric-smartbft")
	}
	var expected []CellRef
	for _, profile := range profiles {
		for _, mode := range presetModes {
			for repeat := 1; repeat <= p.ExpectedRepeats; repeat++ {
				expected = append(expected, CellRef{Profile: profile, Mode: mode, Repeat: repeat})
			}
		}
	}
	for _, want := range expected {
		if !seen[want.Key()] {
			return fmt.Errorf("run-plan: missing canonical cell %s (preset=%s repeats=%d fabric_initial_status=%s)", want.String(), p.Preset, p.ExpectedRepeats, p.FabricInitialStatus)
		}
	}
	if len(p.Cells) != len(expected) {
		wanted := map[string]bool{}
		for _, want := range expected {
			wanted[want.Key()] = true
		}
		for _, c := range p.Cells {
			if !wanted[c.Key()] {
				return fmt.Errorf("run-plan: unexpected cell %s outside canonical coverage", c.String())
			}
		}
		return fmt.Errorf("run-plan: %d cells, canonical coverage requires %d", len(p.Cells), len(expected))
	}
	return nil
}

func (p *RunPlan) CellSet() map[string]CellRef {
	set := map[string]CellRef{}
	for _, c := range p.Cells {
		set[c.Key()] = c
	}
	return set
}

type InvalidCell struct {
	Profile     string   `json:"profile"`
	Mode        string   `json:"mode"`
	Repeat      int      `json:"repeat"`
	StageStatus string   `json:"stage_status"`
	Valid       bool     `json:"valid"`
	Reasons     []string `json:"reasons"`
}

func (c CellRef) invalid(stage string, valid bool, reasons []string) InvalidCell {
	if reasons == nil {
		reasons = []string{}
	}
	sort.Strings(reasons)
	return InvalidCell{Profile: c.Profile, Mode: c.Mode, Repeat: c.Repeat, StageStatus: stage, Valid: valid, Reasons: reasons}
}

type MetricStats struct {
	Median *float64   `json:"median"`
	Min    *float64   `json:"min"`
	Max    *float64   `json:"max"`
	Values []*float64 `json:"values"`
}

func statsFromValues(values []*float64, complete bool) MetricStats {
	out := MetricStats{Values: values}
	if out.Values == nil {
		out.Values = []*float64{}
	}
	if !complete {
		return out
	}
	var present []float64
	for _, v := range values {
		if v != nil {
			present = append(present, *v)
		}
	}
	if len(present) == 0 {
		return out
	}
	sort.Float64s(present)
	med := medianSorted(present)
	min := present[0]
	max := present[len(present)-1]
	out.Median = &med
	out.Min = &min
	out.Max = &max
	return out
}

func medianSorted(sorted []float64) float64 {
	n := len(sorted)
	if n%2 == 1 {
		return sorted[n/2]
	}
	return (sorted[n/2-1] + sorted[n/2]) / 2
}

type LatencyStats struct {
	P50 MetricStats `json:"p50"`
	P95 MetricStats `json:"p95"`
	P99 MetricStats `json:"p99"`
}

type RepeatResult struct {
	Repeat                     int                 `json:"repeat"`
	Valid                      bool                `json:"valid"`
	StageStatus                string              `json:"stage_status"`
	LatencySubmitToObserveMs   *common.Percentiles `json:"latency_submit_to_observe_ms"`
	LatencyScheduleToObserveMs *common.Percentiles `json:"latency_schedule_to_observe_ms"`
	MaxBlockStallSec           *float64            `json:"max_block_stall_sec"`
	DrainSec                   *float64            `json:"drain_sec"`
	PollsPerBlock              *float64            `json:"polls_per_block"`
}

type PairAggregate struct {
	Profile             string         `json:"profile"`
	Mode                string         `json:"mode"`
	ExpectedRepeats     int            `json:"expected_repeats"`
	ValidRepeats        []int          `json:"valid_repeats"`
	Complete            bool           `json:"complete"`
	Repeats             []RepeatResult `json:"repeats"`
	SubmitToObserveMs   LatencyStats   `json:"submit_to_observe_ms"`
	ScheduleToObserveMs LatencyStats   `json:"schedule_to_observe_ms"`
	MaxBlockStallSec    MetricStats    `json:"max_block_stall_sec"`
	DrainSec            MetricStats    `json:"drain_sec"`
	PollsPerBlock       MetricStats    `json:"polls_per_block"`
	FaultType           string         `json:"fault_type,omitempty"`
}

type AggregateSummary struct {
	SchemaVersion        string                  `json:"schema_version"`
	Preset               string                  `json:"preset"`
	ExpectedRepeats      int                     `json:"expected_repeats"`
	ExpectedTimedActions int                     `json:"expected_timed_actions"`
	FaultOffsetSec       float64                 `json:"fault_offset_sec"`
	FaultDurationSec     float64                 `json:"fault_duration_sec"`
	TraceSha256          string                  `json:"trace_sha256"`
	WarmupSha256         string                  `json:"warmup_sha256"`
	FabricInitialStatus  string                  `json:"fabric_initial_status"`
	FabricInitialReason  string                  `json:"fabric_initial_reason"`
	FabricStatus         string                  `json:"fabric_status"`
	FabricReason         string                  `json:"fabric_reason"`
	MatrixComplete       bool                    `json:"matrix_complete"`
	MissingCells         []CellRef               `json:"missing_cells"`
	InvalidCells         []InvalidCell           `json:"invalid_cells"`
	PlanMismatchCells    []CellRef               `json:"plan_mismatch_cells"`
	Pairs                []PairAggregate         `json:"pairs"`
	Profiles             map[string]ProfileModes `json:"profiles"`
}

// ProfileModeRef references one entry of Pairs by index; metrics stay only
// in pairs[] (contract for #125), profiles references it for #124 lookup.
type ProfileModeRef struct {
	PairIndex    int   `json:"pair_index"`
	Complete     bool  `json:"complete"`
	ValidRepeats []int `json:"valid_repeats"`
}

type ProfileModes struct {
	Modes map[string]ProfileModeRef `json:"modes"`
}

type RawDigestEntry struct {
	Profile         string  `json:"profile"`
	Mode            string  `json:"mode"`
	Repeat          int     `json:"repeat"`
	RawEventsSha256 *string `json:"raw_events_sha256"`
	RawEventsBytes  *int64  `json:"raw_events_bytes"`
	Source          string  `json:"source"`
}

type RawDigests struct {
	SchemaVersion string           `json:"schema_version"`
	Cells         []RawDigestEntry `json:"cells"`
}

type AggregateOptions struct {
	PlanPath     string
	RunsDir      string
	OutDir       string
	ArchiveDir   string
	MaxTrackedKB int
}

type discoveredCell struct {
	ref            CellRef
	dir            string
	manifest       *common.RunManifest
	summary        *common.RunSummary
	stageStatus    string
	effectiveValid bool
	reasons        []string
	planMismatch   bool
}

func addReason(reasons []string, r string) []string {
	for _, existing := range reasons {
		if existing == r {
			return reasons
		}
	}
	return append(reasons, r)
}

var planMismatchReasons = map[string]bool{
	"preset_mismatch":                 true,
	"expected_timed_actions_mismatch": true,
	"trace_sha256_mismatch":           true,
	"warmup_sha256_mismatch":          true,
	"fault_offset_mismatch":           true,
	"fault_duration_mismatch":         true,
	"cell_not_in_plan":                true,
	"duplicate_cell":                  true,
}

func discoverCells(runsDir string, plan *RunPlan) (map[string]*discoveredCell, []*discoveredCell, error) {
	info, err := os.Stat(runsDir)
	if err != nil {
		return nil, nil, err
	}
	if !info.IsDir() {
		return nil, nil, fmt.Errorf("runs-dir %s is not a directory", runsDir)
	}
	var cellDirs []string
	err = filepath.WalkDir(runsDir, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if !d.IsDir() {
			return nil
		}
		if d.Name() == "attempts" {
			return filepath.SkipDir
		}
		hasManifest := fileExists(filepath.Join(path, "manifest.json"))
		hasSummary := fileExists(filepath.Join(path, "run-summary.json"))
		if hasManifest || hasSummary {
			cellDirs = append(cellDirs, path)
			return filepath.SkipDir
		}
		return nil
	})
	if err != nil {
		return nil, nil, err
	}
	sort.Strings(cellDirs)
	planSet := plan.CellSet()
	byKey := map[string]*discoveredCell{}
	var ordered []*discoveredCell
	for _, dir := range cellDirs {
		cell := &discoveredCell{dir: dir}
		var manifest *common.RunManifest
		if fileExists(filepath.Join(dir, "manifest.json")) {
			m, rerr := readManifestFile(filepath.Join(dir, "manifest.json"))
			if rerr != nil {
				cell.reasons = addReason(cell.reasons, "manifest_parse_error")
			} else {
				m.Profile = NormalizeProfile(m.Profile)
				manifest = &m
				cell.manifest = manifest
				cell.stageStatus = m.StageStatus
			}
		} else {
			cell.reasons = addReason(cell.reasons, "missing_manifest")
		}
		var summary *common.RunSummary
		if fileExists(filepath.Join(dir, "run-summary.json")) {
			s, rerr := readSummaryFile(filepath.Join(dir, "run-summary.json"))
			if rerr != nil {
				cell.reasons = addReason(cell.reasons, "run_summary_parse_error")
			} else {
				s.Profile = NormalizeProfile(s.Profile)
				summary = &s
				cell.summary = summary
			}
		} else {
			cell.reasons = addReason(cell.reasons, "missing_run_summary")
		}
		if manifest != nil {
			cell.ref = CellRef{Profile: manifest.Profile, Mode: manifest.Mode, Repeat: manifest.Repeat}
		} else if summary != nil {
			cell.ref = CellRef{Profile: summary.Profile, Mode: summary.Mode, Repeat: summary.Repeat}
		} else {
			return nil, nil, fmt.Errorf("cannot determine cell identity for %s", dir)
		}
		if manifest != nil && summary != nil {
			if manifest.Profile != summary.Profile || manifest.Mode != summary.Mode || manifest.Repeat != summary.Repeat {
				cell.reasons = addReason(cell.reasons, "identity_mismatch")
			}
		}
		if _, ok := planSet[cell.ref.Key()]; !ok {
			cell.reasons = addReason(cell.reasons, "cell_not_in_plan")
		}
		if _, dup := byKey[cell.ref.Key()]; !dup {
			byKey[cell.ref.Key()] = cell
		}
		ordered = append(ordered, cell)
	}
	// Duplicate evidence for one logical cell invalidates every copy before
	// pair/matrix computation; the first directory must not supply a median.
	counts := map[string]int{}
	for _, cell := range ordered {
		counts[cell.ref.Key()]++
	}
	for _, cell := range ordered {
		if counts[cell.ref.Key()] > 1 {
			cell.reasons = addReason(cell.reasons, "duplicate_cell")
		}
		evaluateCell(cell, plan)
	}
	return byKey, ordered, nil
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func readManifestFile(path string) (common.RunManifest, error) {
	var m common.RunManifest
	data, err := os.ReadFile(path)
	if err != nil {
		return m, err
	}
	if err := json.Unmarshal(data, &m); err != nil {
		return m, fmt.Errorf("parse %s: %w", path, err)
	}
	return m, nil
}

func readSummaryFile(path string) (common.RunSummary, error) {
	var s common.RunSummary
	data, err := os.ReadFile(path)
	if err != nil {
		return s, err
	}
	if err := json.Unmarshal(data, &s); err != nil {
		return s, fmt.Errorf("parse %s: %w", path, err)
	}
	return s, nil
}

func percentilesComplete(p *common.Percentiles) bool {
	return p != nil && p.P50 != nil && p.P95 != nil && p.P99 != nil
}

func evaluateCell(cell *discoveredCell, plan *RunPlan) {
	m := cell.manifest
	s := cell.summary
	if m != nil {
		if m.Preset != "" && m.Preset != plan.Preset {
			cell.reasons = addReason(cell.reasons, "preset_mismatch")
		}
		if m.Preset == "" {
			cell.reasons = addReason(cell.reasons, "preset_mismatch")
		}
		if m.ExpectedTimedActions != plan.ExpectedTimedActions {
			cell.reasons = addReason(cell.reasons, "expected_timed_actions_mismatch")
		}
		if m.TraceSha256 != plan.TraceSha256 {
			cell.reasons = addReason(cell.reasons, "trace_sha256_mismatch")
		}
		if m.WarmupSha256 != plan.WarmupSha256 {
			cell.reasons = addReason(cell.reasons, "warmup_sha256_mismatch")
		}
		if m.StageStatus != common.StageOK {
			cell.reasons = addReason(cell.reasons, "stage_status_not_ok")
			if m.StageReason != "" {
				cell.reasons = addReason(cell.reasons, "stage_reason:"+m.StageReason)
			}
		}
		if m.Mode == "kill1" {
			// A claimed kill1 measurement must carry the fault evidence needed
			// to verify offset and duration; absence invalidates the cell.
			if m.Fault == nil {
				cell.reasons = addReason(cell.reasons, "fault_record_missing")
			} else {
				f := m.Fault
				if m.TraceStartTsMs == nil {
					cell.reasons = addReason(cell.reasons, "missing_trace_start_ts_ms")
				}
				if f.ActualStopTsMs == nil {
					cell.reasons = addReason(cell.reasons, "fault_stop_missing")
				}
				if f.ActualStartTsMs == nil {
					cell.reasons = addReason(cell.reasons, "fault_start_missing")
				}
				if f.ObservedLossTsMs == nil {
					cell.reasons = addReason(cell.reasons, "fault_observed_loss_missing")
				}
				if f.ResyncTsMs == nil {
					cell.reasons = addReason(cell.reasons, "fault_resync_missing")
				}
				if m.TraceStartTsMs != nil && f.ActualStopTsMs != nil && f.ActualStartTsMs != nil {
					tol, dmin, dmax := TolerancesFor(plan.FaultOffsetSec, plan.FaultDurationSec)
					actualOffset := float64(*f.ActualStopTsMs-*m.TraceStartTsMs) / 1000
					if plan.FaultOffsetSec > 0 && math.Abs(actualOffset-plan.FaultOffsetSec) > tol {
						cell.reasons = addReason(cell.reasons, "fault_offset_mismatch")
					}
					actualDuration := float64(*f.ActualStartTsMs-*f.ActualStopTsMs) / 1000
					if plan.FaultDurationSec > 0 && (actualDuration < dmin || actualDuration > dmax) {
						cell.reasons = addReason(cell.reasons, "fault_duration_mismatch")
					}
				}
			}
		}
	}
	if s != nil {
		if s.ExpectedActions != plan.ExpectedTimedActions {
			cell.reasons = addReason(cell.reasons, "expected_timed_actions_mismatch")
		}
		if s.Valid {
			// Compact invariants of the producer validity rule: a summary
			// claiming valid must carry no invalid reasons, must have applied
			// every expected action, and must carry latency percentiles.
			if len(s.InvalidReasons) > 0 {
				cell.reasons = addReason(cell.reasons, "summary_valid_with_invalid_reasons")
				for _, r := range s.InvalidReasons {
					cell.reasons = addReason(cell.reasons, r)
				}
			}
			if s.Applied != s.ExpectedActions {
				cell.reasons = addReason(cell.reasons, "applied_count_mismatch")
			}
			if !percentilesComplete(s.LatencySubmitToObserveMs) || !percentilesComplete(s.LatencyScheduleToObserveMs) {
				cell.reasons = addReason(cell.reasons, "missing_latency_percentiles")
			}
		} else {
			for _, r := range s.InvalidReasons {
				cell.reasons = addReason(cell.reasons, r)
			}
			if len(s.InvalidReasons) == 0 {
				cell.reasons = addReason(cell.reasons, "invalid_without_reasons")
			}
		}
	}
	// Required compact metrics evidence for every discovered cell.
	metricsPath := filepath.Join(cell.dir, "node-metrics.csv")
	if !fileExists(metricsPath) {
		cell.reasons = addReason(cell.reasons, "missing_node_metrics")
	} else if rows, rerr := readNodeMetrics(metricsPath); rerr != nil {
		cell.reasons = addReason(cell.reasons, "node_metrics_parse_error")
	} else if len(rows) == 0 {
		cell.reasons = addReason(cell.reasons, "missing_node_metrics")
	}
	for _, r := range cell.reasons {
		if planMismatchReasons[r] {
			cell.planMismatch = true
			break
		}
	}
	cell.effectiveValid = len(cell.reasons) == 0 && s != nil && s.Valid && m != nil && m.StageStatus == common.StageOK
	sort.Strings(cell.reasons)
}

func faultLabelFor(manifest *common.RunManifest, profile string) string {
	if manifest != nil && manifest.Fault != nil {
		f := manifest.Fault
		ft := strings.ToLower(f.FaultType)
		if strings.Contains(ft, "leader") {
			return "kill1-leader"
		}
		if strings.Contains(ft, "val4") {
			return "kill1-val4"
		}
		target := strings.ToLower(f.TargetNode + " " + f.TargetRole)
		if strings.Contains(target, "leader") || strings.Contains(target, "orderer") {
			return "kill1-leader"
		}
		if strings.Contains(target, "val4") {
			return "kill1-val4"
		}
	}
	if IsFabricProfile(profile) {
		return "kill1-leader"
	}
	return "kill1-val4"
}

func percentileValue(p *common.Percentiles, which string) *float64 {
	if p == nil {
		return nil
	}
	switch which {
	case "p50":
		return p.P50
	case "p95":
		return p.P95
	default:
		return p.P99
	}
}

func latencyStats(repeats []RepeatResult, complete bool, submit bool) LatencyStats {
	get := func(r RepeatResult) *common.Percentiles {
		if submit {
			return r.LatencySubmitToObserveMs
		}
		return r.LatencyScheduleToObserveMs
	}
	build := func(which string) MetricStats {
		var values []*float64
		for _, r := range repeats {
			values = append(values, percentileValue(get(r), which))
		}
		return statsFromValues(values, complete)
	}
	return LatencyStats{P50: build("p50"), P95: build("p95"), P99: build("p99")}
}

func scalarStats(repeats []RepeatResult, complete bool, pick func(RepeatResult) *float64) MetricStats {
	var values []*float64
	for _, r := range repeats {
		values = append(values, pick(r))
	}
	return statsFromValues(values, complete)
}

type aggregateInternal struct {
	summary        *AggregateSummary
	byKey          map[string]*discoveredCell
	snowData       snowChartData
	faultByProfile map[string]string
}

func buildAggregate(plan *RunPlan, byKey map[string]*discoveredCell, ordered []*discoveredCell) *aggregateInternal {
	summary := &AggregateSummary{
		SchemaVersion:        common.SchemaVersion,
		Preset:               plan.Preset,
		ExpectedRepeats:      plan.ExpectedRepeats,
		ExpectedTimedActions: plan.ExpectedTimedActions,
		FaultOffsetSec:       plan.FaultOffsetSec,
		FaultDurationSec:     plan.FaultDurationSec,
		TraceSha256:          plan.TraceSha256,
		WarmupSha256:         plan.WarmupSha256,
		FabricInitialStatus:  plan.FabricInitialStatus,
		FabricInitialReason:  plan.FabricInitialReason,
		MissingCells:         []CellRef{},
		InvalidCells:         []InvalidCell{},
		PlanMismatchCells:    []CellRef{},
		Pairs:                []PairAggregate{},
	}
	planSet := plan.CellSet()

	pairKeys := map[string]CellRef{}
	pairCells := map[string][]CellRef{}
	for _, c := range plan.Cells {
		pk := c.Profile + "|" + c.Mode
		pairKeys[pk] = CellRef{Profile: c.Profile, Mode: c.Mode}
		pairCells[pk] = append(pairCells[pk], c)
	}
	var pairOrder []string
	for pk := range pairKeys {
		pairOrder = append(pairOrder, pk)
	}
	sort.Slice(pairOrder, func(i, j int) bool {
		a := pairKeys[pairOrder[i]]
		b := pairKeys[pairOrder[j]]
		if profileOrder(a.Profile) != profileOrder(b.Profile) {
			return profileOrder(a.Profile) < profileOrder(b.Profile)
		}
		if a.Profile != b.Profile {
			return a.Profile < b.Profile
		}
		if modeOrder(a.Mode) != modeOrder(b.Mode) {
			return modeOrder(a.Mode) < modeOrder(b.Mode)
		}
		return a.Mode < b.Mode
	})

	faultByProfile := map[string]string{}
	for _, pk := range pairOrder {
		ref := pairKeys[pk]
		cells := append([]CellRef(nil), pairCells[pk]...)
		sort.Slice(cells, func(i, j int) bool { return cells[i].Repeat < cells[j].Repeat })
		pair := PairAggregate{
			Profile:         ref.Profile,
			Mode:            ref.Mode,
			ExpectedRepeats: len(cells),
			ValidRepeats:    []int{},
			Repeats:         []RepeatResult{},
		}
		for _, c := range cells {
			cell, present := byKey[c.Key()]
			if !present {
				summary.MissingCells = append(summary.MissingCells, c)
				continue
			}
			if cell.ref.Mode == "kill1" {
				if _, ok := faultByProfile[c.Profile]; !ok {
					faultByProfile[c.Profile] = faultLabelFor(cell.manifest, c.Profile)
				}
			}
			if !cell.effectiveValid {
				continue
			}
			pair.ValidRepeats = append(pair.ValidRepeats, c.Repeat)
			s := cell.summary
			pair.Repeats = append(pair.Repeats, RepeatResult{
				Repeat:                     c.Repeat,
				Valid:                      true,
				StageStatus:                cell.stageStatus,
				LatencySubmitToObserveMs:   s.LatencySubmitToObserveMs,
				LatencyScheduleToObserveMs: s.LatencyScheduleToObserveMs,
				MaxBlockStallSec:           s.MaxBlockStallSec,
				DrainSec:                   s.DrainSec,
				PollsPerBlock:              s.PollsPerBlock,
			})
		}
		pair.Complete = len(pair.ValidRepeats) == len(cells)
		pair.SubmitToObserveMs = latencyStats(pair.Repeats, pair.Complete, true)
		pair.ScheduleToObserveMs = latencyStats(pair.Repeats, pair.Complete, false)
		pair.MaxBlockStallSec = scalarStats(pair.Repeats, pair.Complete, func(r RepeatResult) *float64 { return r.MaxBlockStallSec })
		pair.DrainSec = scalarStats(pair.Repeats, pair.Complete, func(r RepeatResult) *float64 { return r.DrainSec })
		pair.PollsPerBlock = scalarStats(pair.Repeats, pair.Complete, func(r RepeatResult) *float64 { return r.PollsPerBlock })
		if ref.Mode == "kill1" {
			if label, ok := faultByProfile[ref.Profile]; ok {
				pair.FaultType = label
			} else {
				pair.FaultType = faultLabelFor(nil, ref.Profile)
			}
		}
		summary.Pairs = append(summary.Pairs, pair)
	}

	summary.Profiles = map[string]ProfileModes{}
	for idx, pair := range summary.Pairs {
		pm, ok := summary.Profiles[pair.Profile]
		if !ok {
			pm = ProfileModes{Modes: map[string]ProfileModeRef{}}
		}
		pm.Modes[pair.Mode] = ProfileModeRef{
			PairIndex:    idx,
			Complete:     pair.Complete,
			ValidRepeats: append([]int(nil), pair.ValidRepeats...),
		}
		summary.Profiles[pair.Profile] = pm
	}

	seenInvalid := map[string]bool{}
	for _, c := range plan.Cells {
		cell, present := byKey[c.Key()]
		if !present || cell.effectiveValid {
			continue
		}
		summary.InvalidCells = append(summary.InvalidCells, c.invalid(cell.stageStatus, false, append([]string(nil), cell.reasons...)))
		seenInvalid[c.Key()] = true
		if cell.planMismatch {
			summary.PlanMismatchCells = append(summary.PlanMismatchCells, c)
		}
	}
	var extras []*discoveredCell
	for _, cell := range ordered {
		if _, inPlan := planSet[cell.ref.Key()]; !inPlan {
			extras = append(extras, cell)
		}
	}
	sort.Slice(extras, func(i, j int) bool {
		return extras[i].ref.String() < extras[j].ref.String()
	})
	for _, cell := range extras {
		if seenInvalid[cell.ref.Key()] {
			continue
		}
		summary.InvalidCells = append(summary.InvalidCells, cell.ref.invalid(cell.stageStatus, false, append([]string(nil), cell.reasons...)))
		seenInvalid[cell.ref.Key()] = true
		if cell.planMismatch {
			summary.PlanMismatchCells = append(summary.PlanMismatchCells, cell.ref)
		}
	}
	for _, cell := range ordered {
		if cell.planMismatch {
			found := false
			for _, c := range summary.PlanMismatchCells {
				if c.Key() == cell.ref.Key() {
					found = true
					break
				}
			}
			if !found {
				summary.PlanMismatchCells = append(summary.PlanMismatchCells, cell.ref)
			}
		}
	}
	sortCellRefs(summary.MissingCells)
	sortCellRefs(summary.PlanMismatchCells)
	sort.Slice(summary.InvalidCells, func(i, j int) bool {
		a := CellRef{Profile: summary.InvalidCells[i].Profile, Mode: summary.InvalidCells[i].Mode, Repeat: summary.InvalidCells[i].Repeat}
		b := CellRef{Profile: summary.InvalidCells[j].Profile, Mode: summary.InvalidCells[j].Mode, Repeat: summary.InvalidCells[j].Repeat}
		if profileOrder(a.Profile) != profileOrder(b.Profile) {
			return profileOrder(a.Profile) < profileOrder(b.Profile)
		}
		if a.Profile != b.Profile {
			return a.Profile < b.Profile
		}
		if modeOrder(a.Mode) != modeOrder(b.Mode) {
			return modeOrder(a.Mode) < modeOrder(b.Mode)
		}
		if a.Mode != b.Mode {
			return a.Mode < b.Mode
		}
		return a.Repeat < b.Repeat
	})

	summary.FabricStatus, summary.FabricReason = computeFabricStatus(plan, byKey)

	evmComplete := true
	for _, c := range plan.Cells {
		if IsFabricProfile(c.Profile) {
			continue
		}
		cell, present := byKey[c.Key()]
		if !present || !cell.effectiveValid {
			evmComplete = false
			break
		}
	}
	// matrix_complete requires every frozen cell to be accounted for (no
	// silent drops), all EVM cells valid, a terminal fabric status, and -
	// for a full publication - exactly repeats=3. Smoke/fixture repeats of
	// 1 remain legitimate complete smoke matrices.
	allAccounted := len(summary.MissingCells) == 0
	fullRepeatsGate := !(plan.Preset == "full" && plan.ExpectedRepeats != 3)
	fabricTerminal := false
	switch summary.FabricStatus {
	case FabricStatusReady, FabricStatusUnavailable, FabricStatusSkippedByRequest, FabricStatusMeasurementFailed, FabricStatusPartialInfraFailed:
		fabricTerminal = true
	}
	summary.MatrixComplete = evmComplete && allAccounted && fabricTerminal && fullRepeatsGate

	internal := &aggregateInternal{summary: summary, byKey: byKey, faultByProfile: faultByProfile}
	internal.snowData = buildSnowChartData(plan, byKey)
	return internal
}

func computeFabricStatus(plan *RunPlan, byKey map[string]*discoveredCell) (string, string) {
	switch plan.FabricInitialStatus {
	case FabricStatusSkippedByRequest:
		reason := plan.FabricInitialReason
		if reason == "" {
			reason = "fabric skipped by request"
		}
		return FabricStatusSkippedByRequest, reason
	case FabricStatusUnavailable:
		reason := plan.FabricInitialReason
		if reason == "" {
			reason = "fabric unavailable at plan freeze"
		}
		return FabricStatusUnavailable, reason
	}
	var measurement []string
	var infra []string
	var unverified []string
	total := 0
	validCount := 0
	for _, c := range plan.Cells {
		if !IsFabricProfile(c.Profile) {
			continue
		}
		total++
		cell, present := byKey[c.Key()]
		if !present {
			unverified = append(unverified, c.String())
			continue
		}
		if cell.effectiveValid {
			validCount++
			continue
		}
		// Only recorded stage/valid evidence counts as a failure. Missing
		// artifacts or an unknown stage are unverified evidence, never a
		// measured or infra failure.
		switch {
		case cell.stageStatus == common.StageFailedMeasurement:
			measurement = append(measurement, c.String())
		case cell.stageStatus == common.StageFailedPreflight || cell.stageStatus == common.StageFailedTeardown:
			infra = append(infra, c.String())
		case cell.stageStatus == common.StageOK && cell.manifest != nil && cell.summary != nil && !cell.summary.Valid:
			measurement = append(measurement, c.String())
		default:
			unverified = append(unverified, c.String())
		}
	}
	switch {
	case len(measurement) > 0:
		return FabricStatusMeasurementFailed, "fabric measured failure: " + strings.Join(measurement, ", ")
	case len(infra) > 0:
		return FabricStatusPartialInfraFailed, "fabric infra failure: " + strings.Join(infra, ", ")
	case len(unverified) > 0:
		return FabricStatusIncomplete, "fabric cells unverified or missing: " + strings.Join(unverified, ", ")
	case total > 0 && validCount == total:
		return FabricStatusReady, "all fabric cells valid"
	default:
		return FabricStatusIncomplete, "fabric cells unverified or missing: " + strings.Join(unverified, ", ")
	}
}

type snowSeries struct {
	Profile       string
	Repeat        int
	Points        []snowPoint
	WindowStart   *float64
	WindowEnd     *float64
	PollsPerBlock *float64
	HasData       bool
}

type snowPoint struct {
	XSec   float64
	Height int64
}

type snowChartData struct {
	SeriesByProfile map[string]snowSeries
}

func buildSnowChartData(plan *RunPlan, byKey map[string]*discoveredCell) snowChartData {
	data := snowChartData{SeriesByProfile: map[string]snowSeries{}}
	for _, profile := range []string{"avalanche-snow32", "avalanche-snow43"} {
		series := snowSeries{Profile: profile, HasData: false}
		for _, c := range plan.Cells {
			if c.Profile != profile || c.Mode != "kill1" {
				continue
			}
			cell, present := byKey[c.Key()]
			if !present || !cell.effectiveValid || cell.manifest == nil || cell.manifest.TraceStartTsMs == nil {
				continue
			}
			metricsPath := filepath.Join(cell.dir, "node-metrics.csv")
			if !fileExists(metricsPath) {
				continue
			}
			rows, err := readNodeMetrics(metricsPath)
			if err != nil || len(rows) == 0 {
				continue
			}
			points := snowPointsFromRows(rows, *cell.manifest.TraceStartTsMs)
			if len(points) == 0 {
				continue
			}
			series.Repeat = c.Repeat
			series.Points = points
			series.HasData = true
			// Polls/block for the #86 comparison is recomputed from val1
			// counter deltas inside the actual outage window; the whole-run
			// summary ratio must not be claimed for the outage.
			series.PollsPerBlock = outagePollsPerBlock(rows, cell.manifest.Fault)
			if cell.manifest.Fault != nil && cell.manifest.Fault.ActualStopTsMs != nil && cell.manifest.Fault.ActualStartTsMs != nil {
				ws := float64(*cell.manifest.Fault.ActualStopTsMs-*cell.manifest.TraceStartTsMs) / 1000
				we := float64(*cell.manifest.Fault.ActualStartTsMs-*cell.manifest.TraceStartTsMs) / 1000
				series.WindowStart = &ws
				series.WindowEnd = &we
			}
			break
		}
		data.SeriesByProfile[profile] = series
	}
	return data
}

func selectedNodeRows(rows []common.NodeMetricRow) []common.NodeMetricRow {
	byNode := map[string][]common.NodeMetricRow{}
	for _, r := range rows {
		if r.Height == nil {
			continue
		}
		if r.Role != "" && r.Role != "validator" {
			continue
		}
		byNode[r.NodeID] = append(byNode[r.NodeID], r)
	}
	if len(byNode) == 0 {
		for _, r := range rows {
			if r.Height != nil {
				byNode[r.NodeID] = append(byNode[r.NodeID], r)
			}
		}
	}
	if len(byNode) == 0 {
		return nil
	}
	node := ""
	if _, ok := byNode["val1"]; ok {
		node = "val1"
	} else {
		names := make([]string, 0, len(byNode))
		for n := range byNode {
			names = append(names, n)
		}
		sort.Strings(names)
		node = names[0]
	}
	nodeRows := append([]common.NodeMetricRow(nil), byNode[node]...)
	sort.SliceStable(nodeRows, func(i, j int) bool { return nodeRows[i].TsMs < nodeRows[j].TsMs })
	return nodeRows
}

// outagePollsPerBlock returns delta polls_total / delta height for the
// selected validator (val1 preferred) between the last samples at or before
// the actual stop and restart timestamps. It returns nil when that evidence
// is absent or no block was accepted inside the outage window.
func outagePollsPerBlock(rows []common.NodeMetricRow, fault *common.FaultRecord) *float64 {
	if fault == nil || fault.ActualStopTsMs == nil || fault.ActualStartTsMs == nil {
		return nil
	}
	nodeRows := selectedNodeRows(rows)
	var base, end *common.NodeMetricRow
	for i := range nodeRows {
		if nodeRows[i].TsMs <= *fault.ActualStopTsMs {
			base = &nodeRows[i]
		}
		if nodeRows[i].TsMs <= *fault.ActualStartTsMs {
			end = &nodeRows[i]
		}
	}
	if base == nil || end == nil || end.TsMs <= base.TsMs {
		return nil
	}
	if base.Height == nil || end.Height == nil || base.PollsTotal == nil || end.PollsTotal == nil {
		return nil
	}
	deltaBlocks := *end.Height - *base.Height
	deltaPolls := *end.PollsTotal - *base.PollsTotal
	if deltaBlocks <= 0 || deltaPolls < 0 {
		return nil
	}
	v := float64(deltaPolls) / float64(deltaBlocks)
	return &v
}

func snowPointsFromRows(rows []common.NodeMetricRow, traceStartMs int64) []snowPoint {
	nodeRows := selectedNodeRows(rows)
	if len(nodeRows) == 0 {
		return nil
	}
	var points []snowPoint
	for _, r := range nodeRows {
		points = append(points, snowPoint{XSec: float64(r.TsMs-traceStartMs) / 1000, Height: *r.Height})
	}
	return points
}

func sha256File(path string) (*string, *int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return nil, nil, err
	}
	sum := fmt.Sprintf("%x", h.Sum(nil))
	return &sum, &n, nil
}

func archiveIndex(archiveDir string) map[string]string {
	index := map[string]string{}
	if archiveDir == "" {
		return index
	}
	if _, err := os.Stat(archiveDir); err != nil {
		return index
	}
	_ = filepath.WalkDir(archiveDir, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if d.IsDir() {
			if d.Name() == "attempts" {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Name() != "raw-events.jsonl" {
			return nil
		}
		dir := filepath.Dir(path)
		repeatDir := filepath.Base(dir)
		mode := filepath.Base(filepath.Dir(dir))
		profile := filepath.Base(filepath.Dir(filepath.Dir(dir)))
		repeatStr := strings.TrimPrefix(repeatDir, "repeat-")
		repeatStr = strings.TrimPrefix(repeatStr, "rep-")
		repeat, err := strconv.Atoi(repeatStr)
		if err != nil {
			return nil
		}
		ref := CellRef{Profile: NormalizeProfile(profile), Mode: mode, Repeat: repeat}
		index[ref.Key()] = path
		return nil
	})
	return index
}

func buildRawDigests(plan *RunPlan, byKey map[string]*discoveredCell, archiveDir string) *RawDigests {
	idx := archiveIndex(archiveDir)
	out := &RawDigests{SchemaVersion: common.SchemaVersion, Cells: []RawDigestEntry{}}
	cells := append([]CellRef(nil), plan.Cells...)
	sortCellRefs(cells)
	for _, c := range cells {
		entry := RawDigestEntry{Profile: c.Profile, Mode: c.Mode, Repeat: c.Repeat, Source: "missing"}
		var path string
		if p, ok := idx[c.Key()]; ok {
			path = p
			entry.Source = "archive"
		} else if cell, ok := byKey[c.Key()]; ok {
			candidate := filepath.Join(cell.dir, "raw-events.jsonl")
			if fileExists(candidate) {
				path = candidate
				entry.Source = "runs"
			}
		}
		if path != "" {
			sum, size, err := sha256File(path)
			if err == nil {
				entry.RawEventsSha256 = sum
				entry.RawEventsBytes = size
			} else {
				entry.Source = "missing"
			}
		}
		out.Cells = append(out.Cells, entry)
	}
	return out
}

func formatFloatPtr(v *float64) string {
	if v == nil {
		return "null"
	}
	return strconv.FormatFloat(*v, 'g', -1, 64)
}

func formatStats(s MetricStats) string {
	return fmt.Sprintf("median %s (min %s, max %s)", formatFloatPtr(s.Median), formatFloatPtr(s.Min), formatFloatPtr(s.Max))
}

func renderSummaryMarkdown(s *AggregateSummary) string {
	var b strings.Builder
	b.WriteString("# Seminar benchmark aggregate\n\n")
	fmt.Fprintf(&b, "- preset: `%s`\n", s.Preset)
	fmt.Fprintf(&b, "- expected_repeats: `%d`\n", s.ExpectedRepeats)
	fmt.Fprintf(&b, "- expected_timed_actions: `%d`\n", s.ExpectedTimedActions)
	fmt.Fprintf(&b, "- fault_offset_sec: `%s`\n", formatFloatPtr(&s.FaultOffsetSec))
	fmt.Fprintf(&b, "- fault_duration_sec: `%s`\n", formatFloatPtr(&s.FaultDurationSec))
	fmt.Fprintf(&b, "- trace_sha256: `%s`\n", s.TraceSha256)
	fmt.Fprintf(&b, "- warmup_sha256: `%s`\n", s.WarmupSha256)
	fmt.Fprintf(&b, "- matrix_complete: `%t`\n", s.MatrixComplete)
	fmt.Fprintf(&b, "- fabric_initial_status: `%s`\n", s.FabricInitialStatus)
	fmt.Fprintf(&b, "- fabric_status: `%s`\n", s.FabricStatus)
	if s.FabricReason != "" {
		fmt.Fprintf(&b, "- fabric_reason: `%s`\n", strings.NewReplacer("|", "\\|", "`", "'").Replace(s.FabricReason))
	}
	b.WriteString("\n## Pairs\n\n")
	b.WriteString("| profile | mode | valid_repeats | complete | submit p50 median ms | submit p95 median ms | stall median s | drain median s | polls/block median |\n")
	b.WriteString("|---|---|---|---|---|---|---|---|---|\n")
	for _, p := range s.Pairs {
		reps := make([]string, len(p.ValidRepeats))
		for i, r := range p.ValidRepeats {
			reps[i] = strconv.Itoa(r)
		}
		fmt.Fprintf(&b, "| %s | %s | %s | %t | %s | %s | %s | %s | %s |\n",
			p.Profile, p.Mode, strings.Join(reps, ","), p.Complete,
			formatFloatPtr(p.SubmitToObserveMs.P50.Median),
			formatFloatPtr(p.SubmitToObserveMs.P95.Median),
			formatFloatPtr(p.MaxBlockStallSec.Median),
			formatFloatPtr(p.DrainSec.Median),
			formatFloatPtr(p.PollsPerBlock.Median))
	}
	b.WriteString("\nRaw repeat values, medians and min-max ranges are in summary.json.\n")
	if len(s.MissingCells) > 0 {
		b.WriteString("\n## Missing cells\n\n")
		for _, c := range s.MissingCells {
			fmt.Fprintf(&b, "- %s\n", c.String())
		}
	}
	if len(s.InvalidCells) > 0 {
		b.WriteString("\n## Invalid cells\n\n")
		for _, c := range s.InvalidCells {
			fmt.Fprintf(&b, "- %s/%s/rep-%d stage=%s reasons=%s\n", c.Profile, c.Mode, c.Repeat, c.StageStatus, strings.Join(c.Reasons, ";"))
		}
	}
	return b.String()
}

func writeAggregateFileAtomic(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// Aggregate reads the frozen plan and per-cell artifacts, writes summary.json,
// summary.md, raw-digests.json and charts into OutDir, and verifies every
// generated file is below MaxTrackedKB KiB. It returns the summary together
// with a non-nil error when the matrix is incomplete or a cell mismatches the
// frozen plan; outputs are still written in that case (except size or IO
// failures, which return a nil summary).
func Aggregate(opts AggregateOptions) (*AggregateSummary, error) {
	maxKB := opts.MaxTrackedKB
	if maxKB <= 0 {
		maxKB = 450
	}
	limit := int64(maxKB) * 1024
	plan, err := LoadRunPlan(opts.PlanPath)
	if err != nil {
		return nil, err
	}
	if opts.RunsDir == "" {
		return nil, fmt.Errorf("--runs-dir is required")
	}
	if opts.OutDir == "" {
		return nil, fmt.Errorf("--out-dir is required")
	}
	byKey, ordered, err := discoverCells(opts.RunsDir, plan)
	if err != nil {
		return nil, err
	}
	internal := buildAggregate(plan, byKey, ordered)
	summary := internal.summary
	digests := buildRawDigests(plan, byKey, opts.ArchiveDir)

	summaryJSON, err := json.MarshalIndent(summary, "", "  ")
	if err != nil {
		return nil, err
	}
	summaryJSON = append(summaryJSON, '\n')
	digestsJSON, err := json.MarshalIndent(digests, "", "  ")
	if err != nil {
		return nil, err
	}
	digestsJSON = append(digestsJSON, '\n')
	markdown := renderSummaryMarkdown(summary)
	snowSVG := RenderSnowKill1HeightSVG(internal.snowData)
	latencySVG := RenderLatencyByModeSVG(summary)
	killSVG := RenderKill1StallDrainSVG(summary)

	type outFile struct {
		path string
		data []byte
	}
	files := []outFile{
		{filepath.Join(opts.OutDir, "summary.json"), summaryJSON},
		{filepath.Join(opts.OutDir, "summary.md"), []byte(markdown)},
		{filepath.Join(opts.OutDir, "raw-digests.json"), digestsJSON},
		{filepath.Join(opts.OutDir, "charts", "snow-kill1-height.svg"), []byte(snowSVG)},
		{filepath.Join(opts.OutDir, "charts", "latency-by-mode.svg"), []byte(latencySVG)},
		{filepath.Join(opts.OutDir, "charts", "kill1-stall-drain.svg"), []byte(killSVG)},
	}
	for _, f := range files {
		if int64(len(f.data)) >= limit {
			return nil, fmt.Errorf("generated file %s is %d bytes, limit is %d KiB", f.path, len(f.data), maxKB)
		}
	}
	for _, f := range files {
		if err := writeAggregateFileAtomic(f.path, f.data); err != nil {
			return nil, err
		}
	}

	var problems []string
	if len(summary.PlanMismatchCells) > 0 {
		var names []string
		for _, c := range summary.PlanMismatchCells {
			names = append(names, c.String())
		}
		problems = append(problems, "plan mismatch cells: "+strings.Join(names, ", "))
	}
	if !summary.MatrixComplete {
		problems = append(problems, fmt.Sprintf("matrix incomplete: missing=%d invalid=%d fabric_status=%s", len(summary.MissingCells), len(summary.InvalidCells), summary.FabricStatus))
	}
	if len(problems) > 0 {
		return summary, fmt.Errorf("aggregate: %s", strings.Join(problems, "; "))
	}
	return summary, nil
}
