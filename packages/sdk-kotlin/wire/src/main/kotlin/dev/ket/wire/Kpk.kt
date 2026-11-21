@file:JvmName("Kpk")

package dev.ket.wire

import java.io.ByteArrayOutputStream
import java.math.BigDecimal
import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Date
import java.util.IdentityHashMap
import java.util.UUID
import java.util.zip.Deflater

// KPK v1 encoder (packages/wire/SPEC.md), canonical encoding of SDK_SPEC.md §3. It mirrors the
// reference encoder packages/wire/src/index.ts; the golden vectors are the conformance test.

public const val CODEC_NONE: Int = 0
public const val CODEC_DEFLATE_RAW: Int = 1
public const val CODEC_GZIP: Int = 2
public const val CODEC_ZSTD: Int = 3

/** Per-event `consent` bits (SPEC.md §7). */
public const val CONSENT_ANALYTICS: Int = 0x0001
public const val CONSENT_MARKETING: Int = 0x0002
public const val CONSENT_PERSONALIZATION: Int = 0x0004
public const val CONSENT_REPLAY: Int = 0x0008
public const val CONSENT_AI_LOGGING: Int = 0x0010
public const val CONSENT_PRESENT: Int = 0x4000
public const val CONSENT_COOKIELESS: Int = 0x8000

/**
 * A logical event in the JSON batch shape (02 §5.2). Property values may be null, Boolean, any
 * integer type, BigInteger (i64 range), Float/Double, String, UUID, Date, List, Array or Map; maps
 * keep their iteration order (use LinkedHashMap). Any other value is dropped and counted.
 */
public data class KpkEvent(
    val event: String,
    /** Epoch ms, non-negative. */
    val ts: Long,
    /** Explicit uuid (mobile SDKs set it on every event, SDK_SPEC.md §4). */
    val uuid: String? = null,
    val anonymousId: String? = null,
    val appUserId: String? = null,
    /** Canonical uuid string (no `ses_` prefix). */
    val sessionId: String? = null,
    val context: Map<String, Any?>? = null,
    /** u16 consent bitmask at capture time; 0 = no recorded state. */
    val consent: Int = 0,
    val properties: Map<String, Any?>? = null,
    val set: Map<String, Any?>? = null,
    val setOnce: Map<String, Any?>? = null,
    val unset: List<String>? = null,
    val groups: Map<String, String>? = null,
)

/** A `0x81 IDENTITY` entry: a Ket user token for an identified user in the batch. */
public data class KpkIdentity(val appUserId: String, val token: String)

public data class KpkBatch(
    val events: List<KpkEvent>,
    val identity: List<KpkIdentity> = emptyList(),
    /** `0x80 SDK_STATS`, e.g. `dropped`, `queue_len`, `retries`, `oldest_ms`, `dropped_values`. */
    val sdkStats: Map<String, Any?>? = null,
)

/** What [encodeBody] left out because it could not be represented (SDK_SPEC.md §3.2). */
public class EncodeReport {
    public var droppedValues: Int = 0
}

private const val NULL = 0x00
private const val FALSE = 0x01
private const val TRUE = 0x02
private const val INT = 0x03
private const val FLOAT = 0x04
private const val STR = 0x05
private const val INLINE = 0x06
private const val ARRAY = 0x07
private const val OBJECT = 0x08
private const val TS = 0x09
private const val UUID_TAG = 0x0a
private const val BOOL = 0x10

private const val MAX_FIELDS = 64
private const val MAX_SCHEMAS = 64
private const val MAX_DEPTH = 8
private const val INLINE_OVER = 256
private const val MAX_SAFE = 9007199254740991.0
private val UUID_RE = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
private val TS_RE = Regex("^(\\d{4})-(\\d\\d)-(\\d\\d)T(\\d\\d):(\\d\\d):(\\d\\d)\\.(\\d{3})Z$")

private typealias Out = ByteArrayOutputStream

private class N(val tag: Int, val v: Any?)

private class Unencodable : RuntimeException(null, null, false, false)

private fun Out.u8(b: Int) = write(b and 0xff)

private fun Out.uv(n: Long) {
    var x = n
    while (x and 0x7fL.inv() != 0L) {
        write(((x and 0x7f) or 0x80).toInt())
        x = x ushr 7
    }
    write(x.toInt())
}

private fun Out.uv(n: Int) = uv(n.toLong())

private fun Out.sv(n: Long) = uv((n shl 1) xor (n shr 63))

private fun Out.bytes(b: ByteArray) = write(b, 0, b.size)

private fun le64(n: Long) = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(n).array()

/** Each lone UTF-16 surrogate becomes U+FFFD (SDK_SPEC.md §3.2). */
private fun wf(s: String): String {
    var sb: StringBuilder? = null
    var i = 0
    while (i < s.length) {
        val c = s[i]
        if (c.isHighSurrogate() && i + 1 < s.length && s[i + 1].isLowSurrogate()) {
            sb?.append(c)?.append(s[i + 1])
            i += 2
            continue
        }
        if (c.isSurrogate()) {
            if (sb == null) sb = StringBuilder(s.length).append(s, 0, i)
            sb!!.append('�')
        } else {
            sb?.append(c)
        }
        i++
    }
    return sb?.toString() ?: s
}

// Proleptic Gregorian days since 1970-01-01 (no java.time: Android below API 26 lacks it).
private fun daysFromCivil(y0: Long, m: Int, d: Int): Long {
    val y = if (m <= 2) y0 - 1 else y0
    val era = Math.floorDiv(y, 400L)
    val yoe = y - era * 400
    val doy = (153 * (m + if (m > 2) -3 else 9) + 2) / 5 + d - 1
    val doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

private fun daysInMonth(y: Int, m: Int) = when (m) {
    2 -> if ((y % 4 == 0 && y % 100 != 0) || y % 400 == 0) 29 else 28
    4, 6, 9, 11 -> 30
    else -> 31
}

/** Epoch ms of a `YYYY-MM-DDTHH:MM:SS.mmmZ` string that names a real instant, else null. */
private fun parseTs(s: String): Long? {
    val g = TS_RE.matchEntire(s)?.groupValues?.drop(1)?.map { it.toInt() } ?: return null
    val (y, mo, d, h, mi) = g
    val se = g[5]
    val ms = g[6]
    if (mo !in 1..12 || d !in 1..daysInMonth(y, mo) || h > 23 || mi > 59 || se > 59) return null
    return daysFromCivil(y.toLong(), mo, d) * 86_400_000 + h * 3_600_000L + mi * 60_000L + se * 1000L + ms
}

/** `Date.prototype.toISOString` of an epoch ms value. */
private fun isoString(ms: Long): String {
    val z = Math.floorDiv(ms, 86_400_000L) + 719468
    val t = Math.floorMod(ms, 86_400_000L)
    val era = Math.floorDiv(z, 146097L)
    val doe = z - era * 146097
    val yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    val doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    val mp = (5 * doy + 2) / 153
    val d = doy - (153 * mp + 2) / 5 + 1
    val m = if (mp < 10) mp + 3 else mp - 9
    val y = yoe + era * 400 + if (m <= 2) 1 else 0
    val year = if (y in 0..9999) "%04d".format(y) else (if (y < 0) "-" else "+") + "%06d".format(Math.abs(y))
    return "%s-%02d-%02dT%02d:%02d:%02d.%03dZ".format(
        year, m, d, t / 3_600_000, t / 60_000 % 60, t / 1000 % 60, t % 1000,
    )
}

/** `Number.prototype.toString` (ECMA-262 Number::toString) of a finite double. */
internal fun jsNumber(d: Double): String {
    if (d == 0.0) return "0"
    // shortcut: assumes Double.toString is shortest round-trip (JDK 19+; older Android runtimes
    // can print extra digits in rare cases), only reached for depth-8 JSON text.
    val bd = BigDecimal(java.lang.Double.toString(Math.abs(d))).stripTrailingZeros()
    val digits = bd.unscaledValue().toString()
    val k = digits.length
    val n = k - bd.scale()
    val s = when {
        n in k..21 -> digits + "0".repeat(n - k)
        n in 1..21 -> digits.substring(0, n) + "." + digits.substring(n)
        n in -5..0 -> "0." + "0".repeat(-n) + digits
        else -> {
            val e = n - 1
            val mant = if (k == 1) digits else digits[0] + "." + digits.substring(1)
            mant + "e" + (if (e >= 0) "+" else "-") + Math.abs(e)
        }
    }
    return if (d < 0) "-$s" else s
}

private fun jsonQuote(sb: StringBuilder, s: String) {
    sb.append('"')
    var i = 0
    while (i < s.length) {
        val c = s[i]
        when {
            c == '"' -> sb.append("\\\"")
            c == '\\' -> sb.append("\\\\")
            c == '\b' -> sb.append("\\b")
            c == '\u000c' -> sb.append("\\f")
            c == '\n' -> sb.append("\\n")
            c == '\r' -> sb.append("\\r")
            c == '\t' -> sb.append("\\t")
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

private fun toDouble(n: Number): Double = if (n is Float) n.toString().toDouble() else n.toDouble()

private fun items(v: Any?): List<*> = if (v is Array<*>) v.asList() else v as List<*>

/** `JSON.stringify` of a subtree; throws [Unencodable] on a cycle or an unsupported value. */
private fun json(sb: StringBuilder, v: Any?, stack: IdentityHashMap<Any, Unit>) {
    when (v) {
        null -> sb.append("null")
        is Boolean -> sb.append(v)
        is Byte, is Short, is Int, is Long, is BigInteger -> sb.append(v.toString())
        is Number -> toDouble(v).let { sb.append(if (it.isFinite()) jsNumber(it) else "null") }
        is String -> jsonQuote(sb, v)
        is UUID -> jsonQuote(sb, v.toString())
        is Date -> jsonQuote(sb, isoString(v.time))
        is List<*>, is Array<*>, is Map<*, *> -> {
            if (stack.put(v, Unit) != null) throw Unencodable()
            if (v is Map<*, *>) {
                sb.append('{')
                var first = true
                for ((k, x) in v) {
                    if (!first) sb.append(',')
                    first = false
                    jsonQuote(sb, k.toString())
                    sb.append(':')
                    json(sb, x, stack)
                }
                sb.append('}')
            } else {
                sb.append('[')
                items(v).forEachIndexed { i, x ->
                    if (i > 0) sb.append(',')
                    json(sb, x, stack)
                }
                sb.append(']')
            }
            stack.remove(v)
        }
        else -> throw Unencodable()
    }
}

private fun stringTag(s: String): N {
    val w = wf(s)
    if (w.length == 36 && UUID_RE.matches(w)) return N(UUID_TAG, w)
    if (w.length == 24) parseTs(w)?.let { return N(TS, it) }
    if (w.length > INLINE_OVER / 3) {
        val b = w.toByteArray(Charsets.UTF_8)
        if (b.size > INLINE_OVER) return N(INLINE, b)
    }
    return N(STR, w)
}

/** The 64-bit value of an INT payload; outside i64 is a malformed event. */
private fun i64(v: Any?): Long = when (v) {
    is BigInteger -> {
        require(v.bitLength() <= 63) { "KPK int out of i64 range" }
        v.toLong()
    }
    else -> (v as Number).toLong()
}

/** The 16 network-order bytes of a uuid string (any case). */
public fun uuidBytes(s: String): ByteArray {
    val h = s.lowercase()
    require(UUID_RE.matches(h)) { "KPK: not a uuid: $s" }
    val hex = h.replace("-", "")
    return ByteArray(16) { hex.substring(2 * it, 2 * it + 2).toInt(16).toByte() }
}

private class Table<K> {
    val map = HashMap<K, Int>()
    val list = ArrayList<K>()

    fun intern(k: K): Int = map.getOrPut(k) {
        list.add(k)
        list.size - 1
    }
}

private class Encoder(private val base: Long) {
    var dropped = 0
    val strs = Table<String>()
    val uuids = Table<String>()
    val ctxs = Table<String>()
    val ctxBytes = ArrayList<ByteArray>()
    val schemas = Table<List<Any>>()
    val schemaBytes = ArrayList<ByteArray>()

    fun str(s: String) = strs.intern(wf(s))

    fun uuid(s: String) = uuids.intern(s.lowercase())

    /** A value's tag and payload under JSON.stringify semantics; null = dropped. */
    fun norm(v: Any?, depth: Int): N? = try {
        norm1(v, depth)
    } catch (e: Unencodable) {
        dropped++
        null
    }

    fun norm1(v: Any?, depth: Int): N = when (v) {
        null -> N(NULL, null)
        is Boolean -> N(if (v) TRUE else FALSE, v)
        is Byte, is Short, is Int, is Long, is BigInteger -> N(INT, v)
        is Number -> toDouble(v).let {
            when {
                !it.isFinite() -> N(NULL, null)
                // JSON.stringify cannot tell 2.0 from 2, and -0 is 0.
                it == Math.rint(it) && Math.abs(it) <= MAX_SAFE -> N(INT, it.toLong())
                else -> N(FLOAT, it)
            }
        }
        is String -> stringTag(v)
        is UUID -> N(UUID_TAG, v.toString())
        is Date -> stringTag(isoString(v.time))
        is List<*>, is Array<*>, is Map<*, *> ->
            if (depth >= MAX_DEPTH) {
                stringTag(StringBuilder().also { json(it, v, IdentityHashMap()) }.toString())
            } else {
                N(if (v is Map<*, *>) OBJECT else ARRAY, v)
            }
        else -> throw Unencodable()
    }

    fun entries(obj: Map<*, *>, depth: Int): List<Pair<String, N>> {
        val out = ArrayList<Pair<String, N>>()
        val seen = HashSet<String>()
        for ((key, value) in obj) {
            val k = wf(key.toString())
            if (k in seen) continue // two keys equal after U+FFFD replacement: the first wins
            val n = norm(value, depth) ?: continue
            seen.add(k)
            out.add(k to n)
        }
        return out
    }

    fun payload(o: Out, n: N, depth: Int) {
        val v = n.v
        when (n.tag) {
            INT -> o.sv(i64(v))
            FLOAT -> o.bytes(le64(java.lang.Double.doubleToRawLongBits(v as Double)))
            STR -> o.uv(str(v as String))
            INLINE -> {
                v as ByteArray
                o.uv(v.size)
                o.bytes(v)
            }
            ARRAY -> {
                val xs = items(v).map { norm(it, depth + 1) ?: N(NULL, null) }
                o.uv(xs.size)
                for (x in xs) {
                    o.u8(x.tag)
                    payload(o, x, depth + 1)
                }
            }
            OBJECT -> map(o, entries(v as Map<*, *>, depth + 1), depth + 1)
            TS -> o.sv(v as Long - base)
            UUID_TAG -> o.uv(uuid(v as String))
            BOOL -> o.u8(if (v as Boolean) 1 else 0)
        }
    }

    fun map(o: Out, es: List<Pair<String, N>>, depth: Int) {
        o.uv(es.size)
        for ((k, n) in es) {
            o.uv(str(k))
            o.u8(n.tag)
            payload(o, n, depth)
        }
    }

    fun optStr(o: Out, s: String?) = o.uv(if (s == null) 0 else str(s) + 1)
}

private fun section(o: Out, type: Int, payload: Out) {
    o.u8(type)
    o.uv(payload.size())
    payload.writeTo(o)
}

private fun type(n: N) = if (n.tag == TRUE || n.tag == FALSE) BOOL else n.tag

/**
 * The uncompressed KPK body (SPEC.md §4), canonical encoding (SDK_SPEC.md §3). Throws
 * IllegalArgumentException only for a malformed event (negative `ts`, a bad uuid or consent, an
 * int outside i64); a value it cannot encode is dropped and counted in [EncodeReport.droppedValues].
 */
public fun encodeBody(batch: KpkBatch, report: EncodeReport? = null): ByteArray {
    val events = batch.events
    for (e in events) {
        require(e.ts >= 0) { "KPK: bad ts" }
        require(e.consent in 0..0xffff) { "KPK: bad consent" }
    }
    val base = events.minOfOrNull { it.ts } ?: 0L
    val x = Encoder(base)

    val ev = Out()
    for (e in events) {
        val name = wf(e.event)
        val props = e.properties?.let { x.entries(it, 0) } ?: emptyList()
        var fields = ArrayList<Pair<String, N>>()
        var extra = ArrayList<Pair<String, N>>()
        for (p in props) (if (p.second.tag != NULL && fields.size < MAX_FIELDS) fields else extra).add(p)
        fun key(fs: List<Pair<String, N>>): List<Any> = listOf<Any>(name) + fs.flatMap { listOf(it.first, type(it.second)) }
        var sk = key(fields)
        if (sk !in x.schemas.map && x.schemas.list.size >= MAX_SCHEMAS) {
            fields = ArrayList()
            extra = ArrayList(props)
            sk = key(fields)
        }
        if (sk !in x.schemas.map) {
            val s = Out()
            s.uv(x.str(name))
            s.uv(fields.size)
            for ((k, n) in fields) {
                s.uv(x.str(k))
                s.u8(type(n))
            }
            x.schemaBytes.add(s.toByteArray())
        }
        val schema = x.schemas.intern(sk)

        ev.u8(
            (if (e.uuid != null) 1 else 0) or
                (if (extra.isNotEmpty()) 2 else 0) or
                (if (e.set != null) 4 else 0) or
                (if (e.setOnce != null) 8 else 0) or
                (if (e.unset != null) 16 else 0) or
                (if (e.groups != null) 32 else 0),
        )
        ev.uv(schema)
        ev.uv(e.ts - base)
        x.optStr(ev, e.anonymousId)
        x.optStr(ev, e.appUserId)
        ev.uv(if (e.sessionId == null) 0 else x.uuid(e.sessionId) + 1)
        if (e.context == null) {
            ev.u8(0)
        } else {
            val c = Out()
            x.map(c, x.entries(e.context, 0), 0)
            val cb = c.toByteArray()
            val ck = String(cb, Charsets.ISO_8859_1)
            if (ck !in x.ctxs.map) x.ctxBytes.add(cb)
            ev.uv(x.ctxs.intern(ck) + 1)
        }
        ev.u8(e.consent)
        ev.u8(e.consent shr 8)
        if (e.uuid != null) ev.uv(x.uuid(e.uuid))
        for (i in fields.indices step 8) ev.u8((1 shl minOf(fields.size - i, 8)) - 1)
        for ((_, n) in fields) x.payload(ev, N(type(n), n.v), 0)
        if (extra.isNotEmpty()) x.map(ev, extra, 0)
        e.set?.let { x.map(ev, x.entries(it, 0), 0) }
        e.setOnce?.let { x.map(ev, x.entries(it, 0), 0) }
        e.unset?.let { u ->
            ev.uv(u.size)
            for (k in u) ev.uv(x.str(k))
        }
        e.groups?.let { g ->
            ev.uv(g.size)
            for ((t, k) in g) {
                ev.uv(x.str(t))
                ev.uv(x.str(k))
            }
        }
    }

    val stats = Out()
    batch.sdkStats?.let { x.map(stats, x.entries(it, 0), 0) }
    val ids = Out()
    if (batch.identity.isNotEmpty()) {
        ids.uv(batch.identity.size)
        for ((user, token) in batch.identity) {
            ids.uv(x.str(user))
            val t = wf(token).toByteArray(Charsets.UTF_8)
            ids.uv(t.size)
            ids.bytes(t)
        }
    }

    val body = Out()
    body.bytes(le64(base))
    val s = Out()
    s.uv(x.strs.list.size)
    for (str in x.strs.list) {
        val b = str.toByteArray(Charsets.UTF_8)
        s.uv(b.size)
        s.bytes(b)
    }
    section(body, 0x01, s)
    if (x.uuids.list.isNotEmpty()) {
        val u = Out()
        u.uv(x.uuids.list.size)
        for (id in x.uuids.list) u.bytes(uuidBytes(id))
        section(body, 0x02, u)
    }
    fun list(type: Int, xs: List<ByteArray>) {
        val p = Out()
        p.uv(xs.size)
        for (b in xs) p.bytes(b)
        section(body, type, p)
    }
    if (x.ctxBytes.isNotEmpty()) list(0x03, x.ctxBytes)
    list(0x04, x.schemaBytes)
    val evs = Out()
    evs.uv(events.size)
    ev.writeTo(evs)
    section(body, 0x05, evs)
    if (batch.sdkStats != null) section(body, 0x80, stats)
    if (ids.size() > 0) section(body, 0x81, ids)
    report?.droppedValues = x.dropped
    return body.toByteArray()
}

/**
 * The frame (SPEC.md §3): header plus `data`, the body compressed with [codec] (required unless
 * the codec is 0, which always sends [body]). [eventCount] MUST equal the number of events
 * [body] was encoded from; [batchId] is a UUIDv7 kept on every retry, [sentAt] epoch ms.
 */
public fun encodeFrame(
    body: ByteArray,
    batchId: String,
    sentAt: Long,
    eventCount: Int,
    codec: Int = CODEC_NONE,
    data: ByteArray? = null,
    crc: Boolean = false,
    retry: Boolean = false,
): ByteArray {
    require(eventCount in 1..1000) { "KPK: 1..1000 events" }
    require(body.size <= 4 * 1024 * 1024) { "KPK: body over 4 MiB" }
    require(codec in 0..3) { "KPK: bad codec" }
    require(codec == 0 || data != null) { "KPK: codec without compressed data" }
    val payload = if (codec == 0) body else data!!
    val f = ByteBuffer.allocate((if (crc) 40 else 36) + payload.size).order(ByteOrder.LITTLE_ENDIAN)
    f.put(byteArrayOf(0x4b, 0x50, 0x4b, 1, codec.toByte(), ((if (crc) 2 else 0) or (if (retry) 4 else 0)).toByte()))
    f.putShort(eventCount.toShort())
    f.put(uuidBytes(batchId))
    f.putLong(sentAt)
    f.putInt(body.size)
    if (crc) f.putInt(crc32c(body))
    f.put(payload)
    return f.array()
}

/** Prepares a persisted frame for a resend in place: new `sent_at_ms`, `RETRY` set (SPEC.md §8). */
public fun markRetry(frame: ByteArray, sentAt: Long) {
    frame[5] = (frame[5].toInt() or 4).toByte()
    ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN).putLong(24, sentAt)
}

private val CRC_TABLE = IntArray(256) { i ->
    var c = i
    repeat(8) { c = if (c and 1 != 0) (c ushr 1) xor 0x82f63b78.toInt() else c ushr 1 }
    c
}

/** CRC-32C (Castagnoli) as the `CRC` frame flag uses: the unsigned value in the Int's 32 bits. */
public fun crc32c(data: ByteArray): Int {
    var c = -1
    for (b in data) c = CRC_TABLE[(c xor b.toInt()) and 0xff] xor (c ushr 8)
    return c.inv()
}

/** Raw deflate (RFC 1951) of a body, for codec 1 ([CODEC_DEFLATE_RAW]). */
public fun deflateRaw(body: ByteArray): ByteArray {
    val d = Deflater(Deflater.DEFAULT_COMPRESSION, true)
    try {
        d.setInput(body)
        d.finish()
        val out = Out(body.size / 2 + 64)
        val buf = ByteArray(8192)
        while (!d.finished()) out.write(buf, 0, d.deflate(buf))
        return out.toByteArray()
    } finally {
        d.end()
    }
}
