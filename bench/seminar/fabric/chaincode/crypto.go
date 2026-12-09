package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"math/big"
	"strings"

	"golang.org/x/crypto/sha3"
)

const (
	flagUP byte = 0x01
	flagUV byte = 0x04
	flagBE byte = 0x08
	flagBS byte = 0x10
)

var typeHash = keccak256([]byte("avalanche-wms/SignedAction/v1"))

func keccak256(parts ...[]byte) [32]byte {
	h := sha3.NewLegacyKeccak256()
	for _, p := range parts {
		h.Write(p)
	}
	sum := h.Sum(nil)
	var out [32]byte
	copy(out[:], sum)
	return out
}

func parseUUID(s string) ([16]byte, error) {
	var out [16]byte
	clean := strings.TrimSpace(s)
	if len(clean) == 36 {
		if clean[8] != '-' || clean[13] != '-' || clean[18] != '-' || clean[23] != '-' {
			return out, fmt.Errorf("invalid uuid %q", s)
		}
		clean = clean[:8] + clean[9:13] + clean[14:18] + clean[19:23] + clean[24:]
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

func parseHexBytes(s string) ([]byte, error) {
	clean := strings.TrimPrefix(strings.TrimSpace(s), "0x")
	clean = strings.TrimPrefix(clean, "0X")
	if len(clean)%2 != 0 {
		return nil, fmt.Errorf("odd hex length %q", s)
	}
	return hex.DecodeString(clean)
}

func parseHex32(s string) ([32]byte, error) {
	var out [32]byte
	b, err := parseHexBytes(s)
	if err != nil {
		return out, err
	}
	if len(b) != 32 {
		return out, fmt.Errorf("want 32 bytes, got %d from %q", len(b), s)
	}
	copy(out[:], b)
	return out, nil
}

func hex32(v [32]byte) string { return "0x" + hex.EncodeToString(v[:]) }

func normalizeHex32(s string) (string, [32]byte, error) {
	v, err := parseHex32(s)
	return hex32(v), v, err
}

// challengeFor mirrors SignedAction.challenge: keccak256(abi.encode(TYPEHASH,
// actionId, actionType, itemsHash, detailsHash)) where bytes16/uint8 are
// left-padded/right-padded words exactly as in bench/seminar/common.Challenge.
func challengeFor(actionID [16]byte, actionType uint8, itemsHash, detailsHash [32]byte) [32]byte {
	var id [32]byte
	copy(id[:16], actionID[:])
	var typ [32]byte
	typ[31] = actionType
	return keccak256(typeHash[:], id[:], typ[:], itemsHash[:], detailsHash[:])
}

func itemsHashOf(items [][32]byte) [32]byte {
	buf := make([]byte, 0, 32*len(items))
	for _, id := range items {
		buf = append(buf, id[:]...)
	}
	return keccak256(buf)
}

func keyIDOf(qx, qy [32]byte) [32]byte { return keccak256(qx[:], qy[:]) }

// verifyWebAuthn mirrors bench/seminar/common.VerifyWebAuthn and
// WebAuthn.sol verify(..., requireUV=true): UP+UV required, BS without BE
// rejected, challenge/type indexes checked against clientDataJSON, P-256
// signature over sha256(authData || sha256(clientDataJSON)), low-s enforced.
func verifyWebAuthn(authData []byte, clientDataJSON string, challengeIndex, typeIndex int, r, s [32]byte, challenge, qx, qy [32]byte) error {
	if typeIndex < 0 || typeIndex > len(clientDataJSON) ||
		!strings.HasPrefix(clientDataJSON[typeIndex:], `"type":"webauthn.get"`) {
		return fmt.Errorf("clientDataJSON lacks type at typeIndex %d", typeIndex)
	}
	want := `"challenge":"` + base64.RawURLEncoding.EncodeToString(challenge[:]) + `"`
	if challengeIndex < 0 || challengeIndex > len(clientDataJSON) ||
		!strings.HasPrefix(clientDataJSON[challengeIndex:], want) {
		return fmt.Errorf("clientDataJSON lacks challenge at challengeIndex %d", challengeIndex)
	}
	if len(authData) <= 36 {
		return fmt.Errorf("authenticatorData too short")
	}
	flags := authData[32]
	if flags&flagUP == 0 {
		return fmt.Errorf("user presence flag missing")
	}
	if flags&flagUV == 0 {
		return fmt.Errorf("user verification flag missing")
	}
	if flags&flagBS != 0 && flags&flagBE == 0 {
		return fmt.Errorf("backed up flag without backup eligible")
	}
	pub := &ecdsa.PublicKey{
		Curve: elliptic.P256(),
		X:     new(big.Int).SetBytes(qx[:]),
		Y:     new(big.Int).SetBytes(qy[:]),
	}
	if !pub.Curve.IsOnCurve(pub.X, pub.Y) {
		return fmt.Errorf("public key not on curve")
	}
	sVal := new(big.Int).SetBytes(s[:])
	if sVal.Cmp(new(big.Int).Rsh(pub.Curve.Params().N, 1)) > 0 {
		return fmt.Errorf("high-s signature")
	}
	clientHash := sha256.Sum256([]byte(clientDataJSON))
	h := sha256.New()
	h.Write(authData)
	h.Write(clientHash[:])
	digest := h.Sum(nil)
	if !ecdsa.Verify(pub, digest, new(big.Int).SetBytes(r[:]), sVal) {
		return fmt.Errorf("signature does not verify")
	}
	return nil
}
