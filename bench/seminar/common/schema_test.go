package common

import (
	"encoding/csv"
	"encoding/json"
	"math"
	"strings"
	"testing"
)

func TestTraceActionRoundTripTimedReceive(t *testing.T) {
	ta := TraceAction{
		SchemaVersion:     SchemaVersion,
		Phase:             PhaseTimed,
		Seq:               7,
		ActionID:          "01929c5e-6f00-7000-8000-000000001002",
		ActionType:        ActionReceive,
		ScheduledOffsetMs: 250,
		OrgID:             "01929c5e-6f00-7000-8000-0000000000a1",
		KeyID:             "0x59c89f8ece38815f18358db501a0d83e949694c2bf2e183fb0de9d6344f30b8b",
		ItemIDs:           []string{"0x4ac4a515f579f79cce4ba71ea357787f5208aa5ca7c4f612201be0dd2673ee18"},
		DetailsHash:       "0x83f06a11032c4e39a220263d41f3a8bb604a1ab6cee642b86a44a694c5ee374f",
		Challenge:         "0x88f8402fd775668d91107760a49e3779892d204ae692e6094cf690b8d3afebab",
	}
	data, err := json.Marshal(ta)
	if err != nil {
		t.Fatal(err)
	}
	var back TraceAction
	if err := json.Unmarshal(data, &back); err != nil {
		t.Fatal(err)
	}
	if back.SchemaVersion != "v1" || back.Phase != "timed" || back.ActionType != "Receive" {
		t.Fatalf("got version=%q phase=%q kind=%q", back.SchemaVersion, back.Phase, back.ActionType)
	}
}

func TestNodeMetricCSVHeaderAndEmptyFields(t *testing.T) {
	const want = "ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes"
	if NodeMetricCSVHeader != want {
		t.Fatalf("header=%q want %q", NodeMetricCSVHeader, want)
	}
	height := int64(42)
	row := NodeMetricRow{TsMs: 1000, NodeID: "node-1", Role: "validator", Height: &height, HealthOK: true}
	line := row.CSVLine()
	if strings.Contains(line, "NaN") {
		t.Fatalf("line contains NaN: %s", line)
	}
	fields := strings.Split(line, ",")
	if len(fields) != 14 {
		t.Fatalf("want 14 fields got %d: %s", len(fields), line)
	}
	if len(row.CSVRecord()) != 14 {
		t.Fatalf("CSVRecord len=%d want 14", len(row.CSVRecord()))
	}
	if fields[3] != "42" || fields[4] != "" || fields[6] != "" || fields[11] != "" || fields[12] != "" || fields[13] != "" {
		t.Fatalf("unexpected line: %s", line)
	}
}

func TestNodeMetricCSVNonFiniteFloatsAreEmpty(t *testing.T) {
	nan := math.NaN()
	posInf := math.Inf(1)
	row := NodeMetricRow{
		TsMs: 1000, NodeID: "node-1", Role: "validator", HealthOK: true,
		ConnectedWeightPct: &nan, CPUPct: &posInf, MemMB: &nan,
	}
	line := row.CSVLine()
	if strings.Contains(line, "NaN") || strings.Contains(line, "Inf") {
		t.Fatalf("non-finite values must not be written: %s", line)
	}
	records, err := csv.NewReader(strings.NewReader(line)).Read()
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 14 {
		t.Fatalf("want 14 fields got %d: %s", len(records), line)
	}
	for _, idx := range []int{4, 9, 10} {
		if records[idx] != "" {
			t.Fatalf("field %d=%q want empty in %s", idx, records[idx], line)
		}
	}
}

func TestNodeMetricCSVLineEscapesFields(t *testing.T) {
	row := NodeMetricRow{
		TsMs: 1000, NodeID: "peer,west", Role: `val"idator`, HealthOK: true,
		LeaderID: "lea,der\nline",
	}
	line := row.CSVLine()
	records, err := csv.NewReader(strings.NewReader(line)).Read()
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 14 {
		t.Fatalf("want 14 fields got %d: %q", len(records), line)
	}
	want := row.CSVRecord()
	for i := range want {
		if records[i] != want[i] {
			t.Fatalf("field %d round-trip %q want %q (line %q)", i, records[i], want[i], line)
		}
	}
	if records[1] != "peer,west" || records[11] != "lea,der\nline" {
		t.Fatalf("escaped fields did not round-trip: %v", records)
	}
}

func TestRunSummaryNullablePollsPerBlock(t *testing.T) {
	summary := RunSummary{
		SchemaVersion: SchemaVersion,
		Profile:       "full", Mode: "evm", Repeat: 1,
		Valid: false, InvalidReasons: []string{"test"},
		ExpectedActions: 720,
	}
	data, err := json.Marshal(summary)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"polls_per_block":null`) {
		t.Fatalf("expected null polls_per_block in %s", data)
	}
	if !strings.Contains(string(data), `"valid":false`) {
		t.Fatalf("expected valid=false in %s", data)
	}
}

func TestNodeMetricCSVNetIOFields(t *testing.T) {
	rx := uint64(123456)
	tx := uint64(789)
	row := NodeMetricRow{TsMs: 2000, NodeID: "v1", Role: "validator", HealthOK: true, NetRxBytes: &rx, NetTxBytes: &tx}
	record := row.CSVRecord()
	if len(record) != 14 {
		t.Fatalf("CSVRecord len=%d want 14", len(record))
	}
	if record[12] != "123456" || record[13] != "789" {
		t.Fatalf("net fields=%q,%q want 123456,789", record[12], record[13])
	}
	emptyRow := NodeMetricRow{TsMs: 1}
	if emptyRow.CSVRecord()[12] != "" {
		t.Fatal("nil NetRxBytes must render empty (v1 12-column rows read back as nil)")
	}
}

func TestPlatformMetaStringRoundTrip(t *testing.T) {
	manifest := RunManifest{
		SchemaVersion: SchemaVersion,
		PlatformMeta:  map[string]string{"node_count": "7", "batch_timeout": "200ms"},
	}
	data, err := json.Marshal(manifest)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"node_count":"7"`) {
		t.Fatalf("node_count must stay a JSON string in %s", data)
	}
	var back RunManifest
	if err := json.Unmarshal(data, &back); err != nil {
		t.Fatal(err)
	}
	if back.PlatformMeta["node_count"] != "7" {
		t.Fatalf("round-trip node_count=%q want 7", back.PlatformMeta["node_count"])
	}
}

func TestParseManifestTopology(t *testing.T) {
	topo, err := ParseManifestTopology(map[string]string{
		"node_count": "7", "orderer_count": "7", "peer_count": "4", "batch_timeout": "200ms",
	})
	if err != nil {
		t.Fatal(err)
	}
	if topo.NodeCount == nil || *topo.NodeCount != 7 {
		t.Fatalf("NodeCount=%v want 7", topo.NodeCount)
	}
	if topo.OrdererCount == nil || *topo.OrdererCount != 7 || topo.PeerCount == nil || *topo.PeerCount != 4 {
		t.Fatalf("orderer/peer=%v/%v want 7/4", topo.OrdererCount, topo.PeerCount)
	}
	if topo.BatchTimeout != "200ms" {
		t.Fatalf("BatchTimeout=%q want 200ms", topo.BatchTimeout)
	}
	for _, bad := range []map[string]string{
		{"node_count": "abc"},
		{"node_count": ""},
		{"orderer_count": "0"},
		{"peer_count": "-1"},
		{"batch_timeout": ""},
		{"batch_timeout": "abc"},
		{"batch_timeout": "0s"},
	} {
		if _, err := ParseManifestTopology(bad); err == nil {
			t.Fatalf("meta %v must be rejected", bad)
		}
	}
	if _, err := ParseManifestTopology(map[string]string{"consensus": "etcdraft"}); err != nil {
		t.Fatalf("absent topology keys must be accepted: %v", err)
	}
}
