package v2report

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"bench/seminar/common"
	"bench/seminar/report"
)

type V1Source struct {
	Profile         string  `json:"profile"`
	Mode            string  `json:"mode"`
	Repeat          int     `json:"repeat"`
	RawEventsSHA256 *string `json:"raw_events_sha256"`
	RawEventsBytes  *int64  `json:"raw_events_bytes"`
	Source          string  `json:"source"`
	Verified        bool    `json:"verified"`
}

type V1MissingCell struct {
	Profile string `json:"profile"`
	Mode    string `json:"mode"`
	Repeat  int    `json:"repeat"`
}

type RaftKill1Failures struct {
	Total               *int               `json:"total"`
	CommitStatusTimeout *int               `json:"commit_status_timeout"`
	SubmitError         *int               `json:"submit_error"`
	InvalidMvcc         *int               `json:"invalid_mvcc"`
	Rejected            *int               `json:"rejected"`
	AllWindow           []int64            `json:"all_non_applied_scheduled_offset_window_ms"`
	PerCodeWindows      map[string][]int64 `json:"per_code_scheduled_offset_windows_ms"`
}

type V1Repeat struct {
	Valid bool     `json:"valid"`
	P50Ms *float64 `json:"p50_ms"`
	P95Ms *float64 `json:"p95_ms"`
	P99Ms *float64 `json:"p99_ms"`
}

type V1Pair struct {
	Profile                  string              `json:"profile"`
	Mode                     string              `json:"mode"`
	ExpectedRepeats          int                 `json:"expected_repeats"`
	ValidRepeats             []int               `json:"valid_repeats"`
	Coverage                 string              `json:"coverage"`
	Complete                 bool                `json:"complete"`
	CompletePairV1MedianNull bool                `json:"complete_pair_v1_median_null"`
	PerRepeat                map[string]V1Repeat `json:"per_repeat"`
	ValidRepeatsMinP95Ms     *float64            `json:"valid_repeats_min_p95_ms"`
	ValidRepeatsMaxP95Ms     *float64            `json:"valid_repeats_max_p95_ms"`
	ValidRepeatsMedianP95Ms  *float64            `json:"valid_repeats_median_p95_ms"`
	ValidRepeatsMinP50Ms     *float64            `json:"valid_repeats_min_p50_ms"`
	ValidRepeatsMaxP50Ms     *float64            `json:"valid_repeats_max_p50_ms"`
	ValidRepeatsMedianP50Ms  *float64            `json:"valid_repeats_median_p50_ms"`
	V1MedianP50Ms            *float64            `json:"v1_median_p50_ms"`
	V1MedianP95Ms            *float64            `json:"v1_median_p95_ms"`
	V1MedianP99Ms            *float64            `json:"v1_median_p99_ms"`
}

type Kill1Timeline struct {
	Profile             string    `json:"profile"`
	RepeatsPresent      []int     `json:"repeats_present"`
	Seconds             []int     `json:"seconds"`
	MedianAppliedPerSec []float64 `json:"median_applied_per_sec"`
	MinAppliedPerSec    []float64 `json:"min_applied_per_sec"`
	MaxAppliedPerSec    []float64 `json:"max_applied_per_sec"`
}

type V1Mechanisms struct {
	SchemaVersion                    int                            `json:"schema_version"`
	RawArchiveLoaded                 bool                           `json:"raw_archive_loaded"`
	VerifiedRawFiles                 int                            `json:"verified_raw_files"`
	ExpectedRawFiles                 int                            `json:"expected_raw_files"`
	MissingRawFiles                  []V1MissingCell                `json:"missing_raw_files"`
	Sources                          []V1Source                     `json:"sources"`
	RaftKill1ObservedFailures        RaftKill1Failures              `json:"raft_kill1_observed_failures"`
	ClientOccupiedBlockObserveGapSec map[string]*float64            `json:"client_occupied_block_observe_gap_sec"`
	SampledHeightStallSec            map[string]*float64            `json:"sampled_height_stall_sec"`
	Kill1SampledHeightStallByProfile map[string]map[string]*float64 `json:"kill1_sampled_height_stall_sec_by_profile"`
	ClockAttribution                 []string                       `json:"clock_attribution"`
	Pairs                            []V1Pair                       `json:"pairs"`
	Kill1Timelines                   map[string]*Kill1Timeline      `json:"kill1_timelines"`
}

func sha256FileHex(path string) (string, int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", 0, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}

func archiveIndex(archiveDir string) map[string]string {
	index := map[string]string{}
	if archiveDir == "" {
		return index
	}
	filepath.WalkDir(archiveDir, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if d.IsDir() {
			return nil
		}
		if d.Name() != "raw-events.jsonl" {
			return nil
		}
		dir := filepath.Dir(path)
		repeatDir := filepath.Base(dir)
		mode := filepath.Base(filepath.Dir(dir))
		profile := filepath.Base(filepath.Dir(filepath.Dir(dir)))
		repStr := strings.TrimPrefix(repeatDir, "repeat-")
		repStr = strings.TrimPrefix(repStr, "rep-")
		rep, err := strconv.Atoi(repStr)
		if err != nil {
			return nil
		}
		key := report.NormalizeProfile(profile) + "|" + mode + "|" + strconv.Itoa(rep)
		index[key] = path
		return nil
	})
	return index
}

func readRawEventsFile(path string) ([]common.RawEvent, error) {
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

// ClientOccupiedBlockGapSec implements the pinned algorithm: timed events
// with block_number>0 and observe_ts_ms>0, minimum observe per distinct
// block, blocks sorted by first observation, max successive gap (seconds).
func ClientOccupiedBlockGapSec(events []common.RawEvent) *float64 {
	first := map[int64]int64{}
	for _, e := range events {
		if e.Phase != common.PhaseTimed || e.BlockNumber <= 0 || e.ObserveTsMs <= 0 {
			continue
		}
		if cur, ok := first[e.BlockNumber]; !ok || e.ObserveTsMs < cur {
			first[e.BlockNumber] = e.ObserveTsMs
		}
	}
	if len(first) < 2 {
		return nil
	}
	type pair struct{ block, ts int64 }
	var pairs []pair
	for b, t := range first {
		pairs = append(pairs, pair{b, t})
	}
	sort.Slice(pairs, func(i, j int) bool {
		if pairs[i].ts != pairs[j].ts {
			return pairs[i].ts < pairs[j].ts
		}
		return pairs[i].block < pairs[j].block
	})
	var best int64
	for i := 1; i < len(pairs); i++ {
		if gap := pairs[i].ts - pairs[i-1].ts; gap > best {
			best = gap
		}
	}
	v := float64(best) / 1000.0
	return &v
}

func repKey(rep int) string { return fmt.Sprintf("rep-%d", rep) }

func buildV1Pairs(v1ResultsDir string) ([]V1Pair, error) {
	path := filepath.Join(v1ResultsDir, "summary.json")
	if !fileExists(path) {
		return []V1Pair{}, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read present v1 summary %s: %w", path, err)
	}
	var agg report.AggregateSummary
	if err := json.Unmarshal(data, &agg); err != nil {
		return nil, fmt.Errorf("decode present v1 summary %s: %w", path, err)
	}
	var pairs []V1Pair
	for _, p := range agg.Pairs {
		profile := report.NormalizeProfile(p.Profile)
		vp := V1Pair{
			Profile:                  profile,
			Mode:                     p.Mode,
			ExpectedRepeats:          p.ExpectedRepeats,
			ValidRepeats:             append([]int(nil), p.ValidRepeats...),
			Complete:                 p.Complete,
			CompletePairV1MedianNull: false,
			PerRepeat:                map[string]V1Repeat{},
		}
		if vp.ValidRepeats == nil {
			vp.ValidRepeats = []int{}
		}
		var p50s, p95s []*float64
		for _, r := range p.Repeats {
			vr := V1Repeat{Valid: r.Valid}
			if r.LatencySubmitToObserveMs != nil {
				vr.P50Ms = r.LatencySubmitToObserveMs.P50
				vr.P95Ms = r.LatencySubmitToObserveMs.P95
				vr.P99Ms = r.LatencySubmitToObserveMs.P99
			}
			vp.PerRepeat[repKey(r.Repeat)] = vr
			p50s = append(p50s, vr.P50Ms)
			p95s = append(p95s, vr.P95Ms)
		}
		// Official v1 medians (null for incomplete pairs in v1 summary).
		vp.V1MedianP50Ms = p.SubmitToObserveMs.P50.Median
		vp.V1MedianP95Ms = p.SubmitToObserveMs.P95.Median
		vp.V1MedianP99Ms = p.SubmitToObserveMs.P99.Median
		vp.CompletePairV1MedianNull = !p.Complete && vp.V1MedianP95Ms == nil
		// Valid-repeat range/median computed from the valid repeats only.
		statsP95 := statsOf(p95s)
		statsP50 := statsOf(p50s)
		vp.ValidRepeatsMinP95Ms = statsP95.Min
		vp.ValidRepeatsMaxP95Ms = statsP95.Max
		vp.ValidRepeatsMedianP95Ms = statsP95.Median
		vp.ValidRepeatsMinP50Ms = statsP50.Min
		vp.ValidRepeatsMaxP50Ms = statsP50.Max
		vp.ValidRepeatsMedianP50Ms = statsP50.Median
		total := p.ExpectedRepeats
		if total == 0 {
			total = len(p.Repeats)
		}
		switch {
		case p.Complete:
			vp.Coverage = "complete"
		case len(p.ValidRepeats) == 0:
			vp.Coverage = fmt.Sprintf("failed_0of%d", total)
		default:
			vp.Coverage = fmt.Sprintf("partial_%dof%d", len(p.ValidRepeats), total)
		}
		pairs = append(pairs, vp)
	}
	sort.Slice(pairs, func(i, j int) bool {
		if profileOrder(pairs[i].Profile) != profileOrder(pairs[j].Profile) {
			return profileOrder(pairs[i].Profile) < profileOrder(pairs[j].Profile)
		}
		if pairs[i].Profile != pairs[j].Profile {
			return pairs[i].Profile < pairs[j].Profile
		}
		return pairs[i].Mode < pairs[j].Mode
	})
	if pairs == nil {
		pairs = []V1Pair{}
	}
	return pairs, nil
}

func sampledStallForCell(dir string) *float64 {
	manPath := filepath.Join(dir, "manifest.json")
	if !fileExists(manPath) {
		return nil
	}
	data, err := os.ReadFile(manPath)
	if err != nil {
		return nil
	}
	var man common.RunManifest
	if json.Unmarshal(data, &man) != nil || man.TraceStartTsMs == nil {
		return nil
	}
	metrics := filepath.Join(dir, "node-metrics.csv")
	if !fileExists(metrics) {
		return nil
	}
	rows, err := ReadNodeMetrics(metrics)
	if err != nil || len(rows) == 0 {
		return nil
	}
	durMs, ok := durationMsForPreset(man.Preset)
	if !ok {
		durMs = 180000
	}
	return report.MaxBlockStallSecWindowed(rows, *man.TraceStartTsMs, *man.TraceStartTsMs+durMs)
}

func v1TraceStartMs(v1ResultsDir, profile string, rep int) (int64, bool) {
	path := filepath.Join(v1ResultsDir, "runs", profile, "kill1", repKey(rep), "manifest.json")
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	var man common.RunManifest
	if json.Unmarshal(data, &man) != nil || man.TraceStartTsMs == nil {
		return 0, false
	}
	return *man.TraceStartTsMs, true
}

func BuildV1Mechanisms(v1ResultsDir, v1ArchiveDir string) (*V1Mechanisms, error) {
	mech := &V1Mechanisms{
		SchemaVersion:                    1,
		MissingRawFiles:                  []V1MissingCell{},
		Sources:                          []V1Source{},
		ClientOccupiedBlockObserveGapSec: map[string]*float64{},
		SampledHeightStallSec:            map[string]*float64{},
		Kill1SampledHeightStallByProfile: map[string]map[string]*float64{},
		ClockAttribution: []string{
			"client_occupied_block_observe_gap_sec: raw-events.jsonl client observe_ts_ms clock, timed events with block_number>0, min observe per distinct block (block-boundary times, not a specific action_id)",
			"sampled_height_stall_sec: node-metrics.csv node clock (ts_ms), shared windowed API MaxBlockStallSecWindowed over [trace_start, trace_start+180s] for preset full; distinct from the unwindowed v1 max_block_stall_sec artifact (~176s drain tail)",
			"scheduled_offset_ms windows: client schedule clock (scheduled_offset_ms), used only for failure windows; kill1 timelines bucket by (observe_ts_ms - trace_start_ts_ms) per run manifest (client observe clock)",
		},
		Pairs: []V1Pair{},
	}
	// Load digests (audit source).
	var digests *report.RawDigests
	digestPath := filepath.Join(v1ResultsDir, "raw-digests.json")
	if fileExists(digestPath) {
		data, err := os.ReadFile(digestPath)
		if err != nil {
			return nil, err
		}
		var d report.RawDigests
		if err := json.Unmarshal(data, &d); err != nil {
			return nil, fmt.Errorf("parse %s: %w", digestPath, err)
		}
		digests = &d
	} else if v1ArchiveDir != "" {
		return nil, fmt.Errorf("raw-digests.json not found in --v1-results %q (required to verify --v1-archive-dir)", v1ResultsDir)
	}

	index := map[string]string{}
	if v1ArchiveDir != "" {
		if info, err := os.Stat(v1ArchiveDir); err != nil || !info.IsDir() {
			if err != nil {
				return nil, fmt.Errorf("--v1-archive-dir: %w", err)
			}
			return nil, fmt.Errorf("--v1-archive-dir %q is not a directory", v1ArchiveDir)
		}
		index = archiveIndex(v1ArchiveDir)
		mech.RawArchiveLoaded = true
	}

	// verifiedPaths is the ONLY subset of the archive that may serve as
	// evidence for derived stats/timelines: entries whose SHA-256 (and
	// size) matched raw-digests.json. Extra archive files (e.g. rep-4)
	// are never evidence.
	verifiedPaths := map[string]string{}
	if digests != nil {
		for _, c := range digests.Cells {
			profile := report.NormalizeProfile(c.Profile)
			src := V1Source{
				Profile:         profile,
				Mode:            c.Mode,
				Repeat:          c.Repeat,
				RawEventsSHA256: c.RawEventsSha256,
				RawEventsBytes:  c.RawEventsBytes,
				Source:          c.Source,
			}
			if c.RawEventsSha256 == nil {
				mech.MissingRawFiles = append(mech.MissingRawFiles, V1MissingCell{Profile: profile, Mode: c.Mode, Repeat: c.Repeat})
				mech.Sources = append(mech.Sources, src)
				continue
			}
			mech.ExpectedRawFiles++
			if v1ArchiveDir != "" {
				key := profile + "|" + c.Mode + "|" + strconv.Itoa(c.Repeat)
				path, ok := index[key]
				if !ok {
					return nil, fmt.Errorf("v1 archive: missing raw-events.jsonl for %s/%s/rep-%d (expected sha256 %s)", profile, c.Mode, c.Repeat, *c.RawEventsSha256)
				}
				sum, n, err := sha256FileHex(path)
				if err != nil {
					return nil, err
				}
				if sum != *c.RawEventsSha256 {
					return nil, fmt.Errorf("v1 archive SHA-256 mismatch for %s/%s/rep-%d: got %s, expected %s (file %s)", profile, c.Mode, c.Repeat, sum, *c.RawEventsSha256, path)
				}
				if c.RawEventsBytes != nil && n != *c.RawEventsBytes {
					return nil, fmt.Errorf("v1 archive size mismatch for %s/%s/rep-%d: got %d, expected %d", profile, c.Mode, c.Repeat, n, *c.RawEventsBytes)
				}
				mech.VerifiedRawFiles++
				verifiedPaths[key] = path
				src.Verified = true
				src.Source = "archive"
			}
			mech.Sources = append(mech.Sources, src)
		}
	}
	sort.Slice(mech.Sources, func(i, j int) bool {
		if profileOrder(mech.Sources[i].Profile) != profileOrder(mech.Sources[j].Profile) {
			return profileOrder(mech.Sources[i].Profile) < profileOrder(mech.Sources[j].Profile)
		}
		if mech.Sources[i].Profile != mech.Sources[j].Profile {
			return mech.Sources[i].Profile < mech.Sources[j].Profile
		}
		if mech.Sources[i].Mode != mech.Sources[j].Mode {
			return mech.Sources[i].Mode < mech.Sources[j].Mode
		}
		return mech.Sources[i].Repeat < mech.Sources[j].Repeat
	})
	sort.Slice(mech.MissingRawFiles, func(i, j int) bool {
		if mech.MissingRawFiles[i].Profile != mech.MissingRawFiles[j].Profile {
			return mech.MissingRawFiles[i].Profile < mech.MissingRawFiles[j].Profile
		}
		if mech.MissingRawFiles[i].Mode != mech.MissingRawFiles[j].Mode {
			return mech.MissingRawFiles[i].Mode < mech.MissingRawFiles[j].Mode
		}
		return mech.MissingRawFiles[i].Repeat < mech.MissingRawFiles[j].Repeat
	})

	// Sampled height stall from v1 node-metrics (node clock), independent
	// of the raw archive. Scans runs/<profileDir>/kill1/rep-N.
	profiles := []string{"avalanche-snow32", "avalanche-snow43", "besu-qbft", "fabric-raft", "fabric-smartbft"}
	for _, profile := range profiles {
		byRep := map[string]*float64{}
		for rep := 1; rep <= 9; rep++ {
			dir := filepath.Join(v1ResultsDir, "runs", profile, "kill1", repKey(rep))
			if !fileExists(filepath.Join(dir, "manifest.json")) {
				continue
			}
			v := sampledStallForCell(dir)
			byRep[repKey(rep)] = v
			if profile == "fabric-raft" {
				mech.SampledHeightStallSec[repKey(rep)] = v
			}
		}
		if len(byRep) > 0 {
			mech.Kill1SampledHeightStallByProfile[profile] = byRep
		}
	}

	pairs, perr := buildV1Pairs(v1ResultsDir)
	if perr != nil {
		return nil, perr
	}
	mech.Pairs = pairs

	if v1ArchiveDir == "" {
		// Honest absence: no fabricated counts, windows, or timelines.
		mech.Kill1Timelines = nil
		mech.RaftKill1ObservedFailures = RaftKill1Failures{
			AllWindow:      nil,
			PerCodeWindows: nil,
		}
		return mech, nil
	}

	verifiedRepKeys := func(profile string) []int {
		var reps []int
		for rep := 1; rep <= 99; rep++ {
			if _, ok := verifiedPaths[profile+"|kill1|"+strconv.Itoa(rep)]; ok {
				reps = append(reps, rep)
			}
		}
		return reps
	}

	// Archive-backed extraction, verified entries only.
	// Raft kill1 failures + client gaps over digest-verified reps.
	var timeoutCnt, submitCnt, invalidCnt, rejectedCnt int
	timeoutWin := []int64(nil)
	submitWin := []int64(nil)
	invalidWin := []int64(nil)
	allWin := []int64(nil)
	extendWin := func(win []int64, v int64) []int64 {
		if win == nil {
			return []int64{v, v}
		}
		if v < win[0] {
			win[0] = v
		}
		if v > win[1] {
			win[1] = v
		}
		return win
	}
	for _, rep := range verifiedRepKeys("fabric-raft") {
		path := verifiedPaths["fabric-raft|kill1|"+strconv.Itoa(rep)]
		events, err := readRawEventsFile(path)
		if err != nil {
			return nil, err
		}
		mech.ClientOccupiedBlockObserveGapSec[repKey(rep)] = ClientOccupiedBlockGapSec(events)
		for _, e := range events {
			isNonApplied := false
			switch e.ErrorCode {
			case "commit_status_timeout":
				timeoutCnt++
				timeoutWin = extendWin(timeoutWin, e.ScheduledOffsetMs)
				isNonApplied = true
			case "submit_error":
				submitCnt++
				submitWin = extendWin(submitWin, e.ScheduledOffsetMs)
				isNonApplied = true
			case "invalid_mvcc":
				invalidCnt++
				invalidWin = extendWin(invalidWin, e.ScheduledOffsetMs)
				isNonApplied = true
			}
			if e.Status == "rejected" {
				rejectedCnt++
				isNonApplied = true
			}
			if isNonApplied {
				allWin = extendWin(allWin, e.ScheduledOffsetMs)
			}
		}
	}
	total := timeoutCnt + submitCnt + invalidCnt + rejectedCnt
	mech.RaftKill1ObservedFailures = RaftKill1Failures{
		Total:               &total,
		CommitStatusTimeout: &timeoutCnt,
		SubmitError:         &submitCnt,
		InvalidMvcc:         &invalidCnt,
		Rejected:            &rejectedCnt,
		AllWindow:           allWin,
		PerCodeWindows:      map[string][]int64{},
	}
	if timeoutWin != nil {
		mech.RaftKill1ObservedFailures.PerCodeWindows["commit_status_timeout"] = timeoutWin
	}
	if submitWin != nil {
		mech.RaftKill1ObservedFailures.PerCodeWindows["submit_error"] = submitWin
	}
	if invalidWin != nil {
		mech.RaftKill1ObservedFailures.PerCodeWindows["invalid_mvcc"] = invalidWin
	}

	// Per-second kill1 timelines: CLIENT-OBSERVED applied completions
	// bucketed by (observe_ts_ms - trace_start_ts_ms) using each run's own
	// manifest trace start. Scheduled offsets are never plotted here;
	// they remain only in the separate failure-window metric above.
	timelines := map[string]*Kill1Timeline{}
	for _, profile := range profiles {
		perRep := map[int]map[int]int{}
		var repsPresent []int
		for _, rep := range verifiedRepKeys(profile) {
			path := verifiedPaths[profile+"|kill1|"+strconv.Itoa(rep)]
			traceStart, ok := v1TraceStartMs(v1ResultsDir, profile, rep)
			if !ok {
				continue
			}
			events, err := readRawEventsFile(path)
			if err != nil {
				return nil, err
			}
			buckets := map[int]int{}
			for _, e := range events {
				if e.Phase != "" && e.Phase != common.PhaseTimed {
					continue
				}
				if e.Status != "applied" || e.ObserveTsMs <= 0 {
					continue
				}
				rel := e.ObserveTsMs - traceStart
				if rel < 0 {
					continue
				}
				buckets[int(rel/1000)]++
			}
			perRep[rep] = buckets
			repsPresent = append(repsPresent, rep)
		}
		if len(repsPresent) == 0 {
			continue
		}
		maxSec := 0
		for _, buckets := range perRep {
			for s := range buckets {
				if s > maxSec {
					maxSec = s
				}
			}
		}
		if maxSec > 3600 {
			maxSec = 3600
		}
		tl := &Kill1Timeline{Profile: profile, RepeatsPresent: repsPresent}
		for s := 0; s <= maxSec; s++ {
			var vals []float64
			for _, rep := range repsPresent {
				vals = append(vals, float64(perRep[rep][s]))
			}
			sort.Float64s(vals)
			med := medianFloats(func() []*float64 {
				var ps []*float64
				for _, v := range vals {
					vv := v
					ps = append(ps, &vv)
				}
				return ps
			}())
			tl.Seconds = append(tl.Seconds, s)
			if med != nil {
				tl.MedianAppliedPerSec = append(tl.MedianAppliedPerSec, *med)
			} else {
				tl.MedianAppliedPerSec = append(tl.MedianAppliedPerSec, 0)
			}
			tl.MinAppliedPerSec = append(tl.MinAppliedPerSec, vals[0])
			tl.MaxAppliedPerSec = append(tl.MaxAppliedPerSec, vals[len(vals)-1])
		}
		timelines[profile] = tl
	}
	if len(timelines) > 0 {
		mech.Kill1Timelines = timelines
	}
	return mech, nil
}

func (m *V1Mechanisms) Pair(profile, mode string) *V1Pair {
	profile = report.NormalizeProfile(profile)
	for i := range m.Pairs {
		if m.Pairs[i].Profile == profile && m.Pairs[i].Mode == mode {
			return &m.Pairs[i]
		}
	}
	return nil
}
