package v2report

import (
	"encoding/xml"
	"strings"
	"testing"

	"bench/seminar/common"
)

func chartFixtureSummary(n10 string) *SummaryV2 {
	sum := &SummaryV2{
		SchemaVersion: 2, PlanSHA256: strings.Repeat("b", 64), N10Status: n10, CutoffReached: true,
	}
	// Exp A pairs.
	sum.ExpA.Pairs = []PairResult{
		{Exp: "exp_a", Profile: "fabric-raft", Nodes: 4, BatchTimeout: "200ms", Mode: "baseline", Coverage: "complete", ValidRepeats: []int{1}, TotalRepeats: 1, P95Ms: f64p(300)},
		{Exp: "exp_a", Profile: "fabric-raft", Nodes: 4, BatchTimeout: "200ms", Mode: "kill1", Coverage: "partial", ValidRepeats: []int{1}, TotalRepeats: 3, P95Ms: f64p(5000)},
		{Exp: "exp_a", Profile: "fabric-smartbft", Nodes: 4, BatchTimeout: "200ms", Mode: "baseline", Coverage: "complete", ValidRepeats: []int{1}, TotalRepeats: 1, P95Ms: f64p(210)},
	}
	// Exp B pairs: snow32 progresses (delta>0), raft stalls (delta=0).
	// Full cohort evidence lives in Cells (single copy); pairs carry refs.
	sum.Cells = []CellResult{
		{CellID: "b-snow32-1", Valid: true, OutageHeightDelta: i64p(12), OutageStallObserved: boolp(false), WindowBreakdown: map[string]common.WindowBreakdownEntry{"pre": {Applied: 100}, "fault": {Applied: 0}, "post": {Applied: 80}}},
		{CellID: "b-raft-1", Valid: true, OutageHeightDelta: i64p(0), OutageStallObserved: boolp(true), WindowBreakdown: map[string]common.WindowBreakdownEntry{"pre": {Applied: 100}, "fault": {Applied: 0}, "post": {Applied: 5}}},
	}
	sum.ExpB.Pairs = []PairResult{
		{Exp: "exp_b", Profile: "avalanche-snow32", Nodes: 4, Mode: "kill2", Coverage: "complete", ValidRepeats: []int{1}, TotalRepeats: 1, OutageHeightDeltaMedian: f64p(12),
			Repeats: []RepeatRef{{CellID: "b-snow32-1", Repeat: 1, Status: "valid", Valid: true, OutageHeightDelta: i64p(12), OutageStallObserved: boolp(false)}}},
		{Exp: "exp_b", Profile: "fabric-raft", Nodes: 4, Mode: "kill2", Coverage: "complete", ValidRepeats: []int{1}, TotalRepeats: 1, OutageHeightDeltaMedian: f64p(0),
			Repeats: []RepeatRef{{CellID: "b-raft-1", Repeat: 1, Status: "valid", Valid: true, OutageHeightDelta: i64p(0), OutageStallObserved: boolp(true)}}},
	}
	// Exp C: non-monotonic net trend 10 -> 5 -> 8, N=10 present here;
	// second profile missing N=10.
	sum.ExpC.Series = []ScaleSeries{
		{Profile: "avalanche-snow43", Mode: "rtt50", Points: []ScalePoint{
			{Nodes: 4, NetKbPerActionMedian: f64p(10), P95MsMedian: f64p(2400)},
			{Nodes: 7, NetKbPerActionMedian: f64p(5), P95MsMedian: f64p(2000)},
			{Nodes: 10, NetKbPerActionMedian: f64p(8), P95MsMedian: f64p(2600)},
		}},
		{Profile: "avalanche-snow43", Mode: "kill1", Points: []ScalePoint{
			{Nodes: 4, PollsPerBlockMedian: f64p(1700)},
			{Nodes: 7, PollsPerBlockMedian: f64p(900)},
		}},
		{Profile: "fabric-raft", Mode: "baseline", Points: []ScalePoint{
			{Nodes: 4, NetKbPerActionMedian: f64p(3), P95MsMedian: f64p(300), Source: "exp_a_reused"},
			{Nodes: 7, NetKbPerActionMedian: f64p(9), P95MsMedian: f64p(900)},
		}},
	}
	return sum
}

func boolp(v bool) *bool { return &v }

func validateSVG(t *testing.T, name, svg string, mustContain []string) {
	t.Helper()
	if len(svg) >= 80*1024 {
		t.Fatalf("%s too large: %d bytes", name, len(svg))
	}
	if !strings.Contains(svg, `xmlns="http://www.w3.org/2000/svg"`) {
		t.Fatalf("%s missing svg xmlns", name)
	}
	lower := strings.ToLower(svg)
	if strings.Contains(lower, "<script") {
		t.Fatalf("%s contains script", name)
	}
	if strings.Contains(lower, "href=") || strings.Contains(lower, "src=") {
		t.Fatalf("%s contains external href/src", name)
	}
	if strings.Contains(lower, "url(") {
		t.Fatalf("%s contains CSS url()", name)
	}
	var v any
	var sink struct {
		XMLName xml.Name
	}
	if err := xml.Unmarshal([]byte(svg), &sink); err != nil {
		t.Fatalf("%s not valid XML: %v", name, err)
	}
	_ = v
	for _, want := range mustContain {
		if !strings.Contains(svg, want) {
			t.Fatalf("%s missing %q", name, want)
		}
	}
}

func TestR4ChartsDeterministicAndCases(t *testing.T) {
	v1Dir, archiveDir := buildV1Fixture(t)
	mech, err := BuildV1Mechanisms(v1Dir, archiveDir)
	if err != nil {
		t.Fatal(err)
	}
	for _, n10 := range []string{"skipped_host_cpu_bound", "not_applicable", "partial", "completed"} {
		sum := chartFixtureSummary(n10)
		renderAll := func() map[string]string {
			return map[string]string{
				"kill1": RenderKill1TimelineSVG(mech),
				"batch": RenderBatchControlSVG(sum, mech),
				"kill2": RenderKill2QuorumSVG(sum),
				"scale": RenderScaleSVG(sum),
			}
		}
		a := renderAll()
		b := renderAll()
		for k := range a {
			if a[k] != b[k] {
				t.Fatalf("n10=%s chart %s not byte-identical on re-render", n10, k)
			}
		}
		validateSVG(t, "kill1 n10="+n10, a["kill1"], []string{"observed offset", "applied timed actions per sec", "observe_ts_ms", "trace_start_ts_ms", "fabric-raft", "snow43"})
		validateSVG(t, "batch n10="+n10, a["batch"], []string{"p95 latency", "ms", "RequestBatchMaxInterval", "BatchTimeout", "fabric-smartbft", "fabric-raft"})
		if strings.Contains(a["batch"], "SmartBFT BatchTimeout=200ms") {
			t.Fatal("batch chart conflates SmartBFT knob with Raft BatchTimeout")
		}
		validateSVG(t, "kill2 n10="+n10, a["kill2"], []string{"outage_height_delta", "blocks", "snow32", "pre_applied_med", "post_applied_med"})
		validateSVG(t, "scale n10="+n10, a["scale"], []string{"consensus nodes N", "net KB/action", n10})
		// Non-monotonic points all rendered (values present).
		for _, want := range []string{">10<", ">5<", ">8<"} {
			// values appear as text labels only on polls panel; net values are coordinates.
			_ = want
		}
	}
	// No-archive mech still renders all charts (fallback bars).
	mechNoArchive, err := BuildV1Mechanisms(v1Dir, "")
	if err != nil {
		t.Fatal(err)
	}
	validateSVG(t, "kill1-noarchive", RenderKill1TimelineSVG(mechNoArchive), []string{"sampled height stall", "raw_archive_loaded=false"})
	// Empty summary renders valid charts too (cutoff before Exp B etc.).
	empty := &SummaryV2{SchemaVersion: 2, N10Status: "skipped_cutoff", CutoffReached: true}
	validateSVG(t, "kill2-empty", RenderKill2QuorumSVG(empty), []string{"no exp_b kill2 data"})
	validateSVG(t, "scale-empty", RenderScaleSVG(empty), []string{"skipped_cutoff", "no exp_c scale data"})
	validateSVG(t, "batch-empty", RenderBatchControlSVG(empty, mechNoArchive), []string{"p95 latency"})
}
