package evmrunner

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum"
	ethcommon "github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"

	"bench/seminar/common"
)

const testSeed uint64 = 42

var (
	testRegistry = ethcommon.HexToAddress("0x2222222222222222222222222222222222222222")
	testWMS      = ethcommon.HexToAddress("0x1111111111111111111111111111111111111111")
	testChainID  = int64(31337)
)

type mockKey struct {
	qx     [32]byte
	qy     [32]byte
	orgID  [16]byte
	role   uint8
	active bool
}

type mockLog struct {
	Address ethcommon.Address
	Topics  []ethcommon.Hash
	Data    []byte
}

type mockReceipt struct {
	status    uint64
	block     uint64
	logs      []mockLog
	drop      bool
	readyAtMs int64
}

type sentTx struct {
	tx       *types.Transaction
	to       ethcommon.Address
	selector [4]byte
	atMs     int64
}

type mockChain struct {
	mu                   sync.Mutex
	chainID              int64
	notOwner             bool
	orgExists            bool
	orgID                [16]byte
	nonce                uint64
	block                uint64
	adminKeyID           [32]byte
	pubByKeyID           map[[32]byte][2][32]byte
	keys                 map[[32]byte]mockKey
	items                map[[32]byte]uint8
	receipts             map[ethcommon.Hash]mockReceipt
	sends                []sentTx
	dropActionID         map[string]bool
	estimateFailActionID map[string]bool
	receiptDelayMs       int64
	receiptDelayByAction map[string]int64
}

func newMockChain(fx *testFixture) *mockChain {
	m := &mockChain{
		chainID:      testChainID,
		orgID:        fx.orgID,
		pubByKeyID:   map[[32]byte][2][32]byte{},
		keys:         map[[32]byte]mockKey{},
		items:        map[[32]byte]uint8{},
		receipts:     map[ethcommon.Hash]mockReceipt{},
		dropActionID: map[string]bool{},
	}
	for _, pub := range fx.allPubs {
		qx, err := common.ParseHex32(pub.Qx)
		if err != nil {
			panic(err)
		}
		qy, err := common.ParseHex32(pub.Qy)
		if err != nil {
			panic(err)
		}
		keyID, err := common.ParseHex32(pub.KeyID)
		if err != nil {
			panic(err)
		}
		m.pubByKeyID[keyID] = [2][32]byte{qx, qy}
	}
	adminKeyID, _ := common.ParseHex32(fx.bootstrap.AdminKey.KeyID)
	m.adminKeyID = adminKeyID
	return m
}

func (m *mockChain) registerCount() int {
	return m.countSelector(common.RegistryABI().Methods["registerOrganization"].ID)
}
func (m *mockChain) applyActionsCount() int {
	return m.countSelector(common.WMSABI().Methods["applyActions"].ID)
}
func (m *mockChain) countSelector(sel []byte) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	n := 0
	for _, s := range m.sends {
		if bytes.Equal(s.selector[:], sel) {
			n++
		}
	}
	return n
}
func (m *mockChain) sendsSnapshot() []sentTx {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]sentTx(nil), m.sends...)
}
func (m *mockChain) deactivate(keyIDHex string) {
	keyID, _ := common.ParseHex32(keyIDHex)
	m.mu.Lock()
	k := m.keys[keyID]
	k.active = false
	m.keys[keyID] = k
	m.mu.Unlock()
}

func topicBytes16(id [16]byte) ethcommon.Hash {
	var h ethcommon.Hash
	copy(h[:16], id[:])
	return h
}

func packLogData(source string, eventName string, values ...any) []byte {
	var parsed = common.WMSABI()
	if source == "registry" {
		parsed = common.RegistryABI()
	}
	data, err := parsed.Events[eventName].Inputs.NonIndexed().Pack(values...)
	if err != nil {
		panic(err)
	}
	return data
}

func (m *mockChain) execute(tx *types.Transaction) (uint64, []mockLog) {
	data := tx.Data()
	if len(data) < 4 {
		return 0, nil
	}
	var selector [4]byte
	copy(selector[:], data[:4])
	to := tx.To()
	if to == nil {
		return 0, nil
	}
	if *to == testRegistry && bytes.Equal(selector[:], common.RegistryABI().Methods["registerOrganization"].ID) {
		values, err := common.RegistryABI().Methods["registerOrganization"].Inputs.Unpack(data[4:])
		if err != nil {
			return 0, nil
		}
		orgID := values[0].([16]byte)
		name := values[1].(string)
		adminQx := values[2].([32]byte)
		adminQy := values[3].([32]byte)
		if m.notOwner || m.orgExists {
			return 0, nil
		}
		m.orgExists = true
		adminKeyID := common.KeyID(adminQx, adminQy)
		m.adminKeyID = adminKeyID
		m.keys[adminKeyID] = mockKey{qx: adminQx, qy: adminQy, orgID: orgID, role: 0, active: true}
		log := mockLog{
			Address: testRegistry,
			Topics:  []ethcommon.Hash{common.RegistryABI().Events["OrganizationRegistered"].ID, topicBytes16(orgID)},
			Data:    packLogData("registry", "OrganizationRegistered", name),
		}
		return 1, []mockLog{log}
	}
	if *to == testRegistry && bytes.Equal(selector[:], common.RegistryABI().Methods["applyKeyActions"].ID) {
		values, err := common.RegistryABI().Methods["applyKeyActions"].Inputs.Unpack(data[4:])
		if err != nil {
			return 0, nil
		}
		var actions []common.KeyAction
		if err := common.RegistryABI().Methods["applyKeyActions"].Inputs.Copy(&actions, values); err != nil {
			return 0, nil
		}
		var logs []mockLog
		for _, action := range actions {
			reject := func(reason uint8) {
				logs = append(logs, mockLog{
					Address: testRegistry,
					Topics:  []ethcommon.Hash{common.RegistryABI().Events["ActionRejected"].ID, topicBytes16(action.ActionId)},
					Data:    packLogData("registry", "ActionRejected", reason),
				})
			}
			signer, ok := m.keys[action.SignerKeyId]
			if !ok || !signer.active || action.SignerKeyId != m.adminKeyID {
				reject(5)
				continue
			}
			challenge := common.Challenge(action.ActionId, common.TypeKeyRegister, common.NoItemsHash, common.KeyID(action.Qx, action.Qy))
			auth := common.WebAuthnAuth{
				AuthenticatorData: action.Auth.AuthenticatorData,
				ClientDataJSON:    action.Auth.ClientDataJSON,
				ChallengeIndex:    int(action.Auth.ChallengeIndex.Int64()),
				TypeIndex:         int(action.Auth.TypeIndex.Int64()),
				R:                 action.Auth.R,
				S:                 action.Auth.S,
			}
			if err := common.VerifyWebAuthn(auth, challenge, signer.qx, signer.qy); err != nil {
				reject(3)
				continue
			}
			targetID := common.KeyID(action.Qx, action.Qy)
			if existing, exists := m.keys[targetID]; exists && existing.active {
				reject(6)
				continue
			}
			m.keys[targetID] = mockKey{qx: action.Qx, qy: action.Qy, orgID: m.orgID, role: 1, active: true}
			logs = append(logs, mockLog{
				Address: testRegistry,
				Topics:  []ethcommon.Hash{common.RegistryABI().Events["KeyRegistered"].ID, ethcommon.Hash(targetID)},
				Data:    packLogData("registry", "KeyRegistered", uint8(1), action.Qx, action.Qy, action.ActionId),
			})
		}
		return 1, logs
	}
	if *to == testWMS && bytes.Equal(selector[:], common.WMSABI().Methods["applyActions"].ID) {
		values, err := common.WMSABI().Methods["applyActions"].Inputs.Unpack(data[4:])
		if err != nil {
			return 0, nil
		}
		var actions []common.WarehouseAction
		if err := common.WMSABI().Methods["applyActions"].Inputs.Copy(&actions, values); err != nil {
			return 0, nil
		}
		var logs []mockLog
		for _, action := range actions {
			reject := func(reason uint8) {
				logs = append(logs, mockLog{
					Address: testWMS,
					Topics:  []ethcommon.Hash{common.WMSABI().Events["ActionRejected"].ID, topicBytes16(action.ActionId)},
					Data:    packLogData("wms", "ActionRejected", reason, big.NewInt(0)),
				})
			}
			pub, ok := m.pubByKeyID[action.KeyId]
			keyRecord, keyOK := m.keys[action.KeyId]
			if !ok || !keyOK || !keyRecord.active {
				reject(1)
				continue
			}
			items := make([][32]byte, len(action.ItemIds))
			itemHex := make([]string, len(action.ItemIds))
			for i, itemID := range action.ItemIds {
				itemID.FillBytes(items[i][:])
				itemHex[i] = common.Hex32(items[i])
				_ = itemHex
			}
			code := action.ActionType
			typeName, _ := common.ActionTypeName(code)
			recomputed := common.Challenge(action.ActionId, code, common.ItemsHash(items), action.DetailsHash)
			auth := common.WebAuthnAuth{
				AuthenticatorData: action.Auth.AuthenticatorData,
				ClientDataJSON:    action.Auth.ClientDataJSON,
				ChallengeIndex:    int(action.Auth.ChallengeIndex.Int64()),
				TypeIndex:         int(action.Auth.TypeIndex.Int64()),
				R:                 action.Auth.R,
				S:                 action.Auth.S,
			}
			_ = typeName
			if err := common.VerifyWebAuthn(auth, recomputed, pub[0], pub[1]); err != nil {
				reject(3)
				continue
			}
			var wantStatus uint8
			switch code {
			case common.TypeReceive:
				wantStatus = 0
			case common.TypePutAway:
				wantStatus = 1
			case common.TypePick:
				wantStatus = 2
			case common.TypeShip:
				wantStatus = 3
			default:
				reject(4)
				continue
			}
			mismatch := false
			for _, item := range items {
				if m.items[item] != wantStatus {
					mismatch = true
					break
				}
			}
			if mismatch {
				reject(12)
				continue
			}
			for _, item := range items {
				m.items[item] = wantStatus + 1
			}
			logs = append(logs, mockLog{
				Address: testWMS,
				Topics: []ethcommon.Hash{
					common.WMSABI().Events["ActionApplied"].ID,
					topicBytes16(action.ActionId),
					ethcommon.Hash(action.KeyId),
					topicBytes16(keyRecord.orgID),
				},
				Data: packLogData("wms", "ActionApplied", code, action.DetailsHash, big.NewInt(int64(len(items)))),
			})
		}
		return 1, logs
	}
	return 0, nil
}

func actionIDsInData(to *ethcommon.Address, data []byte) []string {
	if len(data) < 4 || to == nil || *to != testWMS {
		return nil
	}
	return actionIDsInCalldata(data)
}

func actionIDsInCalldata(data []byte) []string {
	if len(data) < 4 {
		return nil
	}
	var selector [4]byte
	copy(selector[:], data[:4])
	if !bytes.Equal(selector[:], common.WMSABI().Methods["applyActions"].ID) {
		return nil
	}
	values, err := common.WMSABI().Methods["applyActions"].Inputs.Unpack(data[4:])
	if err != nil {
		return nil
	}
	var actions []common.WarehouseAction
	if err := common.WMSABI().Methods["applyActions"].Inputs.Copy(&actions, values); err != nil {
		return nil
	}
	var ids []string
	for _, a := range actions {
		ids = append(ids, common.FormatUUID(a.ActionId))
	}
	return ids
}

func actionIDsInTx(tx *types.Transaction) []string {
	return actionIDsInData(tx.To(), tx.Data())
}

func errorSelector(name string) []byte {
	id := common.RegistryABI().Errors[name].ID
	return id[:4]
}

type mockRPCRequest struct {
	ID     json.RawMessage   `json:"id"`
	Method string            `json:"method"`
	Params []json.RawMessage `json:"params"`
}

func (m *mockChain) handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		var rpcReq mockRPCRequest
		if err := json.NewDecoder(req.Body).Decode(&rpcReq); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		writeResult := func(v any) {
			data, _ := json.Marshal(v)
			resp := map[string]any{"jsonrpc": "2.0", "id": rpcReq.ID, "result": json.RawMessage(data)}
			_ = json.NewEncoder(w).Encode(resp)
		}
		writeRawResult := func(raw string) {
			resp := map[string]any{"jsonrpc": "2.0", "id": rpcReq.ID, "result": json.RawMessage(raw)}
			_ = json.NewEncoder(w).Encode(resp)
		}
		writeError := func(code int, message string, data string) {
			resp := map[string]any{"jsonrpc": "2.0", "id": rpcReq.ID, "error": map[string]any{"code": code, "message": message, "data": data}}
			_ = json.NewEncoder(w).Encode(resp)
		}
		switch rpcReq.Method {
		case "eth_chainId":
			writeResult(hexutil.EncodeUint64(uint64(m.chainID)))
		case "eth_gasPrice":
			writeResult(hexutil.EncodeUint64(100))
		case "eth_estimateGas":
			var obj struct {
				To   string `json:"to"`
				Data string `json:"data"`
			}
			_ = json.Unmarshal(rpcReq.Params[0], &obj)
			data, _ := hexutil.Decode(obj.Data)
			if len(data) >= 4 {
				var sel [4]byte
				copy(sel[:], data[:4])
				if ethcommon.HexToAddress(obj.To) == testRegistry && bytes.Equal(sel[:], common.RegistryABI().Methods["registerOrganization"].ID) {
					m.mu.Lock()
					notOwner, exists := m.notOwner, m.orgExists
					m.mu.Unlock()
					if notOwner {
						writeError(3, "execution reverted: NotOwner", hexutil.Encode(errorSelector("NotOwner")))
						return
					}
					if exists {
						writeError(3, "execution reverted: OrganizationExists", hexutil.Encode(errorSelector("OrganizationExists")))
						return
					}
				}
			}
			toAddr := ethcommon.HexToAddress(obj.To)
			for _, id := range actionIDsInData(&toAddr, data) {
				m.mu.Lock()
				fail := m.estimateFailActionID != nil && m.estimateFailActionID[id]
				m.mu.Unlock()
				if fail {
					writeError(-32000, "transaction pool is full: mock pool-full", "0x")
					return
				}
			}
			writeResult("0x30d40")
		case "eth_getTransactionCount":
			m.mu.Lock()
			n := m.nonce
			m.mu.Unlock()
			writeResult(hexutil.EncodeUint64(n))
		case "eth_sendRawTransaction":
			var rawHex string
			_ = json.Unmarshal(rpcReq.Params[0], &rawHex)
			raw, err := hexutil.Decode(rawHex)
			if err != nil {
				writeError(-32602, err.Error(), "0x")
				return
			}
			var tx types.Transaction
			if err := tx.UnmarshalBinary(raw); err != nil {
				writeError(-32602, err.Error(), "0x")
				return
			}
			m.mu.Lock()
			var sel [4]byte
			if len(tx.Data()) >= 4 {
				copy(sel[:], tx.Data()[:4])
			}
			toCopy := ethcommon.Address{}
			if tx.To() != nil {
				toCopy = *tx.To()
			}
			status, logs := m.execute(&tx)
			m.block++
			m.nonce++
			drop := false
			for _, id := range actionIDsInTx(&tx) {
				if m.dropActionID[id] {
					drop = true
				}
			}
			delay := m.receiptDelayMs
			for _, id := range actionIDsInTx(&tx) {
				if d, ok := m.receiptDelayByAction[id]; ok && d > delay {
					delay = d
				}
			}
			hash := tx.Hash()
			m.receipts[hash] = mockReceipt{status: status, block: m.block, logs: logs, drop: drop, readyAtMs: time.Now().UnixMilli() + delay}
			m.sends = append(m.sends, sentTx{tx: &tx, to: toCopy, selector: sel, atMs: time.Now().UnixMilli()})
			m.mu.Unlock()
			writeResult(hash.Hex())
		case "eth_getTransactionReceipt":
			var hashHex string
			_ = json.Unmarshal(rpcReq.Params[0], &hashHex)
			hash := ethcommon.HexToHash(hashHex)
			m.mu.Lock()
			rec, ok := m.receipts[hash]
			m.mu.Unlock()
			if !ok || rec.drop || time.Now().UnixMilli() < rec.readyAtMs {
				writeRawResult("null")
				return
			}
			var logs []any
			for i, lg := range rec.logs {
				topics := make([]string, len(lg.Topics))
				for j, topic := range lg.Topics {
					topics[j] = topic.Hex()
				}
				logs = append(logs, map[string]any{
					"address":          lg.Address.Hex(),
					"topics":           topics,
					"data":             hexutil.Encode(lg.Data),
					"blockNumber":      hexutil.EncodeUint64(rec.block),
					"transactionHash":  hash.Hex(),
					"transactionIndex": "0x0",
					"blockHash":        ethcommon.Hash{}.Hex(),
					"logIndex":         hexutil.EncodeUint64(uint64(i)),
				})
			}
			if logs == nil {
				logs = []any{}
			}
			writeResult(map[string]any{
				"transactionHash":   hash.Hex(),
				"transactionIndex":  "0x0",
				"blockHash":         ethcommon.Hash{}.Hex(),
				"blockNumber":       hexutil.EncodeUint64(rec.block),
				"from":              ethcommon.Address{}.Hex(),
				"to":                testWMS.Hex(),
				"cumulativeGasUsed": "0x186a0",
				"gasUsed":           "0x186a0",
				"contractAddress":   ethcommon.Address{}.Hex(),
				"logs":              logs,
				"logsBloom":         "0x" + strings.Repeat("00", 256),
				"type":              "0x0",
				"status":            hexutil.EncodeUint64(rec.status),
			})
		case "eth_call":
			var obj struct {
				To   string `json:"to"`
				Data string `json:"data"`
			}
			_ = json.Unmarshal(rpcReq.Params[0], &obj)
			data, _ := hexutil.Decode(obj.Data)
			if len(data) >= 36 && ethcommon.HexToAddress(obj.To) == testRegistry {
				var sel [4]byte
				copy(sel[:], data[:4])
				if bytes.Equal(sel[:], common.RegistryABI().Methods["getKey"].ID) {
					var keyID [32]byte
					copy(keyID[:], data[4:36])
					m.mu.Lock()
					record, ok := m.keys[keyID]
					m.mu.Unlock()
					type getKeyTuple struct {
						Qx     [32]byte
						Qy     [32]byte
						OrgId  [16]byte
						Role   uint8
						Active bool
					}
					tuple := getKeyTuple{}
					if ok {
						tuple = getKeyTuple{Qx: record.qx, Qy: record.qy, OrgId: record.orgID, Role: record.role, Active: record.active}
					}
					packed, err := common.RegistryABI().Methods["getKey"].Outputs.Pack(tuple)
					if err != nil {
						writeError(-32603, err.Error(), "0x")
						return
					}
					writeResult(hexutil.Encode(packed))
					return
				}
			}
			writeResult("0x")
		default:
			writeError(-32601, "method not found: "+rpcReq.Method, "0x")
		}
	})
}

type testFixture struct {
	dir       string
	orgID     [16]byte
	bootstrap common.BootstrapFixture
	probes    common.ProbeFixtures
	allPubs   []common.PublicKey
	warmup    []common.TraceAction
	timed     []common.TraceAction
	byLabel   map[string]common.TraceAction
}

func makePub(label string, priv *ecdsa.PrivateKey) common.PublicKey {
	qx, qy := common.PublicCoordinates(priv)
	return common.PublicKey{Label: label, Qx: common.Hex32(qx), Qy: common.Hex32(qy), KeyID: common.Hex32(common.KeyID(qx, qy))}
}

func makeItems(seed uint64, start, n int) [][32]byte {
	var raw [][32]byte
	for i := start; i < start+n; i++ {
		raw = append(raw, common.ItemIDForUUID(common.DeterministicUUID(seed, fmt.Sprintf("item/%d", i))))
	}
	return common.SortItemIDs(raw)
}

func signedAction(seed uint64, orgID [16]byte, label, step, phase string, seq, offset int64, dependsOn string, priv *ecdsa.PrivateKey, items [][32]byte) common.TraceAction {
	actionID := common.DeterministicUUID(seed, "wms-action/"+label)
	code, _ := common.ActionTypeCode(step)
	details := sha256.Sum256([]byte("details/" + label))
	challenge := common.Challenge(actionID, code, common.ItemsHash(items), details)
	auth, err := common.SignWebAuthn(priv, challenge, common.FlagUP|common.FlagUV)
	if err != nil {
		panic(err)
	}
	qx, qy := common.PublicCoordinates(priv)
	itemHex := make([]string, len(items))
	for i, item := range items {
		itemHex[i] = common.Hex32(item)
	}
	return common.TraceAction{
		SchemaVersion:     common.SchemaVersion,
		Phase:             phase,
		Seq:               seq,
		ActionID:          common.FormatUUID(actionID),
		ActionType:        step,
		ScheduledOffsetMs: offset,
		DependsOnActionID: dependsOn,
		OrgID:             common.FormatUUID(orgID),
		KeyID:             common.Hex32(common.KeyID(qx, qy)),
		ItemIDs:           itemHex,
		DetailsHash:       common.Hex32(details),
		Challenge:         common.Hex32(challenge),
		AuthenticatorData: common.HexString(auth.AuthenticatorData),
		ClientDataJSON:    auth.ClientDataJSON,
		ChallengeIndex:    auth.ChallengeIndex,
		TypeIndex:         auth.TypeIndex,
		SigR:              common.Hex32(auth.R),
		SigS:              common.Hex32(auth.S),
	}
}

func flipSig(action common.TraceAction) common.TraceAction {
	s, err := common.ParseHex32(action.SigS)
	if err != nil {
		panic(err)
	}
	s[31] ^= 1
	action.SigS = common.Hex32(s)
	return action
}

func buildFixture(t *testing.T) *testFixture {
	t.Helper()
	seed := testSeed
	orgID := common.DeterministicUUID(seed, "org/main")
	admin := common.AdminKey(seed)
	ops := []*ecdsa.PrivateKey{common.OperatorKey(seed, 1), common.OperatorKey(seed, 2), common.OperatorKey(seed, 3), common.OperatorKey(seed, 4)}
	probe := common.ProbeKey(seed)
	adminPub := makePub("org_admin", admin)
	var opPubs []common.PublicKey
	for i, op := range ops {
		opPubs = append(opPubs, makePub(fmt.Sprintf("op-%d", i+1), op))
	}
	probePub := makePub("probe_op", probe)

	var keyActions []common.KeyRegisterAction
	subjects := append(append([]*ecdsa.PrivateKey{}, ops...), probe)
	labels := []string{"op-1", "op-2", "op-3", "op-4", "probe_op"}
	for i, subject := range subjects {
		actionID := common.DeterministicUUID(seed, "key-action/"+labels[i])
		qx, qy := common.PublicCoordinates(subject)
		details := common.KeyID(qx, qy)
		challenge := common.Challenge(actionID, common.TypeKeyRegister, common.NoItemsHash, details)
		auth, err := common.SignWebAuthn(admin, challenge, common.FlagUP|common.FlagUV)
		if err != nil {
			t.Fatal(err)
		}
		keyActions = append(keyActions, common.KeyRegisterAction{
			SchemaVersion:     common.SchemaVersion,
			ActionID:          common.FormatUUID(actionID),
			ActionType:        common.ActionKeyRegister,
			OrgID:             common.FormatUUID(orgID),
			SubjectLabel:      labels[i],
			Qx:                common.Hex32(qx),
			Qy:                common.Hex32(qy),
			TargetKeyID:       common.Hex32(details),
			SignerKeyID:       adminPub.KeyID,
			DetailsHash:       common.Hex32(details),
			Challenge:         common.Hex32(challenge),
			AuthenticatorData: common.HexString(auth.AuthenticatorData),
			ClientDataJSON:    auth.ClientDataJSON,
			ChallengeIndex:    auth.ChallengeIndex,
			TypeIndex:         auth.TypeIndex,
			SigR:              common.Hex32(auth.R),
			SigS:              common.Hex32(auth.S),
		})
	}

	batchA := makeItems(seed, 0, 2)
	batchB := makeItems(seed, 10, 2)
	batchC := makeItems(seed, 20, 2)

	warmupReceive := signedAction(seed, orgID, "batchA/Receive/warmup", common.ActionReceive, common.PhaseWarmup, 0, -5000, "", ops[0], batchA)
	warmupPutAway := signedAction(seed, orgID, "batchA/PutAway/warmup", common.ActionPutAway, common.PhaseWarmup, 1, -4000, warmupReceive.ActionID, ops[1], batchA)
	timedPick := signedAction(seed, orgID, "batchA/Pick/timed", common.ActionPick, common.PhaseTimed, 2, 200, warmupPutAway.ActionID, ops[2], batchA)
	timedReceiveB := signedAction(seed, orgID, "batchB/Receive/timed", common.ActionReceive, common.PhaseTimed, 3, 220, "", ops[3], batchB)
	timedPutAwayB := signedAction(seed, orgID, "batchB/PutAway/timed", common.ActionPutAway, common.PhaseTimed, 4, 240, timedReceiveB.ActionID, ops[0], batchB)
	timedReceiveC := flipSig(signedAction(seed, orgID, "batchC/Receive/timed", common.ActionReceive, common.PhaseTimed, 5, 260, "", ops[1], batchC))

	validProbe := signedAction(seed, orgID, "probe/valid", common.ActionReceive, common.PhaseTimed, 0, 0, "", probe, makeItems(seed, 100, 2))
	invalidProbe := flipSig(signedAction(seed, orgID, "probe/invalid", common.ActionReceive, common.PhaseTimed, 0, 0, "", probe, makeItems(seed, 200, 2)))

	fx := &testFixture{
		dir:     t.TempDir(),
		orgID:   orgID,
		byLabel: map[string]common.TraceAction{},
		bootstrap: common.BootstrapFixture{
			SchemaVersion:      common.SchemaVersion,
			OrgID:              common.FormatUUID(orgID),
			OrgName:            "Seminar Org",
			OwnerAddress:       common.OwnerAddress(seed),
			AdminKey:           adminPub,
			OperatorKeys:       opPubs,
			ProbeKey:           probePub,
			KeyRegisterActions: keyActions,
		},
		probes: common.ProbeFixtures{
			SchemaVersion:  common.SchemaVersion,
			ValidReceive:   validProbe,
			InvalidReceive: invalidProbe,
		},
		warmup: []common.TraceAction{warmupReceive, warmupPutAway},
		timed:  []common.TraceAction{timedPick, timedReceiveB, timedPutAwayB, timedReceiveC},
	}
	fx.allPubs = append(fx.allPubs, adminPub)
	fx.allPubs = append(fx.allPubs, opPubs...)
	fx.allPubs = append(fx.allPubs, probePub)
	fx.byLabel["timedPick"] = timedPick
	fx.byLabel["timedReceiveB"] = timedReceiveB
	fx.byLabel["timedPutAwayB"] = timedPutAwayB
	fx.byLabel["timedReceiveC"] = timedReceiveC

	bootstrapData, err := json.Marshal(fx.bootstrap)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(fx.dir, "bootstrap.json"), bootstrapData, 0o644); err != nil {
		t.Fatal(err)
	}
	probesData, err := json.Marshal(fx.probes)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(fx.dir, "probes.json"), probesData, 0o644); err != nil {
		t.Fatal(err)
	}
	writeJSONL(t, filepath.Join(fx.dir, "warmup.jsonl"), fx.warmup)
	writeJSONL(t, filepath.Join(fx.dir, "trace.jsonl"), fx.timed)
	return fx
}

func writeJSONL(t *testing.T, path string, actions []common.TraceAction) {
	t.Helper()
	var buf bytes.Buffer
	for _, a := range actions {
		data, err := json.Marshal(a)
		if err != nil {
			t.Fatal(err)
		}
		buf.Write(data)
		buf.WriteByte('\n')
	}
	if err := os.WriteFile(path, buf.Bytes(), 0o644); err != nil {
		t.Fatal(err)
	}
}

func testConfig(fx *testFixture, outDir string, bootstrap bool, gasPolicy string, drain time.Duration) Config {
	return Config{
		ChainID:           big.NewInt(testChainID),
		Registry:          testRegistry,
		WMS:               testWMS,
		OwnerKey:          common.DeployerKey(testSeed),
		GasPolicy:         gasPolicy,
		TraceDir:          fx.dir,
		OutDir:            outDir,
		SubmitTimeout:     2 * time.Second,
		DrainTimeout:      drain,
		BootstrapAndProbe: bootstrap,
		SkipBootstrap:     !bootstrap,
		PollInterval:      5 * time.Millisecond,
		Workers:           4,
	}
}

func readRawEvents(t *testing.T, path string) map[string]common.RawEvent {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]common.RawEvent{}
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		if line == "" {
			continue
		}
		var ev common.RawEvent
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			t.Fatal(err)
		}
		if _, dup := out[ev.ActionID]; dup {
			t.Fatalf("duplicate raw event for %s", ev.ActionID)
		}
		out[ev.ActionID] = ev
	}
	return out
}

func TestFullCycleBootstrapThenSkip(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	ctx := context.Background()

	bootOut := filepath.Join(t.TempDir(), "boot")
	if err := Run(ctx, testConfig(fx, bootOut, true, GasPolicyZero, 3*time.Second), backend); err != nil {
		t.Fatalf("bootstrap-and-probe: %v", err)
	}
	probeData, err := os.ReadFile(filepath.Join(bootOut, "probe-result.json"))
	if err != nil {
		t.Fatal(err)
	}
	var probeResult ProbeResult
	if err := json.Unmarshal(probeData, &probeResult); err != nil {
		t.Fatal(err)
	}
	if !probeResult.OK || probeResult.ValidReceive.Status != StatusApplied {
		t.Fatalf("unexpected probe result %+v", probeResult)
	}
	if probeResult.InvalidReceive.Status != StatusRejected || probeResult.InvalidReceive.RejectReason != common.RejectReasonBadSignature {
		t.Fatalf("unexpected invalid probe %+v", probeResult.InvalidReceive)
	}
	if mock.registerCount() != 1 {
		t.Fatalf("registerOrganization sends=%d want 1", mock.registerCount())
	}
	for _, s := range mock.sendsSnapshot() {
		if s.tx.GasPrice().Sign() != 0 {
			t.Fatalf("zero policy tx gasPrice=%s want 0", s.tx.GasPrice())
		}
		if s.tx.ChainId().Cmp(big.NewInt(testChainID)) != 0 {
			t.Fatalf("zero policy tx chainId=%s want %d", s.tx.ChainId(), testChainID)
		}
		if s.tx.Type() != types.LegacyTxType {
			t.Fatalf("zero policy tx type=%d want legacy %d", s.tx.Type(), types.LegacyTxType)
		}
		_ = crypto.PubkeyToAddress
	}

	runOut := filepath.Join(t.TempDir(), "run")
	traceStartPath := filepath.Join(runOut, "trace-start.json")
	type startObs struct {
		start          TraceStart
		applySends     int
		lastWarmupAtMs int64
	}
	observed := make(chan startObs, 1)
	go func() {
		for {
			data, rerr := os.ReadFile(traceStartPath)
			if rerr == nil {
				var start TraceStart
				if jerr := json.Unmarshal(data, &start); jerr == nil {
					mock.mu.Lock()
					cnt := 0
					var lastWarmup int64
					for _, s := range mock.sends {
						if bytes.Equal(s.selector[:], common.WMSABI().Methods["applyActions"].ID) {
							cnt++
							if cnt > 2 && cnt <= 2+len(fx.warmup) {
								lastWarmup = s.atMs
							}
						}
					}
					mock.mu.Unlock()
					observed <- startObs{start: start, applySends: cnt, lastWarmupAtMs: lastWarmup}
					return
				}
			}
			time.Sleep(time.Millisecond)
		}
	}()

	if err := Run(ctx, testConfig(fx, runOut, false, GasPolicyAuto, 3*time.Second), backend); err != nil {
		t.Fatalf("skip-bootstrap replay: %v", err)
	}
	select {
	case obs := <-observed:
		if obs.applySends != len(fx.warmup)+2 {
			t.Fatalf("timed tx already sent before trace-start observation: applySends=%d want warmup(2) (+2 probes)", obs.applySends)
		}
		if obs.lastWarmupAtMs > obs.start.TraceStartTsMs+2 {
			t.Fatalf("warmup send after trace start: warmupAt=%d traceStart=%d", obs.lastWarmupAtMs, obs.start.TraceStartTsMs)
		}
		if obs.start.PID <= 0 {
			t.Fatalf("trace-start pid=%d", obs.start.PID)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("trace-start.json never observed")
	}
	if mock.registerCount() != 1 {
		t.Fatalf("skip-bootstrap repeated registerOrganization: sends=%d want 1", mock.registerCount())
	}
	sendsAfter := mock.sendsSnapshot()
	seenAuto := false
	for _, s := range sendsAfter {
		if s.tx.GasPrice().Sign() > 0 {
			seenAuto = true
		}
	}
	if !seenAuto {
		t.Fatal("auto policy sends must have non-zero gas price")
	}

	events := readRawEvents(t, filepath.Join(runOut, "raw-events.jsonl"))
	if len(events) != len(fx.timed) {
		t.Fatalf("raw events=%d want %d", len(events), len(fx.timed))
	}
	pick := events[fx.byLabel["timedPick"].ActionID]
	if pick.Status != StatusApplied {
		t.Fatalf("timedPick status=%q err=%q", pick.Status, pick.ErrorCode)
	}
	if pick.ConfirmLatencyMs != pick.ObserveTsMs-pick.SubmitTsMs {
		t.Fatalf("confirm latency mismatch %+v", pick)
	}
	putAway := events[fx.byLabel["timedPutAwayB"].ActionID]
	if putAway.Status != StatusApplied {
		t.Fatalf("timedPutAwayB status=%q err=%q", putAway.Status, putAway.ErrorCode)
	}
	rejected := events[fx.byLabel["timedReceiveC"].ActionID]
	if rejected.Status != StatusRejected || rejected.RejectReason != common.RejectReasonBadSignature {
		t.Fatalf("bad-sig timed action=%+v want rejected/3", rejected)
	}
}

func TestChainIDMismatchFails(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	mock.chainID = 999
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	err := Run(context.Background(), testConfig(fx, t.TempDir(), true, GasPolicyAuto, time.Second), NewHTTPBackend(server.URL))
	if err == nil || !strings.Contains(err.Error(), "chain id mismatch") {
		t.Fatalf("want chain id mismatch error, got %v", err)
	}
	if len(mock.sendsSnapshot()) != 0 {
		t.Fatal("no tx must be sent on chain id mismatch")
	}
}

func TestRegisterNotOwnerFails(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	mock.notOwner = true
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	err := Run(context.Background(), testConfig(fx, t.TempDir(), true, GasPolicyAuto, time.Second), NewHTTPBackend(server.URL))
	if err == nil || !strings.Contains(err.Error(), "registerOrganization") {
		t.Fatalf("want registerOrganization error, got %v", err)
	}
	if mock.registerCount() != 0 {
		t.Fatal("reverted registerOrganization must not be sent")
	}
}

func TestInactiveKeyFailsBeforeTraceStart(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyAuto, 3*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	mock.deactivate(fx.bootstrap.OperatorKeys[0].KeyID)
	outDir := filepath.Join(t.TempDir(), "run")
	err := Run(context.Background(), testConfig(fx, outDir, false, GasPolicyAuto, 3*time.Second), backend)
	if err == nil || !strings.Contains(err.Error(), "not active") {
		t.Fatalf("want inactive key error, got %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(outDir, "trace-start.json")); !os.IsNotExist(statErr) {
		t.Fatalf("trace-start.json must not exist, stat err=%v", statErr)
	}
}

func TestReceiptTimeoutAndRejectedRecorded(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	mock.dropActionID[fx.byLabel["timedReceiveB"].ActionID] = true
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyAuto, 3*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	runOut := filepath.Join(t.TempDir(), "run")
	if err := Run(context.Background(), testConfig(fx, runOut, false, GasPolicyAuto, 600*time.Millisecond), backend); err != nil {
		t.Fatal(err)
	}
	events := readRawEvents(t, filepath.Join(runOut, "raw-events.jsonl"))
	if len(events) != len(fx.timed) {
		t.Fatalf("raw events=%d want %d (no lost IDs)", len(events), len(fx.timed))
	}
	receiveB := events[fx.byLabel["timedReceiveB"].ActionID]
	if receiveB.Status != StatusTimeout {
		t.Fatalf("timedReceiveB status=%q want timeout", receiveB.Status)
	}
	if receiveB.SubmitTsMs <= 0 || receiveB.TxHash == "" {
		t.Fatalf("timedReceiveB must retain real submission metadata: %+v", receiveB)
	}
	putAwayB := events[fx.byLabel["timedPutAwayB"].ActionID]
	if putAwayB.SubmitTsMs != 0 || putAwayB.TxHash != "" {
		t.Fatalf("timedPutAwayB was never submitted, must have zero submit/hash: %+v", putAwayB)
	}
	if putAwayB.Status == StatusApplied {
		t.Fatalf("timedPutAwayB must not be applied when dependency timed out: %+v", putAwayB)
	}
	rejected := events[fx.byLabel["timedReceiveC"].ActionID]
	if rejected.Status != StatusRejected || rejected.RejectReason != common.RejectReasonBadSignature {
		t.Fatalf("timedReceiveC=%+v want rejected/3", rejected)
	}
}

func TestUnpackGetKeyRole(t *testing.T) {
	key := common.GetKeyResult{Role: 1, Active: true}
	copy(key.Qx[:], bytes.Repeat([]byte{7}, 32))
	data, err := common.RegistryABI().Methods["getKey"].Outputs.Pack(key)
	if err != nil {
		t.Fatal(err)
	}
	got, err := common.UnpackGetKey(data)
	if err != nil {
		t.Fatal(err)
	}
	if got.Role != 1 || !got.Active {
		t.Fatalf("role=%d active=%v want 1/true", got.Role, got.Active)
	}
}

type nonceRecoveryBackend struct {
	mu            sync.Mutex
	accepted      uint64
	pending       []uint64
	loseFirst     bool
	nonces        []uint64
	distantLeft   int
	sendErr       error
	attemptHashes []string
}

func (b *nonceRecoveryBackend) ChainID(ctx context.Context) (*big.Int, error) {
	return big.NewInt(99), nil
}
func (b *nonceRecoveryBackend) SuggestGasPrice(ctx context.Context) (*big.Int, error) {
	return big.NewInt(1), nil
}
func (b *nonceRecoveryBackend) EstimateGas(ctx context.Context, call ethereum.CallMsg) (uint64, error) {
	return 21000, nil
}
func (b *nonceRecoveryBackend) PendingNonceAt(ctx context.Context, account ethcommon.Address) (uint64, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.pending) > 0 {
		v := b.pending[0]
		b.pending = b.pending[1:]
		return v, nil
	}
	return b.accepted, nil
}
func (b *nonceRecoveryBackend) SendTransaction(ctx context.Context, tx *types.Transaction) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.nonces = append(b.nonces, tx.Nonce())
	b.attemptHashes = append(b.attemptHashes, tx.Hash().Hex())
	if b.sendErr != nil {
		return b.sendErr
	}
	if b.distantLeft > 0 {
		b.distantLeft--
		return &rpcErrorBody{Code: besuNonceTooDistantCode, Message: besuNonceTooDistantMessage}
	}
	if b.loseFirst {
		b.loseFirst = false
		b.accepted++
		return fmt.Errorf("connection reset after acceptance")
	}
	b.accepted++
	return nil
}
func (b *nonceRecoveryBackend) TransactionReceipt(ctx context.Context, h ethcommon.Hash) (*types.Receipt, error) {
	return nil, ethereum.NotFound
}
func (b *nonceRecoveryBackend) CallContract(ctx context.Context, call ethereum.CallMsg, blockNumber *big.Int) ([]byte, error) {
	return nil, fmt.Errorf("unused")
}

func TestSendRetriesSameTxOnNonceTooDistant(t *testing.T) {
	ownerKey := common.DeployerKey(9)
	newRunner := func(b *nonceRecoveryBackend) *runner {
		return &runner{
			backend: b,
			chainID: big.NewInt(99),
			owner:   crypto.PubkeyToAddress(ownerKey.PublicKey),
			cfg: Config{
				GasPolicy:     GasPolicyZero,
				OwnerKey:      ownerKey,
				SubmitTimeout: time.Second,
				DrainTimeout:  2 * time.Second,
				PollInterval:  2 * time.Millisecond,
				Now:           time.Now,
			},
		}
	}

	backend := &nonceRecoveryBackend{distantLeft: 3}
	r := newRunner(backend)
	hash1, _, err := r.sendInternal(context.Background(), testRegistry, nil, 21000, "demo", true)
	if err != nil {
		t.Fatalf("send must ride out pool backpressure by retrying the same tx: %v", err)
	}
	if len(backend.attemptHashes) != 4 {
		t.Fatalf("attempts=%d want 4 (3 rejections + 1 accept)", len(backend.attemptHashes))
	}
	for _, h := range backend.attemptHashes {
		if h != hash1.Hex() {
			t.Fatalf("retry must resubmit the identical signed tx: attempt hash %s want %s", h, hash1.Hex())
		}
	}
	if _, _, err := r.sendInternal(context.Background(), testRegistry, nil, 21000, "demo2", true); err != nil {
		t.Fatalf("second send: %v", err)
	}
	wantNonces := []uint64{0, 0, 0, 0, 1}
	if len(backend.nonces) != len(wantNonces) {
		t.Fatalf("attempt nonces=%v want %v", backend.nonces, wantNonces)
	}
	for i := range wantNonces {
		if backend.nonces[i] != wantNonces[i] {
			t.Fatalf("attempt nonces=%v want %v", backend.nonces, wantNonces)
		}
	}

	stuck := &nonceRecoveryBackend{distantLeft: 1 << 30}
	r2 := newRunner(stuck)
	r2.cfg.SubmitTimeout = 150 * time.Millisecond
	_, submitTs, err := r2.sendInternal(context.Background(), testRegistry, nil, 21000, "demo-stuck", true)
	if !errors.Is(err, errNonceExhausted) {
		t.Fatalf("exhausted backpressure must return the typed nonce cause, got %v", err)
	}
	if submitTs != 0 {
		t.Fatalf("exhausted retry must not fabricate a submit timestamp, got %d", submitTs)
	}
	if strings.Contains(err.Error(), besuNonceTooDistantMessage) {
		t.Fatalf("exhausted error must carry only the safe local cause, got %q", err.Error())
	}
	if len(stuck.attemptHashes) < 2 {
		t.Fatalf("stuck backend attempts=%d want >=2 retries before giving up", len(stuck.attemptHashes))
	}
	for _, h := range stuck.attemptHashes {
		if h != stuck.attemptHashes[0] {
			t.Fatalf("exhausted retries must stay on one envelope: %v", stuck.attemptHashes)
		}
	}
	if r2.nonce != 0 {
		t.Fatalf("rejected tx must not consume the nonce, local nonce=%d", r2.nonce)
	}
}

func TestNonceRecoveryAfterLostResponse(t *testing.T) {
	ownerKey := common.DeployerKey(9)
	newRunner := func(b *nonceRecoveryBackend) *runner {
		return &runner{
			backend: b,
			chainID: big.NewInt(99),
			owner:   crypto.PubkeyToAddress(ownerKey.PublicKey),
			cfg: Config{
				GasPolicy:     GasPolicyZero,
				OwnerKey:      ownerKey,
				SubmitTimeout: time.Second,
				PollInterval:  time.Millisecond,
				Now:           time.Now,
			},
		}
	}
	backend := &nonceRecoveryBackend{loseFirst: true}
	r := newRunner(backend)
	var errs []error
	for i := 0; i < 3; i++ {
		_, _, err := r.send(context.Background(), testRegistry, nil, 21000, "demo")
		errs = append(errs, err)
	}
	if errs[0] == nil {
		t.Fatal("first send must report the lost response")
	}
	if errs[1] != nil || errs[2] != nil {
		t.Fatalf("subsequent sends must recover, got %v / %v", errs[1], errs[2])
	}
	want := []uint64{0, 1, 2}
	if len(backend.nonces) != 3 {
		t.Fatalf("nonces=%v want %v", backend.nonces, want)
	}
	for i := range want {
		if backend.nonces[i] != want[i] {
			t.Fatalf("nonces=%v want %v", backend.nonces, want)
		}
	}
}

type blockingChainBackend struct{}

func (blockingChainBackend) ChainID(ctx context.Context) (*big.Int, error) {
	<-ctx.Done()
	return nil, ctx.Err()
}
func (blockingChainBackend) SuggestGasPrice(ctx context.Context) (*big.Int, error) {
	return nil, fmt.Errorf("unused")
}
func (blockingChainBackend) EstimateGas(ctx context.Context, call ethereum.CallMsg) (uint64, error) {
	return 0, fmt.Errorf("unused")
}
func (blockingChainBackend) PendingNonceAt(ctx context.Context, account ethcommon.Address) (uint64, error) {
	return 0, fmt.Errorf("unused")
}
func (blockingChainBackend) SendTransaction(ctx context.Context, tx *types.Transaction) error {
	return fmt.Errorf("unused")
}
func (blockingChainBackend) TransactionReceipt(ctx context.Context, h ethcommon.Hash) (*types.Receipt, error) {
	return nil, ethereum.NotFound
}
func (blockingChainBackend) CallContract(ctx context.Context, call ethereum.CallMsg, blockNumber *big.Int) ([]byte, error) {
	return nil, fmt.Errorf("unused")
}

func TestChainIDCallHonorsSubmitTimeout(t *testing.T) {
	fx := buildFixture(t)
	cfg := testConfig(fx, t.TempDir(), true, GasPolicyZero, time.Second)
	cfg.SubmitTimeout = 200 * time.Millisecond
	done := make(chan error, 1)
	go func() { done <- Run(context.Background(), cfg, blockingChainBackend{}) }()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("want eth_chainId timeout error")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Run hung ignoring submit timeout on eth_chainId")
	}
}

func TestWarmupErrorSurfacesDetail(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyZero, 3*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	victim := fx.warmup[0]
	mock.mu.Lock()
	mock.estimateFailActionID = map[string]bool{victim.ActionID: true}
	mock.mu.Unlock()
	outDir := filepath.Join(t.TempDir(), "run")
	err := Run(context.Background(), testConfig(fx, outDir, false, GasPolicyZero, 3*time.Second), backend)
	if err == nil {
		t.Fatal("warmup estimate failure must fail the run")
	}
	msg := err.Error()
	for _, want := range []string{victim.ActionID, "operation=estimate_gas", "rpc_code=-32000", ErrorSubmit} {
		if !strings.Contains(msg, want) {
			t.Fatalf("warmup error must surface safe detail %q, got: %s", want, msg)
		}
	}
	if strings.Contains(msg, "transaction pool is full") {
		t.Fatalf("warmup error must never embed remote backend text, got: %s", msg)
	}
	if _, statErr := os.Stat(filepath.Join(outDir, "trace-start.json")); !os.IsNotExist(statErr) {
		t.Fatalf("trace-start.json must not exist on warmup failure, stat err=%v", statErr)
	}
	if len(mock.sendsSnapshot()) != 4 {
		t.Fatalf("only bootstrap/probe sends must have happened, got %d", len(mock.sendsSnapshot()))
	}
}

func TestWarmupDependencyFutureFails(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyZero, 3*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	fx.warmup[1].DependsOnActionID = fx.timed[1].ActionID
	writeJSONL(t, filepath.Join(fx.dir, "warmup.jsonl"), fx.warmup)
	outDir := filepath.Join(t.TempDir(), "run")
	err := Run(context.Background(), testConfig(fx, outDir, false, GasPolicyZero, 3*time.Second), backend)
	if err == nil {
		t.Fatal("warmup depending on a future timed action must fail")
	}
	if _, statErr := os.Stat(filepath.Join(outDir, "trace-start.json")); !os.IsNotExist(statErr) {
		t.Fatalf("trace-start.json must not exist, stat err=%v", statErr)
	}
}

func TestWarmupPipelined(t *testing.T) {
	fx := buildFixture(t)
	seed := testSeed
	for i := 0; i < 6; i++ {
		items := makeItems(seed, 300+i*10, 2)
		op := common.OperatorKey(seed, i%4+1)
		action := signedAction(seed, fx.orgID, fmt.Sprintf("extra/%d", i), common.ActionReceive, common.PhaseWarmup, int64(100+i), int64(-3000+i*100), "", op, items)
		fx.warmup = append(fx.warmup, action)
	}
	writeJSONL(t, filepath.Join(fx.dir, "warmup.jsonl"), fx.warmup)
	mock := newMockChain(fx)
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyZero, 5*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	mock.mu.Lock()
	mock.receiptDelayMs = 150
	mock.mu.Unlock()
	runOut := filepath.Join(t.TempDir(), "run")
	startedAt := time.Now()
	foundAt := make(chan time.Time, 1)
	go func() {
		for {
			if _, err := os.Stat(filepath.Join(runOut, "trace-start.json")); err == nil {
				foundAt <- time.Now()
				return
			}
			time.Sleep(time.Millisecond)
		}
	}()
	if err := Run(context.Background(), testConfig(fx, runOut, false, GasPolicyZero, 5*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	select {
	case at := <-foundAt:
		elapsed := at.Sub(startedAt)
		if elapsed > 800*time.Millisecond {
			t.Fatalf("warmup took %v; sequential receipt waits would exceed 800ms (8 actions x 150ms)", elapsed)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("trace-start.json never appeared")
	}
}

func TestPollStarvationWorkersOne(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	mock.dropActionID[fx.byLabel["timedPick"].ActionID] = true
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyZero, 3*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	runOut := filepath.Join(t.TempDir(), "run")
	cfg := testConfig(fx, runOut, false, GasPolicyZero, 300*time.Millisecond)
	cfg.Workers = 1
	if err := Run(context.Background(), cfg, backend); err != nil {
		t.Fatal(err)
	}
	events := readRawEvents(t, filepath.Join(runOut, "raw-events.jsonl"))
	receiveB := events[fx.byLabel["timedReceiveB"].ActionID]
	if receiveB.Status != StatusApplied {
		t.Fatalf("timedReceiveB status=%q err=%q (pool starved by missing timedPick receipt)", receiveB.Status, receiveB.ErrorCode)
	}
	putAwayB := events[fx.byLabel["timedPutAwayB"].ActionID]
	if putAwayB.Status != StatusApplied {
		t.Fatalf("timedPutAwayB status=%q err=%q", putAwayB.Status, putAwayB.ErrorCode)
	}
}

func TestDrainAnchoredAtWindowEnd(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	mock.receiptDelayByAction = map[string]int64{fx.byLabel["timedReceiveB"].ActionID: 900}
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyZero, 3*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	runOut := filepath.Join(t.TempDir(), "run")
	cfg := testConfig(fx, runOut, false, GasPolicyZero, 200*time.Millisecond)
	cfg.DurationMs = 1000
	if err := Run(context.Background(), cfg, backend); err != nil {
		t.Fatal(err)
	}
	events := readRawEvents(t, filepath.Join(runOut, "raw-events.jsonl"))
	receiveB := events[fx.byLabel["timedReceiveB"].ActionID]
	if receiveB.Status != StatusApplied {
		t.Fatalf("timedReceiveB status=%q err=%q; receipt ready inside windowEnd+drain must be accepted", receiveB.Status, receiveB.ErrorCode)
	}
	if receiveB.Window != "drain" {
		t.Fatalf("timedReceiveB window=%q want drain (observed after window end)", receiveB.Window)
	}
}

// --- F1/F2/F5/F6 corrections: strict typed match, warmup-only retry,
// single submit budget, safe diagnostics, fail-fast reap. ---

func TestNonceTooDistantMatchStrict(t *testing.T) {
	cases := []struct {
		name    string
		err     error
		wantHit bool
	}{
		{"exact typed -32000", &rpcErrorBody{Code: -32000, Message: besuNonceTooDistantMessage}, true},
		{"wrapped exact typed", fmt.Errorf("outer: %w", &rpcErrorBody{Code: -32000, Message: besuNonceTooDistantMessage}), true},
		{"wrong code exact message", &rpcErrorBody{Code: -32603, Message: besuNonceTooDistantMessage}, false},
		{"right code different message", &rpcErrorBody{Code: -32000, Message: "some other node error"}, false},
		{"phrase only in data", &rpcErrorBody{Code: -32000, Message: "internal error", Data: json.RawMessage(`"` + besuNonceTooDistantMessage + `"`)}, false},
		{"plain formatted text", fmt.Errorf("rpc error -32000: %s", besuNonceTooDistantMessage), false},
		{"transport styled text", fmt.Errorf("rpc eth_sendRawTransaction: http status 502: %s", besuNonceTooDistantMessage), false},
	}
	for _, tc := range cases {
		if got := isExactNonceTooDistant(tc.err); got != tc.wantHit {
			t.Errorf("%s: isExactNonceTooDistant=%v want %v", tc.name, got, tc.wantHit)
		}
	}
	// Behavior-level: a non-matching persistent error gets exactly one
	// attempt even on the opt-in path; the exact typed error retries.
	ownerKey := common.DeployerKey(9)
	mkRunner := func(b *nonceRecoveryBackend) *runner {
		return &runner{backend: b, chainID: big.NewInt(99), owner: crypto.PubkeyToAddress(ownerKey.PublicKey),
			cfg: Config{GasPolicy: GasPolicyZero, OwnerKey: ownerKey, SubmitTimeout: 120 * time.Millisecond, PollInterval: 2 * time.Millisecond, Now: time.Now}}
	}
	for _, tc := range cases {
		b := &nonceRecoveryBackend{sendErr: tc.err}
		_, _, err := mkRunner(b).sendInternal(context.Background(), testRegistry, nil, 21000, "demo", true)
		if tc.wantHit {
			if !errors.Is(err, errNonceExhausted) {
				t.Errorf("%s: want exhausted after retries, got %v (attempts=%d)", tc.name, err, len(b.attemptHashes))
			}
			if len(b.attemptHashes) < 2 {
				t.Errorf("%s: want >=2 attempts, got %d", tc.name, len(b.attemptHashes))
			}
		} else {
			if errors.Is(err, errNonceExhausted) {
				t.Errorf("%s: must not enter retry path, got %v", tc.name, err)
			}
			if len(b.attemptHashes) != 1 {
				t.Errorf("%s: want exactly 1 attempt, got %d", tc.name, len(b.attemptHashes))
			}
		}
	}
	// Opt-in off: even the exact typed rejection is single-attempt.
	b := &nonceRecoveryBackend{sendErr: &rpcErrorBody{Code: -32000, Message: besuNonceTooDistantMessage}}
	if _, _, err := mkRunner(b).sendInternal(context.Background(), testRegistry, nil, 21000, "demo", false); err == nil || len(b.attemptHashes) != 1 {
		t.Errorf("retry disabled: attempts=%d err=%v want 1 attempt", len(b.attemptHashes), err)
	}
}

type budgetBackend struct {
	nonceRecoveryBackend
	estimateDeadline time.Time
	sendDeadline     time.Time
	haveEstimate     bool
	haveSend         bool
}

func (b *budgetBackend) EstimateGas(ctx context.Context, call ethereum.CallMsg) (uint64, error) {
	b.estimateDeadline, b.haveEstimate = ctx.Deadline()
	select {
	case <-ctx.Done():
		return 0, ctx.Err()
	case <-time.After(75 * time.Millisecond):
		return 21000, nil
	}
}

func (b *budgetBackend) SendTransaction(ctx context.Context, tx *types.Transaction) error {
	b.sendDeadline, b.haveSend = ctx.Deadline()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(75 * time.Millisecond):
		return nil
	}
}

func TestSendUsesSingleSubmitDeadline(t *testing.T) {
	key := common.DeployerKey(9)
	b := &budgetBackend{}
	r := &runner{backend: b, chainID: big.NewInt(99), owner: crypto.PubkeyToAddress(key.PublicKey),
		cfg: Config{Now: time.Now, OwnerKey: key, SubmitTimeout: 120 * time.Millisecond, DrainTimeout: 3 * time.Second, GasPolicy: GasPolicyAuto, PollInterval: 2 * time.Millisecond}}
	start := time.Now()
	_, _, err := r.send(context.Background(), testRegistry, nil, 21000, "demo")
	elapsed := time.Since(start)
	if err == nil {
		t.Fatalf("estimate 75ms + send 75ms under one 120ms submit budget must fail, got success after %v", elapsed)
	}
	if !b.haveEstimate || !b.haveSend {
		t.Fatalf("deadlines not captured: estimate=%v send=%v", b.haveEstimate, b.haveSend)
	}
	if !b.estimateDeadline.Equal(b.sendDeadline) {
		t.Fatalf("send must reuse the estimation deadline context: estimate=%v send=%v", b.estimateDeadline, b.sendDeadline)
	}
}

func TestWarmupExhaustionReapsWithinOneBudget(t *testing.T) {
	fx := buildFixture(t)
	cfg := testConfig(fx, t.TempDir(), false, GasPolicyZero, 3*time.Second)
	cfg.SubmitTimeout = 150 * time.Millisecond
	cfg.PollInterval = 5 * time.Millisecond
	cfg.RetryNonceTooDistantWarmup = true
	cfg.normalize()
	backend := &nonceRecoveryBackend{sendErr: &rpcErrorBody{Code: -32000, Message: besuNonceTooDistantMessage}}
	r := &runner{backend: backend, chainID: cfg.ChainID, cfg: cfg, owner: crypto.PubkeyToAddress(cfg.OwnerKey.PublicKey)}
	actions := []common.TraceAction{fx.warmup[0], fx.timed[1], fx.timed[3]}
	start := time.Now()
	_, err := r.runWarmup(context.Background(), actions)
	elapsed := time.Since(start)
	if err == nil {
		t.Fatal("persistent exact rejection must fail warmup")
	}
	if elapsed > 400*time.Millisecond {
		t.Fatalf("3 queued actions took %v; want roughly one 150ms budget, not the sum", elapsed)
	}
	msg := err.Error()
	if !strings.Contains(msg, "cause=nonce_too_distant_exhausted") || !strings.Contains(msg, "rpc_code=-32000") || !strings.Contains(msg, "operation=send_tx") {
		t.Fatalf("originating diagnostic must lead, got: %s", msg)
	}
	found := false
	for _, a := range actions {
		found = found || strings.Contains(msg, a.ActionID)
	}
	if !found {
		t.Fatalf("diagnostic must carry an originating action ID, got: %s", msg)
	}
	if strings.Contains(msg, besuNonceTooDistantMessage) {
		t.Fatalf("diagnostic must not embed the remote message, got: %s", msg)
	}
	if r.nonce != 0 {
		t.Fatalf("no submission was accepted; local nonce=%d want 0", r.nonce)
	}
}

// sendGate intercepts eth_sendRawTransaction / eth_estimateGas on the real
// HTTP backend path, mirroring node responses byte-for-byte.
type sendGate struct {
	mu            sync.Mutex
	active        bool
	rejectLeft    int
	rejectMode    string
	estimate502   bool
	attemptHashes []string
	attemptAtMs   []int64
}

func (g *sendGate) wrap(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		body, _ := io.ReadAll(req.Body)
		req.Body = io.NopCloser(bytes.NewReader(body))
		var rpcReq rpcRequest
		if err := json.Unmarshal(body, &rpcReq); err != nil {
			next.ServeHTTP(w, req)
			return
		}
		g.mu.Lock()
		active := g.active
		g.mu.Unlock()
		if !active {
			next.ServeHTTP(w, req)
			return
		}
		if req.Method == http.MethodPost && rpcReq.Method == "eth_estimateGas" && g.estimate502 {
			http.Error(w, "synthetic-marker-credential", http.StatusBadGateway)
			return
		}
		if rpcReq.Method != "eth_sendRawTransaction" {
			next.ServeHTTP(w, req)
			return
		}
		var rawHex string
		_ = json.Unmarshal(rpcReq.Params[0], &rawHex)
		raw, _ := hexutil.Decode(rawHex)
		var tx types.Transaction
		_ = tx.UnmarshalBinary(raw)
		g.mu.Lock()
		g.attemptHashes = append(g.attemptHashes, tx.Hash().Hex())
		g.attemptAtMs = append(g.attemptAtMs, time.Now().UnixMilli())
		if g.rejectLeft > 0 {
			g.rejectLeft--
			mode := g.rejectMode
			g.mu.Unlock()
			switch mode {
			case "http502":
				http.Error(w, "upstream synthetic-marker timeout; earlier: "+besuNonceTooDistantMessage, http.StatusBadGateway)
			case "wrongcode":
				fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%d,"error":{"code":-32603,"message":%q}}`, rpcReq.ID, besuNonceTooDistantMessage)
			case "dataonly":
				fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%d,"error":{"code":-32603,"message":"internal error","data":%q}}`, rpcReq.ID, besuNonceTooDistantMessage)
			case "diffmsg":
				fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%d,"error":{"code":-32000,"message":"synthetic different node error"}}`, rpcReq.ID)
			default: // exact
				fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%d,"error":{"code":-32000,"message":%q}}`, rpcReq.ID, besuNonceTooDistantMessage)
			}
			return
		}
		g.mu.Unlock()
		next.ServeHTTP(w, req)
	})
}

func (g *sendGate) snapshot() ([]string, []int64) {
	g.mu.Lock()
	defer g.mu.Unlock()
	return append([]string(nil), g.attemptHashes...), append([]int64(nil), g.attemptAtMs...)
}

func gatedRun(t *testing.T, fx *testFixture, gate *sendGate) (*mockChain, string) {
	t.Helper()
	mock := newMockChain(fx)
	server := httptest.NewServer(gate.wrap(mock.handler()))
	t.Cleanup(server.Close)
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyZero, 3*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	gate.mu.Lock()
	gate.active = true
	gate.mu.Unlock()
	return mock, server.URL
}

func TestWarmupExactTypedRejectionRetriesSameEnvelopeHTTP(t *testing.T) {
	fx := buildFixture(t)
	gate := &sendGate{rejectLeft: 2, rejectMode: "exact"}
	mock, url := gatedRun(t, fx, gate)
	outDir := filepath.Join(t.TempDir(), "run")
	cfg := testConfig(fx, outDir, false, GasPolicyZero, 3*time.Second)
	cfg.RetryNonceTooDistantWarmup = true
	cfg.PollInterval = 2 * time.Millisecond
	cfg.SubmitTimeout = 5 * time.Second
	if err := Run(context.Background(), cfg, NewHTTPBackend(url)); err != nil {
		t.Fatalf("warmup must ride out exact typed rejections: %v", err)
	}
	attempts, _ := gate.snapshot()
	if len(attempts) < 3 || attempts[0] != attempts[1] || attempts[1] != attempts[2] {
		t.Fatalf("first warmup tx attempts must be the identical envelope, got %v", attempts)
	}
	byNonce := map[uint64]string{}
	for _, s := range mock.sendsSnapshot() {
		if prev, dup := byNonce[s.tx.Nonce()]; dup && prev != s.tx.Hash().Hex() {
			t.Fatalf("nonce %d carried two distinct envelopes %s and %s", s.tx.Nonce(), prev, s.tx.Hash().Hex())
		}
		byNonce[s.tx.Nonce()] = s.tx.Hash().Hex()
	}
	if _, err := os.Stat(filepath.Join(outDir, "trace-start.json")); err != nil {
		t.Fatalf("trace-start must exist after successful warmup: %v", err)
	}
}

func TestWarmupNonExactRejectionsNeverRetryHTTP(t *testing.T) {
	for _, mode := range []string{"http502", "wrongcode", "dataonly", "diffmsg"} {
		t.Run(mode, func(t *testing.T) {
			fx := buildFixture(t)
			gate := &sendGate{rejectLeft: 10, rejectMode: mode}
			_, url := gatedRun(t, fx, gate)
			outDir := filepath.Join(t.TempDir(), "run")
			cfg := testConfig(fx, outDir, false, GasPolicyZero, 3*time.Second)
			cfg.RetryNonceTooDistantWarmup = true
			cfg.PollInterval = 2 * time.Millisecond
			err := Run(context.Background(), cfg, NewHTTPBackend(url))
			if err == nil {
				t.Fatalf("%s: warmup must fail on a non-exact rejection", mode)
			}
			attempts, _ := gate.snapshot()
			if len(attempts) != 1 {
				t.Fatalf("%s: want exactly 1 send attempt, got %d (%v)", mode, len(attempts), attempts)
			}
			msg := err.Error()
			if strings.Contains(msg, "synthetic") || strings.Contains(msg, besuNonceTooDistantMessage) || strings.Contains(msg, "upstream") {
				t.Fatalf("%s: diagnostic leaked remote text: %s", mode, msg)
			}
			if !strings.Contains(msg, "operation=send_tx") {
				t.Fatalf("%s: diagnostic must carry safe operation, got: %s", mode, msg)
			}
			wantCode := map[string]string{"wrongcode": "rpc_code=-32603", "dataonly": "rpc_code=-32603", "diffmsg": "rpc_code=-32000"}[mode]
			if wantCode != "" && !strings.Contains(msg, wantCode) {
				t.Fatalf("%s: diagnostic must carry %s, got: %s", mode, wantCode, msg)
			}
			if _, statErr := os.Stat(filepath.Join(outDir, "trace-start.json")); !os.IsNotExist(statErr) {
				t.Fatalf("%s: trace-start must not exist", mode)
			}
		})
	}
}

func TestWarmupUnsafeEstimateBodyNeverLeaks(t *testing.T) {
	fx := buildFixture(t)
	gate := &sendGate{estimate502: true}
	_, url := gatedRun(t, fx, gate)
	cfg := testConfig(fx, filepath.Join(t.TempDir(), "run"), false, GasPolicyZero, 3*time.Second)
	cfg.RetryNonceTooDistantWarmup = true
	err := Run(context.Background(), cfg, NewHTTPBackend(url))
	if err == nil {
		t.Fatal("estimate 502 must fail warmup")
	}
	msg := err.Error()
	if strings.Contains(msg, "synthetic-marker") {
		t.Fatalf("diagnostic leaked the estimate response body: %s", msg)
	}
	if !strings.Contains(msg, "operation=estimate_gas") {
		t.Fatalf("diagnostic must carry operation=estimate_gas, got: %s", msg)
	}
	attempts, _ := gate.snapshot()
	if len(attempts) != 0 {
		t.Fatalf("no send attempt may follow a failed estimate, got %d", len(attempts))
	}
}

func TestTimedExactRejectionSingleAttemptUnchanged(t *testing.T) {
	fx := buildFixture(t)
	gate := &sendGate{rejectLeft: 5, rejectMode: "exact"}
	_, url := gatedRun(t, fx, gate)
	cfg := testConfig(fx, t.TempDir(), false, GasPolicyZero, 3*time.Second)
	cfg.RetryNonceTooDistantWarmup = true // warmup opt-in must not affect timed
	cfg.normalize()
	backend := NewHTTPBackend(url)
	r := &runner{cfg: cfg, backend: backend, chainID: cfg.ChainID, owner: crypto.PubkeyToAddress(cfg.OwnerKey.PublicKey)}
	a := fx.timed[1]
	a.ScheduledOffsetMs = 0
	reg := newOutcomeRegistry([]common.TraceAction{a})
	now := r.nowMs()
	r.runTimedAction(context.Background(), reg, a, now, now+1000, nil)
	attempts, attemptAts := gate.snapshot()
	if len(attempts) != 1 {
		t.Fatalf("timed send must be attempted exactly once, got %d", len(attempts))
	}
	ev := reg.slots[a.ActionID].event
	if ev.Status != StatusError || ev.ErrorCode != ErrorSubmit {
		t.Fatalf("timed event=%+v want error/submit_error", ev)
	}
	if ev.SubmitTsMs > attemptAts[0] || attemptAts[0]-ev.SubmitTsMs > 100 {
		t.Fatalf("timed submit_ts must be the single attempt time: event=%d attempt=%d", ev.SubmitTsMs, attemptAts[0])
	}
}

func TestWarmupDeterministicRejectSafeDetail(t *testing.T) {
	fx := buildFixture(t)
	mock := newMockChain(fx)
	server := httptest.NewServer(mock.handler())
	defer server.Close()
	backend := NewHTTPBackend(server.URL)
	if err := Run(context.Background(), testConfig(fx, filepath.Join(t.TempDir(), "boot"), true, GasPolicyZero, 3*time.Second), backend); err != nil {
		t.Fatal(err)
	}
	a := flipSig(fx.warmup[0])
	cfg := testConfig(fx, t.TempDir(), false, GasPolicyZero, 3*time.Second)
	cfg.RetryNonceTooDistantWarmup = true
	cfg.normalize()
	r := &runner{cfg: cfg, backend: backend, chainID: cfg.ChainID, owner: crypto.PubkeyToAddress(cfg.OwnerKey.PublicKey)}
	_, err := r.runWarmup(context.Background(), []common.TraceAction{a})
	if err == nil {
		t.Fatal("bad-signature warmup must fail")
	}
	msg := err.Error()
	for _, want := range []string{a.ActionID, "operation=contract_reject", "reject_reason=3", `"rejected"`} {
		if !strings.Contains(msg, want) {
			t.Fatalf("deterministic reject diagnostic must surface %q, got: %s", want, msg)
		}
	}
}
