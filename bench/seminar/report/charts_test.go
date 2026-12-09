package report

import (
	"bytes"
	"encoding/xml"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"bench/seminar/common"
)

func assertValidSVG(t *testing.T, data []byte, name string) {
	t.Helper()
	if len(data) >= 450*1024 {
		t.Fatalf("%s too large: %d bytes", name, len(data))
	}
	dec := xml.NewDecoder(bytes.NewReader(data))
	root := ""
	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		if se, ok := tok.(xml.StartElement); ok {
			root = se.Name.Local
			break
		}
	}
	if root != "svg" {
		t.Fatalf("%s root element = %q, want svg", name, root)
	}
	rest := bytes.NewReader(data)
	dec2 := xml.NewDecoder(rest)
	count := 0
	for {
		_, err := dec2.Token()
		if err != nil {
			break
		}
		count++
	}
	if count < 5 {
		t.Fatalf("%s not well-formed XML", name)
	}
}

func TestChartsFullMatrixValidXML(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	_, outDir, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"snow-kill1-height.svg", "latency-by-mode.svg", "kill1-stall-drain.svg"} {
		data, err := os.ReadFile(filepath.Join(outDir, "charts", name))
		if err != nil {
			t.Fatal(err)
		}
		assertValidSVG(t, data, name)
	}
	snow, _ := os.ReadFile(filepath.Join(outDir, "charts", "snow-kill1-height.svg"))
	if !strings.Contains(string(snow), "~185") || !strings.Contains(string(snow), "~1700") {
		t.Fatal("snow chart must cite #86 polls/block predictions ~185/~1700")
	}
	if !strings.Contains(string(snow), "Health thresholds (separate)") || !strings.Contains(string(snow), "73.33") || !strings.Contains(string(snow), "80.00") {
		t.Fatal("snow chart must label health thresholds separately from predictions")
	}
	kill, _ := os.ReadFile(filepath.Join(outDir, "charts", "kill1-stall-drain.svg"))
	if !strings.Contains(string(kill), "kill1-val4") {
		t.Fatal("kill1 chart must mark kill1-val4")
	}
	if !strings.Contains(string(kill), "kill1-leader") {
		t.Fatal("kill1 chart must mark kill1-leader for fabric")
	}
}

func TestSnowChartPollsPerBlockNullRendersNA(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref.Mode == "kill1" && (ref.Profile == "avalanche-snow32" || ref.Profile == "avalanche-snow43") {
			s.PollsPerBlock = nil
		}
	})
	_, outDir, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(outDir, "charts", "snow-kill1-height.svg"))
	if err != nil {
		t.Fatal(err)
	}
	assertValidSVG(t, data, "snow-kill1-height.svg")
	if !strings.Contains(string(data), "n/a") {
		t.Fatal("snow chart must render polls/block n/a when null")
	}
}

func TestSnowChartNoDataValidXML(t *testing.T) {
	svg := RenderSnowKill1HeightSVG(snowChartData{SeriesByProfile: map[string]snowSeries{}})
	assertValidSVG(t, []byte(svg), "snow-kill1-height.svg")
	if !strings.Contains(svg, "no valid kill1 data") {
		t.Fatal("snow chart must represent missing series explicitly")
	}
}

func TestLatencyChartIncompletePairMarked(t *testing.T) {
	plan := aggPlanFor(t, "full", "skipped_by_request", "", false)
	runsDir := t.TempDir()
	missing := CellRef{Profile: "besu-qbft", Mode: "slow200", Repeat: 3}
	writeAggMatrix(t, runsDir, plan, func(ref CellRef) bool { return ref == missing }, nil)
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err == nil {
		t.Fatal("want error for missing cell")
	}
	svg := RenderLatencyByModeSVG(sum)
	assertValidSVG(t, []byte(svg), "latency-by-mode.svg")
	if !strings.Contains(svg, "besu-qbft/slow200") {
		t.Fatal("latency chart must keep incomplete pair category")
	}
}

func writeCustomSnowMetrics(t *testing.T, path string, heights []int64, polls []int64) {
	t.Helper()
	var b strings.Builder
	b.WriteString(common.NodeMetricCSVHeader + "\n")
	secs := []int64{0, 60, 120, 180}
	for i, h := range heights {
		height := h
		poll := polls[i]
		row := common.NodeMetricRow{TsMs: 1000000 + secs[i]*1000, NodeID: "val1", Role: "validator", Height: &height, PollsTotal: &poll, HealthOK: true}
		b.WriteString(row.CSVLine() + "\n")
	}
	if err := os.WriteFile(path, []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestSnowChartOutageWindowPollsNAWhenNoBlocksAccepted(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref.Mode == "kill1" && ref.Profile == "avalanche-snow32" {
			// Whole-run ratio from the summary must not be claimed for the outage.
			s.PollsPerBlock = floatPtrAgg(15)
		}
	})
	writeCustomSnowMetrics(t, filepath.Join(runsDir, "avalanche-snow32", "kill1", "repeat-1", "node-metrics.csv"),
		[]int64{0, 10, 10, 20}, []int64{0, 100, 200, 300})
	_, outDir, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(outDir, "charts", "snow-kill1-height.svg"))
	if err != nil {
		t.Fatal(err)
	}
	assertValidSVG(t, data, "snow-kill1-height.svg")
	if !strings.Contains(string(data), "snow32 rep-1 polls/block (val1, outage window): n/a") {
		t.Fatal("zero blocks accepted during outage must render polls/block n/a, not the whole-run ratio")
	}
}

func TestSnowChartOutageWindowPollsRatioFromCounters(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	writeAggMatrix(t, runsDir, plan, nil, nil)
	// Window 60-120s: delta blocks = 12-10 = 2, delta polls = 140-100 = 40 -> 20.
	writeCustomSnowMetrics(t, filepath.Join(runsDir, "avalanche-snow32", "kill1", "repeat-1", "node-metrics.csv"),
		[]int64{0, 10, 12, 20}, []int64{0, 100, 140, 300})
	_, outDir, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(outDir, "charts", "snow-kill1-height.svg"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), "snow32 rep-1 polls/block (val1, outage window): 20") {
		t.Fatal("snow chart must show val1 outage-window counter ratio 20")
	}
}

func TestLatencyChartFabricFooterReflectsPlottedSeries(t *testing.T) {
	plan := aggPlanFor(t, "full", "ready", "", true)
	runsDir := t.TempDir()
	target := CellRef{Profile: "fabric-raft", Mode: "baseline", Repeat: 1}
	writeAggMatrix(t, runsDir, plan, nil, func(ref CellRef, m *common.RunManifest, s *common.RunSummary) {
		if ref == target {
			m.StageStatus = common.StageFailedPreflight
			s.Valid = false
			s.InvalidReasons = []string{"stage_status_not_ok"}
		}
	})
	sum, _, err := runAggregateFixture(t, plan, runsDir)
	if err != nil {
		t.Fatal(err)
	}
	if sum.FabricStatus != "partial_infra_failed" {
		t.Fatalf("fabric_status=%s", sum.FabricStatus)
	}
	svg := RenderLatencyByModeSVG(sum)
	assertValidSVG(t, []byte(svg), "latency-by-mode.svg")
	if !strings.Contains(svg, "fabric-smartbft/baseline") {
		t.Fatal("complete fabric pairs must be plotted as categories")
	}
	if strings.Contains(svg, "(no fabric series plotted)") || strings.Contains(svg, "(no complete fabric pair plotted)") {
		t.Fatal("footer must not deny plotted fabric series")
	}
	if !strings.Contains(svg, "complete fabric pairs plotted") {
		t.Fatal("footer must state fabric pairs are plotted")
	}
}

func TestKill1ChartNoDataValidXML(t *testing.T) {
	sum := &AggregateSummary{FabricStatus: "unavailable"}
	svg := RenderKill1StallDrainSVG(sum)
	assertValidSVG(t, []byte(svg), "kill1-stall-drain.svg")
	if !strings.Contains(svg, "no kill1 data") {
		t.Fatal("kill1 chart must represent missing data explicitly")
	}
	latency := RenderLatencyByModeSVG(sum)
	assertValidSVG(t, []byte(latency), "latency-by-mode.svg")
	if strings.Contains(latency, "fabric-raft") {
		t.Fatal("latency chart must not invent fabric series")
	}
}
