package dev.ket.wire

import org.junit.jupiter.api.Assumptions.assumeTrue
import org.junit.jupiter.api.DynamicTest
import org.junit.jupiter.api.TestFactory
import java.io.File
import java.math.BigInteger
import java.util.zip.GZIPInputStream
import java.util.zip.Inflater
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

// Golden vector conformance (SDK_SPEC.md §5): every encode vector is reproduced byte for byte.
// Decode and reject vectors exercise a decoder; this SDK has none (SDKs do not decode), so they
// are reported as skipped.
class VectorsTest {
    private val dir = File(System.getProperty("ket.vectors") ?: "../../wire/vectors")

    @TestFactory
    fun vectors(): List<DynamicTest> {
        val files = dir.listFiles { f -> f.name.endsWith(".json") }!!.sortedBy { it.name }
        assertTrue(files.size > 100, "vectors found in $dir")
        return files.map { file ->
            @Suppress("UNCHECKED_CAST")
            val v = Json(file.readText()).parse() as Map<String, Any?>
            DynamicTest.dynamicTest("${v["name"]} (${v["kind"]})") {
                assumeTrue(v["kind"] == "encode", "decoder-only vector")
                val kpk = File(dir, file.name.replace(Regex("\\.json$"), ".kpk")).readBytes()
                encodeVector(v, kpk)
            }
        }
    }

    @Suppress("UNCHECKED_CAST")
    private fun encodeVector(v: Map<String, Any?>, kpk: ByteArray) {
        val f = v["frame"] as Map<String, Any?>
        val batch = batch(v["input"] as Map<String, Any?>)
        val codec = (f["codec"] as Long).toInt()
        val crc = f["crc"] as Boolean
        val body = encodeBody(batch)
        val data = kpk.copyOfRange(if (crc) 40 else 36, kpk.size)
        when (codec) {
            CODEC_DEFLATE_RAW -> {
                assertContentEquals(body, inflate(data), "deflate data is our body")
                assertContentEquals(body, inflate(deflateRaw(body)), "deflateRaw round-trips")
            }
            CODEC_GZIP -> assertContentEquals(body, GZIPInputStream(data.inputStream()).readBytes())
            // zstd needs a third-party decoder; the header still pins body_len, and the same
            // events are checked byte for byte by the deflate and gzip vectors.
        }
        val frame = encodeFrame(
            body,
            batchId = f["batch_id"] as String,
            sentAt = f["sent_at_ms"] as Long,
            eventCount = batch.events.size,
            codec = codec,
            data = if (codec == CODEC_NONE) null else data,
            crc = crc,
            retry = f["retry"] as Boolean,
        )
        assertContentEquals(kpk, frame, "byte-identical frame")
    }

    private fun inflate(data: ByteArray): ByteArray {
        val i = Inflater(true)
        i.setInput(data)
        val out = java.io.ByteArrayOutputStream()
        val buf = ByteArray(8192)
        while (!i.finished()) out.write(buf, 0, i.inflate(buf))
        i.end()
        return out.toByteArray()
    }

    @Suppress("UNCHECKED_CAST")
    private fun batch(m: Map<String, Any?>) = KpkBatch(
        events = (m["events"] as List<Map<String, Any?>>).map { e ->
            KpkEvent(
                event = e["event"] as String,
                ts = e["ts"] as Long,
                uuid = e["uuid"] as String?,
                anonymousId = e["anonymous_id"] as String?,
                appUserId = e["app_user_id"] as String?,
                sessionId = e["session_id"] as String?,
                context = e["context"] as Map<String, Any?>?,
                consent = ((e["consent"] as Long?) ?: 0L).toInt(),
                properties = e["properties"] as Map<String, Any?>?,
                set = e["set"] as Map<String, Any?>?,
                setOnce = e["set_once"] as Map<String, Any?>?,
                unset = e["unset"] as List<String>?,
                groups = e["groups"] as Map<String, String>?,
            )
        },
        identity = (m["identity"] as List<Map<String, Any?>>?).orEmpty()
            .map { KpkIdentity(it["app_user_id"] as String, it["token"] as String) },
        sdkStats = m["sdk_stats"] as Map<String, Any?>?,
    )

    private val one = KpkBatch(listOf(KpkEvent("e", 1, anonymousId = "a")))
    private val bid = "019aa0f1-2c3d-7a11-9b22-334455667788"

    @Test
    fun markRetryPatchesSentAtAndFlag() {
        val frame = encodeFrame(encodeBody(one), bid, 5, 1)
        markRetry(frame, (1L shl 40) + 7)
        assertContentEquals(encodeFrame(encodeBody(one), bid, (1L shl 40) + 7, 1, retry = true), frame)
    }

    @Test
    fun crc32cCheckValue() = assertEquals(0xe3069283.toInt(), crc32c("123456789".toByteArray()))

    @Test
    fun rejectsWhatItCannotFrame() {
        val body = encodeBody(one)
        assertFailsWith<IllegalArgumentException> { encodeFrame(body, bid, 1, 0) }
        assertFailsWith<IllegalArgumentException> { encodeFrame(body, bid, 1, 1001) }
        assertFailsWith<IllegalArgumentException> { encodeFrame(body, "nope", 1, 1) }
        assertFailsWith<IllegalArgumentException> { encodeFrame(body, bid, 1, 1, codec = 1) }
        assertFailsWith<IllegalArgumentException> { encodeFrame(body, bid, 1, 1, codec = 4, data = body) }
        assertFailsWith<IllegalArgumentException> { encodeBody(KpkBatch(listOf(KpkEvent("e", -1)))) }
        val big = mapOf("n" to BigInteger.ONE.shiftLeft(63))
        assertFailsWith<IllegalArgumentException> { encodeBody(KpkBatch(listOf(KpkEvent("e", 1, properties = big)))) }
        assertEquals(36 + body.size, encodeFrame(body, bid, 1, 1, data = ByteArray(3)).size)
    }

    @Test
    fun dropsWhatItCannotEncodeAndCounts() {
        val cyclic = LinkedHashMap<String, Any?>()
        cyclic["a"] = 1
        cyclic["self"] = cyclic
        val report = EncodeReport()
        val props = mapOf("ok" to 1, "cyclic" to cyclic, "thing" to Any())
        encodeBody(KpkBatch(listOf(KpkEvent("e", 1, anonymousId = "a", properties = props))), report)
        assertEquals(2, report.droppedValues)
    }

    @Test
    fun canonicalDetails() {
        // -0 is int 0, lone surrogates become U+FFFD, keys equal after that collapse (first wins).
        val messy = linkedMapOf<String, Any?>("z" to -0.0, "s" to "a\uD800b", "k\uD800" to 1, "k�" to 2, "two" to 2.0)
        val clean = linkedMapOf<String, Any?>("z" to 0, "s" to "a�b", "k�" to 1, "two" to 2)
        fun enc(name: String, p: Map<String, Any?>) = encodeBody(KpkBatch(listOf(KpkEvent(name, 1, anonymousId = "a", properties = p))))
        assertContentEquals(enc("e�", clean), enc("e\uDC00", messy))
    }

    @Test
    fun jsNumberFormatting() {
        val cases = mapOf(0.1 to "0.1", 123.0 to "123", 1e21 to "1e+21", 1e20 to "100000000000000000000", 1.5e-7 to "1.5e-7", 1e-6 to "0.000001", -2.5e-300 to "-2.5e-300", 1.7976931348623157e308 to "1.7976931348623157e+308")
        cases.forEach { (d, s) -> assertEquals(s, jsNumber(d)) }
    }
}

/** Minimal JSON reader for the vectors: ordered maps, Long / BigInteger / Double numbers. */
private class Json(private val s: String) {
    private var i = 0

    fun parse(): Any? = value().also { ws() }

    private fun ws() {
        while (i < s.length && s[i].isWhitespace()) i++
    }

    private fun value(): Any? {
        ws()
        return when (val c = s[i]) {
            '{' -> {
                i++
                val m = LinkedHashMap<String, Any?>()
                ws()
                if (s[i] == '}') {
                    i++
                    return m
                }
                while (true) {
                    ws()
                    val k = string()
                    ws()
                    check(s[i++] == ':')
                    m[k] = value()
                    ws()
                    if (s[i++] == '}') return m
                }
                @Suppress("UNREACHABLE_CODE")
                m
            }
            '[' -> {
                i++
                val l = ArrayList<Any?>()
                ws()
                if (s[i] == ']') {
                    i++
                    return l
                }
                while (true) {
                    l.add(value())
                    ws()
                    if (s[i++] == ']') return l
                }
                @Suppress("UNREACHABLE_CODE")
                l
            }
            '"' -> string()
            't' -> true.also { i += 4 }
            'f' -> false.also { i += 5 }
            'n' -> null.also { i += 4 }
            else -> {
                check(c == '-' || c.isDigit())
                val start = i
                while (i < s.length && s[i] in "+-.eE0123456789") i++
                val t = s.substring(start, i)
                if (t.any { it in ".eE" }) t.toDouble() else t.toBigInteger().let { if (it.bitLength() <= 63) it.toLong() else it }
            }
        }
    }

    private fun string(): String {
        check(s[i++] == '"')
        val sb = StringBuilder()
        while (true) {
            val c = s[i++]
            when (c) {
                '"' -> return sb.toString()
                '\\' -> when (val e = s[i++]) {
                    'u' -> {
                        sb.append(s.substring(i, i + 4).toInt(16).toChar())
                        i += 4
                    }
                    'b' -> sb.append('\b')
                    'f' -> sb.append('\u000c')
                    'n' -> sb.append('\n')
                    'r' -> sb.append('\r')
                    't' -> sb.append('\t')
                    else -> sb.append(e)
                }
                else -> sb.append(c)
            }
        }
    }
}
