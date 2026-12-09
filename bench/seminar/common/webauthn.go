package common

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"math/big"
	"strings"
)

var ErrInvalidAssertion = errors.New("invalid assertion")

const (
	Origin = "http://localhost:5173"
	RPID   = "localhost"
)

const (
	FlagUP byte = 0x01
	FlagUV byte = 0x04
	FlagBE byte = 0x08
	FlagBS byte = 0x10
)

type WebAuthnAuth struct {
	AuthenticatorData []byte
	ClientDataJSON    string
	ChallengeIndex    int
	TypeIndex         int
	R                 [32]byte
	S                 [32]byte
}

func BuildClientDataJSON(challenge [32]byte) string {
	return `{"type":"webauthn.get","challenge":"` +
		base64.RawURLEncoding.EncodeToString(challenge[:]) +
		`","origin":"` + Origin + `","crossOrigin":false}`
}

func WebAuthnDigest(authData []byte, clientDataJSON string) []byte {
	clientHash := sha256.Sum256([]byte(clientDataJSON))
	h := sha256.New()
	h.Write(authData)
	h.Write(clientHash[:])
	return h.Sum(nil)
}

func SignWebAuthn(priv *ecdsa.PrivateKey, challenge [32]byte, flags byte) (WebAuthnAuth, error) {
	clientDataJSON := BuildClientDataJSON(challenge)
	rpHash := sha256.Sum256([]byte(RPID))
	authData := make([]byte, 0, 37)
	authData = append(authData, rpHash[:]...)
	authData = append(authData, flags)
	authData = binary.BigEndian.AppendUint32(authData, 1)

	digest := WebAuthnDigest(authData, clientDataJSON)
	r, s, err := SignRFC6979LowS(priv, digest)
	if err != nil {
		return WebAuthnAuth{}, err
	}
	return WebAuthnAuth{
		AuthenticatorData: authData,
		ClientDataJSON:    clientDataJSON,
		TypeIndex:         strings.Index(clientDataJSON, `"type":"webauthn.get"`),
		ChallengeIndex:    strings.Index(clientDataJSON, `"challenge":"`),
		R:                 r,
		S:                 s,
	}, nil
}

func VerifyWebAuthn(auth WebAuthnAuth, challenge [32]byte, qx, qy [32]byte) error {
	if auth.TypeIndex < 0 || auth.TypeIndex > len(auth.ClientDataJSON) ||
		!strings.HasPrefix(auth.ClientDataJSON[auth.TypeIndex:], `"type":"webauthn.get"`) {
		return fmt.Errorf("%w: clientDataJSON lacks type at typeIndex %d", ErrInvalidAssertion, auth.TypeIndex)
	}
	want := `"challenge":"` + base64.RawURLEncoding.EncodeToString(challenge[:]) + `"`
	if auth.ChallengeIndex < 0 || auth.ChallengeIndex > len(auth.ClientDataJSON) ||
		!strings.HasPrefix(auth.ClientDataJSON[auth.ChallengeIndex:], want) {
		return fmt.Errorf("%w: clientDataJSON lacks challenge at challengeIndex %d", ErrInvalidAssertion, auth.ChallengeIndex)
	}
	if len(auth.AuthenticatorData) <= 36 {
		return fmt.Errorf("%w: authenticatorData too short", ErrInvalidAssertion)
	}
	flags := auth.AuthenticatorData[32]
	if flags&FlagUP == 0 {
		return fmt.Errorf("%w: user presence flag missing", ErrInvalidAssertion)
	}
	if flags&FlagUV == 0 {
		return fmt.Errorf("%w: user verification flag missing", ErrInvalidAssertion)
	}
	if flags&FlagBS != 0 && flags&FlagBE == 0 {
		return fmt.Errorf("%w: backed up flag without backup eligible", ErrInvalidAssertion)
	}
	pub := &ecdsa.PublicKey{
		Curve: elliptic.P256(),
		X:     new(big.Int).SetBytes(qx[:]),
		Y:     new(big.Int).SetBytes(qy[:]),
	}
	if !pub.Curve.IsOnCurve(pub.X, pub.Y) {
		return fmt.Errorf("%w: public key not on curve", ErrInvalidAssertion)
	}
	s := new(big.Int).SetBytes(auth.S[:])
	if s.Cmp(new(big.Int).Rsh(pub.Curve.Params().N, 1)) > 0 {
		return fmt.Errorf("%w: high-s signature", ErrInvalidAssertion)
	}
	digest := WebAuthnDigest(auth.AuthenticatorData, auth.ClientDataJSON)
	if !ecdsa.Verify(pub, digest, new(big.Int).SetBytes(auth.R[:]), s) {
		return fmt.Errorf("%w: signature does not verify", ErrInvalidAssertion)
	}
	return nil
}

func RecomputeChallenge(ta TraceAction) ([32]byte, error) {
	var out [32]byte
	id, err := ParseUUID(ta.ActionID)
	if err != nil {
		return out, err
	}
	code, ok := ActionTypeCode(ta.ActionType)
	if !ok {
		return out, fmt.Errorf("unknown action type %q", ta.ActionType)
	}
	detailsHash, err := ParseHex32(ta.DetailsHash)
	if err != nil {
		return out, err
	}
	items := make([][32]byte, len(ta.ItemIDs))
	for i, s := range ta.ItemIDs {
		v, err := ParseHex32(s)
		if err != nil {
			return out, err
		}
		items[i] = v
	}
	return Challenge(id, code, ItemsHash(items), detailsHash), nil
}

func VerifyTraceAction(ta TraceAction, qx, qy [32]byte) error {
	recomputed, err := RecomputeChallenge(ta)
	if err != nil {
		return err
	}
	stored, err := ParseHex32(ta.Challenge)
	if err != nil {
		return err
	}
	if stored != recomputed {
		return fmt.Errorf("%w: challenge mismatch", ErrInvalidAssertion)
	}
	rowKeyID, err := ParseHex32(ta.KeyID)
	if err != nil {
		return err
	}
	if rowKeyID != KeyID(qx, qy) {
		return fmt.Errorf("%w: key_id mismatch", ErrInvalidAssertion)
	}
	authData, err := ParseHex(ta.AuthenticatorData)
	if err != nil {
		return err
	}
	r, err := ParseHex32(ta.SigR)
	if err != nil {
		return err
	}
	s, err := ParseHex32(ta.SigS)
	if err != nil {
		return err
	}
	auth := WebAuthnAuth{
		AuthenticatorData: authData,
		ClientDataJSON:    ta.ClientDataJSON,
		ChallengeIndex:    ta.ChallengeIndex,
		TypeIndex:         ta.TypeIndex,
		R:                 r,
		S:                 s,
	}
	return VerifyWebAuthn(auth, stored, qx, qy)
}
