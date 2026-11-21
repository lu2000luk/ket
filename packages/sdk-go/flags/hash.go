// Package flags is the Ket flag evaluator (docs/plan/05-flags-targeting-marketing.md §3–§4): the bucketing hash,
// SemVer, the KIR interpreter and the §4.4 evaluation algorithm, proven by packages/flag-vectors. KEX is compiled
// on the server; SDKs only evaluate KIR. Values are JSON-shaped: nil, bool, float64, string, []any and
// map[string]any (decode payloads and contexts with Decode).
package flags

import (
	"encoding/binary"
	"math/bits"
)

// Murmur3 is MurmurHash3 x86_32 with seed 0 (05 §4.1).
func Murmur3(data []byte) uint32 {
	const c1, c2 = 0xcc9e2d51, 0x1b873593
	var h uint32
	n := len(data) &^ 3
	for i := 0; i < n; i += 4 {
		k := binary.LittleEndian.Uint32(data[i:])
		h ^= bits.RotateLeft32(k*c1, 15) * c2
		h = bits.RotateLeft32(h, 13)*5 + 0xe6546b64
	}
	var k uint32
	switch len(data) & 3 {
	case 3:
		k |= uint32(data[n+2]) << 16
		fallthrough
	case 2:
		k |= uint32(data[n+1]) << 8
		fallthrough
	case 1:
		k |= uint32(data[n])
		h ^= bits.RotateLeft32(k*c1, 15) * c2
	}
	h ^= uint32(len(data))
	h ^= h >> 16
	h *= 0x85ebca6b
	h ^= h >> 13
	h *= 0xc2b2ae35
	h ^= h >> 16
	return h
}

// Bucket is floor(murmur3("ket1.<salt>.<purpose>.<unit>") * 100000 / 2^32), 0..99999. Purpose "r" is rollout,
// "v" variant, "l" layer, "b" the KIR bucket().
func Bucket(salt, purpose, unit string) int {
	return int(uint64(Murmur3([]byte("ket1."+salt+"."+purpose+"."+unit))) * 100000 >> 32)
}
