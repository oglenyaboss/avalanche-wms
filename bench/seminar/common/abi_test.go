package common

import (
	"bytes"
	"encoding/binary"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
)

func TestEmbeddedABIByteIdenticalToCanonical(t *testing.T) {
	root := filepath.Join("..", "..", "..")
	for name, embedded := range map[string][]byte{
		"SignedMappingWMS.abi.json":   WMSABIJSON,
		"ConsortiumRegistry.abi.json": RegistryABIJSON,
	} {
		canonical, err := os.ReadFile(filepath.Join(root, "ledger-adapter", "internal", "chain", name))
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(embedded, canonical) {
			t.Fatalf("%s differs from canonical ledger-adapter ABI", name)
		}
	}
}

func selector(sig string) []byte {
	h := crypto.Keccak256([]byte(sig))
	return h[:4]
}

func TestABIFunctionSelectors(t *testing.T) {
	var actionID [16]byte
	copy(actionID[:], []byte("selector-test-01"))
	var qx, qy [32]byte
	qx[0], qy[0] = 1, 2

	warehouse, err := PackApplyActions([]WarehouseAction{{
		ActionId: actionID, ActionType: 1,
		ItemIds:     []*big.Int{big.NewInt(7)},
		DetailsHash: qx, KeyId: qy,
		Auth: WebAuthnAuthTuple{R: qx, S: qy, ChallengeIndex: big.NewInt(23), TypeIndex: big.NewInt(1), AuthenticatorData: []byte{1, 2, 3}, ClientDataJSON: "{}"},
	}})
	if err != nil {
		t.Fatal(err)
	}
	wantWMS := "applyActions((bytes16,uint8,uint256[],bytes32,bytes32,(bytes32,bytes32,uint256,uint256,bytes,string))[])"
	if !bytes.Equal(warehouse[:4], selector(wantWMS)) {
		t.Fatalf("applyActions selector %x want %x", warehouse[:4], selector(wantWMS))
	}

	keyActions, err := PackApplyKeyActions([]KeyAction{{
		ActionId: actionID, ActionType: 5, Qx: qx, Qy: qy, SignerKeyId: qx,
		Auth: WebAuthnAuthTuple{R: qx, S: qy, ChallengeIndex: big.NewInt(23), TypeIndex: big.NewInt(1), AuthenticatorData: []byte{1}, ClientDataJSON: "{}"},
	}})
	if err != nil {
		t.Fatal(err)
	}
	wantKey := "applyKeyActions((bytes16,uint8,bytes32,bytes32,bytes32,(bytes32,bytes32,uint256,uint256,bytes,string))[])"
	if !bytes.Equal(keyActions[:4], selector(wantKey)) {
		t.Fatalf("applyKeyActions selector %x want %x", keyActions[:4], selector(wantKey))
	}

	reg, err := PackRegisterOrganization(actionID, "Seminar Org", qx, qy)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(reg[:4], selector("registerOrganization(bytes16,string,bytes32,bytes32)")) {
		t.Fatalf("registerOrganization selector %x", reg[:4])
	}

	getKey, err := PackGetKey(qx)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(getKey[:4], selector("getKey(bytes32)")) {
		t.Fatalf("getKey selector %x", getKey[:4])
	}
}

func wordUint(v uint64) []byte {
	var b [32]byte
	binary.BigEndian.PutUint64(b[24:], v)
	out := make([]byte, 32)
	copy(out, b[:])
	return out
}

func wordBytes16(id [16]byte) []byte {
	out := make([]byte, 32)
	copy(out[:16], id[:])
	return out
}

func topicBytes16(id [16]byte) common.Hash {
	var h common.Hash
	copy(h[:16], id[:])
	return h
}

func eventTopic(sig string) common.Hash {
	return crypto.Keccak256Hash([]byte(sig))
}

func TestUnpackGetKeyRealLayout160Bytes(t *testing.T) {
	var qx, qy [32]byte
	for i := range qx {
		qx[i] = byte(i + 1)
		qy[i] = byte(200 - i)
	}
	var orgID [16]byte
	copy(orgID[:], []byte{0xde, 0xad, 0xbe, 0xef, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b})

	// Real eth_call layout for getKey's single tuple return, built by hand:
	// qx(32) | qy(32) | orgId bytes16 left-aligned word | role uint8 word | active bool word.
	data := make([]byte, 0, 160)
	data = append(data, qx[:]...)
	data = append(data, qy[:]...)
	data = append(data, wordBytes16(orgID)...)
	data = append(data, wordUint(2)...)
	data = append(data, wordUint(1)...)
	if len(data) != 160 {
		t.Fatalf("layout len=%d want 160", len(data))
	}
	got, err := UnpackGetKey(data)
	if err != nil {
		t.Fatalf("UnpackGetKey on real 160-byte response: %v", err)
	}
	if got.Qx != qx || got.Qy != qy || got.OrgId != orgID || got.Role != 2 || !got.Active {
		t.Fatalf("decoded %+v want qx/qy/org role=2 active=true", got)
	}

	unknown := make([]byte, 160)
	got, err = UnpackGetKey(unknown)
	if err != nil {
		t.Fatalf("unknown key zero tuple must decode: %v", err)
	}
	if got.Role != 0 || got.Active {
		t.Fatalf("unknown key decoded as %+v", got)
	}

	if _, err := UnpackGetKey(data[:159]); err == nil {
		t.Fatal("truncated getKey response must error")
	}
}

func TestDecodeGoldenLogs(t *testing.T) {
	wmsAddr := common.HexToAddress("0x1111111111111111111111111111111111111111")
	registryAddr := common.HexToAddress("0x2222222222222222222222222222222222222222")
	var actionID [16]byte
	copy(actionID[:], []byte{0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10})
	var keyID [32]byte
	for i := range keyID {
		keyID[i] = byte(i + 1)
	}

	// WMS ActionRejected(actionId, BadSignature=3, itemIndex=2)
	wmsReject := types.Log{
		Address: wmsAddr,
		Topics: []common.Hash{
			eventTopic("ActionRejected(bytes16,uint8,uint256)"),
			topicBytes16(actionID),
		},
		Data: append(wordUint(3), wordUint(2)...),
	}
	decoded, err := DecodeLog(wmsAddr, registryAddr, wmsReject)
	if err != nil {
		t.Fatal(err)
	}
	if decoded.Kind != "ActionRejected" || decoded.Source != "SignedMappingWMS" {
		t.Fatalf("unexpected kind/source %+v", decoded)
	}
	if decoded.ActionID != actionID {
		t.Fatalf("actionId mismatch %x", decoded.ActionID)
	}
	if decoded.Reason != RejectReasonBadSignature || RejectReasonName(decoded.Reason) != "BadSignature" {
		t.Fatalf("reason=%d want 3 BadSignature", decoded.Reason)
	}
	if decoded.ItemIndex == nil || decoded.ItemIndex.Cmp(big.NewInt(2)) != 0 {
		t.Fatalf("itemIndex=%v want 2", decoded.ItemIndex)
	}

	// Same topic from the wrong emitter must be rejected.
	wrongEmitter := wmsReject
	wrongEmitter.Address = registryAddr
	if _, err := DecodeLog(wmsAddr, registryAddr, wrongEmitter); err == nil || !strings.Contains(err.Error(), "wrong emitter") {
		t.Fatalf("wrong emitter must fail, got %v", err)
	}
	foreign := wmsReject
	foreign.Address = common.HexToAddress("0x3333333333333333333333333333333333333333")
	if _, err := DecodeLog(wmsAddr, registryAddr, foreign); err == nil {
		t.Fatal("foreign emitter must fail")
	}

	// Registry ActionRejected(actionId, reason) — no itemIndex.
	registryReject := types.Log{
		Address: registryAddr,
		Topics: []common.Hash{
			eventTopic("ActionRejected(bytes16,uint8)"),
			topicBytes16(actionID),
		},
		Data: wordUint(5),
	}
	decoded, err = DecodeLog(wmsAddr, registryAddr, registryReject)
	if err != nil {
		t.Fatal(err)
	}
	if decoded.Kind != "ActionRejected" || decoded.Source != "ConsortiumRegistry" || decoded.Reason != 5 || decoded.ItemIndex != nil {
		t.Fatalf("registry reject decoded incorrectly: %+v", decoded)
	}

	// WMS ActionApplied
	applied := types.Log{
		Address: wmsAddr,
		Topics: []common.Hash{
			eventTopic("ActionApplied(bytes16,bytes32,bytes16,uint8,bytes32,uint256)"),
			topicBytes16(actionID),
			common.Hash(keyID),
			topicBytes16(actionID),
		},
		Data: append(append(wordUint(1), keyID[:]...), wordUint(10)...),
	}
	decoded, err = DecodeLog(wmsAddr, registryAddr, applied)
	if err != nil {
		t.Fatal(err)
	}
	if decoded.Kind != "ActionApplied" || decoded.ActionType != 1 || decoded.KeyID != keyID || decoded.ItemCount == nil || decoded.ItemCount.Cmp(big.NewInt(10)) != 0 {
		t.Fatalf("applied decoded incorrectly: %+v", decoded)
	}

	// Registry KeyRegistered
	registered := types.Log{
		Address: registryAddr,
		Topics: []common.Hash{
			eventTopic("KeyRegistered(bytes32,bytes16,uint8,bytes32,bytes32,bytes16)"),
			common.Hash(keyID),
			topicBytes16(actionID),
		},
		Data: append(append(append(wordUint(1), keyID[:]...), keyID[:]...), wordBytes16(actionID)...),
	}
	decoded, err = DecodeLog(wmsAddr, registryAddr, registered)
	if err != nil {
		t.Fatal(err)
	}
	if decoded.Kind != "KeyRegistered" || decoded.KeyID != keyID || decoded.Role != 1 || decoded.Qx != keyID || decoded.ActionID != actionID {
		t.Fatalf("key registered decoded incorrectly: %+v", decoded)
	}
}
