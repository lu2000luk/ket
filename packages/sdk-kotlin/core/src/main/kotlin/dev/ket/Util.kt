package dev.ket

import dev.ket.wire.uuidBytes
import java.io.ByteArrayOutputStream
import java.math.BigInteger
import java.net.URLDecoder
import java.security.SecureRandom
import java.text.SimpleDateFormat
import java.util.Date
import java.util.IdentityHashMap
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

internal const val DAY = 86_400_000L
internal const val HOUR = 3_600_000L
internal const val MAX_SAFE = 9007199254740991L

private val RNG = SecureRandom()
private const val HEX = "0123456789abcdef"

private fun hex(b: ByteArray): String {
    val sb = StringBuilder(b.size * 2)
    for (x in b) sb.append(HEX[(x.toInt() shr 4) and 15]).append(HEX[x.toInt() and 15])
    return sb.toString()
}

private fun dashed(h: String) = "${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}"

/** UUIDv7: 48-bit ms timestamp, then random bits. */
internal fun uuidv7(ms: Long): String {
    val b = ByteArray(16)
    RNG.nextBytes(b)
    for (i in 0..5) b[i] = (ms ushr (8 * (5 - i))).toByte()
    b[6] = (0x70 or (b[6].toInt() and 0x0f)).toByte()
    b[8] = (0x80 or (b[8].toInt() and 0x3f)).toByte()
    return dashed(hex(b))
}

/** `anon_` + 32 random hex chars. */
internal fun newAnonymousId(): String = ByteArray(16).let {
    RNG.nextBytes(it)
    "anon_" + hex(it)
}

private const val B32 = "0123456789abcdefghjkmnpqrstvwxyz"

/** Display form of a session uuid: `ses_` + 26 Crockford base32 chars (02 §2.1). */
internal fun sesForm(uuid: String): String {
    var n = BigInteger(uuid.replace("-", ""), 16)
    val out = CharArray(26)
    val mask = BigInteger.valueOf(31)
    for (i in 25 downTo 0) {
        out[i] = B32[n.and(mask).toInt()]
        n = n.shiftRight(5)
    }
    return "ses_" + String(out)
}

/** SPEC.md §8: the uuid the server derives for event [index] of batch [batchId]. */
internal fun deriveUuid(ts: Long, batchId: String, index: Int): String {
    val u = uuidBytes(batchId)
    for (i in 0..5) u[i] = (ts ushr (8 * (5 - i))).toByte()
    u[6] = (0x70 or (u[6].toInt() and 0x0f)).toByte()
    u[8] = (0x80 or (u[8].toInt() and 0x3f)).toByte()
    for (i in 0..6) u[9 + i] = (u[9 + i].toInt() xor ((index.toLong() ushr (8 * (6 - i))).toInt() and 0xff)).toByte()
    return dashed(hex(u))
}

/** FNV-1a over UTF-16 code units in base 36, as `@ket/js` names its storage. */
internal fun fnv(s: String): String {
    var h = 0x811c9dc5.toInt()
    for (c in s) h = (h xor c.code) * 0x01000193
    return (h.toLong() and 0xffffffffL).toString(36)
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

// ---- JSON -------------------------------------------------------------------------------------

/** JSON text of plain values (null, Boolean, numbers, String, UUID, Date, Map, List, Array); throws on others or a cycle. */
internal fun toJson(v: Any?): String = StringBuilder().also { json(it, v, IdentityHashMap()) }.toString()

internal fun parseJson(s: String): Any? = dev.ket.flags.Json.parse(s)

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
            c < ' ' -> sb.append("\\u%04x".format(c.code))
            c.isHighSurrogate() && i + 1 < s.length && s[i + 1].isLowSurrogate() -> {
                sb.append(c).append(s[i + 1])
                i++
            }
            // Escaped, so a lone surrogate survives storage and the encoder turns it into U+FFFD.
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

/** A JSON object parsed from [s], or null when [s] is null, corrupt or not an object. */
@Suppress("UNCHECKED_CAST")
internal fun jsonObject(s: String?): Map<String, Any?>? = try {
    s?.let { parseJson(it) as? Map<String, Any?> }
} catch (e: RuntimeException) {
    null
}

// ---- URLs and tokens ----------------------------------------------------------------------------

// 02 §3.1: params stripped from every captured URL, plus any `*token*` / `*password*` / `*secret*` key.
private val DENY = setOf("token", "code", "password", "email")
private val DENY_RE = Regex("token|password|secret", RegexOption.IGNORE_CASE)
private val ADDRESS = Regex("^\\s*(mailto|tel|sms):", RegexOption.IGNORE_CASE)

private fun denied(k: String): Boolean {
    val key = try {
        URLDecoder.decode(k, "UTF-8")
    } catch (e: IllegalArgumentException) {
        k
    }
    return key.lowercase() in DENY || DENY_RE.containsMatchIn(key)
}

/** The params without denied keys, or null when none was denied. */
private fun cleanParams(p: String): String? {
    val parts = p.split('&')
    val kept = parts.filter { !denied(it.substringBefore('=')) }
    return if (kept.size == parts.size) null else kept.joinToString("&")
}

/** Removes denylisted query and fragment params; a `mailto:` / `tel:` / `sms:` URL keeps only its scheme. */
internal fun cleanUrl(href: String): String {
    ADDRESS.find(href)?.let { return it.groupValues[1].lowercase() + ":" }
    val hashAt = href.indexOf('#')
    val noHash = if (hashAt < 0) href else href.substring(0, hashAt)
    val hash = if (hashAt < 0) null else href.substring(hashAt + 1)
    val q = noHash.indexOf('?')
    val query = if (q < 0) null else noHash.substring(q + 1)
    val cq = query?.let { cleanParams(it) }
    val ch = hash?.takeIf { '=' in it }?.let { cleanParams(it) }
    if (cq == null && ch == null) return href
    val newQ = cq ?: query
    val newH = ch ?: hash
    val base = if (q < 0) noHash else noHash.substring(0, q)
    return base + (if (newQ.isNullOrEmpty()) "" else "?$newQ") + (if (newH.isNullOrEmpty()) "" else "#$newH")
}

private fun b64url(s: String): ByteArray {
    val out = ByteArrayOutputStream()
    var buf = 0
    var bits = 0
    for (ch in s) {
        val v = when (ch) {
            in 'A'..'Z' -> ch - 'A'
            in 'a'..'z' -> ch - 'a' + 26
            in '0'..'9' -> ch - '0' + 52
            '-', '+' -> 62
            '_', '/' -> 63
            '=' -> continue
            else -> throw IllegalArgumentException("not base64")
        }
        buf = (buf shl 6) or v
        bits += 6
        if (bits >= 8) {
            bits -= 8
            out.write((buf shr bits) and 0xff)
        }
    }
    return out.toByteArray()
}

/** Epoch ms of a JWT's `exp`, or Long.MAX_VALUE when it has none or cannot be read. */
internal fun tokenExp(t: String): Long = try {
    val exp = jsonObject(String(b64url(t.split('.')[1]), Charsets.UTF_8))?.get("exp") as? Number
    exp?.let { (it.toDouble() * 1000).toLong() } ?: Long.MAX_VALUE
} catch (e: RuntimeException) {
    Long.MAX_VALUE
}
