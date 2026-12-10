package v2report

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"

	"bench/seminar/common"
	"bench/seminar/report"
)

const (
	SchemaVersionV2    = 2
	MaxSVGBytesDefault = 80 * 1024
)

type Options struct {
	V1ResultsDir       string
	V1ArchiveDir       string
	V2Dir              string
	OutDir             string
	VerifyReproducible bool
}

type PlanCell struct {
	CellID         string `json:"cell_id"`
	Exp            string `json:"exp"`
	Profile        string `json:"profile"`
	Nodes          int    `json:"nodes"`
	BatchTimeout   string `json:"batch_timeout"`
	Mode           string `json:"mode"`
	Repeat         int    `json:"repeat"`
	ConditionalN10 bool   `json:"conditional_n10"`
	RelDir         string `json:"rel_dir"`
}

type PlanV2 struct {
	SchemaVersion         int        `json:"schema_version"`
	PlanSHA256            string     `json:"plan_sha256"`
	RunID                 string     `json:"run_id"`
	Preset                string     `json:"preset"`
	Repeats               int        `json:"repeats"`
	OnlyExp               string     `json:"only_exp"`
	DeadlineLocalRFC3339  string     `json:"deadline_local_rfc3339"`
	DeadlineUnix          int64      `json:"deadline_unix"`
	AggregationReserveSec int        `json:"aggregation_reserve_sec"`
	Cells                 []PlanCell `json:"cells"`
}

type N10Guard struct {
	SchemaVersion       int      `json:"schema_version"`
	PlanSHA256          string   `json:"plan_sha256"`
	Decision            string   `json:"decision"`
	N7ExpectedCells     int      `json:"n7_expected_cells"`
	N7CellsWithSamples  int      `json:"n7_cells_with_samples"`
	N7PreflightFailures int      `json:"n7_preflight_failures"`
	PeakHostCPUPct      *float64 `json:"peak_host_cpu_pct"`
	SwapBaselineKB      *int64   `json:"swap_baseline_kb"`
	SwapPeakKB          *int64   `json:"swap_peak_kb"`
	SwapDeltaMiB        *float64 `json:"swap_delta_mib"`
	CPUThresholdPct     float64  `json:"cpu_threshold_pct"`
	SwapThresholdMiB    float64  `json:"swap_threshold_mib"`
}

type CutoffState struct {
	SchemaVersion        int      `json:"schema_version"`
	PlanSHA256           string   `json:"plan_sha256"`
	CutoffReached        bool     `json:"cutoff_reached"`
	DeadlineLocalRFC3339 string   `json:"deadline_local_rfc3339"`
	DeadlineUnix         int64    `json:"deadline_unix"`
	TriggeredAtUnix      *int64   `json:"triggered_at_unix"`
	InterruptedCellID    *string  `json:"interrupted_cell_id"`
	SkippedCellIDs       []string `json:"skipped_cell_ids"`
}

type CellState struct {
	CellID              string `json:"cell_id"`
	Status              string `json:"status"`
	Reason              string `json:"reason"`
	InterruptedInFlight bool   `json:"interrupted_in_flight"`
	UpdatedAtUnix       int64  `json:"updated_at_unix"`
}

type PlanCompleteness struct {
	ExpectedMandatory int      `json:"expected_mandatory"`
	ExpectedN10       int      `json:"expected_n10"`
	Valid             int      `json:"valid"`
	FailedMeasurement int      `json:"failed_measurement"`
	FailedPreflight   int      `json:"failed_preflight"`
	SkippedCutoff     int      `json:"skipped_cutoff"`
	SkippedGuard      int      `json:"skipped_guard"`
	MissingFromPlan   []string `json:"missing_from_plan"`
	ExtraNotInPlan    []string `json:"extra_not_in_plan"`
	SetEqual          bool     `json:"set_equal"`
}

type MetricStats struct {
	Median *float64   `json:"median"`
	Min    *float64   `json:"min"`
	Max    *float64   `json:"max"`
	Values []*float64 `json:"values"`
}

type LatencyStats struct {
	P50 MetricStats `json:"p50"`
	P95 MetricStats `json:"p95"`
	P99 MetricStats `json:"p99"`
}

type CellResult struct {
	CellID                      string                                 `json:"cell_id"`
	Exp                         string                                 `json:"exp"`
	Profile                     string                                 `json:"profile"`
	ProfileRaw                  string                                 `json:"profile_raw,omitempty"`
	Nodes                       int                                    `json:"nodes"`
	BatchTimeout                string                                 `json:"batch_timeout"`
	Mode                        string                                 `json:"mode"`
	Repeat                      int                                    `json:"repeat"`
	ConditionalN10              bool                                   `json:"conditional_n10"`
	RelDir                      string                                 `json:"rel_dir"`
	Status                      string                                 `json:"status"`
	Valid                       bool                                   `json:"valid"`
	StageStatus                 string                                 `json:"stage_status,omitempty"`
	InvalidReasons              []string                               `json:"invalid_reasons"`
	Applied                     int                                    `json:"applied"`
	ExpectedActions             int                                    `json:"expected_actions"`
	Rejected                    int                                    `json:"rejected"`
	InvalidMvcc                 int                                    `json:"invalid_mvcc"`
	Timeouts                    int                                    `json:"timeouts"`
	Errors                      int                                    `json:"errors"`
	LatencySubmitToObserveMs    *common.Percentiles                    `json:"latency_submit_to_observe_ms"`
	P50Ms                       *float64                               `json:"p50_ms"`
	P95Ms                       *float64                               `json:"p95_ms"`
	P99Ms                       *float64                               `json:"p99_ms"`
	PollsPerBlock               *float64                               `json:"polls_per_block"`
	MaxBlockStallSec            *float64                               `json:"max_block_stall_sec"`
	DrainSec                    *float64                               `json:"drain_sec"`
	WindowBreakdown             map[string]common.WindowBreakdownEntry `json:"window_breakdown"`
	OutageHeightDelta           *int64                                 `json:"outage_height_delta,omitempty"`
	OutageStallObserved         *bool                                  `json:"outage_stall_observed,omitempty"`
	ObservedInOutageCount       *int64                                 `json:"observed_in_outage_count,omitempty"`
	OutageLostCount             *int64                                 `json:"outage_lost_count,omitempty"`
	PostRecoveryApplied         *int64                                 `json:"post_recovery_applied,omitempty"`
	FaultType                   string                                 `json:"fault_type,omitempty"`
	SkipReason                  string                                 `json:"skip_reason,omitempty"`
	GenesisBatchTimeoutEvidence string                                 `json:"genesis_batch_timeout_evidence,omitempty"`
	EffectiveIntervalEvidence   string                                 `json:"effective_request_batch_max_interval_evidence,omitempty"`
	NetRxBytesTotal             uint64                                 `json:"net_rx_bytes_total"`
	NetTxBytesTotal             uint64                                 `json:"net_tx_bytes_total"`
	NetRxBytesTotalAuxiliary    uint64                                 `json:"net_rx_bytes_total_auxiliary"`
	NetTxBytesTotalAuxiliary    uint64                                 `json:"net_tx_bytes_total_auxiliary"`
	NetKbPerActionConsensusNode *float64                               `json:"net_kb_per_action_consensus_node"`
	NetKbPerSecConsensusNode    *float64                               `json:"net_kb_per_sec_consensus_node"`
	NetIOStatus                 string                                 `json:"net_io_status"`
	ConsensusNodeCount          int                                    `json:"consensus_node_count"`
	AuxiliaryNodeCount          int                                    `json:"auxiliary_node_count"`
	CPUPctPeakConsensus         *float64                               `json:"cpu_pct_peak_consensus"`
	MemMBPeakConsensus          *float64                               `json:"mem_mb_peak_consensus"`
}

// RepeatRef is the compact per-repeat record embedded in a pair. Full
// per-cell evidence (window breakdown, raw NetIO totals, peaks) lives
// once in SummaryV2.Cells; refs carry only the fields pair consumers
// (charts, #144 selectors) need, keeping a full 70-cell summary small.
type RepeatRef struct {
	CellID                      string   `json:"cell_id"`
	Repeat                      int      `json:"repeat"`
	Status                      string   `json:"status"`
	Valid                       bool     `json:"valid"`
	Applied                     int      `json:"applied"`
	P50Ms                       *float64 `json:"p50_ms"`
	P95Ms                       *float64 `json:"p95_ms"`
	P99Ms                       *float64 `json:"p99_ms"`
	NetKbPerActionConsensusNode *float64 `json:"net_kb_per_action_consensus_node"`
	NetIOStatus                 string   `json:"net_io_status"`
	OutageHeightDelta           *int64   `json:"outage_height_delta,omitempty"`
	OutageStallObserved         *bool    `json:"outage_stall_observed,omitempty"`
	PostRecoveryApplied         *int64   `json:"post_recovery_applied,omitempty"`
	PollsPerBlock               *float64 `json:"polls_per_block,omitempty"`
}

type PairResult struct {
	Exp                              string `json:"exp"`
	Profile                          string `json:"profile"`
	Nodes                            int    `json:"nodes"`
	BatchTimeout                     string `json:"batch_timeout"`
	BatchTimeoutNote                 string `json:"batch_timeout_note,omitempty"`
	GenesisBatchTimeout              string `json:"genesis_batch_timeout,omitempty"`
	EffectiveRequestBatchMaxInterval string `json:"effective_request_batch_max_interval,omitempty"`
	// NetIO-eligible repeats (valid measurement AND net_io_status=ok) are
	// the only repeats feeding pair medians/chart points (D3). Coverage
	// is computed over eligible repeats; MeasurementCoverage over valid
	// measurements, so a NetIO-missing valid run is never presented as a
	// platform/measurement failure.
	NetIOEligibleRepeats              []int        `json:"netio_eligible_repeats"`
	MeasurementCoverage               string       `json:"measurement_coverage"`
	Mode                              string       `json:"mode"`
	ValidRepeats                      []int        `json:"valid_repeats"`
	TotalRepeats                      int          `json:"total_repeats"`
	Coverage                          string       `json:"coverage"`
	CellStatuses                      []string     `json:"cell_statuses"`
	Repeats                           []RepeatRef  `json:"repeats"`
	P50Ms                             *float64     `json:"p50_ms"`
	P95Ms                             *float64     `json:"p95_ms"`
	P99Ms                             *float64     `json:"p99_ms"`
	LatencySubmitToObserveMs          LatencyStats `json:"latency_submit_to_observe_ms"`
	NetKbPerActionConsensusNodeMedian *float64     `json:"net_kb_per_action_consensus_node_median"`
	NetKbPerSecConsensusNodeMedian    *float64     `json:"net_kb_per_sec_consensus_node_median"`
	CPUPctPeakConsensusMedian         *float64     `json:"cpu_pct_peak_consensus_median"`
	MemMBPeakConsensusMedian          *float64     `json:"mem_mb_peak_consensus_median"`
	PollsPerBlockMedian               *float64     `json:"polls_per_block_median"`
	OutageHeightDeltaMedian           *float64     `json:"outage_height_delta_median"`
}

type ExpSection struct {
	Pairs []PairResult `json:"pairs"`
}

type ScalePoint struct {
	Nodes                int      `json:"nodes"`
	BatchTimeout         string   `json:"batch_timeout"`
	Mode                 string   `json:"mode"`
	Source               string   `json:"source"`
	NetKbPerActionMedian *float64 `json:"net_kb_per_action_consensus_node_median"`
	NetKbPerSecMedian    *float64 `json:"net_kb_per_sec_consensus_node_median"`
	P50MsMedian          *float64 `json:"p50_ms_median"`
	P95MsMedian          *float64 `json:"p95_ms_median"`
	PollsPerBlockMedian  *float64 `json:"polls_per_block_median"`
	ValidRepeats         int      `json:"valid_repeats"`
	TotalRepeats         int      `json:"total_repeats"`
	Coverage             string   `json:"coverage"`
}

type ScaleSeries struct {
	Profile string       `json:"profile"`
	Mode    string       `json:"mode"`
	Points  []ScalePoint `json:"points"`
}

type ExpCSection struct {
	Pairs  []PairResult  `json:"pairs"`
	Series []ScaleSeries `json:"series"`
}

type SummaryV2 struct {
	SchemaVersion    int              `json:"schema_version"`
	PlanSHA256       string           `json:"plan_sha256"`
	PlanCompleteness PlanCompleteness `json:"plan_completeness"`
	N10Status        string           `json:"n10_status"`
	N10Guard         json.RawMessage  `json:"n10_guard"`
	CutoffReached    bool             `json:"cutoff_reached"`
	ExpA             ExpSection       `json:"exp_a_batch_control"`
	ExpB             ExpSection       `json:"exp_b_quorum_loss"`
	ExpC             ExpCSection      `json:"exp_c_scale"`
	Cells            []CellResult     `json:"cells"`
}

func canonicalPath(p string) (string, error) {
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", err
	}
	abs = filepath.Clean(abs)
	cur := abs
	var suffix []string
	for {
		if _, lerr := os.Lstat(cur); lerr == nil {
			break
		} else if !os.IsNotExist(lerr) {
			return "", fmt.Errorf("stat %s: %w", cur, lerr)
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		suffix = append([]string{filepath.Base(cur)}, suffix...)
		cur = parent
	}
	resolved, err := filepath.EvalSymlinks(cur)
	if err != nil {
		return "", fmt.Errorf("resolve symlinks for %s: %w", cur, err)
	}
	parts := append([]string{resolved}, suffix...)
	return filepath.Clean(filepath.Join(parts...)), nil
}

func sameOrAncestor(a, b string) bool {
	a = filepath.Clean(a)
	b = filepath.Clean(b)
	if a == b {
		return true
	}
	prefix := a
	if !strings.HasSuffix(prefix, string(filepath.Separator)) {
		prefix += string(filepath.Separator)
	}
	return strings.HasPrefix(b, prefix)
}

// builtinV1ResultsCandidates resolves the repository bench/seminar/results
// tree independent of any --v1-results alternate: first from this source
// file's location (module checkout), then by walking up from the cwd
// looking for the seminar module root.
func builtinV1ResultsCandidates() []string {
	seen := map[string]bool{}
	var out []string
	add := func(c string) {
		c = filepath.Clean(c)
		if c == "" || seen[c] {
			return
		}
		seen[c] = true
		out = append(out, c)
	}
	if _, file, _, ok := runtime.Caller(0); ok && file != "" {
		// <repo>/bench/seminar/v2report/v2report.go -> <repo>/bench/seminar/results
		add(filepath.Join(filepath.Dir(file), "..", "results"))
	}
	if wd, err := os.Getwd(); err == nil {
		for dir := wd; ; dir = filepath.Dir(dir) {
			if fileExists(filepath.Join(dir, "bench", "seminar", "go.mod")) {
				add(filepath.Join(dir, "bench", "seminar", "results"))
				break
			}
			if fileExists(filepath.Join(dir, "go.mod")) && filepath.Base(dir) == "seminar" {
				add(filepath.Join(dir, "results"))
				break
			}
			parent := filepath.Dir(dir)
			if parent == dir {
				break
			}
		}
	}
	return out
}

// protectedV1Paths returns the canonical protected v1 trees: the
// --v1-results tree plus the repository bench/seminar/results tree.
func protectedV1Paths(v1ResultsDir string) ([]string, error) {
	raw := []string{v1ResultsDir}
	raw = append(raw, builtinV1ResultsCandidates()...)
	seen := map[string]bool{}
	var out []string
	for _, r := range raw {
		canon, err := canonicalPath(r)
		if err != nil {
			return nil, fmt.Errorf("resolve protected v1 path %q: %w", r, err)
		}
		if !seen[canon] {
			seen[canon] = true
			out = append(out, canon)
		}
	}
	return out, nil
}

func overlapsProtected(canon string, protected []string) (string, bool) {
	for _, prot := range protected {
		if sameOrAncestor(canon, prot) || sameOrAncestor(prot, canon) {
			return prot, true
		}
	}
	return "", false
}

// preflightOutputDestinations canonicalizes every planned output file
// path (resolving existing ancestors, symlinked directories such as an
// existing out/charts symlink, and the final component when present)
// and rejects any destination overlapping a protected tree. It must run
// before any directory creation or file write.
func preflightOutputDestinations(outDir string, protected []string, rels []string) error {
	for _, rel := range rels {
		dest := filepath.Join(outDir, filepath.FromSlash(rel))
		canon, err := canonicalPath(dest)
		if err != nil {
			return fmt.Errorf("resolve output destination %s: %w", dest, err)
		}
		if prot, hit := overlapsProtected(canon, protected); hit {
			return fmt.Errorf("output destination %s (canonical %s) overlaps protected v1 tree %s: refusing to write", dest, canon, prot)
		}
	}
	return nil
}

// GuardOutDir enforces H9: the output directory must not coincide with,
// contain, or be contained in either protected v1 tree (--v1-results and
// the repository bench/seminar/results). It runs before any file (or
// subdirectory) is written.
func GuardOutDir(outDir, v1ResultsDir string) error {
	protected, err := protectedV1Paths(v1ResultsDir)
	if err != nil {
		return err
	}
	outCanon, err := canonicalPath(outDir)
	if err != nil {
		return fmt.Errorf("resolve --out-dir: %w", err)
	}
	if prot, hit := overlapsProtected(outCanon, protected); hit {
		return fmt.Errorf("--out-dir %q (canonical %s) overlaps protected v1 tree %s: refusing to write into the v1 tree", outDir, outCanon, prot)
	}
	return nil
}

func profileOrder(profile string) int {
	order := []string{"avalanche-snow32", "avalanche-snow43", "besu-qbft", "fabric-raft", "fabric-smartbft"}
	for i, p := range order {
		if p == profile {
			return i
		}
	}
	return len(order)
}

func expOrder(exp string) int {
	switch expSectionName(exp) {
	case "exp_a":
		return 0
	case "exp_b":
		return 1
	case "exp_c":
		return 2
	default:
		return 3
	}
}

func finitePtr(v *float64) *float64 {
	if v == nil || math.IsNaN(*v) || math.IsInf(*v, 0) {
		return nil
	}
	return v
}

func medianFloats(values []*float64) *float64 {
	var present []float64
	for _, v := range values {
		if v != nil && !math.IsNaN(*v) && !math.IsInf(*v, 0) {
			present = append(present, *v)
		}
	}
	if len(present) == 0 {
		return nil
	}
	sort.Float64s(present)
	n := len(present)
	var m float64
	if n%2 == 1 {
		m = present[n/2]
	} else {
		m = (present[n/2-1] + present[n/2]) / 2
	}
	return &m
}

func statsOf(values []*float64) MetricStats {
	out := MetricStats{Values: []*float64{}}
	var present []*float64
	for _, v := range values {
		v = finitePtr(v)
		out.Values = append(out.Values, v)
		if v != nil {
			present = append(present, v)
		}
	}
	if len(present) == 0 {
		return out
	}
	out.Median = medianFloats(values)
	sortedVals := append([]float64(nil), func() []float64 {
		var f []float64
		for _, p := range present {
			f = append(f, *p)
		}
		return f
	}()...)
	sort.Float64s(sortedVals)
	mn, mx := sortedVals[0], sortedVals[len(sortedVals)-1]
	out.Min = &mn
	out.Max = &mx
	return out
}

var knownProfiles = map[string]bool{
	"avalanche-snow32": true,
	"avalanche-snow43": true,
	"besu-qbft":        true,
	"fabric-raft":      true,
	"fabric-smartbft":  true,
}

func normalizeDurationEvidence(v string) string {
	v = strings.TrimSpace(v)
	if v == "" {
		return ""
	}
	isNum := true
	for _, r := range v {
		if r < '0' || r > '9' {
			isNum = false
			break
		}
	}
	if isNum {
		return v + "ms"
	}
	return v
}

// smartbftControls resolves the two distinct SmartBFT knobs. Genesis
// BatchTimeout is a Fabric genesis value (default 2s); the effective
// interval for this stand is RequestBatchMaxInterval (200ms), a separate
// knob. The plan batch_timeout field is never relabelled as genesis
// BatchTimeout: when it is not "2s" it denotes the effective interval
// control for SmartBFT; explicit stand platform_meta evidence wins.
func smartbftControls(planBatchTimeout, genesisEvidence, effectiveEvidence string) (genesis, effective, note string) {
	bt := strings.TrimSpace(planBatchTimeout)
	genesisEvidence = normalizeDurationEvidence(genesisEvidence)
	effectiveEvidence = normalizeDurationEvidence(effectiveEvidence)
	var genesisPart string
	switch {
	case genesisEvidence != "":
		genesis = genesisEvidence
		genesisPart = "genesis BatchTimeout=" + genesis + " (verified stand genesis evidence)"
	case bt == "2s":
		genesis = "2s"
		genesisPart = "genesis BatchTimeout=2s (plan batch_timeout)"
	default:
		genesis = "2s"
		genesisPart = "genesis BatchTimeout default 2s (Fabric default; not the plan batch_timeout value)"
	}
	var effectivePart string
	switch {
	case effectiveEvidence != "":
		effective = effectiveEvidence
		effectivePart = "effective SmartBFT RequestBatchMaxInterval=" + effective + " (verified stand evidence)"
	case bt != "" && bt != "na" && bt != "2s":
		effective = bt
		effectivePart = "effective SmartBFT RequestBatchMaxInterval=" + effective + " (plan batch_timeout field for SmartBFT; separate knob, not genesis BatchTimeout)"
	default:
		effective = "200ms"
		effectivePart = "effective SmartBFT RequestBatchMaxInterval=200ms (this stand; separate knob, not genesis BatchTimeout)"
	}
	return genesis, effective, genesisPart + "; " + effectivePart
}

func batchTimeoutNote(profile, batchTimeout, genesisEvidence, effectiveEvidence string) string {
	if report.NormalizeProfile(profile) != "fabric-smartbft" {
		return ""
	}
	_, _, note := smartbftControls(batchTimeout, genesisEvidence, effectiveEvidence)
	return note
}

// platformEvidence extracts verified genesis/effective interval values
// from stand platform_meta (sorted keys for determinism).
func platformEvidence(meta map[string]string) (genesis, effective string) {
	if len(meta) == 0 {
		return "", ""
	}
	keys := make([]string, 0, len(meta))
	for k := range meta {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	norm := func(s string) string {
		s = strings.ToLower(s)
		s = strings.ReplaceAll(s, "_", "")
		s = strings.ReplaceAll(s, "-", "")
		return s
	}
	for _, k := range keys {
		nk := norm(k)
		v := strings.TrimSpace(meta[k])
		if v == "" {
			continue
		}
		if effective == "" && strings.Contains(nk, "requestbatchmaxinterval") {
			effective = v
		}
		if genesis == "" && strings.Contains(nk, "genesis") && strings.Contains(nk, "batch") {
			genesis = v
		}
	}
	return genesis, effective
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func isHex64(s string) bool {
	if len(s) != 64 {
		return false
	}
	for _, r := range s {
		if (r < '0' || r > '9') && (r < 'a' || r > 'f') && (r < 'A' || r > 'F') {
			return false
		}
	}
	return true
}

// validateRelDir rejects absolute and traversal rel_dirs. A canonical
// rel_dir is a clean relative slash path below runs/.
func validateRelDir(rel string) error {
	raw := strings.TrimSpace(rel)
	if raw == "" {
		return fmt.Errorf("rel_dir must not be empty")
	}
	if strings.Contains(raw, "\\") {
		return fmt.Errorf("rel_dir %q must use forward slashes", rel)
	}
	if filepath.IsAbs(raw) || strings.HasPrefix(raw, "/") {
		return fmt.Errorf("rel_dir %q must be relative", rel)
	}
	for _, part := range strings.Split(raw, "/") {
		if part == ".." {
			return fmt.Errorf("rel_dir %q must not contain traversal", rel)
		}
	}
	cleaned := cleanRelDir(raw)
	if cleaned == "." || cleaned == "" || filepath.IsAbs(cleaned) {
		return fmt.Errorf("rel_dir %q is not a canonical in-tree path", rel)
	}
	return nil
}

func validatePlan(plan *PlanV2) error {
	if plan.SchemaVersion != SchemaVersionV2 {
		return fmt.Errorf("run-plan: schema_version must be %d, got %d", SchemaVersionV2, plan.SchemaVersion)
	}
	if !isHex64(plan.PlanSHA256) {
		return fmt.Errorf("run-plan: plan_sha256 must be 64 hex chars")
	}
	if plan.Repeats < 1 {
		return fmt.Errorf("run-plan: repeats must be >= 1")
	}
	switch strings.ToLower(strings.TrimSpace(plan.OnlyExp)) {
	case "", "all", "a", "b", "c":
	default:
		return fmt.Errorf("run-plan: only_exp %q must be all|A|B|C", plan.OnlyExp)
	}
	if len(plan.Cells) == 0 {
		return fmt.Errorf("run-plan: cells must not be empty")
	}
	seenIDs := map[string]bool{}
	seenKeys := map[string]bool{}
	seenRels := map[string]bool{}
	for _, c := range plan.Cells {
		if strings.TrimSpace(c.CellID) == "" {
			return fmt.Errorf("run-plan: cell with empty cell_id")
		}
		if seenIDs[c.CellID] {
			return fmt.Errorf("run-plan: duplicate cell_id %q", c.CellID)
		}
		seenIDs[c.CellID] = true
		canonProfile := report.NormalizeProfile(c.Profile)
		if !knownProfiles[canonProfile] {
			return fmt.Errorf("run-plan: cell %s unknown profile %q (canonical %q)", c.CellID, c.Profile, canonProfile)
		}
		exp := expSectionName(c.Exp)
		if exp != "exp_a" && exp != "exp_b" && exp != "exp_c" {
			return fmt.Errorf("run-plan: cell %s unknown exp %q", c.CellID, c.Exp)
		}
		if c.Nodes < 1 {
			return fmt.Errorf("run-plan: cell %s nodes must be >= 1", c.CellID)
		}
		if strings.TrimSpace(c.BatchTimeout) == "" {
			return fmt.Errorf("run-plan: cell %s batch_timeout must not be empty", c.CellID)
		}
		if strings.TrimSpace(c.Mode) == "" {
			return fmt.Errorf("run-plan: cell %s mode must not be empty", c.CellID)
		}
		if c.Repeat < 1 {
			return fmt.Errorf("run-plan: cell %s repeat must be >= 1", c.CellID)
		}
		if err := validateRelDir(c.RelDir); err != nil {
			return fmt.Errorf("run-plan: cell %s %w", c.CellID, err)
		}
		relKey := filepath.ToSlash(cleanRelDir(c.RelDir))
		if seenRels[relKey] {
			return fmt.Errorf("run-plan: duplicate rel_dir %q (cell %s)", c.RelDir, c.CellID)
		}
		seenRels[relKey] = true
		key := strings.Join([]string{exp, canonProfile, strconv.Itoa(c.Nodes), strings.TrimSpace(c.BatchTimeout), strings.TrimSpace(c.Mode), strconv.Itoa(c.Repeat)}, "|")
		if seenKeys[key] {
			return fmt.Errorf("run-plan: duplicate normalized cell key %s (cell %s)", key, c.CellID)
		}
		seenKeys[key] = true
	}
	return nil
}

func loadPlan(v2Dir string) (*PlanV2, error) {
	path := filepath.Join(v2Dir, "run-plan.json")
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", path, err)
	}
	var plan PlanV2
	if err := json.Unmarshal(data, &plan); err != nil {
		return nil, fmt.Errorf("parse %s: %w", path, err)
	}
	if err := validatePlan(&plan); err != nil {
		return nil, err
	}
	actual, err := computePlanSHA256(data)
	if err != nil {
		return nil, fmt.Errorf("run-plan: recompute plan_sha256: %w", err)
	}
	if plan.PlanSHA256 != actual {
		return nil, fmt.Errorf("run-plan: plan_sha256 mismatch (claimed=%s actual=%s): plan body changed after freezing", plan.PlanSHA256, actual)
	}
	return &plan, nil
}

func loadGuard(v2Dir string, planSHA string) (N10Guard, json.RawMessage, error) {
	path := filepath.Join(v2Dir, "n10-guard.json")
	data, err := os.ReadFile(path)
	if err != nil {
		return N10Guard{}, nil, fmt.Errorf("read %s: %w", path, err)
	}
	var g N10Guard
	if err := json.Unmarshal(data, &g); err != nil {
		return N10Guard{}, nil, fmt.Errorf("parse %s: %w", path, err)
	}
	if g.SchemaVersion != SchemaVersionV2 {
		return N10Guard{}, nil, fmt.Errorf("%s: schema_version must be %d, got %d", path, SchemaVersionV2, g.SchemaVersion)
	}
	if g.PlanSHA256 != planSHA {
		return N10Guard{}, nil, fmt.Errorf("%s: plan_sha256 %q does not match run-plan plan_sha256 %q", path, g.PlanSHA256, planSHA)
	}
	raw := bytes.TrimSpace(data)
	return g, json.RawMessage(raw), nil
}

func loadCutoff(v2Dir string, planSHA string) (CutoffState, error) {
	path := filepath.Join(v2Dir, "cutoff-state.json")
	data, err := os.ReadFile(path)
	if err != nil {
		return CutoffState{}, fmt.Errorf("read %s: %w", path, err)
	}
	var c CutoffState
	if err := json.Unmarshal(data, &c); err != nil {
		return CutoffState{}, fmt.Errorf("parse %s: %w", path, err)
	}
	if c.SchemaVersion != SchemaVersionV2 {
		return CutoffState{}, fmt.Errorf("%s: schema_version must be %d, got %d", path, SchemaVersionV2, c.SchemaVersion)
	}
	if c.PlanSHA256 != planSHA {
		return CutoffState{}, fmt.Errorf("%s: plan_sha256 %q does not match run-plan plan_sha256 %q", path, c.PlanSHA256, planSHA)
	}
	return c, nil
}

func loadHostInfo(v2Dir string) error {
	path := filepath.Join(v2Dir, "host-info.json")
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read %s: %w", path, err)
	}
	var probe map[string]any
	if err := json.Unmarshal(data, &probe); err != nil {
		return fmt.Errorf("parse %s: %w", path, err)
	}
	return nil
}

type loadedCell struct {
	plan   PlanCell
	dir    string
	result CellResult
}

func classifyStatus(stage string, summary *common.RunSummary, cellState *CellState) string {
	if cellState != nil && cellState.Status != "" {
		return cellState.Status
	}
	switch stage {
	case common.StageFailedPreflight, common.StageFailedTeardown:
		return "failed_preflight"
	case common.StageFailedMeasurement:
		return "failed_measurement"
	}
	if summary != nil && summary.Valid && (stage == "" || stage == common.StageOK) {
		return "valid"
	}
	if summary != nil && !summary.Valid {
		return "failed_measurement"
	}
	return "missing"
}

func expSectionName(exp string) string {
	e := strings.ToLower(strings.TrimSpace(exp))
	e = strings.ReplaceAll(e, "-", "_")
	switch e {
	case "a", "exp_a", "expa":
		return "exp_a"
	case "b", "exp_b", "expb":
		return "exp_b"
	case "c", "exp_c", "expc":
		return "exp_c"
	default:
		return e
	}
}

func cleanRelDir(rel string) string {
	r := filepath.Clean(filepath.FromSlash(strings.TrimSpace(rel)))
	if r == "runs" {
		return r
	}
	if strings.HasPrefix(r, "runs"+string(filepath.Separator)) {
		r = strings.TrimPrefix(r, "runs"+string(filepath.Separator))
	}
	return r
}

func buildCellResult(plan PlanCell, v2Dir string) (loadedCell, error) {
	dir := filepath.Join(v2Dir, "runs", cleanRelDir(plan.RelDir))
	canonProfile := report.NormalizeProfile(plan.Profile)
	res := CellResult{
		CellID:          plan.CellID,
		Exp:             plan.Exp,
		Profile:         canonProfile,
		Nodes:           plan.Nodes,
		BatchTimeout:    plan.BatchTimeout,
		Mode:            plan.Mode,
		Repeat:          plan.Repeat,
		ConditionalN10:  plan.ConditionalN10,
		RelDir:          plan.RelDir,
		InvalidReasons:  []string{},
		WindowBreakdown: map[string]common.WindowBreakdownEntry{},
		NetIOStatus:     "missing_net_io",
	}
	if canonProfile != strings.TrimSpace(plan.Profile) {
		res.ProfileRaw = plan.Profile
	}
	lc := loadedCell{plan: plan, dir: dir}
	fail := func(format string, args ...any) (loadedCell, error) {
		return loadedCell{}, fmt.Errorf("cell %s: %s", plan.CellID, fmt.Sprintf(format, args...))
	}

	// cell-state.json (skipped_cutoff / skipped_guard): absence of
	// manifest/summary/fault is normal for these cells, but a present
	// cell-state must agree with the plan and use a supported status.
	var cellState *CellState
	csPath := filepath.Join(dir, "cell-state.json")
	if fileExists(csPath) {
		data, err := os.ReadFile(csPath)
		if err != nil {
			return fail("read cell-state.json: %v", err)
		}
		var cs CellState
		if err := json.Unmarshal(data, &cs); err != nil {
			return fail("parse cell-state.json: %v", err)
		}
		if cs.CellID != plan.CellID {
			return fail("cell-state cell_id %q does not match plan cell_id %q", cs.CellID, plan.CellID)
		}
		if cs.Status != "skipped_cutoff" && cs.Status != "skipped_guard" {
			return fail("cell-state unsupported status %q", cs.Status)
		}
		cellState = &cs
		res.SkipReason = cs.Reason
	}
	var manifest *common.RunManifest
	manPath := filepath.Join(dir, "manifest.json")
	if fileExists(manPath) {
		data, err := os.ReadFile(manPath)
		if err != nil {
			return fail("read manifest.json: %v", err)
		}
		var m common.RunManifest
		if err := json.Unmarshal(data, &m); err != nil {
			return fail("parse manifest.json: %v", err)
		}
		manifest = &m
	}
	var summary *common.RunSummary
	sumPath := filepath.Join(dir, "run-summary.json")
	if fileExists(sumPath) {
		data, err := os.ReadFile(sumPath)
		if err != nil {
			return fail("read run-summary.json: %v", err)
		}
		var s common.RunSummary
		if err := json.Unmarshal(data, &s); err != nil {
			return fail("parse run-summary.json: %v", err)
		}
		summary = &s
	}
	if cellState == nil && manifest == nil && summary == nil {
		res.Status = "missing"
		lc.result = res
		return lc, nil
	}
	// Identity disagreements on present artifacts are malformed evidence:
	// fail closed instead of publishing a set-equal claim.
	if manifest != nil {
		if got := report.NormalizeProfile(manifest.Profile); got != canonProfile {
			return fail("manifest profile %q (canonical %q) disagrees with plan profile %q", manifest.Profile, got, canonProfile)
		}
		if strings.TrimSpace(manifest.Mode) != strings.TrimSpace(plan.Mode) {
			return fail("manifest mode %q disagrees with plan mode %q", manifest.Mode, plan.Mode)
		}
		if manifest.Repeat != plan.Repeat {
			return fail("manifest repeat %d disagrees with plan repeat %d", manifest.Repeat, plan.Repeat)
		}
		topo, terr := common.ParseManifestTopology(manifest.PlatformMeta)
		if terr != nil {
			return fail("manifest topology: %v", terr)
		}
		isFabric := strings.HasPrefix(canonProfile, "fabric-")
		if topo.OrdererCount != nil && isFabric && *topo.OrdererCount != int64(plan.Nodes) {
			return fail("manifest topology orderer_count %d disagrees with plan nodes %d", *topo.OrdererCount, plan.Nodes)
		}
		if topo.NodeCount != nil && !isFabric && *topo.NodeCount != int64(plan.Nodes) {
			return fail("manifest topology node_count %d disagrees with plan nodes %d", *topo.NodeCount, plan.Nodes)
		}
		if canonProfile == "fabric-raft" && topo.BatchTimeout != "" && strings.TrimSpace(plan.BatchTimeout) != "" && strings.TrimSpace(plan.BatchTimeout) != "na" && topo.BatchTimeout != strings.TrimSpace(plan.BatchTimeout) {
			return fail("manifest topology batch_timeout %q disagrees with plan batch_timeout %q", topo.BatchTimeout, plan.BatchTimeout)
		}
		res.GenesisBatchTimeoutEvidence, res.EffectiveIntervalEvidence = platformEvidence(manifest.PlatformMeta)
		res.StageStatus = manifest.StageStatus
	}
	if summary != nil {
		if got := report.NormalizeProfile(summary.Profile); got != canonProfile {
			return fail("run-summary profile %q (canonical %q) disagrees with plan profile %q", summary.Profile, got, canonProfile)
		}
		if strings.TrimSpace(summary.Mode) != strings.TrimSpace(plan.Mode) {
			return fail("run-summary mode %q disagrees with plan mode %q", summary.Mode, plan.Mode)
		}
		if summary.Repeat != plan.Repeat {
			return fail("run-summary repeat %d disagrees with plan repeat %d", summary.Repeat, plan.Repeat)
		}
		res.Applied = summary.Applied
		res.ExpectedActions = summary.ExpectedActions
		res.Rejected = summary.Rejected
		res.InvalidMvcc = summary.InvalidMvcc
		res.Timeouts = summary.Timeouts
		res.Errors = summary.Errors
		res.LatencySubmitToObserveMs = summary.LatencySubmitToObserveMs
		if summary.LatencySubmitToObserveMs != nil {
			res.P50Ms = finitePtr(summary.LatencySubmitToObserveMs.P50)
			res.P95Ms = finitePtr(summary.LatencySubmitToObserveMs.P95)
			res.P99Ms = finitePtr(summary.LatencySubmitToObserveMs.P99)
		}
		res.InvalidReasons = append([]string(nil), summary.InvalidReasons...)
		if res.InvalidReasons == nil {
			res.InvalidReasons = []string{}
		}
		res.PollsPerBlock = finitePtr(summary.PollsPerBlock)
		res.MaxBlockStallSec = finitePtr(summary.MaxBlockStallSec)
		res.DrainSec = finitePtr(summary.DrainSec)
		if summary.WindowBreakdown != nil {
			res.WindowBreakdown = summary.WindowBreakdown
		}
		res.OutageHeightDelta = summary.OutageHeightDelta
		res.OutageStallObserved = summary.OutageStallObserved
		res.ObservedInOutageCount = summary.ObservedInOutageCount
		res.OutageLostCount = summary.OutageLostCount
		res.PostRecoveryApplied = summary.PostRecoveryApplied
	}
	res.Status = classifyStatus(res.StageStatus, summary, cellState)
	res.Valid = res.Status == "valid"

	// Fault evidence: fault.json wins over manifest.Fault.
	var fault *common.FaultRecord
	faultPath := filepath.Join(dir, "fault.json")
	if fileExists(faultPath) {
		data, err := os.ReadFile(faultPath)
		if err != nil {
			return fail("read fault.json: %v", err)
		}
		var f common.FaultRecord
		if err := json.Unmarshal(data, &f); err != nil {
			return fail("parse fault.json: %v", err)
		}
		fault = &f
	}
	if fault == nil && manifest != nil {
		fault = manifest.Fault
	}
	if fault != nil {
		res.FaultType = fault.FaultType
	}

	if cellState == nil && (manifest != nil || summary != nil) {
		metricsPath := filepath.Join(dir, "node-metrics.csv")
		var rows []common.NodeMetricRow
		if fileExists(metricsPath) {
			parsed, perr := ReadNodeMetrics(metricsPath)
			if perr != nil {
				return fail("parse node-metrics.csv: %v", perr)
			}
			rows = parsed
		}
		var traceStart int64
		var windowEnd int64
		preset := ""
		if manifest != nil {
			preset = manifest.Preset
			if manifest.TraceStartTsMs != nil {
				traceStart = *manifest.TraceStartTsMs
			}
		}
		if traceStart != 0 {
			if d, ok := durationMsForPreset(preset); ok {
				windowEnd = traceStart + d
			} else if len(rows) > 0 {
				var maxTs int64
				for _, r := range rows {
					if r.TsMs > maxTs {
						maxTs = r.TsMs
					}
				}
				windowEnd = maxTs
			}
		}
		net := ComputeNetIO(rows, traceStart, windowEnd, RestartedFromFault(fault))
		// Topology: on a measurable run (stage ok) the observed consensus
		// node count must equal the plan; on partial/preflight artifacts a
		// mismatch is recorded as a reason and the cell stays classified.
		if len(rows) > 0 && net.ConsensusNodeCount != plan.Nodes {
			if res.StageStatus == common.StageOK {
				return fail("topology consensus node count %d in node-metrics disagrees with plan nodes %d", net.ConsensusNodeCount, plan.Nodes)
			}
			res.InvalidReasons = append(res.InvalidReasons, "topology_mismatch")
		}
		res.NetRxBytesTotal = net.RxBytesTotal
		res.NetTxBytesTotal = net.TxBytesTotal
		res.NetRxBytesTotalAuxiliary = net.RxBytesTotalAuxiliary
		res.NetTxBytesTotalAuxiliary = net.TxBytesTotalAuxiliary
		res.ConsensusNodeCount = net.ConsensusNodeCount
		res.AuxiliaryNodeCount = net.AuxiliaryNodeCount
		res.CPUPctPeakConsensus = finitePtr(net.CPUPctPeakConsensus)
		res.MemMBPeakConsensus = finitePtr(net.MemMBPeakConsensus)
		windowSec := 0.0
		if windowEnd > traceStart && traceStart != 0 {
			windowSec = float64(windowEnd-traceStart) / 1000.0
		}
		status, perAction, perSec := NetIOStatusAndRates(net, res.Applied, windowSec)
		res.NetIOStatus = status
		res.NetKbPerActionConsensusNode = perAction
		res.NetKbPerSecConsensusNode = perSec
	}
	// Skipped cells keep net_io_status missing (no metrics expected) unless
	// they carried a stage; applied stays 0 but missing_net_io is honest
	// because there are no samples at all. Classify zero_applied only for
	// measured cells (manifest/summary present) via NetIOStatusAndRates.
	lc.result = res
	return lc, nil
}

func discoverExtras(v2Dir string, plan *PlanV2) []CellResult {
	runsDir := filepath.Join(v2Dir, "runs")
	planRels := map[string]bool{}
	for _, c := range plan.Cells {
		planRels[filepath.Clean(filepath.FromSlash(c.RelDir))] = true
		planRels[cleanRelDir(c.RelDir)] = true
	}
	var extras []CellResult
	if !fileExists(runsDir) {
		return extras
	}
	var dirs []string
	filepath.WalkDir(runsDir, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil || !d.IsDir() {
			return nil
		}
		if fileExists(filepath.Join(path, "manifest.json")) || fileExists(filepath.Join(path, "run-summary.json")) || fileExists(filepath.Join(path, "cell-state.json")) {
			dirs = append(dirs, path)
			return filepath.SkipDir
		}
		return nil
	})
	sort.Strings(dirs)
	for _, dir := range dirs {
		rel, err := filepath.Rel(runsDir, dir)
		if err != nil {
			continue
		}
		if planRels[filepath.Clean(rel)] {
			continue
		}
		res := CellResult{
			CellID:          filepath.ToSlash(rel),
			Profile:         "",
			RelDir:          filepath.ToSlash(rel),
			Status:          "extra_not_in_plan",
			InvalidReasons:  []string{"cell_not_in_plan"},
			WindowBreakdown: map[string]common.WindowBreakdownEntry{},
			NetIOStatus:     "missing_net_io",
		}
		// Best-effort identity from manifest/summary.
		for _, name := range []string{"manifest.json", "run-summary.json"} {
			p := filepath.Join(dir, name)
			if !fileExists(p) {
				continue
			}
			data, err := os.ReadFile(p)
			if err != nil {
				continue
			}
			var probe struct {
				Profile string `json:"profile"`
				Mode    string `json:"mode"`
				Repeat  int    `json:"repeat"`
			}
			if json.Unmarshal(data, &probe) == nil {
				res.Profile = report.NormalizeProfile(probe.Profile)
				res.Mode = probe.Mode
				res.Repeat = probe.Repeat
				break
			}
		}
		extras = append(extras, res)
	}
	sort.Slice(extras, func(i, j int) bool { return extras[i].RelDir < extras[j].RelDir })
	return extras
}

func pairKeyOf(r CellResult) string {
	return strings.Join([]string{r.Exp, r.Profile, strconv.Itoa(r.Nodes), r.BatchTimeout, r.Mode}, "|")
}

func buildPairs(cells []CellResult) []PairResult {
	groups := map[string][]CellResult{}
	for _, c := range cells {
		if c.Status == "extra_not_in_plan" || c.Status == "missing" && c.CellID == "" {
			continue
		}
		k := pairKeyOf(c)
		groups[k] = append(groups[k], c)
	}
	var keys []string
	for k := range groups {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		a, b := groups[keys[i]][0], groups[keys[j]][0]
		if expOrder(a.Exp) != expOrder(b.Exp) {
			return expOrder(a.Exp) < expOrder(b.Exp)
		}
		if a.Exp != b.Exp {
			return a.Exp < b.Exp
		}
		if profileOrder(a.Profile) != profileOrder(b.Profile) {
			return profileOrder(a.Profile) < profileOrder(b.Profile)
		}
		if a.Profile != b.Profile {
			return a.Profile < b.Profile
		}
		if a.Nodes != b.Nodes {
			return a.Nodes < b.Nodes
		}
		if a.BatchTimeout != b.BatchTimeout {
			return a.BatchTimeout < b.BatchTimeout
		}
		return a.Mode < b.Mode
	})
	var pairs []PairResult
	for _, k := range keys {
		members := append([]CellResult(nil), groups[k]...)
		sort.Slice(members, func(i, j int) bool {
			if members[i].Repeat != members[j].Repeat {
				return members[i].Repeat < members[j].Repeat
			}
			return members[i].CellID < members[j].CellID
		})
		first := members[0]
		genesisEvidence, effectiveEvidence := "", ""
		for _, m := range members {
			if genesisEvidence == "" {
				genesisEvidence = m.GenesisBatchTimeoutEvidence
			}
			if effectiveEvidence == "" {
				effectiveEvidence = m.EffectiveIntervalEvidence
			}
		}
		p := PairResult{
			Exp:                  first.Exp,
			Profile:              first.Profile,
			Nodes:                first.Nodes,
			BatchTimeout:         first.BatchTimeout,
			BatchTimeoutNote:     batchTimeoutNote(first.Profile, first.BatchTimeout, genesisEvidence, effectiveEvidence),
			Mode:                 first.Mode,
			ValidRepeats:         []int{},
			NetIOEligibleRepeats: []int{},
			TotalRepeats:         len(members),
			CellStatuses:         []string{},
			Repeats:              []RepeatRef{},
		}
		if first.Profile == "fabric-smartbft" {
			genesis, effective, _ := smartbftControls(first.BatchTimeout, genesisEvidence, effectiveEvidence)
			p.GenesisBatchTimeout = genesis
			p.EffectiveRequestBatchMaxInterval = effective
		}
		for _, m := range members {
			p.Repeats = append(p.Repeats, RepeatRef{
				CellID: m.CellID, Repeat: m.Repeat, Status: m.Status, Valid: m.Valid,
				Applied: m.Applied, P50Ms: m.P50Ms, P95Ms: m.P95Ms, P99Ms: m.P99Ms,
				NetKbPerActionConsensusNode: m.NetKbPerActionConsensusNode, NetIOStatus: m.NetIOStatus,
				OutageHeightDelta: m.OutageHeightDelta, OutageStallObserved: m.OutageStallObserved,
				PostRecoveryApplied: m.PostRecoveryApplied, PollsPerBlock: m.PollsPerBlock,
			})
		}
		var p50s, p95s, p99s, nets, netSecs, cpus, mems, polls, outageDeltas []*float64
		for _, m := range members {
			p.CellStatuses = append(p.CellStatuses, m.Status)
			if !m.Valid {
				continue
			}
			p.ValidRepeats = append(p.ValidRepeats, m.Repeat)
			// D3 eligibility: a valid measurement without usable NetIO
			// (missing_net_io / zero_applied_actions) keeps its per-cell
			// evidence (status, raw totals, latency fields in cells[])
			// but feeds NO pair median and NO chart marker. It is not a
			// platform/measurement failure.
			if m.NetIOStatus != "ok" {
				continue
			}
			p.NetIOEligibleRepeats = append(p.NetIOEligibleRepeats, m.Repeat)
			p50s = append(p50s, m.P50Ms)
			p95s = append(p95s, m.P95Ms)
			p99s = append(p99s, m.P99Ms)
			polls = append(polls, m.PollsPerBlock)
			if m.OutageHeightDelta != nil {
				v := float64(*m.OutageHeightDelta)
				outageDeltas = append(outageDeltas, &v)
			}
			nets = append(nets, m.NetKbPerActionConsensusNode)
			netSecs = append(netSecs, m.NetKbPerSecConsensusNode)
			cpus = append(cpus, m.CPUPctPeakConsensus)
			mems = append(mems, m.MemMBPeakConsensus)
		}
		// Coverage describes metric completeness over NetIO-eligible
		// repeats; MeasurementCoverage describes measurement validity.
		switch {
		case len(p.NetIOEligibleRepeats) == p.TotalRepeats && p.TotalRepeats > 0:
			p.Coverage = "complete"
		case len(p.NetIOEligibleRepeats) > 0:
			p.Coverage = "partial"
		default:
			p.Coverage = "failed"
		}
		switch {
		case len(p.ValidRepeats) == p.TotalRepeats && p.TotalRepeats > 0:
			p.MeasurementCoverage = "complete"
		case len(p.ValidRepeats) > 0:
			p.MeasurementCoverage = "partial"
		default:
			p.MeasurementCoverage = "failed"
		}
		p.P50Ms = medianFloats(p50s)
		p.P95Ms = medianFloats(p95s)
		p.P99Ms = medianFloats(p99s)
		p.LatencySubmitToObserveMs = LatencyStats{
			P50: statsOf(p50s),
			P95: statsOf(p95s),
			P99: statsOf(p99s),
		}
		p.NetKbPerActionConsensusNodeMedian = medianFloats(nets)
		p.NetKbPerSecConsensusNodeMedian = medianFloats(netSecs)
		p.CPUPctPeakConsensusMedian = medianFloats(cpus)
		p.MemMBPeakConsensusMedian = medianFloats(mems)
		p.PollsPerBlockMedian = medianFloats(polls)
		p.OutageHeightDeltaMedian = medianFloats(outageDeltas)
		pairs = append(pairs, p)
	}
	if pairs == nil {
		pairs = []PairResult{}
	}
	return pairs
}

func buildScaleSeries(pairs []PairResult) []ScaleSeries {
	// Series keyed by (profile, mode) over exp_c pairs.
	groups := map[string][]PairResult{}
	var order []string
	for _, p := range pairs {
		if expSectionName(p.Exp) != "exp_c" {
			continue
		}
		k := p.Profile + "|" + p.Mode
		if _, ok := groups[k]; !ok {
			order = append(order, k)
		}
		groups[k] = append(groups[k], p)
	}
	sort.Slice(order, func(i, j int) bool {
		a := groups[order[i]][0]
		b := groups[order[j]][0]
		if profileOrder(a.Profile) != profileOrder(b.Profile) {
			return profileOrder(a.Profile) < profileOrder(b.Profile)
		}
		if a.Profile != b.Profile {
			return a.Profile < b.Profile
		}
		return a.Mode < b.Mode
	})
	var series []ScaleSeries
	for _, k := range order {
		ps := groups[k]
		sort.Slice(ps, func(i, j int) bool { return ps[i].Nodes < ps[j].Nodes })
		s := ScaleSeries{Profile: ps[0].Profile, Mode: ps[0].Mode, Points: []ScalePoint{}}
		for _, p := range ps {
			s.Points = append(s.Points, ScalePoint{
				Nodes:                p.Nodes,
				BatchTimeout:         p.BatchTimeout,
				Mode:                 p.Mode,
				Source:               "exp_c",
				NetKbPerActionMedian: p.NetKbPerActionConsensusNodeMedian,
				NetKbPerSecMedian:    p.NetKbPerSecConsensusNodeMedian,
				P50MsMedian:          p.P50Ms,
				P95MsMedian:          p.P95Ms,
				PollsPerBlockMedian:  p.PollsPerBlockMedian,
				ValidRepeats:         len(p.NetIOEligibleRepeats),
				TotalRepeats:         p.TotalRepeats,
				Coverage:             p.Coverage,
			})
		}
		series = append(series, s)
	}
	// Reuse exp_a fabric-raft bt=200ms N=4 points in Exp C BY MODE
	// (baseline, rtt50, kill1, ...): for each mode, an exp_a N=4 point is
	// joined only when Exp C has no direct N=4 point of that same mode.
	// Direct separately-run Exp C N=4 cells always win; no cell records
	// are duplicated (the reused point is a series point, not a cell).
	hasDirectN4 := map[string]bool{}
	for _, s := range series {
		if s.Profile != "fabric-raft" {
			continue
		}
		for _, pt := range s.Points {
			if pt.Nodes == 4 {
				hasDirectN4[s.Mode] = true
			}
		}
	}
	raftAByMode := map[string]PairResult{}
	{
		var candModes []string
		for _, pr := range pairs {
			if expSectionName(pr.Exp) != "exp_a" || pr.Profile != "fabric-raft" || pr.Nodes != 4 {
				continue
			}
			if pr.BatchTimeout != "" && pr.BatchTimeout != "200ms" && pr.BatchTimeout != "na" {
				continue
			}
			if _, seen := raftAByMode[pr.Mode]; !seen {
				raftAByMode[pr.Mode] = pr
				candModes = append(candModes, pr.Mode)
			} else if pr.BatchTimeout == "200ms" && raftAByMode[pr.Mode].BatchTimeout != "200ms" {
				raftAByMode[pr.Mode] = pr
			}
		}
		sort.Strings(candModes)
		for _, mode := range candModes {
			if hasDirectN4[mode] {
				continue
			}
			pr := raftAByMode[mode]
			pt := ScalePoint{
				Nodes:                pr.Nodes,
				BatchTimeout:         pr.BatchTimeout,
				Mode:                 pr.Mode,
				Source:               "exp_a_reused",
				NetKbPerActionMedian: pr.NetKbPerActionConsensusNodeMedian,
				NetKbPerSecMedian:    pr.NetKbPerSecConsensusNodeMedian,
				P50MsMedian:          pr.P50Ms,
				P95MsMedian:          pr.P95Ms,
				PollsPerBlockMedian:  pr.PollsPerBlockMedian,
				ValidRepeats:         len(pr.NetIOEligibleRepeats),
				TotalRepeats:         pr.TotalRepeats,
				Coverage:             pr.Coverage,
			}
			inserted := false
			for i := range series {
				if series[i].Profile == "fabric-raft" && series[i].Mode == mode {
					series[i].Points = append([]ScalePoint{pt}, series[i].Points...)
					sort.Slice(series[i].Points, func(a, b int) bool { return series[i].Points[a].Nodes < series[i].Points[b].Nodes })
					inserted = true
					break
				}
			}
			if !inserted {
				series = append(series, ScaleSeries{Profile: "fabric-raft", Mode: mode, Points: []ScalePoint{pt}})
			}
		}
	}
	if series == nil {
		series = []ScaleSeries{}
	}
	sort.Slice(series, func(i, j int) bool {
		if profileOrder(series[i].Profile) != profileOrder(series[j].Profile) {
			return profileOrder(series[i].Profile) < profileOrder(series[j].Profile)
		}
		if series[i].Profile != series[j].Profile {
			return series[i].Profile < series[j].Profile
		}
		return series[i].Mode < series[j].Mode
	})
	return series
}

func computeN10Status(expectedN10 int, guard N10Guard, cells []CellResult, plan *PlanV2) string {
	if expectedN10 == 0 {
		return "not_applicable"
	}
	switch guard.Decision {
	case "skipped_n7_evidence_incomplete", "skipped_host_cpu_bound", "skipped_cutoff":
		return guard.Decision
	}
	condIDs := map[string]bool{}
	for _, c := range plan.Cells {
		if c.ConditionalN10 {
			condIDs[c.CellID] = true
		}
	}
	completed, skippedCutoff := 0, 0
	for _, c := range cells {
		if !condIDs[c.CellID] {
			continue
		}
		switch c.Status {
		case "valid", "failed_measurement":
			completed++
		case "skipped_cutoff":
			skippedCutoff++
		}
	}
	if completed == expectedN10 {
		return "completed"
	}
	if skippedCutoff == expectedN10 && expectedN10 > 0 {
		return "skipped_cutoff"
	}
	if completed > 0 && skippedCutoff > 0 {
		return "partial"
	}
	if completed > 0 || skippedCutoff > 0 {
		return "partial"
	}
	return "partial"
}

func BuildSummary(plan *PlanV2, guard N10Guard, guardRaw json.RawMessage, cutoff CutoffState, cells []CellResult, extras []CellResult) *SummaryV2 {
	var planCells []CellResult
	planIDs := map[string]bool{}
	for _, c := range plan.Cells {
		planIDs[c.CellID] = true
	}
	byID := map[string]CellResult{}
	for _, c := range cells {
		byID[c.CellID] = c
	}
	completeness := PlanCompleteness{
		MissingFromPlan: []string{},
		ExtraNotInPlan:  []string{},
	}
	for _, pc := range plan.Cells {
		c, ok := byID[pc.CellID]
		if pc.ConditionalN10 {
			completeness.ExpectedN10++
		} else {
			completeness.ExpectedMandatory++
		}
		if !ok || c.Status == "missing" {
			completeness.MissingFromPlan = append(completeness.MissingFromPlan, pc.CellID)
			continue
		}
		planCells = append(planCells, c)
		switch c.Status {
		case "valid":
			completeness.Valid++
		case "failed_measurement":
			completeness.FailedMeasurement++
		case "failed_preflight":
			completeness.FailedPreflight++
		case "skipped_cutoff":
			completeness.SkippedCutoff++
		case "skipped_guard":
			completeness.SkippedGuard++
		}
	}
	sort.Strings(completeness.MissingFromPlan)
	for _, e := range extras {
		completeness.ExtraNotInPlan = append(completeness.ExtraNotInPlan, e.RelDir)
	}
	sort.Strings(completeness.ExtraNotInPlan)
	completeness.SetEqual = len(completeness.MissingFromPlan) == 0 && len(completeness.ExtraNotInPlan) == 0

	// Missing plan cells still appear in cells[] with status missing so
	// cell_statuses/coverage are honest; include them in pair grouping.
	pairMembers := append([]CellResult(nil), planCells...)
	for _, c := range cells {
		if c.Status == "missing" {
			pairMembers = append(pairMembers, c)
		}
	}
	pairs := buildPairs(pairMembers)

	var expA, expB []PairResult
	expA = []PairResult{}
	expB = []PairResult{}
	var expCPairs []PairResult
	expCPairs = []PairResult{}
	for _, p := range pairs {
		switch expSectionName(p.Exp) {
		case "exp_a":
			expA = append(expA, p)
		case "exp_b":
			expB = append(expB, p)
		case "exp_c":
			expCPairs = append(expCPairs, p)
		}
	}
	allCells := append([]CellResult(nil), cells...)
	sort.Slice(allCells, func(i, j int) bool {
		if expOrder(allCells[i].Exp) != expOrder(allCells[j].Exp) {
			return expOrder(allCells[i].Exp) < expOrder(allCells[j].Exp)
		}
		if allCells[i].Exp != allCells[j].Exp {
			return allCells[i].Exp < allCells[j].Exp
		}
		if profileOrder(allCells[i].Profile) != profileOrder(allCells[j].Profile) {
			return profileOrder(allCells[i].Profile) < profileOrder(allCells[j].Profile)
		}
		if allCells[i].Profile != allCells[j].Profile {
			return allCells[i].Profile < allCells[j].Profile
		}
		if allCells[i].Nodes != allCells[j].Nodes {
			return allCells[i].Nodes < allCells[j].Nodes
		}
		if allCells[i].Mode != allCells[j].Mode {
			return allCells[i].Mode < allCells[j].Mode
		}
		if allCells[i].Repeat != allCells[j].Repeat {
			return allCells[i].Repeat < allCells[j].Repeat
		}
		return allCells[i].CellID < allCells[j].CellID
	})
	if allCells == nil {
		allCells = []CellResult{}
	}
	sum := &SummaryV2{
		SchemaVersion:    SchemaVersionV2,
		PlanSHA256:       plan.PlanSHA256,
		PlanCompleteness: completeness,
		N10Guard:         guardRaw,
		CutoffReached:    cutoff.CutoffReached,
		ExpA:             ExpSection{Pairs: expA},
		ExpB:             ExpSection{Pairs: expB},
		ExpC:             ExpCSection{Pairs: expCPairs, Series: buildScaleSeries(pairs)},
		Cells:            allCells,
	}
	sum.N10Status = computeN10Status(completeness.ExpectedN10, guard, cells, plan)
	if sum.N10Guard == nil {
		sum.N10Guard = json.RawMessage("null")
	}
	return sum
}

type outFile struct {
	rel  string
	data []byte
}

func generateOutputs(v1ResultsDir, v1ArchiveDir, v2Dir string) ([]outFile, *SummaryV2, *V1Mechanisms, error) {
	plan, err := loadPlan(v2Dir)
	if err != nil {
		return nil, nil, nil, err
	}
	guard, guardRaw, err := loadGuard(v2Dir, plan.PlanSHA256)
	if err != nil {
		return nil, nil, nil, err
	}
	cutoff, err := loadCutoff(v2Dir, plan.PlanSHA256)
	if err != nil {
		return nil, nil, nil, err
	}
	if err := loadHostInfo(v2Dir); err != nil {
		return nil, nil, nil, err
	}
	var cells []CellResult
	for _, pc := range plan.Cells {
		lc, cerr := buildCellResult(pc, v2Dir)
		if cerr != nil {
			return nil, nil, nil, cerr
		}
		cells = append(cells, lc.result)
	}
	extras := discoverExtras(v2Dir, plan)
	summary := BuildSummary(plan, guard, guardRaw, cutoff, cells, extras)

	mech, err := BuildV1Mechanisms(v1ResultsDir, v1ArchiveDir)
	if err != nil {
		return nil, nil, nil, err
	}

	// Compact encoding keeps a full 70-cell summary well under the
	// tracked-file limit (see schema note: pair repeats are compact refs,
	// full cell records live once in cells[]).
	summaryJSON, err := json.Marshal(summary)
	if err != nil {
		return nil, nil, nil, err
	}
	summaryJSON = append(summaryJSON, '\n')
	mechJSON, err := json.MarshalIndent(mech, "", "  ")
	if err != nil {
		return nil, nil, nil, err
	}
	mechJSON = append(mechJSON, '\n')
	md := RenderSummaryMarkdown(summary, mech)
	charts := map[string]string{
		"charts/kill1-mechanisms-timeline.svg":   RenderKill1TimelineSVG(mech),
		"charts/batch-control-raft-smartbft.svg": RenderBatchControlSVG(summary, mech),
		"charts/kill2-quorum-recovery.svg":       RenderKill2QuorumSVG(summary),
		"charts/scale-n4-n7-n10.svg":             RenderScaleSVG(summary),
	}
	files := []outFile{
		{rel: "summary-v2.json", data: summaryJSON},
		{rel: "summary-v2.md", data: []byte(md)},
		{rel: "v1-mechanisms.json", data: mechJSON},
	}
	for _, rel := range []string{
		"charts/kill1-mechanisms-timeline.svg",
		"charts/batch-control-raft-smartbft.svg",
		"charts/kill2-quorum-recovery.svg",
		"charts/scale-n4-n7-n10.svg",
	} {
		data := []byte(charts[rel])
		if len(data) >= MaxSVGBytesDefault {
			return nil, nil, nil, fmt.Errorf("generated chart %s is %d bytes, limit %d", rel, len(data), MaxSVGBytesDefault)
		}
		files = append(files, outFile{rel: rel, data: data})
	}
	return files, summary, mech, nil
}

func writeFileAtomicLocal(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	// CreateTemp uses an unpredictable O_EXCL name in the destination
	// directory, so a pre-planted symlink at a predictable temp path can
	// never redirect the write; renaming over a symlinked destination
	// replaces the link itself and leaves its target untouched.
	tmpFile, err := os.CreateTemp(dir, ".v2report-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmpFile.Name()
	defer os.Remove(tmpPath)
	if _, err := tmpFile.Write(data); err != nil {
		tmpFile.Close()
		return err
	}
	if err := tmpFile.Chmod(0o644); err != nil {
		tmpFile.Close()
		return err
	}
	if err := tmpFile.Close(); err != nil {
		return err
	}
	return os.Rename(tmpPath, path)
}

func diffSummary(rel string, published, generated []byte) string {
	psha := sha256.Sum256(published)
	gsha := sha256.Sum256(generated)
	var b strings.Builder
	fmt.Fprintf(&b, "%s differs: published sha256=%x (%d bytes), generated sha256=%x (%d bytes)\n", rel, psha, len(published), gsha, len(generated))
	pubLines := strings.Split(string(published), "\n")
	genLines := strings.Split(string(generated), "\n")
	shown := 0
	for i := 0; i < len(pubLines) || i < len(genLines); i++ {
		var pl, gl string
		if i < len(pubLines) {
			pl = pubLines[i]
		}
		if i < len(genLines) {
			gl = genLines[i]
		}
		if pl != gl {
			fmt.Fprintf(&b, "  line %d:\n    published: %s\n    generated: %s\n", i+1, truncate(pl, 200), truncate(gl, 200))
			shown++
			if shown >= 5 {
				break
			}
		}
	}
	return b.String()
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "..."
}

// Run executes the v2report CLI contract. It never writes into the v1
// tree (guarded before any write) and, in verify mode, never overwrites
// published files in --v2-dir.
func Run(opts Options) error {
	if strings.TrimSpace(opts.V1ResultsDir) == "" {
		return fmt.Errorf("--v1-results is required")
	}
	if strings.TrimSpace(opts.V2Dir) == "" {
		return fmt.Errorf("--v2-dir is required")
	}
	outDir := opts.OutDir
	if strings.TrimSpace(outDir) == "" {
		outDir = opts.V2Dir
	}
	if info, err := os.Stat(opts.V1ResultsDir); err != nil || !info.IsDir() {
		if err != nil {
			return fmt.Errorf("--v1-results: %w", err)
		}
		return fmt.Errorf("--v1-results %q is not a directory", opts.V1ResultsDir)
	}
	if info, err := os.Stat(opts.V2Dir); err != nil || !info.IsDir() {
		if err != nil {
			return fmt.Errorf("--v2-dir: %w", err)
		}
		return fmt.Errorf("--v2-dir %q is not a directory", opts.V2Dir)
	}
	protected, err := protectedV1Paths(opts.V1ResultsDir)
	if err != nil {
		return err
	}
	if err := GuardOutDir(outDir, opts.V1ResultsDir); err != nil {
		return err
	}
	// F5: a separate --out-dir must never mutate the v2 input tree. When
	// the canonical output differs from the canonical input (in-place
	// publication is the canonical-equal case and stays allowed), every
	// destination inside the v2 tree is protected just like v1 — this
	// covers out subdirectories and symlinked charts aliases.
	outCanon, err := canonicalPath(outDir)
	if err != nil {
		return fmt.Errorf("resolve --out-dir: %w", err)
	}
	v2Canon, err := canonicalPath(opts.V2Dir)
	if err != nil {
		return fmt.Errorf("resolve --v2-dir: %w", err)
	}
	separateOut := outCanon != v2Canon
	if separateOut {
		protected = append(protected, v2Canon)
	}
	files, _, _, err := generateOutputs(opts.V1ResultsDir, opts.V1ArchiveDir, opts.V2Dir)
	if err != nil {
		return err
	}
	if opts.VerifyReproducible {
		tmpDir, err := os.MkdirTemp("", "v2report-verify-*")
		if err != nil {
			return err
		}
		defer os.RemoveAll(tmpDir)
		for _, f := range files {
			if err := writeFileAtomicLocal(filepath.Join(tmpDir, filepath.FromSlash(f.rel)), f.data); err != nil {
				return err
			}
		}
		var diffs strings.Builder
		mismatch := false
		for _, f := range files {
			genPath := filepath.Join(tmpDir, filepath.FromSlash(f.rel))
			genData, err := os.ReadFile(genPath)
			if err != nil {
				return err
			}
			pubPath := filepath.Join(opts.V2Dir, filepath.FromSlash(f.rel))
			pubData, err := os.ReadFile(pubPath)
			if err != nil {
				fmt.Fprintf(&diffs, "%s missing in %s: %v\n", f.rel, opts.V2Dir, err)
				mismatch = true
				continue
			}
			if !bytes.Equal(pubData, genData) {
				diffs.WriteString(diffSummary(f.rel, pubData, genData))
				mismatch = true
			}
		}
		if mismatch {
			return fmt.Errorf("verify-reproducible: generated outputs differ from published files in --v2-dir:\n%s", diffs.String())
		}
		return nil
	}
	// Preflight every actual destination (incl. symlinked subdirs such as
	// an existing out/charts) before creating any directory or file.
	rels := make([]string, 0, len(files))
	for _, f := range files {
		rels = append(rels, f.rel)
	}
	if err := preflightOutputDestinations(outDir, protected, rels); err != nil {
		return err
	}
	for _, f := range files {
		if err := writeFileAtomicLocal(filepath.Join(outDir, filepath.FromSlash(f.rel)), f.data); err != nil {
			return err
		}
	}
	return nil
}

func fptrStr(v *float64) string {
	if v == nil {
		return "null"
	}
	return strconv.FormatFloat(*v, 'g', -1, 64)
}

func mdEscape(s string) string {
	return strings.ReplaceAll(strings.ReplaceAll(s, "|", "\\|"), "\n", " ")
}

func RenderSummaryMarkdown(sum *SummaryV2, mech *V1Mechanisms) string {
	var b strings.Builder
	b.WriteString("# Seminar v2 report (summary-v2)\n\n")
	fmt.Fprintf(&b, "- plan_sha256: `%s`\n", sum.PlanSHA256)
	fmt.Fprintf(&b, "- plan set_equal: `%t` (missing_from_plan=%d, extra_not_in_plan=%d)\n", sum.PlanCompleteness.SetEqual, len(sum.PlanCompleteness.MissingFromPlan), len(sum.PlanCompleteness.ExtraNotInPlan))
	fmt.Fprintf(&b, "- expected_mandatory: `%d`, expected_n10: `%d`\n", sum.PlanCompleteness.ExpectedMandatory, sum.PlanCompleteness.ExpectedN10)
	fmt.Fprintf(&b, "- valid=%d failed_measurement=%d failed_preflight=%d skipped_cutoff=%d skipped_guard=%d\n",
		sum.PlanCompleteness.Valid, sum.PlanCompleteness.FailedMeasurement, sum.PlanCompleteness.FailedPreflight, sum.PlanCompleteness.SkippedCutoff, sum.PlanCompleteness.SkippedGuard)
	fmt.Fprintf(&b, "- n10_status: `%s`\n", sum.N10Status)
	fmt.Fprintf(&b, "- cutoff_reached: `%t`\n", sum.CutoffReached)
	if mech != nil {
		fmt.Fprintf(&b, "- v1 raw_archive_loaded: `%t` (verified_raw_files=%d)\n", mech.RawArchiveLoaded, mech.VerifiedRawFiles)
	}
	b.WriteString("\nNotes:\n\n")
	b.WriteString("- Medians are computed over NetIO-eligible repeats only (valid measurement with net_io_status=ok); other repeats keep per-cell evidence in cells[] but enter no median and no chart marker. Coverage is over eligible repeats; measurement_coverage is over valid measurements.\n")
	b.WriteString("- NetIO: consensus nodes (validator/orderer) are separated from auxiliary nodes (observer/peer); units are decimal (1000 B = 1 KB).\n")
	b.WriteString("- SmartBFT: genesis BatchTimeout (Fabric default 2s; verified stand value when present in pair notes) is separate from the effective SmartBFT RequestBatchMaxInterval for this stand (200ms) — neither is Raft BatchTimeout, and the plan batch_timeout field is never relabelled as genesis BatchTimeout.\n")
	b.WriteString("- Cells with net_io_status != \"ok\" (zero_applied_actions / missing_net_io) are excluded from NetIO medians and chart points; their per-action value is null, never NaN/Inf.\n")

	writePairs := func(title string, pairs []PairResult) {
		fmt.Fprintf(&b, "\n## %s\n\n", title)
		if len(pairs) == 0 {
			b.WriteString("No cells in this experiment section of the plan.\n")
			return
		}
		b.WriteString("| profile | nodes | batch_timeout | mode | coverage | eligible/total | cell_statuses | p50 ms | p95 ms | net KB/action/node (median) | polls/block (median) |\n")
		b.WriteString("|---|---|---|---|---|---|---|---|---|---|---|\n")
		for _, p := range pairs {
			fmt.Fprintf(&b, "| %s | %d | %s | %s | %s | %d/%d | %s | %s | %s | %s | %s |\n",
				mdEscape(p.Profile), p.Nodes, mdEscape(p.BatchTimeout), mdEscape(p.Mode), p.Coverage,
				len(p.NetIOEligibleRepeats), p.TotalRepeats, mdEscape(strings.Join(p.CellStatuses, ",")),
				fptrStr(p.P50Ms), fptrStr(p.P95Ms), fptrStr(p.NetKbPerActionConsensusNodeMedian), fptrStr(p.PollsPerBlockMedian))
		}
		// Pair notes go AFTER the intact table (a mid-table blockquote
		// would terminate the table for GFM parsers).
		for _, p := range pairs {
			if p.BatchTimeoutNote != "" {
				fmt.Fprintf(&b, "\n> %s batch_timeout=%s: %s\n", mdEscape(p.Profile), mdEscape(p.BatchTimeout), mdEscape(p.BatchTimeoutNote))
			}
		}
	}
	writePairs("Exp A — batch control", sum.ExpA.Pairs)
	writePairs("Exp B — quorum loss (kill2)", sum.ExpB.Pairs)
	writePairs("Exp C — scale", sum.ExpC.Pairs)
	if len(sum.ExpC.Series) > 0 {
		b.WriteString("\n### Exp C scale series\n\n")
		for _, s := range sum.ExpC.Series {
			pts := make([]string, 0, len(s.Points))
			for _, pt := range s.Points {
				pts = append(pts, fmt.Sprintf("N=%d net=%s p95ms=%s src=%s", pt.Nodes, fptrStr(pt.NetKbPerActionMedian), fptrStr(pt.P95MsMedian), pt.Source))
			}
			fmt.Fprintf(&b, "- %s mode=%s: %s\n", mdEscape(s.Profile), mdEscape(s.Mode), mdEscape(strings.Join(pts, "; ")))
		}
		b.WriteString(fmt.Sprintf("\nN=10 status: `%s` (skipped/partial N=10 cells are preserved above with their cell statuses, not dropped).\n", sum.N10Status))
	}
	if len(sum.PlanCompleteness.MissingFromPlan) > 0 {
		b.WriteString("\n## Missing from plan artifacts\n\n")
		for _, id := range sum.PlanCompleteness.MissingFromPlan {
			fmt.Fprintf(&b, "- %s\n", mdEscape(id))
		}
	}
	if len(sum.PlanCompleteness.ExtraNotInPlan) > 0 {
		b.WriteString("\n## Extra not in plan\n\n")
		for _, id := range sum.PlanCompleteness.ExtraNotInPlan {
			fmt.Fprintf(&b, "- %s\n", mdEscape(id))
		}
	}
	b.WriteString("\nCharts: charts/kill1-mechanisms-timeline.svg, charts/batch-control-raft-smartbft.svg, charts/kill2-quorum-recovery.svg, charts/scale-n4-n7-n10.svg\n")
	return b.String()
}
