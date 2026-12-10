package common

import (
	"fmt"
	"strconv"
	"strings"
	"time"
)

type ManifestTopology struct {
	NodeCount    *int64 `json:"node_count,omitempty"`
	OrdererCount *int64 `json:"orderer_count,omitempty"`
	PeerCount    *int64 `json:"peer_count,omitempty"`
	BatchTimeout string `json:"batch_timeout,omitempty"`
}

func parseTopologyCount(meta map[string]string, key string) (*int64, error) {
	raw, present := meta[key]
	if !present {
		return nil, nil
	}
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, fmt.Errorf("platform_meta %s: empty value", key)
	}
	v, err := strconv.ParseInt(raw, 10, 64)
	if err != nil {
		return nil, fmt.Errorf("platform_meta %s: %q is not an integer: %w", key, raw, err)
	}
	if v <= 0 {
		return nil, fmt.Errorf("platform_meta %s: %d must be positive", key, v)
	}
	return &v, nil
}

func ParseManifestTopology(meta map[string]string) (ManifestTopology, error) {
	var topo ManifestTopology
	var err error
	if topo.NodeCount, err = parseTopologyCount(meta, "node_count"); err != nil {
		return ManifestTopology{}, err
	}
	if topo.OrdererCount, err = parseTopologyCount(meta, "orderer_count"); err != nil {
		return ManifestTopology{}, err
	}
	if topo.PeerCount, err = parseTopologyCount(meta, "peer_count"); err != nil {
		return ManifestTopology{}, err
	}
	if raw, present := meta["batch_timeout"]; present {
		raw = strings.TrimSpace(raw)
		duration, err := time.ParseDuration(raw)
		if err != nil || duration <= 0 {
			return ManifestTopology{}, fmt.Errorf("platform_meta batch_timeout: %q must be a positive duration", raw)
		}
		topo.BatchTimeout = raw
	}
	return topo, nil
}
