package main

import (
	"bytes"
	"crypto/elliptic"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"math/big"
	"sort"
	"strconv"
	"strings"

	"github.com/hyperledger/fabric-contract-api-go/v2/contractapi"
)

// Reject reasons mirror SignedAction.RejectReason / bench/seminar/common.
const (
	reasonNone              = 0
	reasonUnknownKey        = 1
	reasonKeyRevoked        = 2
	reasonBadSignature      = 3
	reasonWrongType         = 4
	reasonNotAdmin          = 5
	reasonKeyExists         = 6
	reasonInvalidPublicKey  = 7
	reasonWrongOrganization = 8
	reasonTargetNotOperator = 9
	reasonEmptyItems        = 10
	reasonItemsNotAscending = 11
	reasonWrongItemStatus   = 12
)

func reasonName(code int) string {
	switch code {
	case reasonNone:
		return "None"
	case reasonUnknownKey:
		return "UnknownKey"
	case reasonKeyRevoked:
		return "KeyRevoked"
	case reasonBadSignature:
		return "BadSignature"
	case reasonWrongType:
		return "WrongType"
	case reasonNotAdmin:
		return "NotAdmin"
	case reasonKeyExists:
		return "KeyExists"
	case reasonInvalidPublicKey:
		return "InvalidPublicKey"
	case reasonWrongOrganization:
		return "WrongOrganization"
	case reasonTargetNotOperator:
		return "TargetNotOperator"
	case reasonEmptyItems:
		return "EmptyItems"
	case reasonItemsNotAscending:
		return "ItemsNotAscending"
	case reasonWrongItemStatus:
		return "WrongItemStatus"
	default:
		return "Unknown"
	}
}

// Item FSM statuses stored under item:<itemIdHex>.
const (
	statusNone     = "None"
	statusReceived = "Received"
	statusPutAway  = "PutAway"
	statusPicked   = "Picked"
	statusShipped  = "Shipped"
)

type storedKey struct {
	KeyID  string `json:"key_id"`
	Label  string `json:"label"`
	Role   string `json:"role"`
	OrgID  string `json:"org_id"`
	Qx     string `json:"qx"`
	Qy     string `json:"qy"`
	Active bool   `json:"active"`
}

type storedItem struct {
	ItemID     string `json:"item_id"`
	Status     string `json:"status"`
	LastAction string `json:"last_action_id"`
}

type actionResult struct {
	Status       string `json:"status"`
	ActionID     string `json:"action_id"`
	ActionType   int    `json:"action_type,omitempty"`
	RejectReason int    `json:"reject_reason"`
	RejectName   string `json:"reject_reason_name,omitempty"`
	RejectDetail string `json:"reject_detail,omitempty"`
	ItemIndex    int    `json:"item_index,omitempty"`
	ItemCount    int    `json:"item_count,omitempty"`
	Idempotent   bool   `json:"idempotent,omitempty"`
}

// SeminarContract is the Fabric chaincode with full WebAuthn parity to the
// EVM SignedMappingWMS: 1 action = 1 tx via SubmitAction.
type SeminarContract struct {
	contractapi.Contract
}

func main() {
	cc, err := contractapi.NewChaincode(new(SeminarContract))
	if err != nil {
		log.Panicf("create chaincode: %v", err)
	}
	if err := cc.Start(); err != nil {
		log.Panicf("start chaincode: %v", err)
	}
}

func resultJSON(r actionResult) (string, error) {
	if r.RejectReason != reasonNone {
		r.RejectName = reasonName(r.RejectReason)
	}
	b, err := json.Marshal(r)
	return string(b), err
}

// ---------- BootstrapKeys ----------

// BootstrapKeys input is validated against an explicit allowlist of public
// DTO fields per supported form. Anything else (private material in any
// spelling, unknown fields, wrong JSON types) is rejected before any state
// is written: endorsed invocation arguments are recorded on-chain, so no
// unrecognized payload may pass through.
var arrayKeyFields = map[string]bool{
	"key_id": true, "keyId": true, "keyID": true,
	"org_id": true, "orgId": true, "orgID": true,
	"qx": true, "Qx": true, "qy": true, "Qy": true,
	"role": true, "label": true,
}

var fixtureKeyFields = map[string]bool{
	"label": true, "qx": true, "qy": true, "key_id": true,
}

var fixtureTopFields = map[string]bool{
	"schema_version": true, "org_id": true, "orgId": true, "org_name": true,
	"owner_address": true, "admin_key": true, "operator_keys": true,
	"probe_key": true, "key_register_actions": true,
}

var keyRegisterActionFields = map[string]bool{
	"schema_version": true, "action_id": true, "action_type": true,
	"org_id": true, "subject_label": true, "qx": true, "qy": true,
	"target_key_id": true, "signer_key_id": true, "details_hash": true,
	"challenge": true, "authenticator_data": true, "client_data_json": true,
	"challenge_index": true, "type_index": true, "sig_r": true, "sig_s": true,
}

func checkAllowedFields(m map[string]interface{}, allowed map[string]bool, where string) error {
	for k := range m {
		if !allowed[k] {
			return fmt.Errorf("BootstrapKeys: field %q not allowed in %s (public DTO allowlist)", k, where)
		}
	}
	return nil
}

// strictFieldString returns the first present alias; a present non-string
// value is an error rather than being silently treated as missing.
func strictFieldString(m map[string]interface{}, names ...string) (string, error) {
	for _, n := range names {
		if v, ok := m[n]; ok && v != nil {
			sv, isStr := v.(string)
			if !isStr {
				return "", fmt.Errorf("BootstrapKeys: field %q must be a string", n)
			}
			return sv, nil
		}
	}
	return "", nil
}

func fieldString(m map[string]interface{}, names ...string) string {
	sv, _ := strictFieldString(m, names...)
	return sv
}

func validBootstrapLabel(label string) bool {
	if label == "org_admin" || label == "admin" || label == "Admin" || label == "probe_op" {
		return true
	}
	if strings.HasPrefix(label, "op-") {
		rest := label[3:]
		if rest == "" {
			return false
		}
		for _, c := range rest {
			if c < '0' || c > '9' {
				return false
			}
		}
		return true
	}
	return false
}

func parseBootstrapKey(m map[string]interface{}, defaultOrgID string, fixtureMode bool) (storedKey, error) {
	if fixtureMode {
		if err := checkAllowedFields(m, fixtureKeyFields, "fixture key object"); err != nil {
			return storedKey{}, err
		}
	} else {
		if err := checkAllowedFields(m, arrayKeyFields, "key object"); err != nil {
			return storedKey{}, err
		}
	}
	qxHex, err := strictFieldString(m, "qx", "Qx")
	if err != nil {
		return storedKey{}, err
	}
	qyHex, err := strictFieldString(m, "qy", "Qy")
	if err != nil {
		return storedKey{}, err
	}
	if qxHex == "" || qyHex == "" {
		return storedKey{}, fmt.Errorf("key entry missing qx/qy")
	}
	qxNorm, qx, err := normalizeHex32(qxHex)
	if err != nil {
		return storedKey{}, fmt.Errorf("invalid qx: %w", err)
	}
	qyNorm, qy, err := normalizeHex32(qyHex)
	if err != nil {
		return storedKey{}, fmt.Errorf("invalid qy: %w", err)
	}
	x := new(big.Int).SetBytes(qx[:])
	y := new(big.Int).SetBytes(qy[:])
	if !elliptic.P256().IsOnCurve(x, y) {
		return storedKey{}, fmt.Errorf("public key not on P-256 curve: qx=%s qy=%s", qxNorm, qyNorm)
	}
	keyID := hex32(keyIDOf(qx, qy))
	givenKeyID, err := strictFieldString(m, "key_id", "keyId", "keyID")
	if err != nil {
		return storedKey{}, err
	}
	if givenKeyID != "" {
		gNorm, _, err := normalizeHex32(givenKeyID)
		if err != nil {
			return storedKey{}, fmt.Errorf("invalid key_id: %w", err)
		}
		if gNorm != keyID {
			return storedKey{}, fmt.Errorf("key_id mismatch: given %s computed %s", gNorm, keyID)
		}
	}
	orgID, err := strictFieldString(m, "org_id", "orgId", "orgID")
	if err != nil {
		return storedKey{}, err
	}
	if orgID == "" {
		orgID = defaultOrgID
	}
	if orgID == "" {
		return storedKey{}, fmt.Errorf("key entry missing org_id")
	}
	label, err := strictFieldString(m, "label")
	if err != nil {
		return storedKey{}, err
	}
	role, err := strictFieldString(m, "role")
	if err != nil {
		return storedKey{}, err
	}
	if role != "" {
		switch role {
		case "org_admin", "admin", "Admin", "operator", "probe_op":
		default:
			return storedKey{}, fmt.Errorf("BootstrapKeys: role %q not allowed", role)
		}
	}
	if label != "" && !validBootstrapLabel(label) {
		return storedKey{}, fmt.Errorf("BootstrapKeys: label %q not allowed", label)
	}
	if label == "" {
		label = role
	}
	if role == "" {
		role = roleForLabel(label)
	}
	if label == "" {
		label = role
	}
	return storedKey{
		KeyID: keyID, Label: label, Role: role, OrgID: orgID,
		Qx: qxNorm, Qy: qyNorm, Active: true,
	}, nil
}

func roleForLabel(label string) string {
	switch {
	case label == "org_admin" || label == "admin" || label == "Admin":
		return "org_admin"
	case label == "probe_op":
		return "probe_op"
	case strings.HasPrefix(label, "op-"):
		return "operator"
	default:
		return label
	}
}

func normalizeRole(role, label string) string {
	switch role {
	case "admin", "Admin":
		return "org_admin"
	case "":
		return roleForLabel(label)
	default:
		return role
	}
}

// parseBootstrapKeys accepts: array of key objects, {"keys":[...]} (with
// optional org_id default), or a bench/seminar bootstrap.json fixture
// ({org_id, admin_key, operator_keys, probe_key}). Every level is
// allowlist-validated; only public material may be present.
func parseBootstrapKeys(data []byte) ([]storedKey, error) {
	var generic interface{}
	if err := json.Unmarshal(data, &generic); err != nil {
		return nil, fmt.Errorf("BootstrapKeys: invalid JSON: %w", err)
	}
	type rawKey struct {
		m       map[string]interface{}
		fixture bool
	}
	var rawKeys []rawKey
	var defaultOrg string
	switch top := generic.(type) {
	case []interface{}:
		for _, e := range top {
			m, ok := e.(map[string]interface{})
			if !ok {
				return nil, fmt.Errorf("BootstrapKeys: key entry must be an object")
			}
			rawKeys = append(rawKeys, rawKey{m, false})
		}
	case map[string]interface{}:
		if arrRaw, hasKeys := top["keys"]; hasKeys {
			if err := checkAllowedFields(top, map[string]bool{"keys": true, "org_id": true, "orgId": true}, "keys wrapper object"); err != nil {
				return nil, err
			}
			orgStr, err := strictFieldString(top, "org_id", "orgId")
			if err != nil {
				return nil, err
			}
			defaultOrg = orgStr
			arr, ok := arrRaw.([]interface{})
			if !ok {
				return nil, fmt.Errorf("BootstrapKeys: keys must be an array")
			}
			for _, e := range arr {
				m, ok := e.(map[string]interface{})
				if !ok {
					return nil, fmt.Errorf("BootstrapKeys: key entry must be an object")
				}
				rawKeys = append(rawKeys, rawKey{m, false})
			}
		} else {
			if err := checkAllowedFields(top, fixtureTopFields, "bootstrap fixture object"); err != nil {
				return nil, err
			}
			orgStr, err := strictFieldString(top, "org_id", "orgId")
			if err != nil {
				return nil, err
			}
			defaultOrg = orgStr
			if v, ok := top["admin_key"]; ok && v != nil {
				m, isMap := v.(map[string]interface{})
				if !isMap {
					return nil, fmt.Errorf("BootstrapKeys: admin_key must be an object")
				}
				rawKeys = append(rawKeys, rawKey{m, true})
			}
			if v, ok := top["operator_keys"]; ok && v != nil {
				arr, isArr := v.([]interface{})
				if !isArr {
					return nil, fmt.Errorf("BootstrapKeys: operator_keys must be an array")
				}
				for _, e := range arr {
					m, isMap := e.(map[string]interface{})
					if !isMap {
						return nil, fmt.Errorf("BootstrapKeys: operator_keys entry must be an object")
					}
					rawKeys = append(rawKeys, rawKey{m, true})
				}
			}
			if v, ok := top["probe_key"]; ok && v != nil {
				m, isMap := v.(map[string]interface{})
				if !isMap {
					return nil, fmt.Errorf("BootstrapKeys: probe_key must be an object")
				}
				rawKeys = append(rawKeys, rawKey{m, true})
			}
			if v, ok := top["key_register_actions"]; ok && v != nil {
				arr, isArr := v.([]interface{})
				if !isArr {
					return nil, fmt.Errorf("BootstrapKeys: key_register_actions must be an array")
				}
				for _, e := range arr {
					m, isMap := e.(map[string]interface{})
					if !isMap {
						return nil, fmt.Errorf("BootstrapKeys: key_register_actions entry must be an object")
					}
					if err := checkAllowedFields(m, keyRegisterActionFields, "key_register_actions entry"); err != nil {
						return nil, err
					}
				}
			}
			if len(rawKeys) == 0 {
				return nil, fmt.Errorf("BootstrapKeys: no keys found (want array, {keys:[...]}, or bootstrap fixture)")
			}
		}
	default:
		return nil, fmt.Errorf("BootstrapKeys: top-level JSON must be an array or object")
	}
	if len(rawKeys) == 0 {
		return nil, fmt.Errorf("BootstrapKeys: empty key list")
	}
	keys := make([]storedKey, 0, len(rawKeys))
	seen := map[string]bool{}
	for _, rk := range rawKeys {
		k, err := parseBootstrapKey(rk.m, defaultOrg, rk.fixture)
		if err != nil {
			return nil, err
		}
		k.Role = normalizeRole(k.Role, k.Label)
		if seen[k.KeyID] {
			return nil, fmt.Errorf("BootstrapKeys: duplicate key_id %s", k.KeyID)
		}
		seen[k.KeyID] = true
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool { return keys[i].KeyID < keys[j].KeyID })
	return keys, nil
}

// BootstrapKeys stores active public P-256 keys in world state.
func (s *SeminarContract) BootstrapKeys(ctx contractapi.TransactionContextInterface, publicKeysJSON string) (string, error) {
	keys, err := parseBootstrapKeys([]byte(publicKeysJSON))
	if err != nil {
		return "", err
	}
	stub := ctx.GetStub()
	// Validate against existing state before writing anything.
	for _, k := range keys {
		existing, err := stub.GetState("key:" + k.KeyID)
		if err != nil {
			return "", err
		}
		if len(existing) > 0 {
			var prev storedKey
			if err := json.Unmarshal(existing, &prev); err != nil {
				return "", err
			}
			if prev != k {
				return "", fmt.Errorf("BootstrapKeys: key_id %s already bootstrapped with different material", k.KeyID)
			}
		}
	}
	for _, k := range keys {
		b, err := json.Marshal(k)
		if err != nil {
			return "", err
		}
		if err := stub.PutState("key:"+k.KeyID, b); err != nil {
			return "", err
		}
	}
	ids := make([]string, len(keys))
	for i, k := range keys {
		ids[i] = k.KeyID
	}
	out, err := json.Marshal(map[string]interface{}{
		"status": "bootstrapped", "count": len(keys), "key_ids": ids,
	})
	return string(out), err
}

// ---------- SubmitAction ----------

type parsedAction struct {
	ActionID       string
	ActionType     int
	OrgID          string
	KeyID          string
	ItemIDs        [][32]byte
	ItemIDsHex     []string
	DetailsHash    [32]byte
	ChallengeGiven string
	AuthData       []byte
	ClientDataJSON string
	ChallengeIndex int
	TypeIndex      int
	R, S           [32]byte
}

func rawField(m map[string]json.RawMessage, names ...string) (json.RawMessage, bool) {
	for _, n := range names {
		if v, ok := m[n]; ok {
			return v, true
		}
	}
	return nil, false
}

func rawString(m map[string]json.RawMessage, names ...string) string {
	raw, ok := rawField(m, names...)
	if !ok {
		return ""
	}
	var s string
	if err := json.Unmarshal(raw, &s); err == nil {
		return s
	}
	return ""
}

func actionTypeCode(v json.RawMessage) (int, error) {
	trimmed := strings.TrimSpace(string(v))
	if trimmed == "" || trimmed == "null" {
		return 0, fmt.Errorf("invalid action_type")
	}
	if trimmed[0] == '"' {
		var str string
		if err := json.Unmarshal(v, &str); err != nil {
			return 0, fmt.Errorf("invalid action_type")
		}
		switch str {
		case "None":
			return 0, nil
		case "Receive":
			return 1, nil
		case "PutAway":
			return 2, nil
		case "Pick":
			return 3, nil
		case "Ship":
			return 4, nil
		case "KeyRegister":
			return 5, nil
		case "KeyRevoke":
			return 6, nil
		default:
			return 0, fmt.Errorf("unknown action_type %q", str)
		}
	}
	var num json.Number
	if err := json.Unmarshal(v, &num); err != nil {
		return 0, fmt.Errorf("invalid action_type")
	}
	n, err := strconv.ParseInt(num.String(), 10, 64)
	if err != nil {
		return 0, fmt.Errorf("invalid action_type %q (must be an integer enum 0..6)", num.String())
	}
	if n < 0 || n > 6 {
		return 0, fmt.Errorf("action_type %d out of enum range 0..6", n)
	}
	return int(n), nil
}

func parseAction(data []byte) (parsedAction, error) {
	var out parsedAction
	out.ChallengeIndex = -1
	out.TypeIndex = -1
	var m map[string]json.RawMessage
	if err := json.Unmarshal(data, &m); err != nil {
		return out, fmt.Errorf("SubmitAction: invalid action JSON: %w", err)
	}
	out.ActionID = rawString(m, "action_id", "actionId")
	if out.ActionID == "" {
		return out, fmt.Errorf("SubmitAction: missing action_id")
	}
	if _, err := parseUUID(out.ActionID); err != nil {
		return out, fmt.Errorf("SubmitAction: %w", err)
	}
	rawType, ok := rawField(m, "action_type", "actionType")
	if !ok {
		return out, fmt.Errorf("SubmitAction: missing action_type")
	}
	code, err := actionTypeCode(rawType)
	if err != nil {
		return out, fmt.Errorf("SubmitAction: %w", err)
	}
	out.ActionType = code
	out.OrgID = rawString(m, "org_id", "orgId")
	out.KeyID = rawString(m, "key_id", "keyId", "signer_key_id", "signerKeyId")
	if out.KeyID == "" {
		return out, fmt.Errorf("SubmitAction: missing key_id")
	}
	if rawItems, ok := rawField(m, "item_ids", "itemIds"); ok {
		var strs []string
		if err := json.Unmarshal(rawItems, &strs); err != nil {
			return out, fmt.Errorf("SubmitAction: invalid item_ids: %w", err)
		}
		for _, s := range strs {
			v, err := parseHex32(s)
			if err != nil {
				return out, fmt.Errorf("SubmitAction: invalid item id: %w", err)
			}
			out.ItemIDs = append(out.ItemIDs, v)
			out.ItemIDsHex = append(out.ItemIDsHex, hex32(v))
		}
	}
	dh, err := parseHex32(rawString(m, "details_hash", "detailsHash"))
	if err != nil {
		return out, fmt.Errorf("SubmitAction: invalid details_hash: %w", err)
	}
	out.DetailsHash = dh
	out.ChallengeGiven = rawString(m, "challenge")
	authData, err := parseHexBytes(rawString(m, "authenticator_data", "authenticatorData"))
	if err != nil {
		return out, fmt.Errorf("SubmitAction: invalid authenticator_data: %w", err)
	}
	out.AuthData = authData
	out.ClientDataJSON = rawString(m, "client_data_json", "clientDataJSON")
	if raw, ok := rawField(m, "challenge_index", "challengeIndex"); ok {
		if strings.TrimSpace(string(raw)) == "null" {
			return out, fmt.Errorf("SubmitAction: invalid challenge_index")
		}
		var idx int
		if err := json.Unmarshal(raw, &idx); err != nil {
			return out, fmt.Errorf("SubmitAction: invalid challenge_index: %w", err)
		}
		out.ChallengeIndex = idx
	}
	if raw, ok := rawField(m, "type_index", "typeIndex"); ok {
		if strings.TrimSpace(string(raw)) == "null" {
			return out, fmt.Errorf("SubmitAction: invalid type_index")
		}
		var idx int
		if err := json.Unmarshal(raw, &idx); err != nil {
			return out, fmt.Errorf("SubmitAction: invalid type_index: %w", err)
		}
		out.TypeIndex = idx
	}
	r, err := parseHex32(rawString(m, "sig_r", "r"))
	if err != nil {
		return out, fmt.Errorf("SubmitAction: invalid sig_r: %w", err)
	}
	sv, err := parseHex32(rawString(m, "sig_s", "s"))
	if err != nil {
		return out, fmt.Errorf("SubmitAction: invalid sig_s: %w", err)
	}
	out.R, out.S = r, sv
	return out, nil
}

// authenticate mirrors ConsortiumRegistry.verifySigner + challenge recompute:
// unknown key (1), revoked (2), wrong org (8), any WebAuthn/challenge failure (3).
// Ledger read failures and corrupt stored records are returned as errors
// (4th result), never disguised as business rejects.
func authenticate(stub interface {
	GetState(string) ([]byte, error)
}, a parsedAction) (storedKey, int, string, error) {
	keyNorm, _, err := normalizeHex32(a.KeyID)
	if err != nil {
		return storedKey{}, reasonUnknownKey, "malformed key_id", nil
	}
	raw, err := stub.GetState("key:" + keyNorm)
	if err != nil {
		return storedKey{}, 0, "", fmt.Errorf("read key record: %w", err)
	}
	if len(raw) == 0 {
		return storedKey{}, reasonUnknownKey, "unknown key", nil
	}
	var key storedKey
	if err := json.Unmarshal(raw, &key); err != nil {
		return storedKey{}, 0, "", fmt.Errorf("corrupt key record: %w", err)
	}
	if !key.Active {
		return key, reasonKeyRevoked, "key revoked", nil
	}
	if a.OrgID != "" && !strings.EqualFold(a.OrgID, key.OrgID) {
		return key, reasonWrongOrganization, fmt.Sprintf("action org_id %s != key org_id %s", a.OrgID, key.OrgID), nil
	}
	actionUUID, _ := parseUUID(a.ActionID)
	challenge := challengeFor(actionUUID, uint8(a.ActionType), itemsHashOf(a.ItemIDs), a.DetailsHash)
	if a.ChallengeGiven != "" {
		given, _, err := normalizeHex32(a.ChallengeGiven)
		if err != nil || given != hex32(challenge) {
			return key, reasonBadSignature, "challenge mismatch", nil
		}
	}
	qx, err1 := parseHex32(key.Qx)
	qy, err2 := parseHex32(key.Qy)
	if err1 != nil || err2 != nil {
		return key, 0, "", fmt.Errorf("corrupt key coordinates")
	}
	if err := verifyWebAuthn(a.AuthData, a.ClientDataJSON, a.ChallengeIndex, a.TypeIndex, a.R, a.S, challenge, qx, qy); err != nil {
		return key, reasonBadSignature, err.Error(), nil
	}
	return key, reasonNone, "", nil
}

// actionStateKey normalizes the signed UUID bytes16 to one ledger key:
// dashed and compact spellings of the same UUID are the same action.
func actionStateKey(actionID string) (string, error) {
	uuidBytes, err := parseUUID(actionID)
	if err != nil {
		return "", err
	}
	return "action:" + hex.EncodeToString(uuidBytes[:]), nil
}

func transitionFor(actionType int) (from, to string, known bool) {
	switch actionType {
	case 1:
		return statusNone, statusReceived, true
	case 2:
		return statusReceived, statusPutAway, true
	case 3:
		return statusPutAway, statusPicked, true
	case 4:
		return statusPicked, statusShipped, true
	default:
		return statusNone, statusNone, false
	}
}

// SubmitAction applies exactly one action (1 action = 1 tx). It returns
// structured JSON {"status":"applied"|"rejected","reject_reason":<int>,...}
// instead of failing the tx for business rejects, mirroring EVM events.
func (s *SeminarContract) SubmitAction(ctx contractapi.TransactionContextInterface, actionJSON string) (string, error) {
	a, err := parseAction([]byte(actionJSON))
	if err != nil {
		return "", err
	}
	stub := ctx.GetStub()
	actionKey, err := actionStateKey(a.ActionID)
	if err != nil {
		return "", fmt.Errorf("SubmitAction: %w", err)
	}

	// Idempotency first, mirroring SignedMappingWMS: actionState != None
	// returns silently without re-applying. Read failures and corrupt
	// stored results propagate as errors, never fall through to re-apply.
	prev, err := stub.GetState(actionKey)
	if err != nil {
		return "", fmt.Errorf("SubmitAction: read action record: %w", err)
	}
	if len(prev) > 0 {
		var r actionResult
		if err := json.Unmarshal(prev, &r); err != nil {
			return "", fmt.Errorf("SubmitAction: corrupt action record: %w", err)
		}
		r.Idempotent = true
		return resultJSON(r)
	}

	_, reason, detail, authErr := authenticate(stub, a)
	if authErr != nil {
		return "", authErr
	}
	if reason != reasonNone {
		// Signature-stage rejects are not terminal (Solidity returns before
		// setting actionState), so a corrected retry may still apply.
		return resultJSON(actionResult{
			Status: "rejected", ActionID: a.ActionID, ActionType: a.ActionType,
			RejectReason: reason, RejectDetail: detail,
		})
	}

	from, to, known := transitionFor(a.ActionType)
	reject := func(code, idx int, detail string) (string, error) {
		r := actionResult{
			Status: "rejected", ActionID: a.ActionID, ActionType: a.ActionType,
			RejectReason: code, RejectDetail: detail, ItemIndex: idx,
		}
		b, err := json.Marshal(r)
		if err != nil {
			return "", err
		}
		if err := stub.PutState(actionKey, b); err != nil {
			return "", err
		}
		return resultJSON(r)
	}
	if !known {
		return reject(reasonWrongType, 0, fmt.Sprintf("action_type %d is not a warehouse action", a.ActionType))
	}
	if len(a.ItemIDs) == 0 {
		return reject(reasonEmptyItems, 0, "empty item_ids")
	}
	statuses := make([]string, len(a.ItemIDs))
	for i, item := range a.ItemIDs {
		if i > 0 && bytes.Compare(item[:], a.ItemIDs[i-1][:]) <= 0 {
			return reject(reasonItemsNotAscending, i, "item_ids not strictly ascending")
		}
		raw, err := stub.GetState("item:" + a.ItemIDsHex[i])
		if err != nil {
			return "", err
		}
		cur := statusNone
		if len(raw) > 0 {
			var rec storedItem
			if err := json.Unmarshal(raw, &rec); err != nil {
				return "", fmt.Errorf("corrupt item record %s: %w", a.ItemIDsHex[i], err)
			}
			switch rec.Status {
			case statusNone, statusReceived, statusPutAway, statusPicked, statusShipped:
				cur = rec.Status
			default:
				return "", fmt.Errorf("corrupt item record %s: unknown status %q", a.ItemIDsHex[i], rec.Status)
			}
		}
		if cur != from {
			return reject(reasonWrongItemStatus, i, fmt.Sprintf("item %s status %s, want %s", a.ItemIDsHex[i], cur, from))
		}
		statuses[i] = cur
		_ = statuses
	}
	for i := range a.ItemIDs {
		rec := storedItem{ItemID: a.ItemIDsHex[i], Status: to, LastAction: a.ActionID}
		b, err := json.Marshal(rec)
		if err != nil {
			return "", err
		}
		if err := stub.PutState("item:"+a.ItemIDsHex[i], b); err != nil {
			return "", err
		}
	}
	r := actionResult{
		Status: "applied", ActionID: a.ActionID, ActionType: a.ActionType,
		ItemCount: len(a.ItemIDs),
	}
	b, err := json.Marshal(r)
	if err != nil {
		return "", err
	}
	if err := stub.PutState(actionKey, b); err != nil {
		return "", err
	}
	return resultJSON(r)
}

// GetItem returns the FSM record for item:<itemIdHex> (query).
func (s *SeminarContract) GetItem(ctx contractapi.TransactionContextInterface, itemID string) (string, error) {
	norm, _, err := normalizeHex32(itemID)
	if err != nil {
		return "", err
	}
	raw, err := ctx.GetStub().GetState("item:" + norm)
	if err != nil {
		return "", err
	}
	if len(raw) == 0 {
		b, _ := json.Marshal(storedItem{ItemID: norm, Status: statusNone})
		return string(b), nil
	}
	var rec storedItem
	if err := json.Unmarshal(raw, &rec); err != nil {
		return "", fmt.Errorf("corrupt item record: %w", err)
	}
	return string(raw), nil
}

// GetKey returns the stored public key record for key:<keyIdHex> (query).
func (s *SeminarContract) GetKey(ctx contractapi.TransactionContextInterface, keyID string) (string, error) {
	norm, _, err := normalizeHex32(keyID)
	if err != nil {
		return "", err
	}
	raw, err := ctx.GetStub().GetState("key:" + norm)
	if err != nil {
		return "", err
	}
	if len(raw) == 0 {
		return "", fmt.Errorf("unknown key %s", norm)
	}
	return string(raw), nil
}

// GetAction returns the terminal result recorded for action:<actionId>.
// The UUID is normalized from its bytes, so dashed and compact spellings
// address the same record.
func (s *SeminarContract) GetAction(ctx contractapi.TransactionContextInterface, actionID string) (string, error) {
	key, err := actionStateKey(actionID)
	if err != nil {
		return "", err
	}
	raw, err := ctx.GetStub().GetState(key)
	if err != nil {
		return "", err
	}
	if len(raw) == 0 {
		return "", fmt.Errorf("unknown action %s", actionID)
	}
	return string(raw), nil
}
