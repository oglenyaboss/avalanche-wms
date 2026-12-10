package v2report

import (
	"encoding/csv"
	"fmt"
	"math"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"bench/seminar/common"
)

var logicalNodeRe = regexp.MustCompile(`(val|orderer|peer|obs|observer)[0-9]+$`)

// LogicalNodeID extracts the logical suffix (val4, orderer1, peer2, obs1)
// from a project/container node name such as
// "avalanche-snow43-kill1-rep1-val4". Names without such a suffix are
// returned lower-cased and trimmed.
func LogicalNodeID(name string) string {
	s := strings.ToLower(strings.TrimSpace(name))
	m := logicalNodeRe.FindString(s)
	if m == "" {
		return s
	}
	m = strings.Replace(m, "observer", "obs", 1)
	return m
}

func isConsensusRole(role string) bool {
	r := strings.ToLower(strings.TrimSpace(role))
	return r == "validator" || r == "orderer"
}

func isAuxiliaryRole(role string) bool {
	r := strings.ToLower(strings.TrimSpace(role))
	return r == "observer" || r == "peer" || r == "obs"
}

// RestartedFromFault maps each restarted logical node to the fault's
// actual_start_ts_ms. RestartedNodes takes precedence; when empty the
// single TargetNode (kill1/kill2 target) is the restarted node.
func RestartedFromFault(f *common.FaultRecord) map[string]int64 {
	out := map[string]int64{}
	if f == nil || f.ActualStartTsMs == nil {
		return out
	}
	names := f.RestartedNodes
	if len(names) == 0 && strings.TrimSpace(f.TargetNode) != "" {
		names = []string{f.TargetNode}
	}
	for _, n := range names {
		id := LogicalNodeID(n)
		if id != "" {
			out[id] = *f.ActualStartTsMs
		}
	}
	return out
}

type NetIOResult struct {
	RxBytesTotal          uint64
	TxBytesTotal          uint64
	RxBytesTotalAuxiliary uint64
	TxBytesTotalAuxiliary uint64
	ConsensusNodeCount    int
	AuxiliaryNodeCount    int
	HasConsensusSamples   bool
	CPUPctPeakConsensus   *float64
	MemMBPeakConsensus    *float64
}

// ComputeNetIO sums monotonic NetIO counter deltas inside
// [traceStartMs, windowEndMs] per node incarnation. A new incarnation for a
// restarted node starts at its first non-nil sample at/after
// actual_start_ts_ms (delta += curr); any node whose counter drops
// (curr < prev) also starts a new incarnation at that sample. Surviving
// nodes never receive a restart reset. Nil samples are skipped (prev is
// retained), never treated as zero. The first ever sample of a node/channel
// is a baseline and contributes nothing.
func ComputeNetIO(rows []common.NodeMetricRow, traceStartMs, windowEndMs int64, restarted map[string]int64) NetIOResult {
	byNode := map[string][]common.NodeMetricRow{}
	roles := map[string]string{}
	for _, r := range rows {
		id := r.NodeID
		byNode[id] = append(byNode[id], r)
		if roles[id] == "" && strings.TrimSpace(r.Role) != "" {
			roles[id] = r.Role
		}
	}
	var res NetIOResult
	nodeIDs := make([]string, 0, len(byNode))
	for id := range byNode {
		nodeIDs = append(nodeIDs, id)
	}
	sort.Strings(nodeIDs)

	for _, id := range nodeIDs {
		series := append([]common.NodeMetricRow(nil), byNode[id]...)
		sort.SliceStable(series, func(i, j int) bool { return series[i].TsMs < series[j].TsMs })
		role := roles[id]
		consensus := isConsensusRole(role)
		auxiliary := isAuxiliaryRole(role)
		if consensus {
			res.ConsensusNodeCount++
		} else if auxiliary {
			res.AuxiliaryNodeCount++
		}
		restartAt, isRestarted := restarted[LogicalNodeID(id)]
		// Also match exact node id when the caller keyed by raw name.
		if !isRestarted {
			if v, ok := restarted[id]; ok {
				restartAt, isRestarted = v, true
			}
		}
		channels := []struct {
			get func(common.NodeMetricRow) *uint64
			add func(uint64)
		}{
			{func(r common.NodeMetricRow) *uint64 { return r.NetRxBytes }, func(v uint64) {
				if consensus {
					res.RxBytesTotal += v
				} else if auxiliary {
					res.RxBytesTotalAuxiliary += v
				}
			}},
			{func(r common.NodeMetricRow) *uint64 { return r.NetTxBytes }, func(v uint64) {
				if consensus {
					res.TxBytesTotal += v
				} else if auxiliary {
					res.TxBytesTotalAuxiliary += v
				}
			}},
		}
		for ci := range channels {
			ch := channels[ci]
			var prev *uint64
			restartConsumed := false
			for _, r := range series {
				if windowEndMs > 0 && r.TsMs > windowEndMs {
					continue
				}
				v := ch.get(r)
				if v == nil {
					continue
				}
				inWindow := traceStartMs == 0 || r.TsMs >= traceStartMs
				// A warmup-only (pre-window) counter is a usable baseline
				// for the first timed delta, but it is not proof of any
				// in-window NetIO sample.
				if consensus && inWindow {
					res.HasConsensusSamples = true
				}
				if prev == nil {
					// First ever sample: baseline contributes nothing,
					// except an explicit restart of this (restarted) node
					// inside the window, whose first timed sample counts
					// its full counter as the new incarnation's traffic.
					restartAtInWindow := traceStartMs == 0 || restartAt >= traceStartMs
					if isRestarted && !restartConsumed && r.TsMs >= restartAt {
						// This first post-restart sample consumes the
						// restart boundary; it only contributes its
						// counter when the restart itself is in-window.
						if inWindow && restartAtInWindow && (windowEndMs == 0 || restartAt <= windowEndMs) {
							ch.add(*v)
						}
						restartConsumed = true
					}
					cur := *v
					prev = &cur
					continue
				}
				restartFirst := isRestarted && !restartConsumed && r.TsMs >= restartAt
				switch {
				case restartFirst || *v < *prev:
					if inWindow {
						ch.add(*v)
					}
					if restartFirst {
						restartConsumed = true
					}
				default:
					if inWindow {
						ch.add(*v - *prev)
					}
				}
				cur := *v
				prev = &cur
			}
		}
		if consensus {
			for _, r := range series {
				if traceStartMs != 0 && r.TsMs < traceStartMs {
					continue
				}
				if windowEndMs > 0 && r.TsMs > windowEndMs {
					continue
				}
				if r.CPUPct != nil && (res.CPUPctPeakConsensus == nil || *r.CPUPct > *res.CPUPctPeakConsensus) {
					v := *r.CPUPct
					res.CPUPctPeakConsensus = &v
				}
				if r.MemMB != nil && (res.MemMBPeakConsensus == nil || *r.MemMB > *res.MemMBPeakConsensus) {
					v := *r.MemMB
					res.MemMBPeakConsensus = &v
				}
			}
		}
	}
	return res
}

// NetIOStatusAndRates applies the zero-denominator rules (D3/N8).
func NetIOStatusAndRates(net NetIOResult, applied int, windowDurationSec float64) (status string, perAction *float64, perSec *float64) {
	if applied == 0 {
		return "zero_applied_actions", nil, nil
	}
	if !net.HasConsensusSamples || net.ConsensusNodeCount == 0 {
		return "missing_net_io", nil, nil
	}
	totalKB := float64(net.RxBytesTotal+net.TxBytesTotal) / 1000.0
	v := totalKB / float64(net.ConsensusNodeCount) / float64(applied)
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return "missing_net_io", nil, nil
	}
	perAction = &v
	if windowDurationSec > 0 {
		s := totalKB / float64(net.ConsensusNodeCount) / windowDurationSec
		if !math.IsNaN(s) && !math.IsInf(s, 0) {
			perSec = &s
		}
	}
	return "ok", perAction, perSec
}

func parseIntPtr(s string) (*int64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, nil
	}
	v, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		return nil, err
	}
	return &v, nil
}

func parseUintPtr(s string) (*uint64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, nil
	}
	v, err := strconv.ParseUint(s, 10, 64)
	if err != nil {
		return nil, err
	}
	return &v, nil
}

func parseFloatPtr(s string) (*float64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, nil
	}
	v, err := strconv.ParseFloat(s, 64)
	if err != nil {
		return nil, err
	}
	return &v, nil
}

// ReadNodeMetrics parses node-metrics.csv tolerating both the v1
// 12-column header (no net columns) and the v2 14-column header.
func ReadNodeMetrics(path string) ([]common.NodeMetricRow, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	reader := csv.NewReader(f)
	reader.TrimLeadingSpace = true
	records, err := reader.ReadAll()
	if err != nil {
		return nil, fmt.Errorf("parse %s: %w", path, err)
	}
	if len(records) == 0 {
		return nil, nil
	}
	header := records[0]
	index := map[string]int{}
	for i, name := range header {
		index[strings.TrimSpace(name)] = i
	}
	field := func(rec []string, name string) string {
		i, ok := index[name]
		if !ok || i >= len(rec) {
			return ""
		}
		return rec[i]
	}
	var rows []common.NodeMetricRow
	for _, rec := range records[1:] {
		if len(rec) == 0 {
			continue
		}
		empty := true
		for _, v := range rec {
			if strings.TrimSpace(v) != "" {
				empty = false
				break
			}
		}
		if empty {
			continue
		}
		tsMs, err := strconv.ParseInt(strings.TrimSpace(field(rec, "ts_ms")), 10, 64)
		if err != nil {
			return nil, fmt.Errorf("parse %s ts_ms: %w", path, err)
		}
		height, err := parseIntPtr(field(rec, "height"))
		if err != nil {
			return nil, fmt.Errorf("parse %s height: %w", path, err)
		}
		connected, err := parseFloatPtr(field(rec, "connected_weight_pct"))
		if err != nil {
			return nil, fmt.Errorf("parse %s connected_weight_pct: %w", path, err)
		}
		peers, err := parseIntPtr(field(rec, "peers"))
		if err != nil {
			return nil, fmt.Errorf("parse %s peers: %w", path, err)
		}
		polls, err := parseIntPtr(field(rec, "polls_total"))
		if err != nil {
			return nil, fmt.Errorf("parse %s polls_total: %w", path, err)
		}
		accepted, err := parseIntPtr(field(rec, "accepted_blocks_total"))
		if err != nil {
			return nil, fmt.Errorf("parse %s accepted_blocks_total: %w", path, err)
		}
		cpu, err := parseFloatPtr(field(rec, "cpu_pct"))
		if err != nil {
			return nil, fmt.Errorf("parse %s cpu_pct: %w", path, err)
		}
		mem, err := parseFloatPtr(field(rec, "mem_mb"))
		if err != nil {
			return nil, fmt.Errorf("parse %s mem_mb: %w", path, err)
		}
		netRx, err := parseUintPtr(field(rec, "net_rx_bytes"))
		if err != nil {
			return nil, fmt.Errorf("parse %s net_rx_bytes: %w", path, err)
		}
		netTx, err := parseUintPtr(field(rec, "net_tx_bytes"))
		if err != nil {
			return nil, fmt.Errorf("parse %s net_tx_bytes: %w", path, err)
		}
		healthOK, _ := strconv.ParseBool(strings.TrimSpace(field(rec, "health_ok")))
		rows = append(rows, common.NodeMetricRow{
			TsMs:                tsMs,
			NodeID:              field(rec, "node_id"),
			Role:                field(rec, "role"),
			Height:              height,
			ConnectedWeightPct:  connected,
			HealthOK:            healthOK,
			Peers:               peers,
			PollsTotal:          polls,
			AcceptedBlocksTotal: accepted,
			CPUPct:              cpu,
			MemMB:               mem,
			LeaderID:            field(rec, "leader_id"),
			NetRxBytes:          netRx,
			NetTxBytes:          netTx,
		})
	}
	return rows, nil
}

func durationMsForPreset(preset string) (int64, bool) {
	switch strings.ToLower(strings.TrimSpace(preset)) {
	case "full":
		return 180000, true
	case "mech90":
		return 90000, true
	case "smoke":
		return 20000, true
	default:
		return 0, false
	}
}
