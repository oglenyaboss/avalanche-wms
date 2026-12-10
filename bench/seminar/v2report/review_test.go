package v2report

import (
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"bench/seminar/common"
)

// F4: an extra unverified archive repeat is never evidence.
func TestF4ExtraRep4Ignored(t *testing.T) {
	v1Dir, archiveDir := buildV1Fixture(t)
	extraDir := filepath.Join(archiveDir, "fabric-raft", "kill1", "rep-4")
	if err := os.MkdirAll(extraDir, 0o755); err != nil {
		t.Fatal(err)
	}
	// Extra trace: many failures + applied observations if (wrongly) read.
	var lines []string
	for i := 0; i < 50; i++ {
		lines = append(lines, rawEventLine(common.RawEvent{
			SchemaVersion: "v1", Phase: "timed", ScheduledOffsetMs: int64(58250 + i),
			SubmitTsMs: v1Trace + 58250, ObserveTsMs: v1Trace + 60000,
			Status: "timeout", ErrorCode: "commit_status_timeout", Window: "pre",
		}))
	}
	if err := os.WriteFile(filepath.Join(extraDir, "raw-events.jsonl"), []byte(strings.Join(lines, "\n")+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	mech, err := BuildV1Mechanisms(v1Dir, archiveDir)
	if err != nil {
		t.Fatal(err)
	}
	if mech.VerifiedRawFiles != 3 {
		t.Fatalf("verified=%d want 3", mech.VerifiedRawFiles)
	}
	f := mech.RaftKill1ObservedFailures
	if f.Total == nil || *f.Total != 12 {
		t.Fatalf("total=%v want 12 (extra rep-4 must not double failures)", f.Total)
	}
	if _, ok := mech.ClientOccupiedBlockObserveGapSec["rep-4"]; ok {
		t.Fatal("rep-4 must not appear in client gaps")
	}
	tl := mech.Kill1Timelines["fabric-raft"]
	if tl == nil {
		t.Fatal("raft timeline missing")
	}
	if fmt.Sprint(tl.RepeatsPresent) != "[1 2 3]" {
		t.Fatalf("timeline repeats=%v want [1 2 3]", tl.RepeatsPresent)
	}
}

// F1: timeline buckets by client observation relative to trace_start.
func TestF1TimelineObservedBuckets(t *testing.T) {
	v1Dir, archiveDir := buildV1Fixture(t)
	mech, err := BuildV1Mechanisms(v1Dir, archiveDir)
	if err != nil {
		t.Fatal(err)
	}
	tl := mech.Kill1Timelines["fabric-raft"]
	if tl == nil {
		t.Fatal("raft timeline missing")
	}
	at := func(sec int) float64 {
		for i, s := range tl.Seconds {
			if s == sec {
				return tl.MedianAppliedPerSec[i]
			}
		}
		return -1
	}
	atMax := func(sec int) float64 {
		for i, s := range tl.Seconds {
			if s == sec {
				return tl.MaxAppliedPerSec[i]
			}
		}
		return -1
	}
	// Fixture: block42 applied observed at +58s bucket, block43 observed
	// at +68/+69/+70s per rep; second 64 has NO observation in any rep
	// (scheduled demand there is irrelevant to the observed timeline).
	if got := at(64); got != 0 {
		t.Fatalf("observed second 64 median=%v want 0", got)
	}
	if got := atMax(64); got != 0 {
		t.Fatalf("observed second 64 max=%v want 0 (no rep observed applied then)", got)
	}
	if got := atMax(58); got != 1 {
		t.Fatalf("observed second 58 max=%v want 1", got)
	}
	if got := atMax(70); got != 1 {
		t.Fatalf("observed second 70 max=%v want 1", got)
	}
	// Scheduled-offset failure windows unchanged (calibrated separately).
	f := mech.RaftKill1ObservedFailures
	if len(f.AllWindow) != 2 || f.AllWindow[0] != 58250 || f.AllWindow[1] != 61000 {
		t.Fatalf("all window=%v", f.AllWindow)
	}
	if w := f.PerCodeWindows["commit_status_timeout"]; len(w) != 2 || w[0] != 58250 || w[1] != 60000 {
		t.Fatalf("timeout window=%v", w)
	}
}

// F7: present-but-corrupt v1 summary propagates.
func TestF7MalformedV1SummaryPropagates(t *testing.T) {
	v1Dir, archiveDir := buildV1Fixture(t)
	if err := os.WriteFile(filepath.Join(v1Dir, "summary.json"), []byte("{invalid"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := BuildV1Mechanisms(v1Dir, archiveDir); err == nil {
		t.Fatal("malformed present v1 summary must propagate an error")
	}
	if _, err := BuildV1Mechanisms(v1Dir, ""); err == nil {
		t.Fatal("malformed present v1 summary must propagate even without archive")
	}
}

// F5: separate out-dir never mutates v2 input.
func TestF5SeparateOutNeverMutatesV2(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	planBefore := mustRead(t, filepath.Join(v2Dir, "run-plan.json"))
	// Subdir inside v2.
	preview := filepath.Join(v2Dir, "preview")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: preview}); err == nil {
		t.Fatal("separate out-dir inside v2 must be rejected")
	}
	if _, err := os.Stat(preview); err == nil {
		t.Fatal("created preview dir inside v2 input")
	}
	// charts symlink alias into v2/charts with a sentinel publication.
	chartsDir := filepath.Join(v2Dir, "charts")
	if err := os.MkdirAll(chartsDir, 0o755); err != nil {
		t.Fatal(err)
	}
	sentinel := filepath.Join(chartsDir, "scale-n4-n7-n10.svg")
	if err := os.WriteFile(sentinel, []byte("previous publication"), 0o644); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	separate := filepath.Join(root, "separate")
	if err := os.MkdirAll(separate, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(chartsDir, filepath.Join(separate, "charts")); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: separate}); err == nil {
		t.Fatal("separate out with charts symlink into v2 must be rejected")
	}
	if got := string(mustRead(t, sentinel)); got != "previous publication" {
		t.Fatalf("v2 sentinel overwritten: %q", got)
	}
	if _, err := os.Stat(filepath.Join(separate, "summary-v2.json")); err == nil {
		t.Fatal("wrote into separate out before preflight failure")
	}
	// Sibling separate out works and leaves inputs byte-identical.
	sibling := filepath.Join(root, "sibling")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: sibling}); err != nil {
		t.Fatal(err)
	}
	if string(mustRead(t, filepath.Join(v2Dir, "run-plan.json"))) != string(planBefore) {
		t.Fatal("separate out mutated v2 run-plan.json")
	}
	if got := string(mustRead(t, sentinel)); got != "previous publication" {
		t.Fatalf("sibling run mutated v2 charts sentinel: %q", got)
	}
	// In-place (default) publication still works.
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir}); err != nil {
		t.Fatalf("in-place publication: %v", err)
	}
}

// F2+F3 fixture: paired 4→7 rtt50 with partial NetIO eligibility.
func buildScaleReuseFixture(t *testing.T) (v2Dir, v1Dir string) {
	t.Helper()
	root := t.TempDir()
	v2Dir = filepath.Join(root, "v2")
	v1Dir = filepath.Join(root, "v1")
	if err := os.MkdirAll(v2Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(v1Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeJSON(t, filepath.Join(v1Dir, "raw-digests.json"), map[string]any{"schema_version": "v1", "cells": []any{}})
	ts := int64(1000000)
	orderers := []string{"orderer1", "orderer2", "orderer3", "orderer4", "orderer5", "orderer6", "orderer7"}
	mk := func(cellID, exp, mode string, nodes, rep int, p95 float64, applied int) PlanCell {
		rel := fmt.Sprintf("%s/fabric-raft/n%d/%s/rep-%d", exp, nodes, mode, rep)
		// writeValidCell uses first nodes entries for topology match.
		writeValidCell(t, v2Dir, rel, "fabric-raft", mode, rep, ts, applied, p95, "ok", true, orderers[:nodes])
		return PlanCell{CellID: cellID, Exp: exp, Profile: "fabric-raft", Nodes: nodes, BatchTimeout: "200ms", Mode: mode, Repeat: rep, RelDir: rel}
	}
	stripNet := func(pp PlanCell) {
		p := filepath.Join(v2Dir, "runs", filepath.FromSlash(pp.RelDir), "node-metrics.csv")
		lines := strings.Split(strings.TrimSpace(string(mustRead(t, p))), "\n")
		for i, ln := range lines {
			f := strings.Split(ln, ",")
			if len(f) >= 14 {
				lines[i] = strings.Join(f[:12], ",") + ",,"
			}
		}
		if err := os.WriteFile(p, []byte(strings.Join(lines, "\n")+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	cells := []PlanCell{
		mk("a-base-1", "exp_a", "baseline", 4, 1, 200, 360),
		mk("a-rtt-1", "exp_a", "rtt50", 4, 1, 210, 360),
		mk("a-kill-1", "exp_a", "kill1", 4, 1, 220, 360),
		mk("c-base-1", "exp_c", "baseline", 7, 1, 800, 360),
		mk("c-rtt-1", "exp_c", "rtt50", 7, 1, 900, 360),
	}
	rtt2 := mk("c-rtt-2", "exp_c", "rtt50", 7, 2, 9999, 360)
	stripNet(rtt2)
	cells = append(cells, rtt2)
	cells = append(cells, mk("c-rtt-3", "exp_c", "rtt50", 7, 3, 8888, 0))
	cells = append(cells, mk("c-kill-1", "exp_c", "kill1", 7, 1, 5000, 360))

	plan := PlanV2{
		SchemaVersion: 2, RunID: "reuse", Preset: "mech90", Repeats: 3, OnlyExp: "all",
		DeadlineLocalRFC3339: "2030-01-01T00:00:00Z", DeadlineUnix: 1893456000, AggregationReserveSec: 60,
		Cells: cells,
	}
	resignPlan(t, &plan)
	writeJSON(t, filepath.Join(v2Dir, "run-plan.json"), plan)
	writeJSON(t, filepath.Join(v2Dir, "host-info.json"), map[string]any{"hostname": "reuse"})
	writeJSON(t, filepath.Join(v2Dir, "n10-guard.json"), map[string]any{
		"schema_version": 2, "plan_sha256": plan.PlanSHA256, "decision": "not_applicable",
		"n7_expected_cells": 0, "n7_cells_with_samples": 0, "n7_preflight_failures": 0,
		"peak_host_cpu_pct": nil, "swap_baseline_kb": nil, "swap_peak_kb": nil, "swap_delta_mib": nil,
		"cpu_threshold_pct": 85.0, "swap_threshold_mib": 512.0,
	})
	writeJSON(t, filepath.Join(v2Dir, "cutoff-state.json"), map[string]any{
		"schema_version": 2, "plan_sha256": plan.PlanSHA256, "cutoff_reached": false,
		"deadline_local_rfc3339": "2030-01-01T00:00:00Z", "deadline_unix": 1893456000,
		"triggered_at_unix": nil, "interrupted_cell_id": nil, "skipped_cell_ids": []any{},
	})
	return v2Dir, v1Dir
}

func TestF2F3ScaleReuseRtt50AndNetIOEligibility(t *testing.T) {
	v2Dir, v1Dir := buildScaleReuseFixture(t)
	out := filepath.Join(t.TempDir(), "out")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out}); err != nil {
		t.Fatal(err)
	}
	var sum SummaryV2
	if err := json.Unmarshal(mustRead(t, filepath.Join(out, "summary-v2.json")), &sum); err != nil {
		t.Fatal(err)
	}
	if len(sum.Cells) != 8 {
		t.Fatalf("cells=%d want 8 (reuse must not duplicate cell records)", len(sum.Cells))
	}
	// F2: all three raft modes reused at N=4 alongside direct N=7.
	byMode := map[string][]ScalePoint{}
	for _, s := range sum.ExpC.Series {
		if s.Profile == "fabric-raft" {
			byMode[s.Mode] = s.Points
		}
	}
	for _, mode := range []string{"baseline", "rtt50", "kill1"} {
		pts := byMode[mode]
		if len(pts) != 2 || pts[0].Nodes != 4 || pts[1].Nodes != 7 {
			t.Fatalf("mode %s points=%+v want N4+N7", mode, pts)
		}
		if pts[0].Source != "exp_a_reused" {
			t.Fatalf("mode %s N4 source=%q want exp_a_reused", mode, pts[0].Source)
		}
		if pts[1].Source != "exp_c" {
			t.Fatalf("mode %s N7 source=%q want exp_c (direct)", mode, pts[1].Source)
		}
	}
	if got := byMode["rtt50"][0].P95MsMedian; got == nil || *got != 210 {
		t.Fatalf("rtt50 N4 reused p95=%v want 210", got)
	}
	// F3: pair medians over eligible rep1 only; honest coverage tags.
	for _, p := range sum.ExpC.Pairs {
		if p.Profile == "fabric-raft" && p.Mode == "rtt50" && p.Nodes == 7 {
			if fmt.Sprint(p.ValidRepeats) != "[1 2 3]" {
				t.Fatalf("valid repeats=%v", p.ValidRepeats)
			}
			if fmt.Sprint(p.NetIOEligibleRepeats) != "[1]" {
				t.Fatalf("eligible=%v want [1]", p.NetIOEligibleRepeats)
			}
			if p.Coverage != "partial" || p.MeasurementCoverage != "complete" {
				t.Fatalf("coverage=%q measurement=%q", p.Coverage, p.MeasurementCoverage)
			}
			if p.P95Ms == nil || *p.P95Ms != 900 {
				t.Fatalf("p95 median=%v want 900 (eligible only)", p.P95Ms)
			}
		}
	}
	for _, c := range sum.Cells {
		if c.CellID == "c-rtt-2" {
			if c.Status != "valid" || c.NetIOStatus != "missing_net_io" || c.P95Ms == nil || *c.P95Ms != 9999 {
				t.Fatalf("c-rtt-2 status=%q net=%q p95=%v (evidence preserved, still valid measurement)", c.Status, c.NetIOStatus, c.P95Ms)
			}
		}
		if c.CellID == "c-rtt-3" {
			if c.NetIOStatus != "zero_applied_actions" || c.NetKbPerActionConsensusNode != nil {
				t.Fatalf("c-rtt-3 net=%q perAction=%v", c.NetIOStatus, c.NetKbPerActionConsensusNode)
			}
		}
	}
	// Scale SVG geometry: raft rtt50 panel-A line joins N4 (x=80) to N7
	// (x=400); no marker at N10 x=720.
	svg := RenderScaleSVG(&sum)
	if !strings.Contains(svg, `stroke-dasharray="6,3"`) {
		t.Fatal("expected dashed p95 segment")
	}
	if strings.Contains(svg, `cx="720"`) {
		t.Fatal("unexpected N=10 marker")
	}
	foundJoin := false
	for _, m := range regexp.MustCompile(`<polyline[^>]*points="([^"]*)"`).FindAllStringSubmatch(svg, -1) {
		if strings.Contains(m[1], "80,") && strings.Contains(m[1], "400,") {
			foundJoin = true
		}
	}
	if !foundJoin {
		t.Fatal("raft rtt50 4→7 segment not drawn")
	}
}

// F8/F9 geometry helpers.
func circlesAt(svg, fill string) [][2]float64 {
	var out [][2]float64
	re := regexp.MustCompile(`<circle cx="([0-9.]+)" cy="([0-9.]+)"[^>]*fill="` + regexp.QuoteMeta(fill) + `"`)
	for _, m := range re.FindAllStringSubmatch(svg, -1) {
		x, _ := strconv.ParseFloat(m[1], 64)
		y, _ := strconv.ParseFloat(m[2], 64)
		out = append(out, [2]float64{x, y})
	}
	return out
}

func polylinesWith(svg, stroke string) []string {
	var out []string
	for _, m := range regexp.MustCompile(`<polyline[^>]*points="([^"]*)"`).FindAllStringSubmatch(svg, -1) {
		full := m[0]
		if strings.Contains(full, `stroke="`+stroke+`"`) {
			out = append(out, m[1])
		}
	}
	return out
}

func scaleGeoSummary(status string, snow43Points []ScalePoint) *SummaryV2 {
	return &SummaryV2{
		SchemaVersion: 2, N10Status: status,
		ExpC: ExpCSection{Series: []ScaleSeries{
			{Profile: "avalanche-snow43", Mode: "rtt50", Points: snow43Points},
			{Profile: "avalanche-snow43", Mode: "kill1", Points: []ScalePoint{
				{Nodes: 4, PollsPerBlockMedian: f64p(1700)},
				{Nodes: 7, PollsPerBlockMedian: f64p(900)},
				{Nodes: 10, PollsPerBlockMedian: f64p(500)},
			}},
		}},
	}
}

func TestF8N10MarkerGatingGeometry(t *testing.T) {
	pts := []ScalePoint{
		{Nodes: 4, NetKbPerActionMedian: f64p(10), P95MsMedian: f64p(2400)},
		{Nodes: 7, NetKbPerActionMedian: f64p(5), P95MsMedian: f64p(2000)},
		{Nodes: 10, NetKbPerActionMedian: f64p(8), P95MsMedian: f64p(2600)},
	}
	// Skipped: no circle at x=720 (N=10) anywhere; trend markers at 4,7.
	svgSkipped := RenderScaleSVG(scaleGeoSummary("skipped_host_cpu_bound", pts))
	for _, c := range circlesAt(svgSkipped, "#dc2626") {
		if math.Abs(c[0]-720) < 0.01 {
			t.Fatal("N=10 marker rendered while status=skipped_host_cpu_bound")
		}
	}
	circs := circlesAt(svgSkipped, "#dc2626")
	// Panel A net circles (r=3.5) plus panel B polls circles (r=4): filter by x.
	var panelA [][2]float64
	for _, c := range circs {
		if c[1] < 300 { // panel A occupies top ~280px
			panelA = append(panelA, c)
		}
	}
	if len(panelA) != 2 {
		t.Fatalf("panel A snow43 circles=%v want exactly N4,N7", panelA)
	}
	// Non-monotonic geometry: yMax=11, panel top=70 height=210 → Y(10)=89.09, Y(5)=184.55.
	byX := map[float64]float64{}
	for _, c := range panelA {
		byX[c[0]] = c[1]
	}
	if math.Abs(byX[80]-89.0909) > 0.01 || math.Abs(byX[400]-184.5454) > 0.01 {
		t.Fatalf("panel A marker geometry=%v want x80/y89.09 x400/y184.55", panelA)
	}
	// Partial: N=10 marker present.
	svgPartial := RenderScaleSVG(scaleGeoSummary("partial", pts))
	found10 := false
	for _, c := range circlesAt(svgPartial, "#dc2626") {
		if math.Abs(c[0]-720) < 0.01 {
			found10 = true
		}
	}
	if !found10 {
		t.Fatal("N=10 marker missing while status=partial")
	}
	// Not applicable: gated as well.
	svgNA := RenderScaleSVG(scaleGeoSummary("not_applicable", pts))
	for _, c := range circlesAt(svgNA, "#dc2626") {
		if math.Abs(c[0]-720) < 0.01 {
			t.Fatal("N=10 marker rendered while status=not_applicable")
		}
	}
}

func TestF9MissingIntermediateBreaksLine(t *testing.T) {
	sum := &SummaryV2{
		SchemaVersion: 2, N10Status: "completed",
		ExpC: ExpCSection{Series: []ScaleSeries{
			{Profile: "avalanche-snow43", Mode: "rtt50", Points: []ScalePoint{
				{Nodes: 4, NetKbPerActionMedian: f64p(10)},
				{Nodes: 10, NetKbPerActionMedian: f64p(8)},
			}},
			{Profile: "besu-qbft", Mode: "rtt50", Points: []ScalePoint{
				{Nodes: 4, NetKbPerActionMedian: f64p(3)},
				{Nodes: 7, NetKbPerActionMedian: f64p(9)},
			}},
			{Profile: "avalanche-snow43", Mode: "kill1", Points: []ScalePoint{
				{Nodes: 4, PollsPerBlockMedian: f64p(1700)},
				{Nodes: 10, PollsPerBlockMedian: f64p(500)},
			}},
		}},
	}
	svg := RenderScaleSVG(sum)
	for _, pl := range polylinesWith(svg, "#dc2626") {
		if strings.Contains(pl, "80,") && strings.Contains(pl, "720,") {
			t.Fatalf("snow43 polyline spans missing N=7: %s", pl)
		}
	}
	// Endpoint markers preserved.
	cnt := 0
	for _, c := range circlesAt(svg, "#dc2626") {
		if c[1] < 300 && (math.Abs(c[0]-80) < 0.01 || math.Abs(c[0]-720) < 0.01) {
			cnt++
		}
	}
	if cnt != 2 {
		t.Fatalf("endpoint markers=%d want 2 (N4,N10)", cnt)
	}
	// Nil-valued intermediate point also breaks (domain includes its N).
	sum.ExpC.Series[0].Points = []ScalePoint{
		{Nodes: 4, NetKbPerActionMedian: f64p(10)},
		{Nodes: 7},
		{Nodes: 10, NetKbPerActionMedian: f64p(8)},
	}
	svg2 := RenderScaleSVG(sum)
	for _, pl := range polylinesWith(svg2, "#dc2626") {
		if strings.Contains(pl, "80,") && strings.Contains(pl, "720,") {
			t.Fatalf("nil-N7 polyline spans gap: %s", pl)
		}
	}
}

func TestF10BatchChartFitsNotes(t *testing.T) {
	v1Dir, archiveDir := buildV1Fixture(t)
	mech, err := BuildV1Mechanisms(v1Dir, archiveDir)
	if err != nil {
		t.Fatal(err)
	}
	svg := RenderBatchControlSVG(chartFixtureSummary("completed"), mech)
	m := regexp.MustCompile(`viewBox="0 0 960 ([0-9]+)"`).FindStringSubmatch(svg)
	if m == nil {
		t.Fatal("no viewBox")
	}
	h, _ := strconv.Atoi(m[1])
	maxY := 0.0
	for _, tm := range regexp.MustCompile(`<text[^>]* y="([0-9.]+)"`).FindAllStringSubmatch(svg, -1) {
		y, _ := strconv.ParseFloat(tm[1], 64)
		if y > maxY {
			maxY = y
		}
	}
	if maxY >= float64(h) {
		t.Fatalf("text at y=%v outside viewBox height %d", maxY, h)
	}
	if !strings.Contains(svg, "fabric-smartbft / baseline:") || !strings.Contains(svg, "fabric-smartbft / kill1:") {
		t.Fatal("smartbft coverage notes missing")
	}
}

func TestF11MarkdownNotesAfterTable(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	out := filepath.Join(t.TempDir(), "out")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out}); err != nil {
		t.Fatal(err)
	}
	md := string(mustRead(t, filepath.Join(out, "summary-v2.md")))
	lines := strings.Split(md, "\n")
	rowIdx := -1
	for i, ln := range lines {
		if strings.HasPrefix(ln, "| fabric-smartbft |") {
			rowIdx = i
			break
		}
	}
	if rowIdx < 0 {
		t.Fatal("smartbft table row not found")
	}
	if rowIdx+1 < len(lines) && strings.HasPrefix(lines[rowIdx+1], ">") {
		t.Fatal("batch note terminates markdown table mid-section")
	}
	// Note still present, after the table rows of that section.
	noteIdx := -1
	for i, ln := range lines {
		if strings.Contains(ln, "RequestBatchMaxInterval") && strings.HasPrefix(ln, ">") {
			noteIdx = i
		}
	}
	if noteIdx < 0 {
		t.Fatal("smartbft note missing from markdown")
	}
	// Every line between the smartbft row and its note must not be a table row
	// broken by the note: note must come after at least one blank line.
	foundBlank := false
	for i := rowIdx + 1; i < noteIdx; i++ {
		if strings.TrimSpace(lines[i]) == "" {
			foundBlank = true
		}
	}
	if !foundBlank {
		t.Fatal("note not separated from table by blank line")
	}
}
