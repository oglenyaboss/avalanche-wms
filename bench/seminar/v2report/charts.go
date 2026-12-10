package v2report

import (
	"fmt"
	"sort"
	"strconv"
	"strings"
)

const (
	cW = 960
	cH = 540
)

var profileColors = map[string]string{
	"avalanche-snow32": "#2563eb",
	"avalanche-snow43": "#dc2626",
	"besu-qbft":        "#059669",
	"fabric-raft":      "#d97706",
	"fabric-smartbft":  "#7c3aed",
}
var profileShort = map[string]string{
	"avalanche-snow32": "snow32",
	"avalanche-snow43": "snow43",
	"besu-qbft":        "besu-qbft",
	"fabric-raft":      "fabric-raft",
	"fabric-smartbft":  "fabric-smartbft",
}
var chartProfiles = []string{"avalanche-snow32", "avalanche-snow43", "besu-qbft", "fabric-raft", "fabric-smartbft"}

func esc(s string) string {
	r := strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;", "\"", "&quot;", "'", "&apos;")
	return r.Replace(s)
}

func fnum(v float64) string {
	if v == float64(int64(v)) && v < 1e15 && v > -1e15 {
		return strconv.FormatInt(int64(v), 10)
	}
	return strconv.FormatFloat(v, 'g', -1, 64)
}

func f3(v float64) string {
	return strconv.FormatFloat(v, 'f', 3, 64)
}

func ftick(v float64) string {
	return strconv.FormatFloat(v, 'g', 4, 64)
}

func svgOpen(title string) string { return svgOpenHeight(title, cH) }

func svgOpenHeight(title string, height int) string {
	if height < cH {
		height = cH
	}
	var b strings.Builder
	b.WriteString("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
	fmt.Fprintf(&b, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\" role=\"img\">\n", cW, height, cW, height)
	b.WriteString("<rect x=\"0\" y=\"0\" width=\"100%\" height=\"100%\" fill=\"#ffffff\"/>\n")
	fmt.Fprintf(&b, "<text x=\"70\" y=\"28\" font-family=\"sans-serif\" font-size=\"17\" font-weight=\"bold\" fill=\"#111827\">%s</text>\n", esc(title))
	return b.String()
}

func textEl(b *strings.Builder, x, y float64, size int, fill, content string) {
	fmt.Fprintf(b, "<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"%d\" fill=\"%s\">%s</text>\n", fnum(x), fnum(y), size, fill, esc(content))
}

func textAnchor(b *strings.Builder, x, y float64, size int, fill, anchor, content string) {
	fmt.Fprintf(b, "<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"%d\" fill=\"%s\" text-anchor=\"%s\">%s</text>\n", fnum(x), fnum(y), size, fill, anchor, esc(content))
}

type plotArea struct {
	left, top, width, height float64
	xMin, xMax, yMin, yMax   float64
}

func (p plotArea) X(v float64) float64 {
	if p.xMax == p.xMin {
		return p.left + p.width/2
	}
	return p.left + (v-p.xMin)/(p.xMax-p.xMin)*p.width
}
func (p plotArea) Y(v float64) float64 {
	if p.yMax == p.yMin {
		return p.top + p.height/2
	}
	return p.top + p.height - (v-p.yMin)/(p.yMax-p.yMin)*p.height
}

func drawAxes(b *strings.Builder, p plotArea, xLabel, yLabel string, yTicks []float64, yFmt func(float64) string, xTicks []float64, xFmt func(float64) string, rightTicks []float64, rightFmt func(float64) string, rightLabel string) {
	// frame
	fmt.Fprintf(b, "<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"none\" stroke=\"#374151\" stroke-width=\"1\"/>\n", fnum(p.left), fnum(p.top), fnum(p.width), fnum(p.height))
	for _, tv := range yTicks {
		y := p.Y(tv)
		fmt.Fprintf(b, "<line x1=\"%s\" y1=\"%s\" x2=\"%s\" y2=\"%s\" stroke=\"#e5e7eb\" stroke-width=\"1\"/>\n", fnum(p.left), fnum(y), fnum(p.left+p.width), fnum(y))
		textAnchor(b, p.left-8, y+4, 11, "#374151", "end", yFmt(tv))
	}
	for _, tv := range xTicks {
		x := p.X(tv)
		textAnchor(b, x, p.top+p.height+18, 11, "#374151", "middle", xFmt(tv))
	}
	if rightTicks != nil {
		// right ticks are values in secondary scale mapped by caller via same Y using p.yMin/yMax replaced? Caller passes ticks already as primary-equivalent via rightFmt labels only; positions computed from tick's primary value stored in separate slice handled by caller drawing. Here rightTicks are primary positions.
		for _, pv := range rightTicks {
			y := p.Y(pv)
			label := ""
			if rightFmt != nil {
				label = rightFmt(pv)
			}
			textAnchor(b, p.left+p.width+8, y+4, 11, "#7c2d12", "start", label)
		}
		if rightLabel != "" {
			ry := p.top + p.height/2
			fmt.Fprintf(b, "<text x=\"%s\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#7c2d12\" text-anchor=\"middle\" transform=\"rotate(-90 %s %s)\">%s</text>\n", fnum(p.left+p.width+42), fnum(ry), fnum(p.left+p.width+42), fnum(ry), esc(rightLabel))
		}
	}
	textAnchor(b, p.left+p.width/2, p.top+p.height+38, 12, "#111827", "middle", xLabel)
	ly := p.top + p.height/2
	fmt.Fprintf(b, "<text x=\"18\" y=\"%s\" font-family=\"sans-serif\" font-size=\"12\" fill=\"#111827\" text-anchor=\"middle\" transform=\"rotate(-90 18 %s)\">%s</text>\n", fnum(ly), fnum(ly), esc(yLabel))
}

func niceMax(v float64) float64 {
	if v <= 0 {
		return 1
	}
	return v * 1.1
}

func ticks5(minV, maxV float64) []float64 {
	var out []float64
	for i := 0; i <= 4; i++ {
		out = append(out, minV+(maxV-minV)*float64(i)/4)
	}
	return out
}

func gapText(mech *V1Mechanisms) []string {
	var lines []string
	if mech == nil {
		return lines
	}
	if len(mech.ClientOccupiedBlockObserveGapSec) > 0 {
		keys := make([]string, 0, len(mech.ClientOccupiedBlockObserveGapSec))
		for k := range mech.ClientOccupiedBlockObserveGapSec {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		var parts []string
		for _, k := range keys {
			v := mech.ClientOccupiedBlockObserveGapSec[k]
			if v == nil {
				parts = append(parts, k+"=null")
			} else {
				parts = append(parts, k+"="+f3(*v)+"s")
			}
		}
		lines = append(lines, "fabric-raft kill1 client occupied-block observe gap (client observe_ts_ms clock): "+strings.Join(parts, ", "))
	}
	if len(mech.SampledHeightStallSec) > 0 {
		keys := make([]string, 0, len(mech.SampledHeightStallSec))
		for k := range mech.SampledHeightStallSec {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		var parts []string
		for _, k := range keys {
			v := mech.SampledHeightStallSec[k]
			if v == nil {
				parts = append(parts, k+"=null")
			} else {
				parts = append(parts, k+"="+f3(*v)+"s")
			}
		}
		lines = append(lines, "fabric-raft kill1 sampled height stall (node ts_ms clock, windowed trace_start..+180s): "+strings.Join(parts, ", "))
	}
	return lines
}

// RenderKill1TimelineSVG is chart 1: per-second client-observed kill1
// picture across all 5 profiles when the verified raw archive is loaded;
// otherwise a sampled-height-stall bar chart from node metrics (no
// fabricated per-second series).
func RenderKill1TimelineSVG(mech *V1Mechanisms) string {
	var b strings.Builder
	b.WriteString(svgOpen("v1 kill1 mechanisms timeline — client-observed, all profiles"))
	rawLoaded := mech != nil && mech.RawArchiveLoaded && len(mech.Kill1Timelines) > 0
	writeNotes := func(startY float64) float64 {
		y := startY
		lines := []string{
			"Client clock: x = (observe_ts_ms − per-run trace_start_ts_ms)/1000, including drain observations within 3600s.",
			"Separate clocks: scheduled_offset_ms for failure windows; node ts_ms for sampled height stalls.",
		}
		if mech != nil {
			lines = append(lines, fmt.Sprintf("raw_archive_loaded=%t verified_raw_files=%d (SHA-256 checked against raw-digests.json)", mech.RawArchiveLoaded, mech.VerifiedRawFiles))
		}
		lines = append(lines, gapText(mech)...)
		for _, ln := range lines {
			textEl(&b, 70, y, 11, "#374151", ln)
			y += 16
		}
		return y
	}
	if rawLoaded {
		plot := plotArea{left: 70, top: 110, width: 820, height: 300, xMin: 0, yMin: 0}
		xMax, yMax := 0.0, 0.0
		for _, p := range chartProfiles {
			tl := mech.Kill1Timelines[p]
			if tl == nil {
				continue
			}
			if len(tl.Seconds) > 0 {
				if float64(tl.Seconds[len(tl.Seconds)-1]) > xMax {
					xMax = float64(tl.Seconds[len(tl.Seconds)-1])
				}
			}
			for _, v := range tl.MaxAppliedPerSec {
				if v > yMax {
					yMax = v
				}
			}
		}
		if xMax <= 0 {
			xMax = 180
		}
		if yMax <= 0 {
			yMax = 1
		}
		plot.xMax = xMax
		plot.yMax = niceMax(yMax)
		drawAxes(&b, plot, "observed offset, sec from trace_start (client observe clock)", "applied timed actions per sec (median across repeats)", ticks5(0, plot.yMax), func(v float64) string { return fnum(v) }, ticks5(0, xMax), func(v float64) string { return fnum(v) }, nil, nil, "")
		legendY := plot.top + 18
		for _, p := range chartProfiles {
			tl := mech.Kill1Timelines[p]
			if tl == nil {
				textEl(&b, 82, legendY+4, 11, "#9ca3af", profileShort[p]+": no verified raw kill1 timeline")
				legendY += 18
				continue
			}
			var pts []string
			for i, s := range tl.Seconds {
				if i >= len(tl.MedianAppliedPerSec) {
					break
				}
				pts = append(pts, fmt.Sprintf("%s,%s", fnum(plot.X(float64(s))), fnum(plot.Y(tl.MedianAppliedPerSec[i]))))
			}
			fmt.Fprintf(&b, "<polyline fill=\"none\" stroke=\"%s\" stroke-width=\"2\" points=\"%s\"/>\n", profileColors[p], strings.Join(pts, " "))
			fmt.Fprintf(&b, "<rect x=\"82\" y=\"%s\" width=\"14\" height=\"10\" fill=\"%s\"/>\n", fnum(legendY-8), profileColors[p])
			repStrs := make([]string, len(tl.RepeatsPresent))
			for i, r := range tl.RepeatsPresent {
				repStrs[i] = repKey(r)
			}
			mn, mx := 0.0, 0.0
			for i, v := range tl.MinAppliedPerSec {
				if i == 0 || v < mn {
					mn = v
				}
			}
			for _, v := range tl.MaxAppliedPerSec {
				if v > mx {
					mx = v
				}
			}
			textEl(&b, 102, legendY+4, 11, "#111827", fmt.Sprintf("%s (repeats %s; per-sec min %s, max %s across repeats)", profileShort[p], strings.Join(repStrs, ","), fnum(mn), fnum(mx)))
			legendY += 18
		}
		writeNotes(plot.top + plot.height + 62)
	} else {
		// Fallback: sampled height stall bars per profile (median) with
		// per-repeat dots. No per-second series is fabricated.
		plot := plotArea{left: 70, top: 110, width: 820, height: 300, xMin: 0, yMin: 0}
		yMax := 0.0
		type profData struct {
			profile string
			values  []*float64
			median  *float64
		}
		var datas []profData
		for _, p := range chartProfiles {
			var vals []*float64
			if mech != nil {
				if byRep := mech.Kill1SampledHeightStallByProfile[p]; byRep != nil {
					keys := make([]string, 0, len(byRep))
					for k := range byRep {
						keys = append(keys, k)
					}
					sort.Strings(keys)
					for _, k := range keys {
						vals = append(vals, byRep[k])
					}
				}
			}
			datas = append(datas, profData{p, vals, medianFloats(vals)})
		}
		for _, d := range datas {
			for _, v := range d.values {
				if v != nil && *v > yMax {
					yMax = *v
				}
			}
		}
		plot.xMax = float64(len(datas))
		plot.yMax = niceMax(yMax)
		if plot.yMax <= 1 {
			plot.yMax = 10
		}
		drawAxes(&b, plot, "profile (v1 kill1)", "sampled height stall, sec (node-metrics windowed)", ticks5(0, plot.yMax), func(v float64) string { return fnum(v) }, nil, nil, nil, nil, "")
		slot := plot.width / float64(len(datas))
		for i, d := range datas {
			cx := plot.left + slot*(float64(i)+0.5)
			if d.median != nil {
				h := plot.Y(0) - plot.Y(*d.median)
				fmt.Fprintf(&b, "<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"%s\"/>\n", fnum(cx-slot*0.28), fnum(plot.Y(*d.median)), fnum(slot*0.56), fnum(h), profileColors[d.profile])
				textAnchor(&b, cx, plot.Y(*d.median)-6, 11, "#111827", "middle", fnum(*d.median))
				for j, v := range d.values {
					if v == nil {
						continue
					}
					dx := cx + float64(j-1)*8
					fmt.Fprintf(&b, "<circle cx=\"%s\" cy=\"%s\" r=\"3\" fill=\"#111827\"/>\n", fnum(dx), fnum(plot.Y(*v)))
				}
			} else {
				textAnchor(&b, cx, plot.Y(0)-8, 11, "#9ca3af", "middle", "no data")
			}
			textAnchor(&b, cx, plot.top+plot.height+18, 11, "#374151", "middle", profileShort[d.profile])
		}
		textEl(&b, 82, plot.top+18, 11, "#111827", "Bars: median sampled height stall across repeats; dots: per-repeat values")
		writeNotes(plot.top + plot.height + 62)
	}
	b.WriteString("</svg>\n")
	return b.String()
}

type batchCategory struct {
	label  string
	v1     *float64
	v1Note string
	v2     *float64
	v2Note string
}

func RenderBatchControlSVG(sum *SummaryV2, mech *V1Mechanisms) string {
	var b strings.Builder
	// Header written after categories are known so the canvas can grow
	// to fit every coverage note (F10).
	// Categories: profile x mode union of v1 baseline/kill1 and v2 exp_a modes.
	type catKey struct{ profile, mode string }
	seen := map[catKey]bool{}
	var cats []batchCategory
	addCat := func(profile, mode string) {
		k := catKey{profile, mode}
		if seen[k] {
			return
		}
		seen[k] = true
		cats = append(cats, batchCategory{label: profileShort[profile] + " / " + mode})
	}
	raftSmart := []string{"fabric-raft", "fabric-smartbft"}
	for _, p := range raftSmart {
		for _, m := range []string{"baseline", "kill1"} {
			addCat(p, m)
		}
	}
	if sum != nil {
		for _, pr := range sum.ExpA.Pairs {
			if pr.Profile == "fabric-raft" || pr.Profile == "fabric-smartbft" {
				addCat(pr.Profile, pr.Mode)
			}
		}
	}
	sort.SliceStable(cats, func(i, j int) bool { return cats[i].label < cats[j].label })
	// Re-sort deterministically by raft-before-smartbft then mode order.
	sort.Slice(cats, func(i, j int) bool {
		ord := func(s string) int {
			if strings.HasPrefix(s, "fabric-raft") {
				return 0
			}
			if strings.HasPrefix(s, "fabric-smartbft") {
				return 1
			}
			return 2
		}
		if ord(cats[i].label) != ord(cats[j].label) {
			return ord(cats[i].label) < ord(cats[j].label)
		}
		modeOf := func(s string) string {
			parts := strings.SplitN(s, " / ", 2)
			if len(parts) == 2 {
				return parts[1]
			}
			return s
		}
		mo := func(m string) int {
			switch m {
			case "baseline":
				return 0
			case "kill1":
				return 1
			default:
				return 2
			}
		}
		if mo(modeOf(cats[i].label)) != mo(modeOf(cats[j].label)) {
			return mo(modeOf(cats[i].label)) < mo(modeOf(cats[j].label))
		}
		return cats[i].label < cats[j].label
	})
	// Fill values.
	for i := range cats {
		parts := strings.SplitN(cats[i].label, " / ", 2)
		profile := "fabric-raft"
		if strings.HasPrefix(cats[i].label, "fabric-smartbft") {
			profile = "fabric-smartbft"
		}
		mode := parts[1]
		if mech != nil {
			if vp := mech.Pair(profile, mode); vp != nil {
				cats[i].v1 = vp.ValidRepeatsMedianP95Ms
				if vp.ValidRepeatsMedianP95Ms == nil {
					cats[i].v1Note = "v1: no valid repeats (" + vp.Coverage + ")"
				} else {
					cats[i].v1Note = fmt.Sprintf("v1 %s/%d valid", vp.Coverage, len(vp.ValidRepeats))
				}
			}
		}
		if sum != nil {
			for _, pr := range sum.ExpA.Pairs {
				if pr.Profile == profile && pr.Mode == mode {
					cats[i].v2 = pr.P95Ms
					if pr.Profile == "fabric-smartbft" {
						eff := pr.EffectiveRequestBatchMaxInterval
						if eff == "" {
							_, eff, _ = smartbftControls(pr.BatchTimeout, "", "")
						}
						cats[i].v2Note = fmt.Sprintf("v2 effective RequestBatchMaxInterval=%s (genesis BatchTimeout=%s, separate knob) %s %d/%d", eff, pr.GenesisBatchTimeout, pr.Coverage, len(pr.ValidRepeats), pr.TotalRepeats)
					} else {
						cats[i].v2Note = fmt.Sprintf("v2 bt=%s %s %d/%d", pr.BatchTimeout, pr.Coverage, len(pr.ValidRepeats), pr.TotalRepeats)
					}
				}
			}
		}
	}
	yMax := 0.0
	for _, c := range cats {
		if c.v1 != nil && *c.v1 > yMax {
			yMax = *c.v1
		}
		if c.v2 != nil && *c.v2 > yMax {
			yMax = *c.v2
		}
	}
	// Footer layout: first note at plot bottom+48, then 4 fixed lines
	// (+16 each) and one coverage line per noted category (+14 each).
	// Reserve canvas height for the actual category count.
	notedCats := 0
	for _, c := range cats {
		if c.v1Note != "" || c.v2Note != "" {
			notedCats++
		}
	}
	footerLastY := 80 + 330 + 48 + 16*3 + 14*notedCats
	canvasH := cH
	if need := footerLastY + 20; need > canvasH {
		canvasH = need
	}
	b.WriteString(svgOpenHeight("Batch control: fabric-raft vs fabric-smartbft latency (p95, ms)", canvasH))
	plot := plotArea{left: 80, top: 80, width: 800, height: 330, xMin: 0, xMax: float64(len(cats)), yMin: 0, yMax: niceMax(yMax)}
	if plot.yMax <= 1 {
		plot.yMax = 100
	}
	drawAxes(&b, plot, "profile / mode", "p95 latency submit-to-observe, ms (median of valid repeats)", ticks5(0, plot.yMax), func(v float64) string { return ftick(v) }, nil, nil, nil, nil, "")
	slot := plot.width / float64(maxInt2(len(cats), 1))
	for i, c := range cats {
		cx := plot.left + slot*(float64(i)+0.5)
		bw := slot * 0.26
		if bw < 6 {
			bw = 6
		}
		if c.v1 != nil {
			h := plot.Y(0) - plot.Y(*c.v1)
			fmt.Fprintf(&b, "<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"#2563eb\"/>\n", fnum(cx-bw-2), fnum(plot.Y(*c.v1)), fnum(bw), fnum(h))
			textAnchor(&b, cx-bw/2-2, plot.Y(*c.v1)-5, 10, "#111827", "middle", fnum(*c.v1))
		} else {
			textAnchor(&b, cx-bw/2-2, plot.Y(0)-6, 10, "#9ca3af", "middle", "x")
		}
		if c.v2 != nil {
			h := plot.Y(0) - plot.Y(*c.v2)
			fmt.Fprintf(&b, "<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"#d97706\"/>\n", fnum(cx+2), fnum(plot.Y(*c.v2)), fnum(bw), fnum(h))
			textAnchor(&b, cx+bw/2+2, plot.Y(*c.v2)-5, 10, "#111827", "middle", fnum(*c.v2))
		} else {
			textAnchor(&b, cx+bw/2+2, plot.Y(0)-6, 10, "#9ca3af", "middle", "x")
		}
		textAnchor(&b, cx, plot.top+plot.height+18, 11, "#374151", "middle", c.label)
	}
	y := plot.top + plot.height + 48
	fmt.Fprintf(&b, "<rect x=\"82\" y=\"%s\" width=\"14\" height=\"10\" fill=\"#2563eb\"/>\n", fnum(y-9))
	textEl(&b, 102, y, 11, "#111827", "v1 median (valid repeats only; x = none/invalid)")
	y += 16
	fmt.Fprintf(&b, "<rect x=\"82\" y=\"%s\" width=\"14\" height=\"10\" fill=\"#d97706\"/>\n", fnum(y-9))
	textEl(&b, 102, y, 11, "#111827", "v2 exp_a median (valid repeats only; x = none/invalid)")
	y += 16
	textEl(&b, 82, y, 11, "#374151", "Raft: v1 BatchTimeout=2s (default) vs v2 BatchTimeout=200ms (exp_a bt=200ms).")
	y += 16
	textEl(&b, 82, y, 11, "#374151", "SmartBFT: genesis BatchTimeout default 2s (verified stand value in pair notes); effective RequestBatchMaxInterval=200ms for this stand is a separate knob, not Raft BatchTimeout.")
	y += 16
	for _, c := range cats {
		if c.v1Note != "" || c.v2Note != "" {
			textEl(&b, 82, y, 10, "#6b7280", fmt.Sprintf("%s: %s; %s", c.label, valueOr(c.v1Note, "v1 n/a"), valueOr(c.v2Note, "v2 n/a")))
			y += 14
		}
	}
	b.WriteString("</svg>\n")
	return b.String()
}

func valueOr(s, def string) string {
	if s == "" {
		return def
	}
	return s
}

func maxInt2(a, b int) int {
	if a > b {
		return a
	}
	return b
}

func cellsByID(sum *SummaryV2) map[string]CellResult {
	out := map[string]CellResult{}
	if sum == nil {
		return out
	}
	for _, c := range sum.Cells {
		out[c.CellID] = c
	}
	return out
}

func medianWindowApplied(pair PairResult, byID map[string]CellResult, window string) *float64 {
	var vals []*float64
	for _, ref := range pair.Repeats {
		c, ok := byID[ref.CellID]
		if !ok || !c.Valid {
			continue
		}
		if ref.NetIOStatus != "ok" {
			continue
		}
		if e, ok := c.WindowBreakdown[window]; ok {
			v := float64(e.Applied)
			vals = append(vals, &v)
		}
	}
	return medianFloats(vals)
}

func RenderKill2QuorumSVG(sum *SummaryV2) string {
	var b strings.Builder
	b.WriteString(svgOpen("Exp B kill2 quorum loss: outage height delta by profile"))
	var pairs []PairResult
	if sum != nil {
		pairs = append(pairs, sum.ExpB.Pairs...)
	}
	// Prefer kill2-mode pairs when present.
	yMax := 0.0
	for _, p := range pairs {
		if p.OutageHeightDeltaMedian != nil && *p.OutageHeightDeltaMedian > yMax {
			yMax = *p.OutageHeightDeltaMedian
		}
		for _, c := range p.Repeats {
			if c.Valid && c.OutageHeightDelta != nil && float64(*c.OutageHeightDelta) > yMax {
				yMax = float64(*c.OutageHeightDelta)
			}
		}
	}
	plot := plotArea{left: 80, top: 80, width: 790, height: 320, xMin: 0, yMin: 0, yMax: niceMax(yMax)}
	if plot.yMax <= 1 {
		plot.yMax = 10
	}
	plot.xMax = float64(maxInt2(len(pairs), 1))
	drawAxes(&b, plot, "profile (exp_b)", "outage_height_delta, blocks (median of valid repeats)", ticks5(0, plot.yMax), func(v float64) string { return fnum(v) }, nil, nil, nil, nil, "")
	slot := plot.width / float64(maxInt2(len(pairs), 1))
	if len(pairs) == 0 {
		textAnchor(&b, plot.left+plot.width/2, plot.top+plot.height/2, 13, "#9ca3af", "middle", "no exp_b kill2 data")
	} else {
		for i, p := range pairs {
			cx := plot.left + slot*(float64(i)+0.5)
			bw := slot * 0.5
			if bw > 90 {
				bw = 90
			}
			if p.OutageHeightDeltaMedian != nil {
				h := plot.Y(0) - plot.Y(*p.OutageHeightDeltaMedian)
				fmt.Fprintf(&b, "<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"%s\"/>\n", fnum(cx-bw/2), fnum(plot.Y(*p.OutageHeightDeltaMedian)), fnum(bw), fnum(h), profileColors[p.Profile])
				textAnchor(&b, cx, plot.Y(*p.OutageHeightDeltaMedian)-6, 11, "#111827", "middle", fnum(*p.OutageHeightDeltaMedian))
				idx := 0
				for _, c := range p.Repeats {
					if !c.Valid || c.NetIOStatus != "ok" || c.OutageHeightDelta == nil {
						continue
					}
					dx := cx + float64(idx-1)*10
					fmt.Fprintf(&b, "<circle cx=\"%s\" cy=\"%s\" r=\"3.5\" fill=\"#111827\"/>\n", fnum(dx), fnum(plot.Y(float64(*c.OutageHeightDelta))))
					idx++
				}
			} else {
				textAnchor(&b, cx, plot.Y(0)-8, 11, "#9ca3af", "middle", "no valid data")
			}
			label := profileShort[p.Profile]
			if p.Mode != "" {
				label += " / " + p.Mode
			}
			textAnchor(&b, cx, plot.top+plot.height+18, 11, "#374151", "middle", label)
		}
	}
	y := plot.top + plot.height + 48
	textEl(&b, 82, y, 11, "#111827", "Bars/dots: outage_height_delta (neutral — 0 = stalled in outage, >0 = chain progressed during outage; both drawn as measured).")
	y += 16
	byID := cellsByID(sum)
	for _, p := range pairs {
		pre := medianWindowApplied(p, byID, "pre")
		faultApplied := medianWindowApplied(p, byID, "fault")
		post := medianWindowApplied(p, byID, "post")
		stall := "n/a"
		var stallVals []bool
		for _, c := range p.Repeats {
			if c.Valid && c.NetIOStatus == "ok" && c.OutageStallObserved != nil {
				stallVals = append(stallVals, *c.OutageStallObserved)
			}
		}
		if len(stallVals) > 0 {
			// Majority vote.
			trues := 0
			for _, v := range stallVals {
				if v {
					trues++
				}
			}
			stall = strconv.FormatBool(trues*2 >= len(stallVals))
		}
		lost := "n/a"
		var lostVals []*float64
		for _, ref := range p.Repeats {
			c, ok := byID[ref.CellID]
			if ok && c.Valid && ref.NetIOStatus == "ok" && c.OutageLostCount != nil {
				v := float64(*c.OutageLostCount)
				lostVals = append(lostVals, &v)
			}
		}
		if m := medianFloats(lostVals); m != nil {
			lost = fnum(*m)
		}
		textEl(&b, 82, y, 11, "#374151", fmt.Sprintf("%s: pre_applied_med=%s outage_applied_med=%s post_applied_med=%s outage_lost_med=%s stall_observed=%s coverage=%s valid=%d/%d",
			profileShort[p.Profile], fptrStr(pre), fptrStr(faultApplied), fptrStr(post), lost, stall, p.Coverage, len(p.ValidRepeats), p.TotalRepeats))
		y += 16
	}
	if sum != nil && len(pairs) == 0 {
		textEl(&b, 82, y, 11, "#6b7280", fmt.Sprintf("exp_b has no pairs in plan (cutoff_reached=%t, n10_status=%s)", sum.CutoffReached, sum.N10Status))
	}
	b.WriteString("</svg>\n")
	return b.String()
}

type scaleXY struct {
	n  int
	pt string
}

// scaleSegments splits a point sequence at absent intermediate N values
// (present in the chart domain but missing in this series), so a gap is
// drawn as a gap while measured endpoint markers remain.
func scaleSegments(pts []scaleXY, domain []int) [][]scaleXY {
	if len(pts) == 0 {
		return nil
	}
	var segs [][]scaleXY
	cur := []scaleXY{pts[0]}
	for i := 1; i < len(pts); i++ {
		gap := false
		for _, d := range domain {
			if d > pts[i-1].n && d < pts[i].n {
				gap = true
				break
			}
		}
		if gap {
			segs = append(segs, cur)
			cur = []scaleXY{pts[i]}
		} else {
			cur = append(cur, pts[i])
		}
	}
	return append(segs, cur)
}

func emitScaleSegments(b *strings.Builder, segs [][]scaleXY, attrs string) {
	for _, seg := range segs {
		if len(seg) < 2 {
			continue
		}
		parts := make([]string, len(seg))
		for i, s := range seg {
			parts[i] = s.pt
		}
		fmt.Fprintf(b, "<polyline fill=\"none\" %s points=\"%s\"/>\n", attrs, strings.Join(parts, " "))
	}
}

func RenderScaleSVG(sum *SummaryV2) string {
	var b strings.Builder
	b.WriteString(svgOpenHeight("Exp C scale: N=4 → 7 (→ 10) network cost, latency and Snowman polls", 580))
	var series []ScaleSeries
	var n10Status string
	if sum != nil {
		series = sum.ExpC.Series
		n10Status = sum.N10Status
	}
	// N=10 markers/points render only for completed|partial (D5).
	showN10 := n10Status == "completed" || n10Status == "partial"
	visibleN := func(n int) bool { return n != 10 || showN10 }
	// Chart domain: every N appearing in any series (including nil-valued
	// points) defines where a break must occur.
	domainSet := map[int]bool{}
	for _, s := range series {
		for _, pt := range s.Points {
			domainSet[pt.Nodes] = true
		}
	}
	var domain []int
	for n := range domainSet {
		domain = append(domain, n)
	}
	sort.Ints(domain)
	// Preferred mode for panel A per profile: rtt50 > baseline > first.
	type aSeries struct {
		profile string
		mode    string
		points  []ScalePoint
	}
	var aList []aSeries
	byProfile := map[string][]ScaleSeries{}
	for _, s := range series {
		byProfile[s.Profile] = append(byProfile[s.Profile], s)
	}
	for _, p := range chartProfiles {
		cands := byProfile[p]
		if len(cands) == 0 {
			continue
		}
		pick := cands[0]
		for _, pref := range []string{"rtt50", "baseline"} {
			found := false
			for _, c := range cands {
				if c.Mode == pref {
					pick = c
					found = true
					break
				}
			}
			if found {
				break
			}
		}
		var visPts []ScalePoint
		for _, pt := range pick.Points {
			if visibleN(pt.Nodes) {
				visPts = append(visPts, pt)
			}
		}
		aList = append(aList, aSeries{p, pick.Mode, visPts})
	}
	// Panel A geometry.
	plotA := plotArea{left: 80, top: 70, width: 640, height: 210, xMin: 4, xMax: 10, yMin: 0}
	netMax, p95Max := 0.0, 0.0
	for _, s := range aList {
		for _, pt := range s.points {
			if pt.NetKbPerActionMedian != nil && *pt.NetKbPerActionMedian > netMax {
				netMax = *pt.NetKbPerActionMedian
			}
			if pt.P95MsMedian != nil && *pt.P95MsMedian > p95Max {
				p95Max = *pt.P95MsMedian
			}
		}
	}
	plotA.yMax = niceMax(netMax)
	if plotA.yMax <= 1 {
		plotA.yMax = 1
	}
	// Secondary (p95) ticks mapped into primary plot coordinates.
	var rightPrimary []float64
	var rightLabels []float64
	if p95Max > 0 {
		for _, tv := range ticks5(0, niceMax(p95Max)) {
			rightLabels = append(rightLabels, tv)
			rightPrimary = append(rightPrimary, tv/niceMax(p95Max)*plotA.yMax)
		}
	}
	textEl(&b, 80, 58, 13, "#111827", "(a) NetIO per action + p95 latency by consensus size N")
	drawAxes(&b, plotA, "consensus nodes N", "net KB/action/consensus node (decimal KB)", ticks5(0, plotA.yMax), func(v float64) string { return ftick(v) }, []float64{4, 7, 10}, func(v float64) string { return fnum(v) }, rightPrimary, func(pv float64) string {
		// pv is primary-equivalent; recover secondary label by index lookup is avoided: caller labels via formatted secondary value stored parallel.
		///rightPrimary values are monotonic; find nearest label.
		best := 0.0
		bestDiff := -1.0
		for _, lv := range rightLabels {
			d := lv/niceMax(p95Max)*plotA.yMax - pv
			if d < 0 {
				d = -d
			}
			if bestDiff < 0 || d < bestDiff {
				bestDiff = d
				best = lv
			}
		}
		return ftick(best)
	}, "p95 latency, ms")
	// Panel A lines: net solid, p95 dashed (secondary scale).
	legendY := plotA.top + 16
	for _, s := range aList {
		color := profileColors[s.profile]
		pts := append([]ScalePoint(nil), s.points...)
		sort.Slice(pts, func(i, j int) bool { return pts[i].Nodes < pts[j].Nodes })
		var netXY, p95XY []scaleXY
		for _, pt := range pts {
			if pt.NetKbPerActionMedian != nil {
				netXY = append(netXY, scaleXY{pt.Nodes, fmt.Sprintf("%s,%s", fnum(plotA.X(float64(pt.Nodes))), fnum(plotA.Y(*pt.NetKbPerActionMedian)))})
			}
			if pt.P95MsMedian != nil && p95Max > 0 {
				primaryEquiv := *pt.P95MsMedian / niceMax(p95Max) * plotA.yMax
				p95XY = append(p95XY, scaleXY{pt.Nodes, fmt.Sprintf("%s,%s", fnum(plotA.X(float64(pt.Nodes))), fnum(plotA.Y(primaryEquiv)))})
			}
		}
		emitScaleSegments(&b, scaleSegments(netXY, domain), fmt.Sprintf("stroke=\"%s\" stroke-width=\"2\"", color))
		for _, pt := range pts {
			if pt.NetKbPerActionMedian != nil {
				fmt.Fprintf(&b, "<circle cx=\"%s\" cy=\"%s\" r=\"3.5\" fill=\"%s\"/>\n", fnum(plotA.X(float64(pt.Nodes))), fnum(plotA.Y(*pt.NetKbPerActionMedian)), color)
			}
		}
		emitScaleSegments(&b, scaleSegments(p95XY, domain), fmt.Sprintf("stroke=\"%s\" stroke-width=\"2\" stroke-dasharray=\"6,3\"", color))
		for _, pt := range pts {
			if pt.P95MsMedian != nil && p95Max > 0 {
				primaryEquiv := *pt.P95MsMedian / niceMax(p95Max) * plotA.yMax
				fmt.Fprintf(&b, "<rect x=\"%s\" y=\"%s\" width=\"7\" height=\"7\" fill=\"%s\"/>\n", fnum(plotA.X(float64(pt.Nodes))-3.5), fnum(plotA.Y(primaryEquiv)-3.5), color)
			}
		}
		var ns []string
		for _, pt := range pts {
			ns = append(ns, strconv.Itoa(pt.Nodes))
		}
		fmt.Fprintf(&b, "<rect x=\"%s\" y=\"%s\" width=\"14\" height=\"10\" fill=\"%s\"/>\n", fnum(plotA.left+plotA.width+52), fnum(legendY-8), color)
		textEl(&b, plotA.left+plotA.width+72, legendY, 11, "#111827", fmt.Sprintf("%s mode=%s N=%s", profileShort[s.profile], s.mode, strings.Join(ns, ",")))
		legendY += 18
	}
	if len(aList) == 0 {
		textAnchor(&b, plotA.left+plotA.width/2, plotA.top+plotA.height/2, 12, "#9ca3af", "middle", "no exp_c scale data")
	}
	// Panel B: snow43 kill1 polls/block by N.
	plotB := plotArea{left: 80, top: 340, width: 640, height: 150, xMin: 4, xMax: 10, yMin: 0}
	textEl(&b, 80, 328, 13, "#111827", "(b) Snowman snow43 polls/block at kill1 by N")
	var pollsPts []ScalePoint
	for _, s := range series {
		if s.Profile == "avalanche-snow43" && s.Mode == "kill1" {
			pollsPts = s.Points
		}
	}
	// Fallback: exp_c pairs snow43 kill1.
	if len(pollsPts) == 0 && sum != nil {
		for _, p := range sum.ExpC.Pairs {
			if p.Profile == "avalanche-snow43" && p.Mode == "kill1" {
				pollsPts = append(pollsPts, ScalePoint{Nodes: p.Nodes, PollsPerBlockMedian: p.PollsPerBlockMedian, P95MsMedian: p.P95Ms})
			}
		}
	}
	// N=10 gating applies to panel B as well.
	{
		var vis []ScalePoint
		for _, pt := range pollsPts {
			if visibleN(pt.Nodes) {
				vis = append(vis, pt)
			}
		}
		pollsPts = vis
	}
	pollsMax := 0.0
	for _, pt := range pollsPts {
		if pt.PollsPerBlockMedian != nil && *pt.PollsPerBlockMedian > pollsMax {
			pollsMax = *pt.PollsPerBlockMedian
		}
	}
	plotB.yMax = niceMax(pollsMax)
	if plotB.yMax <= 1 {
		plotB.yMax = 1
	}
	drawAxes(&b, plotB, "consensus nodes N", "polls/block (snow43, kill1)", ticks5(0, plotB.yMax), func(v float64) string { return ftick(v) }, []float64{4, 7, 10}, func(v float64) string { return fnum(v) }, nil, nil, "")
	color43 := profileColors["avalanche-snow43"]
	var lineXY []scaleXY
	sort.Slice(pollsPts, func(i, j int) bool { return pollsPts[i].Nodes < pollsPts[j].Nodes })
	for _, pt := range pollsPts {
		if pt.PollsPerBlockMedian != nil {
			lineXY = append(lineXY, scaleXY{pt.Nodes, fmt.Sprintf("%s,%s", fnum(plotB.X(float64(pt.Nodes))), fnum(plotB.Y(*pt.PollsPerBlockMedian)))})
		}
	}
	if len(lineXY) > 0 {
		emitScaleSegments(&b, scaleSegments(lineXY, domain), fmt.Sprintf("stroke=\"%s\" stroke-width=\"2\"", color43))
		for _, pt := range pollsPts {
			if pt.PollsPerBlockMedian != nil {
				fmt.Fprintf(&b, "<circle cx=\"%s\" cy=\"%s\" r=\"4\" fill=\"%s\"/>\n", fnum(plotB.X(float64(pt.Nodes))), fnum(plotB.Y(*pt.PollsPerBlockMedian)), color43)
				labelX := plotB.X(float64(pt.Nodes))
				anchor := "middle"
				if pt.Nodes == int(plotB.xMin) {
					labelX += 8
					anchor = "start"
				}
				textAnchor(&b, labelX, plotB.Y(*pt.PollsPerBlockMedian)-8, 11, "#111827", anchor, fnum(*pt.PollsPerBlockMedian))
			}
		}
	} else {
		textAnchor(&b, plotB.left+plotB.width/2, plotB.top+plotB.height/2, 12, "#9ca3af", "middle", "no snow43 kill1 polls/block scale data")
	}
	y := plotB.top + plotB.height + 58
	textEl(&b, 80, y, 11, "#374151", fmt.Sprintf("N=10 status: %s — missing/skipped N points are absent (gap), trends are plotted exactly as measured (growth, plateau, or inversion).", n10Status))
	y += 16
	textEl(&b, 80, y, 11, "#374151", "Panel (a): solid = net KB/action/consensus node (left axis); dashed squares = p95 latency ms (right axis). Cells with net_io_status != ok are excluded.")
	b.WriteString("</svg>\n")
	return b.String()
}
