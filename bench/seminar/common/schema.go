package common

const SchemaVersion = "v1"

const (
	PhaseWarmup = "warmup"
	PhaseTimed  = "timed"
)

const (
	ActionReceive     = "Receive"
	ActionPutAway     = "PutAway"
	ActionPick        = "Pick"
	ActionShip        = "Ship"
	ActionKeyRegister = "KeyRegister"
	ActionKeyRevoke   = "KeyRevoke"
)

const (
	RejectReasonNone              = 0
	RejectReasonUnknownKey        = 1
	RejectReasonKeyRevoked        = 2
	RejectReasonBadSignature      = 3
	RejectReasonWrongType         = 4
	RejectReasonNotAdmin          = 5
	RejectReasonKeyExists         = 6
	RejectReasonInvalidPublicKey  = 7
	RejectReasonWrongOrganization = 8
	RejectReasonTargetNotOperator = 9
	RejectReasonEmptyItems        = 10
	RejectReasonItemsNotAscending = 11
	RejectReasonWrongItemStatus   = 12
)

const (
	StageOK                = "ok"
	StageFailedPreflight   = "failed_preflight"
	StageFailedMeasurement = "failed_measurement"
	StageFailedTeardown    = "failed_teardown"
	StageSkippedByRequest  = "skipped_by_request"
)

func RejectReasonName(code uint8) string {
	switch code {
	case RejectReasonNone:
		return "None"
	case RejectReasonUnknownKey:
		return "UnknownKey"
	case RejectReasonKeyRevoked:
		return "KeyRevoked"
	case RejectReasonBadSignature:
		return "BadSignature"
	case RejectReasonWrongType:
		return "WrongType"
	case RejectReasonNotAdmin:
		return "NotAdmin"
	case RejectReasonKeyExists:
		return "KeyExists"
	case RejectReasonInvalidPublicKey:
		return "InvalidPublicKey"
	case RejectReasonWrongOrganization:
		return "WrongOrganization"
	case RejectReasonTargetNotOperator:
		return "TargetNotOperator"
	case RejectReasonEmptyItems:
		return "EmptyItems"
	case RejectReasonItemsNotAscending:
		return "ItemsNotAscending"
	case RejectReasonWrongItemStatus:
		return "WrongItemStatus"
	default:
		return "Unknown"
	}
}

func ActionTypeCode(name string) (uint8, bool) {
	switch name {
	case "None":
		return 0, true
	case ActionReceive:
		return TypeReceive, true
	case ActionPutAway:
		return TypePutAway, true
	case ActionPick:
		return TypePick, true
	case ActionShip:
		return TypeShip, true
	case ActionKeyRegister:
		return TypeKeyRegister, true
	case ActionKeyRevoke:
		return TypeKeyRevoke, true
	default:
		return 0, false
	}
}

func ActionTypeName(code uint8) (string, bool) {
	switch code {
	case 0:
		return "None", true
	case TypeReceive:
		return ActionReceive, true
	case TypePutAway:
		return ActionPutAway, true
	case TypePick:
		return ActionPick, true
	case TypeShip:
		return ActionShip, true
	case TypeKeyRegister:
		return ActionKeyRegister, true
	case TypeKeyRevoke:
		return ActionKeyRevoke, true
	default:
		return "", false
	}
}

type TraceAction struct {
	SchemaVersion     string   `json:"schema_version"`
	Phase             string   `json:"phase"`
	Seq               int64    `json:"seq"`
	ActionID          string   `json:"action_id"`
	ActionType        string   `json:"action_type"`
	ScheduledOffsetMs int64    `json:"scheduled_offset_ms"`
	DependsOnActionID string   `json:"depends_on_action_id"`
	OrgID             string   `json:"org_id"`
	KeyID             string   `json:"key_id"`
	ItemIDs           []string `json:"item_ids"`
	DetailsHash       string   `json:"details_hash"`
	Challenge         string   `json:"challenge"`
	AuthenticatorData string   `json:"authenticator_data"`
	ClientDataJSON    string   `json:"client_data_json"`
	ChallengeIndex    int      `json:"challenge_index"`
	TypeIndex         int      `json:"type_index"`
	SigR              string   `json:"sig_r"`
	SigS              string   `json:"sig_s"`
}

type PublicKey struct {
	Label string `json:"label"`
	Qx    string `json:"qx"`
	Qy    string `json:"qy"`
	KeyID string `json:"key_id"`
}

type KeyRegisterAction struct {
	SchemaVersion     string `json:"schema_version"`
	ActionID          string `json:"action_id"`
	ActionType        string `json:"action_type"`
	OrgID             string `json:"org_id"`
	SubjectLabel      string `json:"subject_label"`
	Qx                string `json:"qx"`
	Qy                string `json:"qy"`
	TargetKeyID       string `json:"target_key_id"`
	SignerKeyID       string `json:"signer_key_id"`
	DetailsHash       string `json:"details_hash"`
	Challenge         string `json:"challenge"`
	AuthenticatorData string `json:"authenticator_data"`
	ClientDataJSON    string `json:"client_data_json"`
	ChallengeIndex    int    `json:"challenge_index"`
	TypeIndex         int    `json:"type_index"`
	SigR              string `json:"sig_r"`
	SigS              string `json:"sig_s"`
}

type BootstrapFixture struct {
	SchemaVersion      string              `json:"schema_version"`
	OrgID              string              `json:"org_id"`
	OrgName            string              `json:"org_name"`
	OwnerAddress       string              `json:"owner_address"`
	AdminKey           PublicKey           `json:"admin_key"`
	OperatorKeys       []PublicKey         `json:"operator_keys"`
	ProbeKey           PublicKey           `json:"probe_key"`
	KeyRegisterActions []KeyRegisterAction `json:"key_register_actions"`
}

type RawP256Vector struct {
	Hash string `json:"hash"`
	R    string `json:"r"`
	S    string `json:"s"`
	Qx   string `json:"qx"`
	Qy   string `json:"qy"`
	Data string `json:"data"`
}

type ProbeFixtures struct {
	SchemaVersion  string        `json:"schema_version"`
	ValidReceive   TraceAction   `json:"valid_receive"`
	InvalidReceive TraceAction   `json:"invalid_receive"`
	RawP256Valid   RawP256Vector `json:"raw_p256_valid"`
	RawP256Invalid RawP256Vector `json:"raw_p256_invalid"`
}

type RawEvent struct {
	SchemaVersion     string `json:"schema_version"`
	ActionID          string `json:"action_id"`
	ActionType        string `json:"action_type"`
	Phase             string `json:"phase"`
	ScheduledOffsetMs int64  `json:"scheduled_offset_ms"`
	SubmitTsMs        int64  `json:"submit_ts_ms"`
	ObserveTsMs       int64  `json:"observe_ts_ms"`
	ConfirmLatencyMs  int64  `json:"confirm_latency_ms"`
	E2EFromScheduleMs int64  `json:"e2e_from_schedule_ms"`
	TxHash            string `json:"tx_hash"`
	BlockNumber       int64  `json:"block_number"`
	Status            string `json:"status"`
	ErrorCode         string `json:"error_code"`
	RejectReason      uint8  `json:"reject_reason"`
	Window            string `json:"window"`
}

const NodeMetricCSVHeader = "ts_ms,node_id,role,height,connected_weight_pct,health_ok,peers,polls_total,accepted_blocks_total,cpu_pct,mem_mb,leader_id,net_rx_bytes,net_tx_bytes"

type NodeMetricRow struct {
	TsMs                int64    `json:"ts_ms"`
	NodeID              string   `json:"node_id"`
	Role                string   `json:"role"`
	Height              *int64   `json:"height"`
	ConnectedWeightPct  *float64 `json:"connected_weight_pct"`
	HealthOK            bool     `json:"health_ok"`
	Peers               *int64   `json:"peers"`
	PollsTotal          *int64   `json:"polls_total"`
	AcceptedBlocksTotal *int64   `json:"accepted_blocks_total"`
	CPUPct              *float64 `json:"cpu_pct"`
	MemMB               *float64 `json:"mem_mb"`
	LeaderID            string   `json:"leader_id"`
	NetRxBytes          *uint64  `json:"net_rx_bytes"`
	NetTxBytes          *uint64  `json:"net_tx_bytes"`
}

type FaultRecord struct {
	FaultType         string            `json:"fault_type"`
	TargetNode        string            `json:"target_node"`
	TargetRole        string            `json:"target_role"`
	SignalTsMs        int64             `json:"signal_ts_ms"`
	ActualStopTsMs    *int64            `json:"actual_stop_ts_ms"`
	ObservedLossTsMs  *int64            `json:"observed_loss_ts_ms"`
	ActualStartTsMs   *int64            `json:"actual_start_ts_ms"`
	ResyncTsMs        *int64            `json:"resync_ts_ms"`
	OverlapTxCount    *int64            `json:"overlap_tx_count"`
	NetemRttBeforeMs  *int64            `json:"netem_rtt_before_ms"`
	NetemRttDuringMs  *int64            `json:"netem_rtt_during_ms"`
	NetemRttAfterMs   *int64            `json:"netem_rtt_after_ms"`
	TargetNodes       []string          `json:"target_nodes,omitempty"`
	TargetContainers  []string          `json:"target_containers,omitempty"`
	RestartedNodes    []string          `json:"restarted_nodes,omitempty"`
	KeptDownNodes     []string          `json:"kept_down_nodes,omitempty"`
	RecoveryStartTsMs *int64            `json:"recovery_start_ts_ms,omitempty"`
	KeptDownConfirmed *bool             `json:"kept_down_confirmed,omitempty"`
	TargetErrors      map[string]string `json:"target_errors,omitempty"`
}

type RunManifest struct {
	SchemaVersion        string            `json:"schema_version"`
	Profile              string            `json:"profile"`
	Mode                 string            `json:"mode"`
	Repeat               int               `json:"repeat"`
	Preset               string            `json:"preset"`
	TraceSha256          string            `json:"trace_sha256"`
	WarmupSha256         string            `json:"warmup_sha256"`
	ExpectedTimedActions int               `json:"expected_timed_actions"`
	ActionsPerTx         int               `json:"actions_per_tx"`
	TraceStartTsMs       *int64            `json:"trace_start_ts_ms"`
	StageStatus          string            `json:"stage_status"`
	StageReason          string            `json:"stage_reason"`
	Fault                *FaultRecord      `json:"fault,omitempty"`
	PlatformMeta         map[string]string `json:"platform_meta"`
}

type Percentiles struct {
	P50 *float64 `json:"p50"`
	P95 *float64 `json:"p95"`
	P99 *float64 `json:"p99"`
}

type WindowBreakdownEntry struct {
	Applied     int `json:"applied"`
	Rejected    int `json:"rejected"`
	InvalidMvcc int `json:"invalid_mvcc"`
	Timeouts    int `json:"timeouts"`
	Errors      int `json:"errors"`
}

type RunSummary struct {
	SchemaVersion              string                          `json:"schema_version"`
	Profile                    string                          `json:"profile"`
	Mode                       string                          `json:"mode"`
	Repeat                     int                             `json:"repeat"`
	Valid                      bool                            `json:"valid"`
	InvalidReasons             []string                        `json:"invalid_reasons"`
	ExpectedActions            int                             `json:"expected_actions"`
	UniqueSubmitted            int                             `json:"unique_submitted"`
	Applied                    int                             `json:"applied"`
	Rejected                   int                             `json:"rejected"`
	InvalidMvcc                int                             `json:"invalid_mvcc"`
	Timeouts                   int                             `json:"timeouts"`
	Errors                     int                             `json:"errors"`
	LatencySubmitToObserveMs   *Percentiles                    `json:"latency_submit_to_observe_ms"`
	LatencyScheduleToObserveMs *Percentiles                    `json:"latency_schedule_to_observe_ms"`
	MaxBlockStallSec           *float64                        `json:"max_block_stall_sec"`
	DrainSec                   *float64                        `json:"drain_sec"`
	DrainCutoffSec             float64                         `json:"drain_cutoff_sec"`
	WindowBreakdown            map[string]WindowBreakdownEntry `json:"window_breakdown"`
	PollsPerBlock              *float64                        `json:"polls_per_block"`
	PostRecoveryApplied        *int64                          `json:"post_recovery_applied,omitempty"`
	OutageHeightDelta          *int64                          `json:"outage_height_delta,omitempty"`
	OutageStallObserved        *bool                           `json:"outage_stall_observed,omitempty"`
	ObservedInOutageCount      *int64                          `json:"observed_in_outage_count,omitempty"`
	OutageLostCount            *int64                          `json:"outage_lost_count,omitempty"`
	ScheduleSkewCount          int64                           `json:"schedule_skew_count"`
}
