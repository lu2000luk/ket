package dev.ket.server

import dev.ket.wire.CODEC_DEFLATE_RAW
import dev.ket.wire.CODEC_NONE
import dev.ket.wire.EncodeReport
import dev.ket.wire.KpkBatch
import dev.ket.wire.KpkEvent
import dev.ket.wire.deflateRaw
import dev.ket.wire.encodeBody
import dev.ket.wire.encodeFrame
import dev.ket.wire.markRetry
import java.nio.ByteBuffer
import java.nio.ByteOrder

// SDK_SPEC.md §2: uncompressed body 4 MiB, compressed 1 MiB, 65,536 STRINGS entries per batch.
private const val MAX_BODY = 4 * 1024 * 1024
private const val MAX_DATA = 1024 * 1024
private const val MAX_STRINGS = 65_536

/** Bodies under 4 KiB go uncompressed (SDK_SPEC.md §3.6). */
private const val COMPRESS_OVER = 4096

/** A frozen batch in memory: the frame bytes next to its logical events (SDK_SPEC.md §4). */
internal class Frame(
    val id: String,
    val created: Long,
    val events: List<KpkEvent>,
    val bytes: ByteArray,
    val codec: Int,
    /** The SDK_STATS delta written into the frame, handed back to the counters if it is dropped. */
    val stats: Map<String, Long>?,
    val droppedValues: Int,
) {
    fun copy(created: Long) = Frame(id, created, events, bytes, codec, stats, droppedValues)
}

/** The JSON batch shape of an event (02 §5.2). */
internal fun eventToMap(e: KpkEvent): Map<String, Any?> = LinkedHashMap<String, Any?>().apply {
    put("event", e.event)
    put("ts", e.ts)
    e.uuid?.let { put("uuid", it) }
    e.anonymousId?.let { put("anonymous_id", it) }
    e.appUserId?.let { put("app_user_id", it) }
    e.sessionId?.let { put("session_id", it) }
    e.context?.let { put("context", it) }
    put("consent", e.consent)
    e.properties?.let { put("properties", it) }
    e.set?.let { put("set", it) }
    e.setOnce?.let { put("set_once", it) }
    e.unset?.let { put("unset", it) }
    e.groups?.let { put("groups", it) }
}

/** The STRINGS count: the section follows the 8-byte base_ts as `type, len, count` varints. */
private fun stringCount(body: ByteArray): Long {
    var p = 9
    fun uv(): Long {
        var n = 0L
        var s = 0
        while (true) {
            val b = body[p++].toInt() and 0xff
            n = n or ((b and 127).toLong() shl s)
            if (b < 128) return n
            s += 7
        }
    }
    uv()
    return uv()
}

/** The frame for [events] (codec 1 deflate-raw: the JDK has no zstd), or null when a limit says split. */
internal fun buildFrame(events: List<KpkEvent>, id: String, stats: Map<String, Long>?, now: Long, deflate: Boolean): Frame? {
    val report = EncodeReport()
    val body = encodeBody(KpkBatch(events, emptyList(), stats), report)
    if (body.size > MAX_BODY || stringCount(body) > MAX_STRINGS) return null
    var codec = CODEC_NONE
    var data: ByteArray? = null
    if (deflate && body.size >= COMPRESS_OVER) {
        val z = deflateRaw(body)
        if (z.size < body.size) {
            codec = CODEC_DEFLATE_RAW
            data = z
        }
    }
    if ((data ?: body).size > MAX_DATA) return null
    return Frame(id, now, events, encodeFrame(body, id, now, events.size, codec, data), codec, stats, report.droppedValues)
}

/** Every event with an explicit uuid: its own, else the one the server derives (SPEC.md §8). */
internal fun withUuids(events: List<KpkEvent>, batchId: String): List<KpkEvent> =
    events.mapIndexed { i, e -> if (e.uuid != null) e else e.copy(uuid = deriveUuid(e.ts, batchId, i)) }

/** The JSON fallback body (`wire: "json"`, 02 §5.2). */
internal fun jsonBody(f: Frame, now: Long): ByteArray = toJson(
    LinkedHashMap<String, Any?>().apply {
        put("batch_id", f.id)
        put("sent_at", isoUtc(now))
        put("events", withUuids(f.events, f.id).map(::eventToMap))
        f.stats?.let { put("sdk_stats", it) }
    },
).toByteArray(Charsets.UTF_8)

/** Patches `sent_at_ms` of a frame in place; [retry] also sets the RETRY flag (SPEC.md §8). */
internal fun stamp(bytes: ByteArray, now: Long, retry: Boolean) {
    if (retry) markRetry(bytes, now) else ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).putLong(24, now)
}
