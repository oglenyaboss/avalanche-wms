package runtime

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"math/big"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"
	"golang.org/x/crypto/sha3"
)

// Owner key derivation replicates bench/seminar/common (DeployerKey /
// OwnerAddress) exactly, without importing go-ethereum: avalanchego's libevm
// fork and go-ethereum both link secp256k1 C symbols and cannot link together.

var secp256k1Order, _ = new(big.Int).SetString("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141", 16)

const ownerKeyLabel = "deployer/owner"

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

// OwnerPrivateKey returns the 32-byte secp256k1 private key for the trace seed.
func OwnerPrivateKey(seed uint64) []byte {
	d := deriveScalar(seed, ownerKeyLabel, secp256k1Order)
	out := make([]byte, 32)
	d.FillBytes(out)
	return out
}

// OwnerAddressHex returns the EVM address (0x-prefixed) for the trace seed.
func OwnerAddressHex(seed uint64) string {
	priv := secp256k1.PrivKeyFromBytes(OwnerPrivateKey(seed))
	pub := priv.PubKey().SerializeUncompressed() // 0x04 || X || Y
	legacy := sha3.NewLegacyKeccak256()
	legacy.Write(pub[1:])
	sum := legacy.Sum(nil)
	return "0x" + hex.EncodeToString(sum[len(sum)-20:])
}
