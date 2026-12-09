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
	if !strings.Contains(string(snow), "73.33") || !strings.Contains(string(snow), "80.00") {
		t.Fatal("snow chart must annotate #86 predictions")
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
