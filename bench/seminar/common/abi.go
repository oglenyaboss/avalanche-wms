package common

import (
	_ "embed"
	"fmt"
	"math/big"
	"strings"

	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
)

//go:embed abi/SignedMappingWMS.abi.json
var WMSABIJSON []byte

//go:embed abi/ConsortiumRegistry.abi.json
var RegistryABIJSON []byte

var wmsABI = mustParseABI(WMSABIJSON, "SignedMappingWMS")
var registryABI = mustParseABI(RegistryABIJSON, "ConsortiumRegistry")

func mustParseABI(data []byte, _ string) abi.ABI {
	parsed, err := abi.JSON(strings.NewReader(string(data)))
	if err != nil {
		panic(fmt.Sprintf("parse embedded ABI: %v", err))
	}
	return parsed
}

func WMSABI() abi.ABI { return wmsABI }

func RegistryABI() abi.ABI { return registryABI }

type WebAuthnAuthTuple struct {
	R                 [32]byte
	S                 [32]byte
	ChallengeIndex    *big.Int
	TypeIndex         *big.Int
	AuthenticatorData []byte
	ClientDataJSON    string
}

type WarehouseAction struct {
	ActionId    [16]byte
	ActionType  uint8
	ItemIds     []*big.Int
	DetailsHash [32]byte
	KeyId       [32]byte
	Auth        WebAuthnAuthTuple
}

type KeyAction struct {
	ActionId    [16]byte
	ActionType  uint8
	Qx          [32]byte
	Qy          [32]byte
	SignerKeyId [32]byte
	Auth        WebAuthnAuthTuple
}

type GetKeyResult struct {
	Qx     [32]byte
	Qy     [32]byte
	OrgId  [16]byte
	Role   uint8
	Active bool
}

func PackApplyActions(actions []WarehouseAction) ([]byte, error) {
	return wmsABI.Pack("applyActions", actions)
}

func PackApplyKeyActions(actions []KeyAction) ([]byte, error) {
	return registryABI.Pack("applyKeyActions", actions)
}

func PackRegisterOrganization(orgID [16]byte, name string, adminQx, adminQy [32]byte) ([]byte, error) {
	return registryABI.Pack("registerOrganization", orgID, name, adminQx, adminQy)
}

func PackGetKey(keyID [32]byte) ([]byte, error) {
	return registryABI.Pack("getKey", keyID)
}

func UnpackGetKey(data []byte) (GetKeyResult, error) {
	var out GetKeyResult
	values, err := registryABI.Unpack("getKey", data)
	if err != nil {
		return out, err
	}
	if len(values) != 1 {
		return out, fmt.Errorf("getKey: want 1 return value, got %d", len(values))
	}
	type keyTuple struct {
		Qx     [32]byte
		Qy     [32]byte
		OrgId  [16]byte
		Role   uint8
		Active bool
	}
	converted := abi.ConvertType(values[0], new(keyTuple))
	tuple, ok := converted.(*keyTuple)
	if !ok || tuple == nil {
		return out, fmt.Errorf("getKey: unexpected tuple type %T", converted)
	}
	out = GetKeyResult{Qx: tuple.Qx, Qy: tuple.Qy, OrgId: tuple.OrgId, Role: tuple.Role, Active: tuple.Active}
	return out, nil
}

func authTupleFromFields(authDataHex, clientDataJSON string, challengeIndex, typeIndex int, rHex, sHex string) (WebAuthnAuthTuple, error) {
	var out WebAuthnAuthTuple
	authData, err := ParseHex(authDataHex)
	if err != nil {
		return out, err
	}
	r, err := ParseHex32(rHex)
	if err != nil {
		return out, err
	}
	s, err := ParseHex32(sHex)
	if err != nil {
		return out, err
	}
	out = WebAuthnAuthTuple{
		R:                 r,
		S:                 s,
		ChallengeIndex:    big.NewInt(int64(challengeIndex)),
		TypeIndex:         big.NewInt(int64(typeIndex)),
		AuthenticatorData: authData,
		ClientDataJSON:    clientDataJSON,
	}
	return out, nil
}

func WarehouseActionFromTrace(ta TraceAction) (WarehouseAction, error) {
	var out WarehouseAction
	id, err := ParseUUID(ta.ActionID)
	if err != nil {
		return out, err
	}
	code, ok := ActionTypeCode(ta.ActionType)
	if !ok {
		return out, fmt.Errorf("unknown action type %q", ta.ActionType)
	}
	items := make([]*big.Int, len(ta.ItemIDs))
	for i, s := range ta.ItemIDs {
		v, err := ParseHex32(s)
		if err != nil {
			return out, err
		}
		items[i] = new(big.Int).SetBytes(v[:])
	}
	detailsHash, err := ParseHex32(ta.DetailsHash)
	if err != nil {
		return out, err
	}
	keyID, err := ParseHex32(ta.KeyID)
	if err != nil {
		return out, err
	}
	auth, err := authTupleFromFields(ta.AuthenticatorData, ta.ClientDataJSON, ta.ChallengeIndex, ta.TypeIndex, ta.SigR, ta.SigS)
	if err != nil {
		return out, err
	}
	out = WarehouseAction{
		ActionId:    id,
		ActionType:  code,
		ItemIds:     items,
		DetailsHash: detailsHash,
		KeyId:       keyID,
		Auth:        auth,
	}
	return out, nil
}

func PackApplyActionsFromTrace(actions []TraceAction) ([]byte, error) {
	tuples := make([]WarehouseAction, len(actions))
	for i, ta := range actions {
		tuple, err := WarehouseActionFromTrace(ta)
		if err != nil {
			return nil, err
		}
		tuples[i] = tuple
	}
	return PackApplyActions(tuples)
}

func KeyActionFromBootstrap(a KeyRegisterAction) (KeyAction, error) {
	var out KeyAction
	id, err := ParseUUID(a.ActionID)
	if err != nil {
		return out, err
	}
	code, ok := ActionTypeCode(a.ActionType)
	if !ok {
		return out, fmt.Errorf("unknown action type %q", a.ActionType)
	}
	qx, err := ParseHex32(a.Qx)
	if err != nil {
		return out, err
	}
	qy, err := ParseHex32(a.Qy)
	if err != nil {
		return out, err
	}
	signerKeyID, err := ParseHex32(a.SignerKeyID)
	if err != nil {
		return out, err
	}
	auth, err := authTupleFromFields(a.AuthenticatorData, a.ClientDataJSON, a.ChallengeIndex, a.TypeIndex, a.SigR, a.SigS)
	if err != nil {
		return out, err
	}
	out = KeyAction{
		ActionId:    id,
		ActionType:  code,
		Qx:          qx,
		Qy:          qy,
		SignerKeyId: signerKeyID,
		Auth:        auth,
	}
	return out, nil
}

func PackApplyKeyActionsFromBootstrap(actions []KeyRegisterAction) ([]byte, error) {
	tuples := make([]KeyAction, len(actions))
	for i, a := range actions {
		tuple, err := KeyActionFromBootstrap(a)
		if err != nil {
			return nil, err
		}
		tuples[i] = tuple
	}
	return PackApplyKeyActions(tuples)
}

type DecodedLog struct {
	Kind        string
	Source      string
	Emitter     common.Address
	ActionID    [16]byte
	HasActionID bool
	KeyID       [32]byte
	OrgID       [16]byte
	Role        uint8
	Qx          [32]byte
	Qy          [32]byte
	ActionType  uint8
	Status      uint8
	DetailsHash [32]byte
	ItemCount   *big.Int
	ItemID      [32]byte
	Reason      uint8
	ItemIndex   *big.Int
	Name        string
	Active      bool
}

func DecodeLog(wmsAddr, registryAddr common.Address, log types.Log) (DecodedLog, error) {
	var out DecodedLog
	out.Emitter = log.Address
	if len(log.Topics) == 0 {
		return out, fmt.Errorf("log has no topics")
	}
	var parsed abi.ABI
	var source string
	switch log.Address {
	case wmsAddr:
		parsed, source = wmsABI, "SignedMappingWMS"
	case registryAddr:
		parsed, source = registryABI, "ConsortiumRegistry"
	default:
		return out, fmt.Errorf("unexpected log emitter %s", log.Address.Hex())
	}
	out.Source = source

	var event abi.Event
	var found bool
	for _, candidate := range parsed.Events {
		if candidate.ID == log.Topics[0] {
			event, found = candidate, true
			break
		}
	}
	if !found {
		// A topic known to the other contract is an emitter mismatch, not a foreign log.
		other := registryABI
		if source == "ConsortiumRegistry" {
			other = wmsABI
		}
		for _, candidate := range other.Events {
			if candidate.ID == log.Topics[0] {
				return out, fmt.Errorf("event %s from wrong emitter %s (source %s)", candidate.Name, log.Address.Hex(), source)
			}
		}
		return out, fmt.Errorf("unknown event topic %s from %s", log.Topics[0].Hex(), source)
	}
	out.Kind = event.RawName

	nonIndexed := event.Inputs.NonIndexed()
	values, err := nonIndexed.UnpackValues(log.Data)
	if err != nil {
		// Events whose non-indexed inputs are empty legitimately have empty data.
		if len(nonIndexed) > 0 {
			return out, fmt.Errorf("decode %s data: %w", event.RawName, err)
		}
		values = nil
	}
	if len(values) != len(nonIndexed) {
		return out, fmt.Errorf("decode %s: want %d data values, got %d", event.RawName, len(nonIndexed), len(values))
	}

	topicIndex := 1
	dataIndex := 0
	for _, input := range event.Inputs {
		if input.Indexed {
			if topicIndex >= len(log.Topics) {
				return out, fmt.Errorf("decode %s: missing topic for %s", event.RawName, input.Name)
			}
			topic := log.Topics[topicIndex]
			topicIndex++
			assignLogField(&out, input.Name, topicValue(input.Type, topic))
		} else {
			assignLogField(&out, input.Name, values[dataIndex])
			dataIndex++
		}
	}
	return out, nil
}

func topicValue(typ abi.Type, topic common.Hash) any {
	switch typ.T {
	case abi.FixedBytesTy:
		switch typ.Size {
		case 16:
			var out [16]byte
			copy(out[:], topic[:16])
			return out
		case 32:
			return topic
		default:
			return topic
		}
	case abi.UintTy:
		if typ.Size <= 8 {
			return uint8(topic[31])
		}
		return new(big.Int).SetBytes(topic[:])
	case abi.BoolTy:
		return topic[31] != 0
	case abi.AddressTy:
		var out common.Address
		copy(out[:], topic[12:])
		return out
	default:
		return topic
	}
}

func assignLogField(out *DecodedLog, name string, value any) {
	switch name {
	case "actionId":
		if v, ok := value.([16]byte); ok {
			out.ActionID = v
			out.HasActionID = true
		} else if v, ok := value.(common.Hash); ok {
			copy(out.ActionID[:], v[:16])
			out.HasActionID = true
		}
	case "keyId":
		if v, ok := value.([32]byte); ok {
			out.KeyID = v
		} else if v, ok := value.(common.Hash); ok {
			out.KeyID = v
		}
	case "orgId":
		if v, ok := value.([16]byte); ok {
			out.OrgID = v
		} else if v, ok := value.(common.Hash); ok {
			copy(out.OrgID[:], v[:16])
		}
	case "role":
		out.Role = toUint8(value)
	case "qx":
		if v, ok := value.([32]byte); ok {
			out.Qx = v
		} else if v, ok := value.(common.Hash); ok {
			out.Qx = v
		}
	case "qy":
		if v, ok := value.([32]byte); ok {
			out.Qy = v
		} else if v, ok := value.(common.Hash); ok {
			out.Qy = v
		}
	case "actionType":
		out.ActionType = toUint8(value)
	case "status":
		out.Status = toUint8(value)
	case "detailsHash":
		if v, ok := value.([32]byte); ok {
			out.DetailsHash = v
		} else if v, ok := value.(common.Hash); ok {
			out.DetailsHash = v
		}
	case "itemCount":
		out.ItemCount = toBigInt(value)
	case "itemIndex":
		out.ItemIndex = toBigInt(value)
	case "itemId":
		if v, ok := value.([32]byte); ok {
			out.ItemID = v
		} else if v, ok := value.(common.Hash); ok {
			out.ItemID = v
		} else if v := toBigInt(value); v != nil {
			v.FillBytes(out.ItemID[:])
		}
	case "reason":
		out.Reason = toUint8(value)
	case "name":
		if v, ok := value.(string); ok {
			out.Name = v
		}
	case "active":
		if v, ok := value.(bool); ok {
			out.Active = v
		}
	}
}

func toUint8(value any) uint8 {
	switch v := value.(type) {
	case uint8:
		return v
	case *big.Int:
		return uint8(v.Uint64())
	case common.Hash:
		return uint8(v[31])
	default:
		return 0
	}
}

func toBigInt(value any) *big.Int {
	switch v := value.(type) {
	case *big.Int:
		return new(big.Int).Set(v)
	case uint8:
		return big.NewInt(int64(v))
	case common.Hash:
		return new(big.Int).SetBytes(v[:])
	case [32]byte:
		return new(big.Int).SetBytes(v[:])
	case [16]byte:
		return new(big.Int).SetBytes(v[:])
	default:
		return nil
	}
}
