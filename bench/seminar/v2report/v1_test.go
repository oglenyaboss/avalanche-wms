package v2report

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"bench/seminar/common"
	"bench/seminar/report"
)

const v1Trace = int64(1000000)

func rawEventLine(e common.RawEvent) string {
	data, _ := json.Marshal(e)
	return string(data)
}

// buildV1Fixture: digests + archive for fabric-raft kill1 reps 1..3 with
// pinned windows/gaps, node-metrics for sampled stall, and a v1 summary
// with complete + partial_2of3 pairs.
func buildV1Fixture(t *testing.T) (v1Dir, archiveDir string) {
	t.Helper()
	root := t.TempDir()
	v1Dir = filepath.Join(root, "v1results")
	archiveDir = filepath.Join(root, "archive")
	if err := os.MkdirAll(v1Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(archiveDir, 0o755); err != nil {
		t.Fatal(err)
	}
	gaps := map[int][2]int64{1: {58275, 70019}, 2: {58522, 69524}, 3: {58270, 68022}}   // -> 11.744/11.002/9.752
	stalls := map[int][2]int64{1: {60114, 72188}, 2: {60312, 72389}, 3: {60308, 70368}} // -> 12.074/12.077/10.060 (from h43 first obs)
	var digestCells []report.RawDigestEntry
	for rep := 1; rep <= 3; rep++ {
		var lines []string
		ev := func(sched, observe int64, block int64, status, code string) {
			lines = append(lines, rawEventLine(common.RawEvent{
				SchemaVersion: "v1", Phase: "timed", ScheduledOffsetMs: sched,
				SubmitTsMs: v1Trace + sched, ObserveTsMs: observe, BlockNumber: block,
				Status: status, ErrorCode: code, Window: "pre",
			}))
		}
		// Occupied blocks 42 and 43 (first observations define the gap).
		ev(56250, v1Trace+gaps[rep][0], 42, "applied", "")
		ev(60500, v1Trace+gaps[rep][1], 43, "applied", "")
		// commit_status_timeout inside [58250,60000]
		ev(58250, v1Trace+360000, 0, "timeout", "commit_status_timeout")
		ev(60000, v1Trace+360000, 0, "timeout", "commit_status_timeout")
		// submit_error inside [60250,61000]
		ev(60250, v1Trace+360000, 0, "error", "submit_error")
		ev(61000, v1Trace+360000, 0, "error", "submit_error")
		sort.Strings(lines)
		content := strings.Join(lines, "\n") + "\n"
		p := filepath.Join(archiveDir, "fabric-raft", "kill1", repKey(rep), "raw-events.jsonl")
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256([]byte(content))
		sumHex := hex.EncodeToString(sum[:])
		size := int64(len(content))
		digestCells = append(digestCells, report.RawDigestEntry{
			Profile: "fabric-raft", Mode: "kill1", Repeat: rep,
			RawEventsSha256: &sumHex, RawEventsBytes: &size, Source: "archive",
		})
		// v1 runs manifest + node-metrics for sampled stall.
		dir := filepath.Join(v1Dir, "runs", "fabric-raft", "kill1", repKey(rep))
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		writeJSON(t, filepath.Join(dir, "manifest.json"), common.RunManifest{
			SchemaVersion: "v1", Profile: "fabric-raft", Mode: "kill1", Repeat: rep,
			Preset: "full", TraceStartTsMs: i64p(v1Trace), StageStatus: "ok",
			PlatformMeta: map[string]string{},
		})
		var b strings.Builder
		b.WriteString("ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id\n")
		fmt.Fprintf(&b, "%d,orderer1,orderer,41,,true,,,,,,\n", v1Trace+stalls[rep][0]-4000)
		fmt.Fprintf(&b, "%d,orderer1,orderer,42,,true,,,,,,\n", v1Trace+stalls[rep][0]-2000)
		fmt.Fprintf(&b, "%d,orderer1,orderer,43,,true,,,,,,\n", v1Trace+stalls[rep][0])
		fmt.Fprintf(&b, "%d,orderer1,orderer,43,,true,,,,,,\n", v1Trace+stalls[rep][0]+2000)
		fmt.Fprintf(&b, "%d,orderer1,orderer,44,,true,,,,,,\n", v1Trace+stalls[rep][1])
		fmt.Fprintf(&b, "%d,orderer1,orderer,45,,true,,,,,,\n", v1Trace+stalls[rep][1]+2000)
		fmt.Fprintf(&b, "%d,orderer1,orderer,46,,true,,,,,,\n", v1Trace+stalls[rep][1]+4000)
		if err := os.WriteFile(filepath.Join(dir, "node-metrics.csv"), []byte(b.String()), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	writeJSON(t, filepath.Join(v1Dir, "raw-digests.json"), report.RawDigests{
		SchemaVersion: "v1", Cells: digestCells,
	})
	// v1 summary with complete + partial pairs.
	mkPair := func(profile, mode string, complete bool, valid []int, lat map[int][3]float64) report.PairAggregate {
		p := report.PairAggregate{
			Profile: profile, Mode: mode, ExpectedRepeats: 3,
			ValidRepeats: valid, Complete: complete,
			Repeats: []report.RepeatResult{},
		}
		for _, r := range valid {
			v := lat[r]
			p.Repeats = append(p.Repeats, report.RepeatResult{
				Repeat: r, Valid: true, StageStatus: "ok",
				LatencySubmitToObserveMs: &common.Percentiles{P50: f64p(v[0]), P95: f64p(v[1]), P99: f64p(v[2])},
			})
		}
		if complete {
			// median of values (odd count fixture uses 1 valid repeat for simplicity in medians below via stats fields)
			med := medianFloats([]*float64{f64p(lat[valid[0]][1])})
			p.SubmitToObserveMs.P95.Median = med
			p.SubmitToObserveMs.P50.Median = medianFloats([]*float64{f64p(lat[valid[0]][0])})
		}
		return p
	}
	agg := report.AggregateSummary{
		SchemaVersion: "v1", Preset: "full", ExpectedRepeats: 3,
		Pairs: []report.PairAggregate{
			mkPair("fabric-smartbft", "baseline", true, []int{1}, map[int][3]float64{1: {100, 200, 300}}),
			mkPair("fabric-raft", "rtt50", false, []int{2, 3}, map[int][3]float64{2: {1100, 2213, 3000}, 3: {1200, 2214, 3100}}),
			mkPair("fabric-smartbft", "rtt50", false, []int{1, 3}, map[int][3]float64{1: {150, 377, 900}, 3: {160, 377, 950}}),
			mkPair("fabric-smartbft", "kill1", true, []int{1}, map[int][3]float64{1: {102, 205, 400}}),
			mkPair("fabric-raft", "baseline", true, []int{1}, map[int][3]float64{1: {1000, 2012, 2100}}),
		},
	}
	writeJSON(t, filepath.Join(v1Dir, "summary.json"), agg)
	return v1Dir, archiveDir
}

func TestR3V1ExtractorVerifiedArchive(t *testing.T) {
	v1Dir, archiveDir := buildV1Fixture(t)
	mech, err := BuildV1Mechanisms(v1Dir, archiveDir)
	if err != nil {
		t.Fatal(err)
	}
	if !mech.RawArchiveLoaded || mech.VerifiedRawFiles != 3 {
		t.Fatalf("loaded=%t verified=%d want true/3", mech.RawArchiveLoaded, mech.VerifiedRawFiles)
	}
	f := mech.RaftKill1ObservedFailures
	if f.Total == nil || *f.Total != 12 {
		t.Fatalf("total=%v want 12 (4/rep x3)", f.Total)
	}
	if f.CommitStatusTimeout == nil || *f.CommitStatusTimeout != 6 || *f.SubmitError != 6 {
		t.Fatalf("counts timeout=%v submit=%v", f.CommitStatusTimeout, f.SubmitError)
	}
	if len(f.AllWindow) != 2 || f.AllWindow[0] != 58250 || f.AllWindow[1] != 61000 {
		t.Fatalf("all window=%v want [58250 61000]", f.AllWindow)
	}
	if w := f.PerCodeWindows["commit_status_timeout"]; len(w) != 2 || w[0] != 58250 || w[1] != 60000 {
		t.Fatalf("timeout window=%v want [58250 60000]", w)
	}
	if w := f.PerCodeWindows["submit_error"]; len(w) != 2 || w[0] != 60250 || w[1] != 61000 {
		t.Fatalf("submit window=%v want [60250 61000]", w)
	}
	wantGaps := map[string]float64{"rep-1": 11.744, "rep-2": 11.002, "rep-3": 9.752}
	for k, want := range wantGaps {
		got := mech.ClientOccupiedBlockObserveGapSec[k]
		if got == nil || *got != want {
			t.Fatalf("gap %s=%v want %v", k, *got, want)
		}
	}
	wantStalls := map[string]float64{"rep-1": 12.074, "rep-2": 12.077, "rep-3": 10.060}
	for k, want := range wantStalls {
		got := mech.SampledHeightStallSec[k]
		if got == nil || *got != want {
			t.Fatalf("stall %s=%v want %v", k, *got, want)
		}
	}
	// partial_2of3 structured per_repeat (M12) for both rtt50 pairs.
	for _, tc := range []struct {
		profile, mode string
		reps          []string
	}{
		{"fabric-raft", "rtt50", []string{"rep-2", "rep-3"}},
		{"fabric-smartbft", "rtt50", []string{"rep-1", "rep-3"}},
	} {
		p := mech.Pair(tc.profile, tc.mode)
		if p == nil {
			t.Fatalf("pair %s/%s missing", tc.profile, tc.mode)
		}
		if p.Coverage != "partial_2of3" || !p.CompletePairV1MedianNull {
			t.Fatalf("%s/%s coverage=%q medianNull=%t", tc.profile, tc.mode, p.Coverage, p.CompletePairV1MedianNull)
		}
		for _, r := range tc.reps {
			vr, ok := p.PerRepeat[r]
			if !ok || vr.P95Ms == nil {
				t.Fatalf("%s/%s per_repeat[%s]=%+v", tc.profile, tc.mode, r, vr)
			}
		}
		if p.ValidRepeatsMinP95Ms == nil || p.ValidRepeatsMaxP95Ms == nil || p.ValidRepeatsMedianP95Ms == nil {
			t.Fatalf("%s/%s valid repeat p95 range/median must be set", tc.profile, tc.mode)
		}
	}
	if mech.Kill1Timelines == nil || mech.Kill1Timelines["fabric-raft"] == nil {
		t.Fatal("timelines must be present with verified archive")
	}
}

func TestR3V1TamperedByteRejected(t *testing.T) {
	v1Dir, archiveDir := buildV1Fixture(t)
	p := filepath.Join(archiveDir, "fabric-raft", "kill1", "rep-1", "raw-events.jsonl")
	data, err := os.ReadFile(p)
	if err != nil {
		t.Fatal(err)
	}
	data[5] ^= 0x01
	if err := os.WriteFile(p, data, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := BuildV1Mechanisms(v1Dir, archiveDir); err == nil {
		t.Fatal("tampered raw file must be rejected (exit != 0 at CLI)")
	}
}

func TestR3V1NoArchiveHonestAbsence(t *testing.T) {
	v1Dir, _ := buildV1Fixture(t)
	mech, err := BuildV1Mechanisms(v1Dir, "")
	if err != nil {
		t.Fatal(err)
	}
	if mech.RawArchiveLoaded || mech.VerifiedRawFiles != 0 {
		t.Fatalf("loaded=%t verified=%d want false/0", mech.RawArchiveLoaded, mech.VerifiedRawFiles)
	}
	if mech.Kill1Timelines != nil {
		t.Fatal("timelines must be null without archive (no fabricated per-second series)")
	}
	if mech.RaftKill1ObservedFailures.AllWindow != nil || mech.RaftKill1ObservedFailures.Total != nil {
		t.Fatal("raft failure windows/counts must be null without archive")
	}
	if len(mech.ClientOccupiedBlockObserveGapSec) != 0 {
		t.Fatal("client gaps must be empty without archive")
	}
	// JSON encodes timelines as null.
	data, err := json.Marshal(mech)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"kill1_timelines":null`) {
		t.Fatalf("expected null timelines in JSON: %s", data)
	}
}
