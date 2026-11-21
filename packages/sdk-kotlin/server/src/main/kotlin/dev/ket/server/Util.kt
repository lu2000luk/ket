package dev.ket.server

import dev.ket.wire.uuidBytes
import java.math.BigInteger
import java.security.SecureRandom
import java.text.SimpleDateFormat
import java.util.Date
import java.util.IdentityHashMap
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

// Small helpers shared by the client and its flags. :core holds the same ones for the mobile SDK; they stay
// separate so this module carries no mobile code.

internal const val DAY = 86_400_000L
internal const val HOUR = 3_600_000L
internal const val MAX_SAFE = 9007199254740991L

private val RNG = SecureRandom()
private const val HEX = "0123456789abcdef"

private fun dashed(b: ByteArray): String {
    val sb = StringBuilder(36)
    for ((i, x) in b.withIndex()) {
        if (i == 4 || i == 6 || i == 8 || i == 10) sb.append('-')
        sb.append(HEX[(x.toInt() shr 4) and 15]).append(HEX[x.toInt() and 15])
    }
    return sb.toString()
}

/** UUIDv7: 48-bit ms timestamp, then random bits. */
internal fun uuidv7(ms: Long): String {
    val b = ByteArray(16)
    RNG.nextBytes(b)
    for (i in 0..5) b[i] = (ms ushr (8 * (5 - i))).toByte()
    b[6] = (0x70 or (b[6].toInt() and 0x0f)).toByte()
    b[8] = (0x80 or (b[8].toInt() and 0x3f)).toByte()
    return dashed(b)
}

/** SPEC.md §8: the uuid the server derives for event [index] of batch [batchId]. */
internal fun deriveUuid(ts: Long, batchId: String, index: Int): String {
    val u = uuidBytes(batchId)
    for (i in 0..5) u[i] = (ts ushr (8 * (5 - i))).toByte()
    u[6] = (0x70 or (u[6].toInt() and 0x0f)).toByte()
    u[8] = (0x80 or (u[8].toInt() and 0x3f)).toByte()
    for (i in 0..6) u[9 + i] = (u[9 + i].toInt() xor ((index.toLong() ushr (8 * (6 - i))).toInt() and 0xff)).toByte()
    return dashed(u)
}

internal fun isoUtc(ms: Long): String =
    SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }.format(Date(ms))

/** Bytes of [s] in UTF-8 without encoding it (a lone surrogate counts as its U+FFFD, 3 bytes). */
internal fun utf8Len(s: String): Int {
    var n = 0
    var i = 0
    while (i < s.length) {
        val c = s[i]
        n += when {
            c.code < 0x80 -> 1
            c.code < 0x800 -> 2
            c.isHighSurrogate() && i + 1 < s.length && s[i + 1].isLowSurrogate() -> {
                i++
                4
            }
            else -> 3
        }
        i++
    }
    return n
}

// ---- JSON ---------------------------------------------------------------------------------------

/**
 * JSON text of plain values (null, Boolean, numbers, String, UUID, Date, Map, List, Array) with the escapes of JS
 * `JSON.stringify` (the user token must be byte-identical to @ket/js); throws on other values or a cycle.
 */
internal fun toJson(v: Any?): String = StringBuilder().also { json(it, v, IdentityHashMap()) }.toString()

private fun quote(sb: StringBuilder, s: String) {
    sb.append('"')
    var i = 0
    while (i < s.length) {
        val c = s[i]
        when {
            c == '"' -> sb.append("\\\"")
            c == '\\' -> sb.append("\\\\")
            c == '\n' -> sb.append("\\n")
            c == '\r' -> sb.append("\\r")
            c == '\t' -> sb.append("\\t")
            c == '\b' -> sb.append("\\b")
            c == '\u000c' -> sb.append("\\f")
            c < ' ' -> sb.append("\\u%04x".format(c.code))
            c.isHighSurrogate() && i + 1 < s.length && s[i + 1].isLowSurrogate() -> {
                sb.append(c).append(s[i + 1])
                i++
            }
            c.isSurrogate() -> sb.append("\\u%04x".format(c.code))
            else -> sb.append(c)
        }
        i++
    }
    sb.append('"')
}

private fun json(sb: StringBuilder, v: Any?, stack: IdentityHashMap<Any, Unit>) {
    when (v) {
        null -> sb.append("null")
        is Boolean -> sb.append(v)
        is Byte, is Short, is Int, is Long, is BigInteger -> sb.append(v.toString())
        is Number -> {
            val d = if (v is Float) v.toString().toDouble() else v.toDouble()
            when {
                !d.isFinite() -> sb.append("null")
                d == Math.rint(d) && Math.abs(d) <= MAX_SAFE -> sb.append(d.toLong())
                else -> sb.append(d.toString())
            }
        }
        is String -> quote(sb, v)
        is UUID -> quote(sb, v.toString())
        is Date -> quote(sb, isoUtc(v.time))
        is Map<*, *>, is List<*>, is Array<*> -> {
            require(stack.put(v, Unit) == null) { "cyclic value" }
            if (v is Map<*, *>) {
                sb.append('{')
                var first = true
                for ((k, x) in v) {
                    if (!first) sb.append(',')
                    first = false
                    quote(sb, k.toString())
                    sb.append(':')
                    json(sb, x, stack)
                }
                sb.append('}')
            } else {
                sb.append('[')
                val items = if (v is Array<*>) v.asList() else v as List<*>
                items.forEachIndexed { i, x ->
                    if (i > 0) sb.append(',')
                    json(sb, x, stack)
                }
                sb.append(']')
            }
            stack.remove(v)
        }
        else -> throw IllegalArgumentException("not a JSON value: ${v.javaClass.name}")
    }
}

/** A JSON object parsed from [s], or null when it is corrupt or not an object. */
@Suppress("UNCHECKED_CAST")
internal fun jsonObject(s: String): Map<String, Any?>? = try {
    dev.ket.flags.Json.parse(s) as? Map<String, Any?>
} catch (e: RuntimeException) {
    null
}
