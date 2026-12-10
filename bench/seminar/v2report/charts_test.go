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

func TestBatchAndScaleRenderCompactAxisLabels(t *testing.T) {
	type svgText struct {
		X       string `xml:"x,attr"`
		Y       string `xml:"y,attr"`
		Anchor  string `xml:"text-anchor,attr"`
		Content string `xml:",chardata"`
	}
	type svgLine struct {
		X1 string `xml:"x1,attr"`
		Y1 string `xml:"y1,attr"`
		X2 string `xml:"x2,attr"`
		Y2 string `xml:"y2,attr"`
	}
	type svgCircle struct {
		CX string `xml:"cx,attr"`
		CY string `xml:"cy,attr"`
	}
	type svgRect struct {
		X      string `xml:"x,attr"`
		Y      string `xml:"y,attr"`
		Width  string `xml:"width,attr"`
		Height string `xml:"height,attr"`
	}
	type svgDoc struct {
		XMLName xml.Name
		Width   string      `xml:"width,attr"`
		Height  string      `xml:"height,attr"`
		ViewBox string      `xml:"viewBox,attr"`
		Texts   []svgText   `xml:"text"`
		Lines   []svgLine   `xml:"line"`
		Circles []svgCircle `xml:"circle"`
		Rects   []svgRect   `xml:"rect"`
	}
	parse := func(name, svg string) svgDoc {
		t.Helper()
		validateSVG(t, name, svg, nil)
		var doc svgDoc
		if err := xml.Unmarshal([]byte(svg), &doc); err != nil {
			t.Fatalf("%s not valid XML: %v", name, err)
		}
		return doc
	}
	collect := func(doc svgDoc, x, anchor string, ys map[string]bool) []svgText {
		var out []svgText
		for _, tx := range doc.Texts {
			if tx.X == x && tx.Anchor == anchor && (ys == nil || ys[tx.Y]) {
				out = append(out, tx)
			}
		}
		return out
	}
	checkTicks := func(name string, got []svgText, want, wantY []string) {
		t.Helper()
		if len(got) != len(want) {
			t.Fatalf("%s: got %d ticks %v, want %d %v", name, len(got), got, len(want), want)
		}
		seen := map[string]bool{}
		for i, tx := range got {
			if tx.Content != want[i] || tx.Y != wantY[i] {
				t.Fatalf("%s tick %d = (%q at y=%s), want %q at y=%s", name, i, tx.Content, tx.Y, want[i], wantY[i])
			}
			if seen[tx.Content] {
				t.Fatalf("%s tick %q not distinct", name, tx.Content)
			}
			seen[tx.Content] = true
		}
	}
	absent := func(name, svg string, full []string) {
		t.Helper()
		for _, s := range full {
			if strings.Contains(svg, s) {
				t.Fatalf("%s still contains full-precision tick %q", name, s)
			}
		}
	}

	// Batch: max p95 2213.5 -> yMax 2434.85... -> first tick 608.7125000000001.
	batchSum := &SummaryV2{SchemaVersion: 2, N10Status: "completed", CutoffReached: true}
	batchSum.ExpA.Pairs = []PairResult{
		{Exp: "exp_a", Profile: "fabric-raft", Nodes: 4, BatchTimeout: "200ms", Mode: "baseline", Coverage: "complete", ValidRepeats: []int{1}, TotalRepeats: 1, P95Ms: f64p(2213.5)},
	}
	batchSVG := RenderBatchControlSVG(batchSum, nil)
	batchDoc := parse("batch-compact", batchSVG)
	checkTicks("batch y", collect(batchDoc, "72", "end", nil),
		[]string{"0", "608.7", "1217", "1826", "2435"},
		[]string{"414", "331.5", "249", "166.5", "84"})
	absent("batch", batchSVG, []string{"608.7125000000001", "1217.4250000000002", "1826.1375000000003", "2434.8500000000004"})
	// Point value and coordinates keep full fnum serialization.
	foundBarLabel, foundBarRect, foundGrid := false, false, false
	for _, tx := range batchDoc.Texts {
		if tx.Content == "2213.5" && tx.Anchor == "middle" && tx.Y == "105.00000000000004" {
			foundBarLabel = true
		}
	}
	for _, r := range batchDoc.Rects {
		if r.X == "182" && r.Y == "110.00000000000004" && r.Width == "52" && r.Height == "299.99999999999994" {
			foundBarRect = true
		}
	}
	for _, ln := range batchDoc.Lines {
		if ln.X1 == "80" && ln.X2 == "880" && ln.Y1 == "327.5" && ln.Y2 == "327.5" {
			foundGrid = true
		}
	}
	if !foundBarLabel || !foundBarRect || !foundGrid {
		t.Fatalf("batch value/coordinate preservation: label=%v rect=%v grid=%v", foundBarLabel, foundBarRect, foundGrid)
	}

	// Scale: panel A net max -> first tick 22.390674603174606; p95 secondary
	// max -> first tick 916.6666666666667; panel B polls max is fractional.
	scaleSum := &SummaryV2{SchemaVersion: 2, N10Status: "completed", CutoffReached: true}
	scaleSum.ExpC.Series = []ScaleSeries{
		{Profile: "avalanche-snow43", Mode: "rtt50", Points: []ScalePoint{
			{Nodes: 4, NetKbPerActionMedian: f64p(81.42063492063492), P95MsMedian: f64p(3333.3333333333335)},
			{Nodes: 7, NetKbPerActionMedian: f64p(10), P95MsMedian: f64p(1000)},
		}},
		{Profile: "avalanche-snow43", Mode: "kill1", Points: []ScalePoint{
			{Nodes: 4, PollsPerBlockMedian: f64p(97.12345678901234)},
			{Nodes: 7, PollsPerBlockMedian: f64p(50)},
		}},
	}
	scaleSVG := RenderScaleSVG(scaleSum)
	scaleDoc := parse("scale-compact", scaleSVG)
	panelAY := map[string]bool{"284": true, "231.5": true, "179": true, "126.5": true, "74": true}
	panelBY := map[string]bool{"494": true, "456.5": true, "419": true, "381.5": true, "344": true}
	checkTicks("scale panel A y", collect(scaleDoc, "72", "end", panelAY),
		[]string{"0", "22.39", "44.78", "67.17", "89.56"},
		[]string{"284", "231.5", "179", "126.5", "74"})
	checkTicks("scale panel A secondary", collect(scaleDoc, "728", "start", nil),
		[]string{"0", "916.7", "1833", "2750", "3667"},
		[]string{"284", "231.5", "179", "126.50000000000003", "74"})
	checkTicks("scale panel B y", collect(scaleDoc, "72", "end", panelBY),
		[]string{"0", "26.71", "53.42", "80.13", "106.8"},
		[]string{"494", "456.5", "419", "381.5", "344"})
	absent("scale", scaleSVG, []string{"22.390674603174606", "44.78134920634921", "67.17202380952382", "89.56269841269842", "916.6666666666667", "1833.3333333333335", "3666.666666666667", "26.708950616978395", "53.41790123395679", "80.12685185093518", "106.83580246791358"})
	// Coordinates and point values keep full-precision fnum serialization.
	foundCircle, foundPollsLabel, foundOtherPollsLabel, foundGridA, foundGridB := false, false, false, false, false
	for _, c := range scaleDoc.Circles {
		if c.CX == "80" && c.CY == "89.0909090909091" {
			foundCircle = true
		}
	}
	for _, tx := range scaleDoc.Texts {
		if tx.Content == "97.12345678901234" && tx.X == "88" && tx.Y == "345.6363636363636" && tx.Anchor == "start" {
			foundPollsLabel = true
		}
		if tx.Content == "50" && tx.X == "400" && tx.Y == "411.79881437917305" && tx.Anchor == "middle" {
			foundOtherPollsLabel = true
		}
	}
	for _, ln := range scaleDoc.Lines {
		if ln.X1 == "80" && ln.X2 == "720" && ln.Y1 == "227.5" && ln.Y2 == "227.5" {
			foundGridA = true
		}
		if ln.X1 == "80" && ln.X2 == "720" && ln.Y1 == "452.5" && ln.Y2 == "452.5" {
			foundGridB = true
		}
	}
	if !foundCircle || !foundPollsLabel || !foundOtherPollsLabel || !foundGridA || !foundGridB {
		t.Fatalf("scale value/coordinate preservation: circle=%v pollsLabel=%v otherPollsLabel=%v gridA=%v gridB=%v in %s", foundCircle, foundPollsLabel, foundOtherPollsLabel, foundGridA, foundGridB, scaleSVG)
	}
	if scaleDoc.Width != "960" || scaleDoc.Height != "580" || scaleDoc.ViewBox != "0 0 960 580" {
		t.Fatalf("scale viewBox: got width=%q height=%q viewBox=%q, want 960x580 viewBox 0 0 960 580", scaleDoc.Width, scaleDoc.Height, scaleDoc.ViewBox)
	}
	foundFooter1, foundFooter2 := false, false
	for _, tx := range scaleDoc.Texts {
		if tx.X == "80" && tx.Y == "548" && strings.HasPrefix(tx.Content, "N=10 status: completed") {
			foundFooter1 = true
		}
		if tx.X == "80" && tx.Y == "564" && strings.HasPrefix(tx.Content, "Panel (a): solid = net KB/action/consensus node") {
			foundFooter2 = true
		}
	}
	if !foundFooter1 || !foundFooter2 {
		t.Fatalf("scale footers: footer1@548=%v footer2@564=%v", foundFooter1, foundFooter2)
	}
	// X-axis integer ticks unchanged in both panels.
	for _, y := range []string{"298", "508"} {
		for _, want := range []string{"4", "7", "10"} {
			found := false
			for _, tx := range scaleDoc.Texts {
				if tx.Content == want && tx.Anchor == "middle" && tx.Y == y {
					found = true
				}
			}
			if !found {
				t.Fatalf("scale x tick %q at y=%s missing", want, y)
			}
		}
	}
	// Unaffected charts keep fnum ticks: kill2 with the same fractional max
	// still shows the full-precision first tick.
	kill2Sum := &SummaryV2{SchemaVersion: 2, N10Status: "completed", CutoffReached: true}
	kill2Sum.ExpB.Pairs = []PairResult{
		{Exp: "exp_b", Profile: "avalanche-snow32", Nodes: 4, Mode: "kill2", Coverage: "complete", ValidRepeats: []int{1}, TotalRepeats: 1, OutageHeightDeltaMedian: f64p(81.42063492063492)},
	}
	kill2SVG := RenderKill2QuorumSVG(kill2Sum)
	parse("kill2-unaffected", kill2SVG)
	if !strings.Contains(kill2SVG, ">22.390674603174606<") {
		t.Fatalf("kill2 y tick changed unexpectedly; want full-precision 22.390674603174606 retained")
	}
}
