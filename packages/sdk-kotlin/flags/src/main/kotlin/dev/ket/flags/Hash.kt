// Bucketing hash (05 §4.1): MurmurHash3 x86_32, seed 0, over UTF-8; vectors in packages/flag-vectors/hash.json.
@file:JvmName("Hash")

package dev.ket.flags

private fun scramble(k: Int): Int = Integer.rotateLeft(k * -0x3361d2af, 15) * 0x1b873593

/** MurmurHash3 x86_32 of the UTF-8 bytes of [input], as an unsigned 32-bit value. */
public fun murmur3(input: String, seed: Int = 0): Long = murmur3(input.toByteArray(Charsets.UTF_8), seed)

/** MurmurHash3 x86_32 of [data], as an unsigned 32-bit value. */
public fun murmur3(data: ByteArray, seed: Int = 0): Long {
    val len = data.size
    val tail = len and 3.inv()
    var h = seed
    fun b(i: Int) = data[i].toInt() and 0xff
    var i = 0
    while (i < tail) {
        h = h xor scramble(b(i) or (b(i + 1) shl 8) or (b(i + 2) shl 16) or (b(i + 3) shl 24))
        h = Integer.rotateLeft(h, 13) * 5 + -0x19ab949c
        i += 4
    }
    val rest = len and 3
    if (rest != 0) {
        var k = b(tail)
        if (rest > 1) k = k or (b(tail + 1) shl 8)
        if (rest > 2) k = k or (b(tail + 2) shl 16)
        h = h xor scramble(k)
    }
    h = h xor len
    h = h xor (h ushr 16)
    h *= -0x7a143595
    h = h xor (h ushr 13)
    h *= -0x3d4d51cb
    h = h xor (h ushr 16)
    return h.toLong() and 0xffffffffL
}

/** [purpose]: "r" rollout, "v" variant, "l" layer, "b" KEX bucket(). Returns 0..99999. */
public fun bucket(salt: String, purpose: String, unit: String): Int =
    ((murmur3("ket1.$salt.$purpose.$unit") * 100000L) ushr 32).toInt()
