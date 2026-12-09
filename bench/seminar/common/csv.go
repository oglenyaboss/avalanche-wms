package common

import (
	"strconv"
	"strings"
)

func fmtIntPtr(v *int64) string {
	if v == nil {
		return ""
	}
	return strconv.FormatInt(*v, 10)
}

func fmtFloatPtr(v *float64) string {
	if v == nil {
		return ""
	}
	return strconv.FormatFloat(*v, 'g', -1, 64)
}

func (r NodeMetricRow) CSVRecord() []string {
	return []string{
		strconv.FormatInt(r.TsMs, 10),
		r.NodeID,
		r.Role,
		fmtIntPtr(r.Height),
		fmtFloatPtr(r.ConnectedWeightPct),
		strconv.FormatBool(r.HealthOK),
		fmtIntPtr(r.Peers),
		fmtIntPtr(r.PollsTotal),
		fmtIntPtr(r.AcceptedBlocksTotal),
		fmtFloatPtr(r.CPUPct),
		fmtFloatPtr(r.MemMB),
		r.LeaderID,
	}
}

func (r NodeMetricRow) CSVLine() string {
	return strings.Join(r.CSVRecord(), ",")
}
