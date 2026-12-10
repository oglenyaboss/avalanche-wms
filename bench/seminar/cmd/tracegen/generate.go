package main

import (
	"crypto/ecdsa"
	cryptosha256 "crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"bench/seminar/common"
)

type preset struct {
	Name           string
	DurationSec    int64
	GapSec         int64
	Rate           int64
	ItemsPerAction int
}

var presets = map[string]preset{
	"full":   {Name: "full", DurationSec: 180, GapSec: 60, Rate: 40, ItemsPerAction: 10},
	"smoke":  {Name: "smoke", DurationSec: 20, GapSec: 5, Rate: 40, ItemsPerAction: 10},
	"mech90": {Name: "mech90", DurationSec: 90, GapSec: 30, Rate: 40, ItemsPerAction: 10},
}

const traceEpochMs = 1760781600000

type batch struct {
	GlobalID  int
	ClassIdx  int
	ClassStep string
	ItemUUIDs [][16]byte
	ItemIDs   [][32]byte
}

type generator struct {
	seed         uint64
	p            preset
	orgID        [16]byte
	operatorKeys []*ecdsa.PrivateKey
	operatorPub  []common.PublicKey
	adminKey     *ecdsa.PrivateKey
	probeKey     *ecdsa.PrivateKey
	nextItem     int
}

func newGenerator(seed uint64, p preset) *generator {
	g := &generator{
		seed:     seed,
		p:        p,
		orgID:    common.DeterministicUUID(seed, "org/main"),
		adminKey: common.AdminKey(seed),
		probeKey: common.ProbeKey(seed),
	}
	for i := 1; i <= 4; i++ {
		key := common.OperatorKey(seed, i)
		g.operatorKeys = append(g.operatorKeys, key)
		g.operatorPub = append(g.operatorPub, publicKey(fmt.Sprintf("op-%d", i), key))
	}
	return g
}

func publicKey(label string, priv *ecdsa.PrivateKey) common.PublicKey {
	qx, qy := common.PublicCoordinates(priv)
	return common.PublicKey{
		Label: label,
		Qx:    common.Hex32(qx),
		Qy:    common.Hex32(qy),
		KeyID: common.Hex32(common.KeyID(qx, qy)),
	}
}

func (g *generator) newBatch(globalID, classIdx int, class string) batch {
	b := batch{GlobalID: globalID, ClassIdx: classIdx, ClassStep: class}
	raw := make([][32]byte, 0, g.p.ItemsPerAction)
	for i := 0; i < g.p.ItemsPerAction; i++ {
		u := common.DeterministicUUID(g.seed, fmt.Sprintf("item/%d", g.nextItem))
		g.nextItem++
		b.ItemUUIDs = append(b.ItemUUIDs, u)
		raw = append(raw, common.ItemIDForUUID(u))
	}
	b.ItemIDs = common.SortItemIDs(raw)
	return b
}

func (g *generator) detailsHash(b batch, step string, operatorID [16]byte, occurredAtMs uint64) [32]byte {
	salt := common.DeterministicSalt(g.seed, fmt.Sprintf("salt/batch-%d/%s", b.GlobalID, step))
	switch step {
	case common.ActionReceive:
		cargo := common.DeterministicUUID(g.seed, fmt.Sprintf("cargoplace/%d", b.GlobalID))
		return common.ReceiveDetailsHash(salt, cargo, operatorID, occurredAtMs)
	case common.ActionPutAway:
		bin := common.DeterministicUUID(g.seed, fmt.Sprintf("storage-bin/%d", b.GlobalID))
		return common.PutAwayDetailsHash(salt, bin, operatorID, occurredAtMs)
	case common.ActionPick:
		buffer := common.DeterministicUUID(g.seed, fmt.Sprintf("shipping-buffer/%d", b.GlobalID))
		orders := [][16]byte{
			common.DeterministicUUID(g.seed, fmt.Sprintf("order/%d/0", b.GlobalID)),
			common.DeterministicUUID(g.seed, fmt.Sprintf("order/%d/1", b.GlobalID)),
		}
		return common.PickDetailsHash(salt, buffer, orders, operatorID, occurredAtMs)
	case common.ActionShip:
		dispatch := common.DeterministicUUID(g.seed, fmt.Sprintf("dispatch/%d", b.GlobalID))
		buffer := common.DeterministicUUID(g.seed, fmt.Sprintf("shipping-buffer/%d", b.GlobalID))
		orders := [][16]byte{
			common.DeterministicUUID(g.seed, fmt.Sprintf("order/%d/0", b.GlobalID)),
			common.DeterministicUUID(g.seed, fmt.Sprintf("order/%d/1", b.GlobalID)),
		}
		return common.ShipDetailsHash(salt, dispatch, buffer, orders, operatorID, occurredAtMs)
	default:
		return [32]byte{}
	}
}

func adjustOccurred(offsetMs, warmupShiftMs int64) uint64 {
	return uint64(int64(traceEpochMs) + offsetMs + warmupShiftMs)
}

func (g *generator) makeAction(b batch, step, phase string, seq, offsetMs int64, dependsOn string, warmupShiftMs int64) (common.TraceAction, error) {
	opIdx := int(seq % int64(len(g.operatorKeys)))
	priv := g.operatorKeys[opIdx]
	qx, qy := common.PublicCoordinates(priv)
	operatorID := common.DeterministicUUID(g.seed, fmt.Sprintf("operator/op-%d", opIdx+1))
	actionID := common.DeterministicUUID(g.seed, fmt.Sprintf("wms-action/batch-%d/%s", b.GlobalID, step))
	code, _ := common.ActionTypeCode(step)
	detailsHash := g.detailsHash(b, step, operatorID, adjustOccurred(offsetMs, warmupShiftMs))
	challenge := common.Challenge(actionID, code, common.ItemsHash(b.ItemIDs), detailsHash)
	auth, err := common.SignWebAuthn(priv, challenge, common.FlagUP|common.FlagUV)
	if err != nil {
		return common.TraceAction{}, err
	}
	items := make([]string, len(b.ItemIDs))
	for i, id := range b.ItemIDs {
		items[i] = common.Hex32(id)
	}
	return common.TraceAction{
		SchemaVersion:     common.SchemaVersion,
		Phase:             phase,
		Seq:               seq,
		ActionID:          common.FormatUUID(actionID),
		ActionType:        step,
		ScheduledOffsetMs: offsetMs,
		DependsOnActionID: dependsOn,
		OrgID:             common.FormatUUID(g.orgID),
		KeyID:             common.Hex32(common.KeyID(qx, qy)),
		ItemIDs:           items,
		DetailsHash:       common.Hex32(detailsHash),
		Challenge:         common.Hex32(challenge),
		AuthenticatorData: common.HexString(auth.AuthenticatorData),
		ClientDataJSON:    auth.ClientDataJSON,
		ChallengeIndex:    auth.ChallengeIndex,
		TypeIndex:         auth.TypeIndex,
		SigR:              common.Hex32(auth.R),
		SigS:              common.Hex32(auth.S),
	}, nil
}

func (g *generator) generateActions() (warmup []common.TraceAction, timed []common.TraceAction, err error) {
	p := g.p
	totalTimed := int(p.Rate * p.DurationSec / int64(p.ItemsPerAction))
	if int64(totalTimed)*int64(p.ItemsPerAction) != p.Rate*p.DurationSec || totalTimed%4 != 0 {
		return nil, nil, fmt.Errorf("preset %s: rate*duration not divisible by actions*items", p.Name)
	}
	timedPerType := totalTimed / 4
	gapMs := p.GapSec * 1000
	warmupShiftMs := 3 * gapMs

	classes := []string{"timedReceive", "timedPutAway", "timedPick", "timedShip"}
	batchesByClass := make([][]batch, len(classes))
	globalID := 0
	for ci, class := range classes {
		for idx := 0; idx < timedPerType; idx++ {
			batchesByClass[ci] = append(batchesByClass[ci], g.newBatch(globalID, idx, class))
			globalID++
		}
	}

	var seq int64 = 0
	lastByBatch := map[int]string{}

	// Warm-up rounds: all Receives needed before timed window, then PutAways, then Picks.
	// Round r for batch classIdx j is scheduled at -(3-r)*gap - (perType-1) + j,
	// so consecutive steps of one batch differ by exactly gap and the last
	// warm-up step finishes at -gap + j - (perType-1) <= -gap.
	roundSteps := []string{common.ActionReceive, common.ActionPutAway, common.ActionPick}
	for round, step := range roundSteps {
		for ci := 1; ci < len(classes); ci++ {
			// Determine whether this class needs this round step in warm-up:
			// timedPutAway needs Receive; timedPick needs Receive+PutAway; timedShip needs all three.
			needs := false
			switch step {
			case common.ActionReceive:
				needs = ci >= 1
			case common.ActionPutAway:
				needs = ci >= 2
			case common.ActionPick:
				needs = ci >= 3
			}
			if !needs {
				continue
			}
			for _, b := range batchesByClass[ci] {
				offset := int64(-(3-round))*gapMs - int64(timedPerType-1) + int64(b.ClassIdx)
				action, err := g.makeAction(b, step, common.PhaseWarmup, seq, offset, lastByBatch[b.GlobalID], warmupShiftMs)
				if err != nil {
					return nil, nil, err
				}
				warmup = append(warmup, action)
				lastByBatch[b.GlobalID] = action.ActionID
				seq++
			}
		}
	}

	intervalMs := int64(p.ItemsPerAction) * 1000 / p.Rate
	classToStep := []string{common.ActionReceive, common.ActionPutAway, common.ActionPick, common.ActionShip}
	timedTotal := timedPerType * 4
	for k := 0; k < timedTotal; k++ {
		ci := k % 4
		idx := k / 4
		b := batchesByClass[ci][idx]
		offset := int64(k) * intervalMs
		action, err := g.makeAction(b, classToStep[ci], common.PhaseTimed, seq, offset, lastByBatch[b.GlobalID], warmupShiftMs)
		if err != nil {
			return nil, nil, err
		}
		timed = append(timed, action)
		lastByBatch[b.GlobalID] = action.ActionID
		seq++
	}
	return warmup, timed, nil
}

func (g *generator) makeKeyRegisterAction(label string, subject *ecdsa.PrivateKey) (common.KeyRegisterAction, error) {
	actionID := common.DeterministicUUID(g.seed, fmt.Sprintf("key-action/%s", label))
	qx, qy := common.PublicCoordinates(subject)
	adminQx, adminQy := common.PublicCoordinates(g.adminKey)
	detailsHash := common.KeyID(qx, qy)
	challenge := common.Challenge(actionID, common.TypeKeyRegister, common.NoItemsHash, detailsHash)
	auth, err := common.SignWebAuthn(g.adminKey, challenge, common.FlagUP|common.FlagUV)
	if err != nil {
		return common.KeyRegisterAction{}, err
	}
	return common.KeyRegisterAction{
		SchemaVersion:     common.SchemaVersion,
		ActionID:          common.FormatUUID(actionID),
		ActionType:        common.ActionKeyRegister,
		OrgID:             common.FormatUUID(g.orgID),
		SubjectLabel:      label,
		Qx:                common.Hex32(qx),
		Qy:                common.Hex32(qy),
		TargetKeyID:       common.Hex32(detailsHash),
		SignerKeyID:       common.Hex32(common.KeyID(adminQx, adminQy)),
		DetailsHash:       common.Hex32(detailsHash),
		Challenge:         common.Hex32(challenge),
		AuthenticatorData: common.HexString(auth.AuthenticatorData),
		ClientDataJSON:    auth.ClientDataJSON,
		ChallengeIndex:    auth.ChallengeIndex,
		TypeIndex:         auth.TypeIndex,
		SigR:              common.Hex32(auth.R),
		SigS:              common.Hex32(auth.S),
	}, nil
}

func (g *generator) bootstrap() (common.BootstrapFixture, error) {
	subjects := []*ecdsa.PrivateKey{}
	labels := []string{}
	for i := 1; i <= 4; i++ {
		labels = append(labels, fmt.Sprintf("op-%d", i))
		subjects = append(subjects, common.OperatorKey(g.seed, i))
	}
	labels = append(labels, "probe_op")
	subjects = append(subjects, g.probeKey)

	actions := make([]common.KeyRegisterAction, 0, len(subjects))
	for i, subject := range subjects {
		action, err := g.makeKeyRegisterAction(labels[i], subject)
		if err != nil {
			return common.BootstrapFixture{}, err
		}
		actions = append(actions, action)
	}
	probePub := publicKey("probe_op", g.probeKey)
	return common.BootstrapFixture{
		SchemaVersion:      common.SchemaVersion,
		OrgID:              common.FormatUUID(g.orgID),
		OrgName:            "Seminar Org",
		OwnerAddress:       common.OwnerAddress(g.seed),
		AdminKey:           publicKey("org_admin", g.adminKey),
		OperatorKeys:       g.operatorPub,
		ProbeKey:           probePub,
		KeyRegisterActions: actions,
	}, nil
}

func (g *generator) probeAction(label string, itemIndex int, mutate bool) (common.TraceAction, error) {
	itemUUID := common.DeterministicUUID(g.seed, fmt.Sprintf("probe/item/%s", label))
	itemID := common.ItemIDForUUID(itemUUID)
	actionID := common.DeterministicUUID(g.seed, fmt.Sprintf("probe-action/%s", label))
	operatorID := common.DeterministicUUID(g.seed, "operator/probe_op")
	salt := common.DeterministicSalt(g.seed, fmt.Sprintf("probe/salt/%s", label))
	cargo := common.DeterministicUUID(g.seed, fmt.Sprintf("probe/cargoplace/%s", label))
	detailsHash := common.ReceiveDetailsHash(salt, cargo, operatorID, traceEpochMs)
	challenge := common.Challenge(actionID, common.TypeReceive, common.ItemsHash([][32]byte{itemID}), detailsHash)
	auth, err := common.SignWebAuthn(g.probeKey, challenge, common.FlagUP|common.FlagUV)
	if err != nil {
		return common.TraceAction{}, err
	}
	r, s := auth.R, auth.S
	if mutate {
		r[0] ^= 0xff
	}
	qx, qy := common.PublicCoordinates(g.probeKey)
	_ = itemIndex
	return common.TraceAction{
		SchemaVersion:     common.SchemaVersion,
		Phase:             common.PhaseTimed,
		Seq:               0,
		ActionID:          common.FormatUUID(actionID),
		ActionType:        common.ActionReceive,
		ScheduledOffsetMs: 0,
		DependsOnActionID: "",
		OrgID:             common.FormatUUID(g.orgID),
		KeyID:             common.Hex32(common.KeyID(qx, qy)),
		ItemIDs:           []string{common.Hex32(itemID)},
		DetailsHash:       common.Hex32(detailsHash),
		Challenge:         common.Hex32(challenge),
		AuthenticatorData: common.HexString(auth.AuthenticatorData),
		ClientDataJSON:    auth.ClientDataJSON,
		ChallengeIndex:    auth.ChallengeIndex,
		TypeIndex:         auth.TypeIndex,
		SigR:              common.Hex32(r),
		SigS:              common.Hex32(s),
	}, nil
}

func (g *generator) rawVector(mutate bool) (common.RawP256Vector, error) {
	digest := cryptosha256.Sum256([]byte(fmt.Sprintf("bench/seminar/raw-probe/v1/%d", g.seed)))
	r, s, err := common.SignRFC6979LowS(g.probeKey, digest[:])
	if err != nil {
		return common.RawP256Vector{}, err
	}
	qx, qy := common.PublicCoordinates(g.probeKey)
	if mutate {
		s[31] ^= 0x01
	}
	data := make([]byte, 0, 160)
	data = append(data, digest[:]...)
	data = append(data, r[:]...)
	data = append(data, s[:]...)
	data = append(data, qx[:]...)
	data = append(data, qy[:]...)
	return common.RawP256Vector{
		Hash: common.Hex32(digest),
		R:    common.Hex32(r),
		S:    common.Hex32(s),
		Qx:   common.Hex32(qx),
		Qy:   common.Hex32(qy),
		Data: "0x" + hex.EncodeToString(data),
	}, nil
}

func (g *generator) probes() (common.ProbeFixtures, error) {
	valid, err := g.probeAction("valid", 0, false)
	if err != nil {
		return common.ProbeFixtures{}, err
	}
	invalid, err := g.probeAction("invalid", 1, true)
	if err != nil {
		return common.ProbeFixtures{}, err
	}
	rawValid, err := g.rawVector(false)
	if err != nil {
		return common.ProbeFixtures{}, err
	}
	rawInvalid, err := g.rawVector(true)
	if err != nil {
		return common.ProbeFixtures{}, err
	}
	return common.ProbeFixtures{
		SchemaVersion:  common.SchemaVersion,
		ValidReceive:   valid,
		InvalidReceive: invalid,
		RawP256Valid:   rawValid,
		RawP256Invalid: rawInvalid,
	}, nil
}

func generate(seed uint64, presetName, outDir string) error {
	p, ok := presets[presetName]
	if !ok {
		return fmt.Errorf("unknown preset %q", presetName)
	}
	g := newGenerator(seed, p)
	warmup, timed, err := g.generateActions()
	if err != nil {
		return err
	}
	bootstrap, err := g.bootstrap()
	if err != nil {
		return err
	}
	probes, err := g.probes()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return err
	}
	warmupPath := filepath.Join(outDir, "warmup.jsonl")
	tracePath := filepath.Join(outDir, "trace.jsonl")
	if err := writeJSONL(warmupPath, warmup); err != nil {
		return err
	}
	if err := writeJSONL(tracePath, timed); err != nil {
		return err
	}
	if err := writeJSONIndent(filepath.Join(outDir, "bootstrap.json"), bootstrap); err != nil {
		return err
	}
	if err := writeJSONIndent(filepath.Join(outDir, "probes.json"), probes); err != nil {
		return err
	}
	warmupSum, err := fileSHA256(warmupPath)
	if err != nil {
		return err
	}
	traceSum, err := fileSHA256(tracePath)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(outDir, "warmup.sha256"), []byte(warmupSum+"  warmup.jsonl\n"), 0o644); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(outDir, "trace.sha256"), []byte(traceSum+"  trace.jsonl\n"), 0o644); err != nil {
		return err
	}
	return nil
}

func writeJSONL(path string, actions []common.TraceAction) error {
	var buf []byte
	for _, action := range actions {
		line, err := json.Marshal(action)
		if err != nil {
			return err
		}
		buf = append(buf, line...)
		buf = append(buf, '\n')
	}
	return os.WriteFile(path, buf, 0o644)
}

func writeJSONIndent(path string, v any) error {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return os.WriteFile(path, data, 0o644)
}

func fileSHA256(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	sum := cryptosha256.Sum256(data)
	return hex.EncodeToString(sum[:]), nil
}
