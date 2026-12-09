package common

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"math/big"
	"sort"
	"strings"

	"github.com/ethereum/go-ethereum/crypto"
)

var TypeHash = keccak256([]byte("avalanche-wms/SignedAction/v1"))

var NoItemsHash = keccak256(nil)

const (
	TypeNone        uint8 = 0
	TypeReceive     uint8 = 1
	TypePutAway     uint8 = 2
	TypePick        uint8 = 3
	TypeShip        uint8 = 4
	TypeKeyRegister uint8 = 5
	TypeKeyRevoke   uint8 = 6
)

func keccak256(parts ...[]byte) [32]byte {
	h := crypto.Keccak256(parts...)
	var out [32]byte
	copy(out[:], h)
	return out
}

func Challenge(actionID [16]byte, actionType uint8, itemsHash, detailsHash [32]byte) [32]byte {
	var id [32]byte
	copy(id[:16], actionID[:])
	var typ [32]byte
	typ[31] = actionType
	return keccak256(TypeHash[:], id[:], typ[:], itemsHash[:], detailsHash[:])
}

func FormatUUID(id [16]byte) string {
	var b strings.Builder
	b.Grow(36)
	for i, v := range id {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			b.WriteByte('-')
		}
		fmt.Fprintf(&b, "%02x", v)
	}
	return b.String()
}

func ParseUUID(s string) ([16]byte, error) {
	var out [16]byte
	clean := s
	if len(s) == 36 {
		if s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' {
			return out, fmt.Errorf("invalid uuid %q", s)
		}
		clean = s[:8] + s[9:13] + s[14:18] + s[19:23] + s[24:]
	}
	if len(clean) != 32 {
		return out, fmt.Errorf("invalid uuid %q", s)
	}
	b, err := hex.DecodeString(clean)
	if err != nil {
		return out, fmt.Errorf("invalid uuid %q: %w", s, err)
	}
	copy(out[:], b)
	return out, nil
}

func ItemID(productID string) [32]byte {
	return keccak256([]byte(productID))
}

func ItemIDForUUID(productID [16]byte) [32]byte {
	return ItemID(FormatUUID(productID))
}

func SortItemIDs(ids [][32]byte) [][32]byte {
	out := make([][32]byte, len(ids))
	copy(out, ids)
	sort.Slice(out, func(i, j int) bool { return bytes.Compare(out[i][:], out[j][:]) < 0 })
	return out
}

func ItemsHash(sorted [][32]byte) [32]byte {
	buf := make([]byte, 0, 32*len(sorted))
	for _, id := range sorted {
		buf = append(buf, id[:]...)
	}
	return keccak256(buf)
}

func entityDetailsHash(salt, entity [32]byte, operatorID [16]byte, occurredAtMs uint64) [32]byte {
	var operator [32]byte
	copy(operator[:16], operatorID[:])
	var ms [32]byte
	binary.BigEndian.PutUint64(ms[24:], occurredAtMs)
	return keccak256(salt[:], entity[:], operator[:], ms[:])
}

func ReceiveDetailsHash(salt [32]byte, cargoplaceID, operatorID [16]byte, occurredAtMs uint64) [32]byte {
	var cargo [32]byte
	copy(cargo[:16], cargoplaceID[:])
	return entityDetailsHash(salt, cargo, operatorID, occurredAtMs)
}

func PutAwayDetailsHash(salt [32]byte, storageBinID, operatorID [16]byte, occurredAtMs uint64) [32]byte {
	var bin [32]byte
	copy(bin[:16], storageBinID[:])
	return entityDetailsHash(salt, bin, operatorID, occurredAtMs)
}

func orderedListDetailsHash(salt [32]byte, entities [][16]byte, orderIDs [][16]byte, operatorID [16]byte, occurredAtMs uint64) [32]byte {
	orders := sortedUniqueIDs(orderIDs)
	var operator [32]byte
	copy(operator[:16], operatorID[:])
	var ms, offset, length [32]byte
	binary.BigEndian.PutUint64(ms[24:], occurredAtMs)
	binary.BigEndian.PutUint64(offset[24:], uint64(32*(len(entities)+4)))
	binary.BigEndian.PutUint64(length[24:], uint64(len(orders)))
	buf := make([]byte, 0, 32*(len(entities)+5+len(orders)))
	buf = append(buf, salt[:]...)
	for _, entity := range entities {
		var word [32]byte
		copy(word[:16], entity[:])
		buf = append(buf, word[:]...)
	}
	buf = append(buf, offset[:]...)
	buf = append(buf, operator[:]...)
	buf = append(buf, ms[:]...)
	buf = append(buf, length[:]...)
	for _, id := range orders {
		var word [32]byte
		copy(word[:16], id[:])
		buf = append(buf, word[:]...)
	}
	return keccak256(buf)
}

func sortedUniqueIDs(ids [][16]byte) [][16]byte {
	sorted := make([][16]byte, len(ids))
	copy(sorted, ids)
	sort.Slice(sorted, func(i, j int) bool { return bytes.Compare(sorted[i][:], sorted[j][:]) < 0 })
	out := sorted[:0]
	for i, id := range sorted {
		if i > 0 && id == sorted[i-1] {
			continue
		}
		out = append(out, id)
	}
	return out
}

func PickDetailsHash(salt [32]byte, shippingBufferBinID [16]byte, orderIDs [][16]byte, operatorID [16]byte, occurredAtMs uint64) [32]byte {
	return orderedListDetailsHash(salt, [][16]byte{shippingBufferBinID}, orderIDs, operatorID, occurredAtMs)
}

func ShipDetailsHash(salt [32]byte, dispatchID, shippingBufferBinID [16]byte, orderIDs [][16]byte, operatorID [16]byte, occurredAtMs uint64) [32]byte {
	return orderedListDetailsHash(salt, [][16]byte{dispatchID, shippingBufferBinID}, orderIDs, operatorID, occurredAtMs)
}

func KeyDetailsHash(qx, qy [32]byte) [32]byte { return keccak256(qx[:], qy[:]) }

func KeyID(qx, qy [32]byte) [32]byte { return KeyDetailsHash(qx, qy) }

func HexString(b []byte) string { return "0x" + hex.EncodeToString(b) }

func Hex32(v [32]byte) string { return HexString(v[:]) }

func Hex16(v [16]byte) string { return HexString(v[:]) }

func ParseHex(s string) ([]byte, error) {
	s = strings.TrimPrefix(s, "0x")
	s = strings.TrimPrefix(s, "0X")
	if len(s)%2 != 0 {
		return nil, fmt.Errorf("odd hex length %q", s)
	}
	return hex.DecodeString(s)
}

func ParseHex32(s string) ([32]byte, error) {
	var out [32]byte
	b, err := ParseHex(s)
	if err != nil {
		return out, err
	}
	if len(b) != 32 {
		return out, fmt.Errorf("want 32 bytes, got %d from %q", len(b), s)
	}
	copy(out[:], b)
	return out, nil
}

func DeterministicUUID(seed uint64, label string) [16]byte {
	var seedBytes [8]byte
	binary.BigEndian.PutUint64(seedBytes[:], seed)
	h := sha256.New()
	h.Write([]byte("bench/seminar/uuid/v1\x00"))
	h.Write(seedBytes[:])
	h.Write([]byte(label))
	sum := h.Sum(nil)
	var out [16]byte
	copy(out[:], sum[:16])
	out[6] = (out[6] & 0x0f) | 0x70
	out[8] = (out[8] & 0x3f) | 0x80
	return out
}

func DeterministicSalt(seed uint64, label string) [32]byte {
	var seedBytes [8]byte
	binary.BigEndian.PutUint64(seedBytes[:], seed)
	h := sha256.New()
	h.Write([]byte("bench/seminar/salt/v1\x00"))
	h.Write(seedBytes[:])
	h.Write([]byte(label))
	var out [32]byte
	h.Sum(out[:0])
	return out
}

func hkdfSHA256(seed uint64, label string, length int) []byte {
	var seedBytes [8]byte
	binary.BigEndian.PutUint64(seedBytes[:], seed)
	ikm := append([]byte("bench/seminar/seed/v1\x00"), seedBytes[:]...)

	mac := hmac.New(sha256.New, []byte("bench/seminar/v1"))
	mac.Write(ikm)
	prk := mac.Sum(nil)

	var out, t []byte
	for counter := byte(1); len(out) < length; counter++ {
		m := hmac.New(sha256.New, prk)
		m.Write(t)
		m.Write([]byte(label))
		m.Write([]byte{counter})
		t = m.Sum(nil)
		out = append(out, t...)
	}
	return out[:length]
}

func deriveScalar(seed uint64, label string, order *big.Int) *big.Int {
	for attempt := 0; ; attempt++ {
		suffix := label
		if attempt > 0 {
			suffix = fmt.Sprintf("%s#%d", label, attempt)
		}
		k := new(big.Int).SetBytes(hkdfSHA256(seed, suffix, 32))
		if k.Sign() > 0 && k.Cmp(order) < 0 {
			return k
		}
	}
}

const (
	OwnerKeyLabel    = "deployer/owner"
	AdminKeyLabel    = "org_admin"
	ProbeKeyLabel    = "probe_op"
	OperatorKeyLabel = "op-%d"
)

func DeriveP256Key(seed uint64, label string) *ecdsa.PrivateKey {
	curve := elliptic.P256()
	d := deriveScalar(seed, label, curve.Params().N)
	priv := &ecdsa.PrivateKey{PublicKey: ecdsa.PublicKey{Curve: curve}, D: d}
	priv.X, priv.Y = curve.ScalarBaseMult(d.Bytes())
	return priv
}

func DeriveSecp256k1Key(seed uint64, label string) *ecdsa.PrivateKey {
	curve := crypto.S256()
	d := deriveScalar(seed, label, curve.Params().N)
	priv := &ecdsa.PrivateKey{PublicKey: ecdsa.PublicKey{Curve: curve}, D: d}
	priv.X, priv.Y = curve.ScalarBaseMult(d.Bytes())
	return priv
}

func AdminKey(seed uint64) *ecdsa.PrivateKey { return DeriveP256Key(seed, AdminKeyLabel) }

func ProbeKey(seed uint64) *ecdsa.PrivateKey { return DeriveP256Key(seed, ProbeKeyLabel) }

func OperatorKey(seed uint64, index int) *ecdsa.PrivateKey {
	return DeriveP256Key(seed, fmt.Sprintf(OperatorKeyLabel, index))
}

func DeployerKey(seed uint64) *ecdsa.PrivateKey { return DeriveSecp256k1Key(seed, OwnerKeyLabel) }

func OwnerAddress(seed uint64) string {
	priv := DeployerKey(seed)
	return "0x" + hex.EncodeToString(secp256k1Address(priv))
}

func secp256k1Address(priv *ecdsa.PrivateKey) []byte {
	var x, y [32]byte
	priv.X.FillBytes(x[:])
	priv.Y.FillBytes(y[:])
	buf := make([]byte, 0, 64)
	buf = append(buf, x[:]...)
	buf = append(buf, y[:]...)
	h := crypto.Keccak256(buf)
	return h[len(h)-20:]
}

func PublicCoordinates(priv *ecdsa.PrivateKey) (qx, qy [32]byte) {
	priv.X.FillBytes(qx[:])
	priv.Y.FillBytes(qy[:])
	return qx, qy
}

func signRFC6979(priv *ecdsa.PrivateKey, digest []byte) (r, s *big.Int, err error) {
	if priv.D == nil || priv.Curve == nil {
		return nil, nil, fmt.Errorf("invalid private key")
	}
	params := priv.Curve.Params()
	order := params.N
	qlen := order.BitLen()
	z := bytesToIntTrunc(digest, qlen)

	xOctets := intToOctets(priv.D, order)
	hOctets := intToOctets(z, order)

	v := bytes.Repeat([]byte{0x01}, 32)
	k := bytes.Repeat([]byte{0x00}, 32)
	k = hmacSHA256(k, append(append(v, 0x00), append(xOctets, hOctets...)...))
	v = hmacSHA256(k, v)
	k = hmacSHA256(k, append(append(v, 0x01), append(xOctets, hOctets...)...))
	v = hmacSHA256(k, v)

	for {
		var t []byte
		for len(t)*8 < qlen {
			v = hmacSHA256(k, v)
			t = append(t, v...)
		}
		candidate := bytesToIntTrunc(t, qlen)
		if candidate.Sign() > 0 && candidate.Cmp(order) < 0 {
			rx, _ := priv.Curve.ScalarBaseMult(intToBytes(candidate))
			if rx != nil {
				rVal := new(big.Int).Mod(rx, order)
				if rVal.Sign() != 0 {
					sVal := new(big.Int).Mul(rVal, priv.D)
					sVal.Add(sVal, z)
					inv := new(big.Int).ModInverse(candidate, order)
					if inv != nil {
						sVal.Mul(sVal, inv)
						sVal.Mod(sVal, order)
						if sVal.Sign() != 0 {
							return rVal, sVal, nil
						}
					}
				}
			}
		}
		k = hmacSHA256(k, append(v, 0x00))
		v = hmacSHA256(k, v)
	}
}

func hmacSHA256(key, data []byte) []byte {
	m := hmac.New(sha256.New, key)
	m.Write(data)
	return m.Sum(nil)
}

func intToOctets(v *big.Int, order *big.Int) []byte {
	reduced := new(big.Int).Mod(v, order)
	rolen := (order.BitLen() + 7) / 8
	out := make([]byte, rolen)
	reduced.FillBytes(out)
	return out
}

func bytesToIntTrunc(b []byte, bitlen int) *big.Int {
	x := new(big.Int).SetBytes(b)
	excess := len(b)*8 - bitlen
	if excess > 0 {
		x.Rsh(x, uint(excess))
	}
	return x
}

func intToBytes(v *big.Int) []byte { return v.Bytes() }

func SignRFC6979LowS(priv *ecdsa.PrivateKey, digest []byte) (r, s [32]byte, err error) {
	rVal, sVal, err := signRFC6979(priv, digest)
	if err != nil {
		return r, s, err
	}
	half := new(big.Int).Rsh(priv.Curve.Params().N, 1)
	if sVal.Cmp(half) > 0 {
		sVal = new(big.Int).Sub(priv.Curve.Params().N, sVal)
	}
	rVal.FillBytes(r[:])
	sVal.FillBytes(s[:])
	return r, s, nil
}
