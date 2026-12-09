package report

import (
	"fmt"
	"strconv"
	"strings"
)

const (
	chartWidth  = 960
	chartHeight = 540
	chartLeft   = 78
	chartRight  = 28
	chartTop    = 54
	chartBottom = 78
)

func svgEscape(s string) string {
	replacer := strings.NewReplacer(
		"&", "&amp;",
		"<", "&lt;",
		">", "&gt;",
		"\"", "&quot;",
		"'", "&apos;",
	)
	return replacer.Replace(s)
}

func fmtChartFloat(v float64) string {
	if v == float64(int64(v)) {
		return strconv.FormatInt(int64(v), 10)
	}
	return strconv.FormatFloat(v, 'g', -1, 64)
}

func svgOpen(title string) string {
	var b strings.Builder
	b.WriteString("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
	fmt.Fprintf(&b, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\" role=\"img\">\n", chartWidth, chartHeight, chartWidth, chartHeight)
	b.WriteString("<rect x=\"0\" y=\"0\" width=\"100%\" height=\"100%\" fill=\"#ffffff\"/>\n")
	fmt.Fprintf(&b, "<text x=\"%d\" y=\"28\" font-family=\"sans-serif\" font-size=\"17\" font-weight=\"bold\" fill=\"#111827\">%s</text>\n", chartLeft, svgEscape(title))
	return b.String()
}

func chartPlotWidth() float64  { return float64(chartWidth - chartLeft - chartRight) }
func chartPlotHeight() float64 { return float64(chartHeight - chartTop - chartBottom) }

func chartX(x, xMax float64) float64 {
	if xMax <= 0 {
		xMax = 1
	}
	return float64(chartLeft) + (x/xMax)*chartPlotWidth()
}

func chartY(y, yMax float64) float64 {
	if yMax <= 0 {
		yMax = 1
	}
	return float64(chartTop) + chartPlotHeight() - (y/yMax)*chartPlotHeight()
}

func axes(b *strings.Builder, xLabel string, yLabel string, xMax float64, yMax float64, yUnit string, showXTickLabels bool) {
	plotW := chartPlotWidth()
	plotH := chartPlotHeight()
	b.WriteString(fmt.Sprintf("<line x1=\"%s\" y1=\"%s\" x2=\"%s\" y2=\"%s\" stroke=\"#374151\" stroke-width=\"1\"/>\n",
		fmtChartFloat(float64(chartLeft)), fmtChartFloat(float64(chartTop)+plotH),
		fmtChartFloat(float64(chartLeft)+plotW), fmtChartFloat(float64(chartTop)+plotH)))
	b.WriteString(fmt.Sprintf("<line x1=\"%s\" y1=\"%s\" x2=\"%s\" y2=\"%s\" stroke=\"#374151\" stroke-width=\"1\"/>\n",
		fmtChartFloat(float64(chartLeft)), fmtChartFloat(float64(chartTop)),
		fmtChartFloat(float64(chartLeft)), fmtChartFloat(float64(chartTop)+plotH)))
	for i := 0; i <= 4; i++ {
		frac := float64(i) / 4
		yVal := yMax * frac
		y := chartY(yVal, yMax)
		b.WriteString(fmt.Sprintf("<line x1=\"%s\" y1=\"%s\" x2=\"%s\" y2=\"%s\" stroke=\"#e5e7eb\" stroke-width=\"1\"/>\n",
			fmtChartFloat(float64(chartLeft)), fmtChartFloat(y),
			fmtChartFloat(float64(chartLeft)+plotW), fmtChartFloat(y)))
		b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"11\" fill=\"#374151\" text-anchor=\"end\">%s%s</text>\n",
			fmtChartFloat(float64(chartLeft)-8), fmtChartFloat(y+4), svgEscape(fmtChartFloat(yVal)), svgEscape(yUnit)))
		if showXTickLabels {
			xVal := xMax * frac
			x := chartX(xVal, xMax)
			b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"11\" fill=\"#374151\" text-anchor=\"middle\">%s</text>\n",
				fmtChartFloat(x), fmtChartFloat(float64(chartTop)+plotH+18), svgEscape(fmtChartFloat(xVal))))
		}
	}
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\" text-anchor=\"middle\">%s</text>\n",
		fmtChartFloat(float64(chartLeft)+plotW/2), fmtChartFloat(float64(chartHeight)-12), svgEscape(xLabel)))
	b.WriteString(fmt.Sprintf("<text x=\"18\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\" text-anchor=\"middle\" transform=\"rotate(-90 18 %s)\">%s</text>\n",
		fmtChartFloat(float64(chartTop)+plotH/2), fmtChartFloat(float64(chartTop)+plotH/2), svgEscape(yLabel)))
}

func RenderSnowKill1HeightSVG(data snowChartData) string {
	var b strings.Builder
	b.WriteString(svgOpen("Accepted block height over time (kill1, snow32 vs snow43)"))
	profiles := []string{"avalanche-snow32", "avalanche-snow43"}
	colors := map[string]string{"avalanche-snow32": "#2563eb", "avalanche-snow43": "#dc2626"}
	short := map[string]string{"avalanche-snow32": "snow32", "avalanche-snow43": "snow43"}
	xMax := 0.0
	yMax := 0.0
	for _, p := range profiles {
		s, ok := data.SeriesByProfile[p]
		if !ok || !s.HasData {
			continue
		}
		for _, pt := range s.Points {
			if pt.XSec > xMax {
				xMax = pt.XSec
			}
			if float64(pt.Height) > yMax {
				yMax = float64(pt.Height)
			}
		}
		if s.WindowEnd != nil && *s.WindowEnd > xMax {
			xMax = *s.WindowEnd
		}
	}
	anyData := xMax > 0
	if !anyData {
		xMax = 240
		yMax = 10
	}
	axes(&b, "seconds from trace start", "block height", xMax, yMax, "", true)
	// Kill windows (actual stop-start per profile).
	legendY := float64(chartTop) + 18
	legendX := float64(chartLeft) + 12
	for _, p := range profiles {
		s, ok := data.SeriesByProfile[p]
		if !ok || !s.HasData || s.WindowStart == nil || s.WindowEnd == nil {
			continue
		}
		x1 := chartX(*s.WindowStart, xMax)
		x2 := chartX(*s.WindowEnd, xMax)
		if x2 < x1 {
			x1, x2 = x2, x1
		}
		plotH := chartPlotHeight()
		b.WriteString(fmt.Sprintf("<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"%s\" fill-opacity=\"0.14\" stroke=\"%s\" stroke-opacity=\"0.5\" stroke-width=\"1\"/>\n",
			fmtChartFloat(x1), fmtChartFloat(float64(chartTop)), fmtChartFloat(x2-x1), fmtChartFloat(plotH), colors[p], colors[p]))
	}
	for _, p := range profiles {
		s, ok := data.SeriesByProfile[p]
		if !ok || !s.HasData {
			continue
		}
		var pts []string
		for _, pt := range s.Points {
			pts = append(pts, fmt.Sprintf("%s,%s", fmtChartFloat(chartX(pt.XSec, xMax)), fmtChartFloat(chartY(float64(pt.Height), yMax))))
		}
		b.WriteString(fmt.Sprintf("<polyline fill=\"none\" stroke=\"%s\" stroke-width=\"2\" points=\"%s\"/>\n", colors[p], strings.Join(pts, " ")))
		for _, pt := range s.Points {
			b.WriteString(fmt.Sprintf("<circle cx=\"%s\" cy=\"%s\" r=\"2.5\" fill=\"%s\"/>\n",
				fmtChartFloat(chartX(pt.XSec, xMax)), fmtChartFloat(chartY(float64(pt.Height), yMax)), colors[p]))
		}
		b.WriteString(fmt.Sprintf("<rect x=\"%s\" y=\"%s\" width=\"14\" height=\"10\" fill=\"%s\"/>\n", fmtChartFloat(legendX), fmtChartFloat(legendY), colors[p]))
		b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\">%s</text>\n",
			fmtChartFloat(legendX+20), fmtChartFloat(legendY+9), svgEscape(short[p])))
		legendY += 20
	}
	noteY := float64(chartHeight) - chartBottom - 46
	if noteY < float64(chartTop)+60 {
		noteY = float64(chartTop) + 60
	}
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\">%s</text>\n",
		fmtChartFloat(float64(chartLeft)+12), fmtChartFloat(noteY), svgEscape("Shaded bands: actual kill1 stop-start window per profile")))
	noteY += 18
	for _, p := range profiles {
		s, ok := data.SeriesByProfile[p]
		label := short[p]
		if !ok || !s.HasData {
			b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#6b7280\">%s: no valid kill1 data</text>\n",
				fmtChartFloat(float64(chartLeft)+12), fmtChartFloat(noteY), svgEscape(label)))
		} else {
			polls := "n/a"
			if s.PollsPerBlock != nil {
				polls = fmtChartFloat(*s.PollsPerBlock)
			}
			b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\">%s rep-%d polls/block (val1, outage window): %s</text>\n",
				fmtChartFloat(float64(chartLeft)+12), fmtChartFloat(noteY), svgEscape(label), s.Repeat, svgEscape(polls)))
		}
		noteY += 18
	}
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#374151\">%s</text>\n",
		fmtChartFloat(float64(chartLeft)+12), fmtChartFloat(noteY),
		svgEscape("Predictions #86 polls/block in outage (val1): snow32 ~185, snow43 ~1700")))
	noteY += 18
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#374151\">%s</text>\n",
		fmtChartFloat(float64(chartLeft)+12), fmtChartFloat(noteY),
		svgEscape("Health thresholds (separate): snow32 73.33%, snow43 80.00% connectivity; kill 1 of 4 leaves 75% stake")))
	b.WriteString("</svg>\n")
	return b.String()
}

func RenderLatencyByModeSVG(sum *AggregateSummary) string {
	var b strings.Builder
	b.WriteString(svgOpen("Submit-to-observe latency by profile and mode (median, min-max)"))
	groups := sum.Pairs
	yMax := 0.0
	for _, p := range groups {
		for _, st := range []MetricStats{p.SubmitToObserveMs.P50, p.SubmitToObserveMs.P95} {
			if st.Max != nil && *st.Max > yMax {
				yMax = *st.Max
			}
			if st.Median != nil && *st.Median > yMax {
				yMax = *st.Median
			}
		}
	}
	if yMax <= 0 {
		yMax = 100
	}
	axes(&b, "profile / mode", "latency (ms)", float64(maxInt(len(groups), 1)), yMax, "", false)
	plotW := chartPlotWidth()
	plotH := chartPlotHeight()
	n := len(groups)
	if n == 0 {
		b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"13\" fill=\"#6b7280\" text-anchor=\"middle\">no valid latency data</text>\n",
			fmtChartFloat(float64(chartLeft)+plotW/2), fmtChartFloat(float64(chartTop)+plotH/2)))
	} else {
		slot := plotW / float64(n)
		for i, p := range groups {
			cx := float64(chartLeft) + slot*float64(i) + slot/2
			label := p.Profile + "/" + p.Mode
			if !p.Complete || p.SubmitToObserveMs.P50.Median == nil {
				b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#9ca3af\" text-anchor=\"middle\">x</text>\n",
					fmtChartFloat(cx), fmtChartFloat(float64(chartTop)+plotH-14)))
			} else {
				drawWhisker(&b, cx-8, p.SubmitToObserveMs.P50, yMax, "#2563eb", "circle")
				drawWhisker(&b, cx+8, p.SubmitToObserveMs.P95, yMax, "#dc2626", "rect")
			}
			b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"10\" fill=\"#374151\" text-anchor=\"middle\" transform=\"rotate(-35 %s %s)\">%s</text>\n",
				fmtChartFloat(cx), fmtChartFloat(float64(chartTop)+plotH+30),
				fmtChartFloat(cx), fmtChartFloat(float64(chartTop)+plotH+30), svgEscape(label)))
		}
	}
	legendY := float64(chartTop) + 18
	legendX := float64(chartLeft) + 12
	b.WriteString(fmt.Sprintf("<circle cx=\"%s\" cy=\"%s\" r=\"5\" fill=\"#2563eb\"/>\n", fmtChartFloat(legendX+6), fmtChartFloat(legendY+4)))
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\">p50 median (whisker min-max)</text>\n", fmtChartFloat(legendX+18), fmtChartFloat(legendY+8)))
	legendY += 20
	b.WriteString(fmt.Sprintf("<rect x=\"%s\" y=\"%s\" width=\"10\" height=\"10\" fill=\"#dc2626\"/>\n", fmtChartFloat(legendX+2), fmtChartFloat(legendY)))
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\">p95 median (whisker min-max)</text>\n", fmtChartFloat(legendX+18), fmtChartFloat(legendY+9)))
	if sum.FabricStatus != "" {
		fabricPlotted := false
		fabricPresent := false
		for _, p := range groups {
			if IsFabricProfile(p.Profile) {
				fabricPresent = true
				if p.Complete && p.SubmitToObserveMs.P50.Median != nil {
					fabricPlotted = true
				}
			}
		}
		var note string
		switch {
		case fabricPlotted:
			note = fmt.Sprintf("fabric: %s (complete fabric pairs plotted; x = incomplete)", sum.FabricStatus)
		case fabricPresent:
			note = fmt.Sprintf("fabric: %s (no complete fabric pair plotted)", sum.FabricStatus)
		case sum.FabricStatus != FabricStatusReady:
			note = fmt.Sprintf("fabric: %s (no fabric series plotted)", sum.FabricStatus)
		}
		if note != "" {
			b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#6b7280\">%s</text>\n",
				fmtChartFloat(float64(chartLeft)+12), fmtChartFloat(legendY+24), svgEscape(note)))
		}
	}
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"11\" fill=\"#6b7280\">x = incomplete pair, median null in summary.json</text>\n",
		fmtChartFloat(float64(chartLeft)+12), fmtChartFloat(float64(chartHeight)-chartBottom-8)))
	b.WriteString("</svg>\n")
	return b.String()
}

func drawWhisker(b *strings.Builder, cx float64, st MetricStats, yMax float64, color string, marker string) {
	if st.Median == nil || st.Min == nil || st.Max == nil {
		return
	}
	yMin := chartY(*st.Min, yMax)
	yMaxPt := chartY(*st.Max, yMax)
	yMed := chartY(*st.Median, yMax)
	b.WriteString(fmt.Sprintf("<line x1=\"%s\" y1=\"%s\" x2=\"%s\" y2=\"%s\" stroke=\"%s\" stroke-width=\"2\"/>\n",
		fmtChartFloat(cx), fmtChartFloat(yMin), fmtChartFloat(cx), fmtChartFloat(yMaxPt), color))
	b.WriteString(fmt.Sprintf("<line x1=\"%s\" y1=\"%s\" x2=\"%s\" y2=\"%s\" stroke=\"%s\" stroke-width=\"2\"/>\n",
		fmtChartFloat(cx-6), fmtChartFloat(yMin), fmtChartFloat(cx+6), fmtChartFloat(yMin), color))
	b.WriteString(fmt.Sprintf("<line x1=\"%s\" y1=\"%s\" x2=\"%s\" y2=\"%s\" stroke=\"%s\" stroke-width=\"2\"/>\n",
		fmtChartFloat(cx-6), fmtChartFloat(yMaxPt), fmtChartFloat(cx+6), fmtChartFloat(yMaxPt), color))
	if marker == "rect" {
		b.WriteString(fmt.Sprintf("<rect x=\"%s\" y=\"%s\" width=\"10\" height=\"10\" fill=\"%s\"/>\n",
			fmtChartFloat(cx-5), fmtChartFloat(yMed-5), color))
	} else {
		b.WriteString(fmt.Sprintf("<circle cx=\"%s\" cy=\"%s\" r=\"5\" fill=\"%s\"/>\n",
			fmtChartFloat(cx), fmtChartFloat(yMed), color))
	}
}

func RenderKill1StallDrainSVG(sum *AggregateSummary) string {
	var b strings.Builder
	b.WriteString(svgOpen("kill1: max block stall and drain by platform"))
	var groups []PairAggregate
	for _, p := range sum.Pairs {
		if p.Mode == "kill1" {
			groups = append(groups, p)
		}
	}
	yMax := 0.0
	for _, p := range groups {
		if p.Complete {
			if p.MaxBlockStallSec.Median != nil && *p.MaxBlockStallSec.Median > yMax {
				yMax = *p.MaxBlockStallSec.Median
			}
			if p.DrainSec.Median != nil && *p.DrainSec.Median > yMax {
				yMax = *p.DrainSec.Median
			}
		}
	}
	if yMax <= 0 {
		yMax = 10
	}
	axes(&b, "platform (fault type)", "seconds", float64(maxInt(len(groups), 1)), yMax, "", false)
	plotW := chartPlotWidth()
	plotH := chartPlotHeight()
	n := len(groups)
	if n == 0 {
		b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"13\" fill=\"#6b7280\" text-anchor=\"middle\">no kill1 data</text>\n",
			fmtChartFloat(float64(chartLeft)+plotW/2), fmtChartFloat(float64(chartTop)+plotH/2)))
	} else {
		slot := plotW / float64(n)
		barW := slot * 0.28
		if barW < 4 {
			barW = 4
		}
		if barW > 44 {
			barW = 44
		}
		for i, p := range groups {
			cx := float64(chartLeft) + slot*float64(i) + slot/2
			fault := p.FaultType
			if fault == "" {
				fault = faultLabelFor(nil, p.Profile)
			}
			label := p.Profile + " (" + fault + ")"
			if !p.Complete || (p.MaxBlockStallSec.Median == nil && p.DrainSec.Median == nil) {
				b.WriteString(fmt.Sprintf("<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"none\" stroke=\"#9ca3af\" stroke-width=\"1\" stroke-dasharray=\"4,3\"/>\n",
					fmtChartFloat(cx-barW), fmtChartFloat(float64(chartTop)+plotH-36), fmtChartFloat(barW*2), fmtChartFloat(36)))
				b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"11\" fill=\"#6b7280\" text-anchor=\"middle\">no valid data</text>\n",
					fmtChartFloat(cx), fmtChartFloat(float64(chartTop)+plotH-44)))
			} else {
				drawBar(&b, cx-barW-3, barW, p.MaxBlockStallSec.Median, yMax, "#2563eb")
				drawBar(&b, cx+3, barW, p.DrainSec.Median, yMax, "#dc2626")
			}
			b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"10\" fill=\"#374151\" text-anchor=\"middle\" transform=\"rotate(-25 %s %s)\">%s</text>\n",
				fmtChartFloat(cx), fmtChartFloat(float64(chartTop)+plotH+30),
				fmtChartFloat(cx), fmtChartFloat(float64(chartTop)+plotH+30), svgEscape(label)))
		}
	}
	legendY := float64(chartTop) + 18
	legendX := float64(chartLeft) + 12
	b.WriteString(fmt.Sprintf("<rect x=\"%s\" y=\"%s\" width=\"14\" height=\"10\" fill=\"#2563eb\"/>\n", fmtChartFloat(legendX), fmtChartFloat(legendY)))
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\">max_block_stall_sec median</text>\n", fmtChartFloat(legendX+20), fmtChartFloat(legendY+9)))
	legendY += 20
	b.WriteString(fmt.Sprintf("<rect x=\"%s\" y=\"%s\" width=\"14\" height=\"10\" fill=\"#dc2626\"/>\n", fmtChartFloat(legendX), fmtChartFloat(legendY)))
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\">drain_sec median</text>\n", fmtChartFloat(legendX+20), fmtChartFloat(legendY+9)))
	b.WriteString("</svg>\n")
	return b.String()
}

func drawBar(b *strings.Builder, x float64, w float64, v *float64, yMax float64, color string) {
	if v == nil {
		return
	}
	plotH := chartPlotHeight()
	baseY := float64(chartTop) + plotH
	topY := chartY(*v, yMax)
	h := baseY - topY
	if h < 0 {
		h = 0
	}
	b.WriteString(fmt.Sprintf("<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"%s\"/>\n",
		fmtChartFloat(x), fmtChartFloat(topY), fmtChartFloat(w), fmtChartFloat(h), color))
	b.WriteString(fmt.Sprintf("<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"10\" fill=\"#111827\" text-anchor=\"middle\">%s</text>\n",
		fmtChartFloat(x+w/2), fmtChartFloat(topY-4), svgEscape(fmtChartFloat(*v))))
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
