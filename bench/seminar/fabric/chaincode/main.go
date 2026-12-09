package main

import (
	"bytes"
	"crypto/elliptic"
	"encoding/json"
	"fmt"
	"log"
	"math/big"
	"sort"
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

var privateKeyFields = map[string]bool{
	"d": true, "private_key": true, "privatekey": true, "privateKey": true,
	"priv": true, "private": true, "seed": true, "secret": true,
}

func rejectPrivateFields(v interface{}) error {
	switch t := v.(type) {
	case map[string]interface{}:
		for k, val := range t {
			if privateKeyFields[k] {
				return fmt.Errorf("BootstrapKeys accepts public keys only: private field %q present", k)
			}
			if err := rejectPrivateFields(val); err != nil {
				return err
			}
		}
	case []interface{}:
		for _, e := range t {
			if err := rejectPrivateFields(e); err != nil {
				return err
			}
		}
	}
	return nil
}

func fieldString(m map[string]interface{}, names ...string) string {
	for _, n := range names {
		if v, ok := m[n]; ok {
			if s, ok := v.(string); ok {
				return s
			}
		}
	}
	return ""
}

func parseBootstrapKey(m map[string]interface{}, defaultOrgID string) (storedKey, error) {
	qxHex := fieldString(m, "qx", "Qx")
	qyHex := fieldString(m, "qy", "Qy")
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
	if given := fieldString(m, "key_id", "keyId", "keyID"); given != "" {
		gNorm, _, err := normalizeHex32(given)
		if err != nil {
			return storedKey{}, fmt.Errorf("invalid key_id: %w", err)
		}
		if gNorm != keyID {
			return storedKey{}, fmt.Errorf("key_id mismatch: given %s computed %s", gNorm, keyID)
		}
	}
	orgID := fieldString(m, "org_id", "orgId", "orgID")
	if orgID == "" {
		orgID = defaultOrgID
	}
	if orgID == "" {
		return storedKey{}, fmt.Errorf("key entry missing org_id")
	}
	label := fieldString(m, "label", "name")
	role := fieldString(m, "role")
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

// parseBootstrapKeys accepts: array of key objects, {"keys":[...]}, or a
// bench/seminar bootstrap.json fixture ({org_id, admin_key, operator_keys,
// probe_key}). Only public material (key_id/org_id/qx/qy/role/label).
func parseBootstrapKeys(data []byte) ([]storedKey, error) {
	var generic interface{}
	if err := json.Unmarshal(data, &generic); err != nil {
		return nil, fmt.Errorf("BootstrapKeys: invalid JSON: %w", err)
	}
	if err := rejectPrivateFields(generic); err != nil {
		return nil, err
	}
	var rawKeys []map[string]interface{}
	var defaultOrg string
	switch top := generic.(type) {
	case []interface{}:
		for _, e := range top {
			m, ok := e.(map[string]interface{})
			if !ok {
				return nil, fmt.Errorf("BootstrapKeys: key entry must be an object")
			}
			rawKeys = append(rawKeys, m)
		}
	case map[string]interface{}:
		defaultOrg = fieldString(top, "org_id", "orgId")
		if arr, ok := top["keys"].([]interface{}); ok {
			for _, e := range arr {
				m, ok := e.(map[string]interface{})
				if !ok {
					return nil, fmt.Errorf("BootstrapKeys: key entry must be an object")
				}
				rawKeys = append(rawKeys, m)
			}
		} else {
			if v, ok := top["admin_key"].(map[string]interface{}); ok {
				rawKeys = append(rawKeys, v)
			}
			if arr, ok := top["operator_keys"].([]interface{}); ok {
				for _, e := range arr {
					if m, ok := e.(map[string]interface{}); ok {
						rawKeys = append(rawKeys, m)
					}
				}
			}
			if v, ok := top["probe_key"].(map[string]interface{}); ok {
				rawKeys = append(rawKeys, v)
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
	for _, m := range rawKeys {
		k, err := parseBootstrapKey(m, defaultOrg)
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
	var n int
	if err := json.Unmarshal(v, &n); err == nil {
		return n, nil
	}
	var s string
	if err := json.Unmarshal(v, &s); err != nil {
		return 0, fmt.Errorf("invalid action_type")
	}
	switch s {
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
		return 0, fmt.Errorf("unknown action_type %q", s)
	}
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
		_ = json.Unmarshal(raw, &out.ChallengeIndex)
	}
	if raw, ok := rawField(m, "type_index", "typeIndex"); ok {
		_ = json.Unmarshal(raw, &out.TypeIndex)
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
func authenticate(stub interface {
	GetState(string) ([]byte, error)
}, a parsedAction) (storedKey, int, string) {
	keyNorm, _, err := normalizeHex32(a.KeyID)
	if err != nil {
		return storedKey{}, reasonUnknownKey, "malformed key_id"
	}
	raw, err := stub.GetState("key:" + keyNorm)
	if err != nil || len(raw) == 0 {
		return storedKey{}, reasonUnknownKey, "unknown key"
	}
	var key storedKey
	if err := json.Unmarshal(raw, &key); err != nil {
		return storedKey{}, reasonUnknownKey, "corrupt key record"
	}
	if !key.Active {
		return key, reasonKeyRevoked, "key revoked"
	}
	if a.OrgID != "" && !strings.EqualFold(a.OrgID, key.OrgID) {
		return key, reasonWrongOrganization, fmt.Sprintf("action org_id %s != key org_id %s", a.OrgID, key.OrgID)
	}
	actionUUID, _ := parseUUID(a.ActionID)
	challenge := challengeFor(actionUUID, uint8(a.ActionType), itemsHashOf(a.ItemIDs), a.DetailsHash)
	if a.ChallengeGiven != "" {
		given, _, err := normalizeHex32(a.ChallengeGiven)
		if err != nil || given != hex32(challenge) {
			return key, reasonBadSignature, "challenge mismatch"
		}
	}
	qx, err1 := parseHex32(key.Qx)
	qy, err2 := parseHex32(key.Qy)
	if err1 != nil || err2 != nil {
		return key, reasonBadSignature, "corrupt key coordinates"
	}
	if err := verifyWebAuthn(a.AuthData, a.ClientDataJSON, a.ChallengeIndex, a.TypeIndex, a.R, a.S, challenge, qx, qy); err != nil {
		return key, reasonBadSignature, err.Error()
	}
	return key, reasonNone, ""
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
	actionKey := "action:" + strings.ToLower(a.ActionID)

	// Idempotency first, mirroring SignedMappingWMS: actionState != None
	// returns silently without re-applying.
	if prev, err := stub.GetState(actionKey); err == nil && len(prev) > 0 {
		var r actionResult
		if err := json.Unmarshal(prev, &r); err == nil {
			r.Idempotent = true
			return resultJSON(r)
		}
	}

	_, reason, detail := authenticate(stub, a)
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
			if err := json.Unmarshal(raw, &rec); err == nil {
				cur = rec.Status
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
func (s *SeminarContract) GetAction(ctx contractapi.TransactionContextInterface, actionID string) (string, error) {
	raw, err := ctx.GetStub().GetState("action:" + strings.ToLower(actionID))
	if err != nil {
		return "", err
	}
	if len(raw) == 0 {
		return "", fmt.Errorf("unknown action %s", actionID)
	}
	return string(raw), nil
}
