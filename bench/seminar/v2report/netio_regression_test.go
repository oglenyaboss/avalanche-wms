package v2report

import (
	"testing"

	"bench/seminar/common"
)

func TestNetIOWarmupOnlyCounterIsMissingNotOK(t *testing.T) {
	mk := func(ts int64, node, role string, rx, tx *uint64) common.NodeMetricRow {
		return common.NodeMetricRow{TsMs: ts, NodeID: node, Role: role, NetRxBytes: rx, NetTxBytes: tx}
	}
	// Warmup counter exists (usable baseline), but every timed consensus
	// sample is nil: no in-window NetIO evidence.
	rows := []common.NodeMetricRow{
		mk(500, "val1", "validator", u64p(1000), u64p(1000)),
		mk(1500, "val1", "validator", nil, nil),
		mk(2500, "val1", "validator", nil, nil),
	}
	net := ComputeNetIO(rows, 1000, 5000, nil)
	if net.HasConsensusSamples {
		t.Fatal("warmup-only counter must not count as in-window sample")
	}
	status, perAction, perSec := NetIOStatusAndRates(net, 10, 4.0)
	if status != "missing_net_io" || perAction != nil || perSec != nil {
		t.Fatalf("status=%q perAction=%v perSec=%v want missing_net_io/null/null", status, perAction, perSec)
	}
	// The same warmup baseline does serve the first timed delta.
	rows2 := []common.NodeMetricRow{
		mk(500, "val1", "validator", u64p(1000), u64p(2000)),
		mk(1500, "val1", "validator", u64p(3000), u64p(5000)),
	}
	net2 := ComputeNetIO(rows2, 1000, 5000, nil)
	if net2.RxBytesTotal != 2000 || net2.TxBytesTotal != 3000 {
		t.Fatalf("baseline delta rx=%d tx=%d want 2000/3000", net2.RxBytesTotal, net2.TxBytesTotal)
	}
	status, perAction, _ = NetIOStatusAndRates(net2, 10, 4.0)
	if status != "ok" || perAction == nil || *perAction != 0.5 {
		t.Fatalf("status=%q perAction=%v want ok/0.5", status, perAction)
	}
}

func TestNetIORestartFirstSampleNoPrior(t *testing.T) {
	mk := func(ts int64, node, role string, rx, tx *uint64) common.NodeMetricRow {
		return common.NodeMetricRow{TsMs: ts, NodeID: node, Role: role, NetRxBytes: rx, NetTxBytes: tx}
	}
	restarted := map[string]int64{"val4": 2500}
	rows := []common.NodeMetricRow{
		// Restarted node: first ever sample is after restart inside window
		// -> its full counter counts.
		mk(3000, "val4", "validator", u64p(2500), u64p(4500)),
		mk(4000, "val4", "validator", u64p(3500), u64p(5500)),
		// Survivor: first sample is a baseline even at/after 2500.
		mk(3000, "val1", "validator", u64p(9999), u64p(8888)),
		mk(4000, "val1", "validator", u64p(10999), u64p(9888)),
	}
	net := ComputeNetIO(rows, 1000, 5000, restarted)
	if net.RxBytesTotal != 2500+1000+1000 {
		t.Fatalf("rx=%d want 4500 (2500 restart curr + 1000 val4 delta + 1000 val1 delta)", net.RxBytesTotal)
	}
	if net.TxBytesTotal != 4500+1000+1000 {
		t.Fatalf("tx=%d want 6500", net.TxBytesTotal)
	}
	// Restart before the window: first timed sample stays a baseline.
	restartedEarly := map[string]int64{"val4": 500}
	rowsEarly := []common.NodeMetricRow{
		mk(3000, "val4", "validator", u64p(2500), u64p(4500)),
		mk(4000, "val4", "validator", u64p(3500), u64p(5500)),
	}
	netEarly := ComputeNetIO(rowsEarly, 1000, 5000, restartedEarly)
	if netEarly.RxBytesTotal != 1000 || netEarly.TxBytesTotal != 1000 {
		t.Fatalf("pre-window restart rx=%d tx=%d want baseline-only 1000/1000", netEarly.RxBytesTotal, netEarly.TxBytesTotal)
	}
}
