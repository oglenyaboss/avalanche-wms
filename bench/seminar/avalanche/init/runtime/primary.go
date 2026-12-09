package runtime

import "strconv"

// PrimaryValidator is the minimal platform.getCurrentValidators entry needed
// to derive the subnet-validator end time.
type PrimaryValidator struct {
	NodeID  string `json:"nodeID"`
	EndTime string `json:"endTime"`
	Weight  string `json:"weight"`
}

// MinPrimaryEnd returns the earliest endTime among wanted nodeIDs.
func MinPrimaryEnd(validators []PrimaryValidator, wanted map[string]bool) (uint64, bool) {
	var min uint64
	found := false
	for _, v := range validators {
		if !wanted[v.NodeID] {
			continue
		}
		e, err := strconv.ParseUint(v.EndTime, 10, 64)
		if err != nil {
			continue
		}
		if !found || e < min {
			min = e
			found = true
		}
	}
	return min, found
}
