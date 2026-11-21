package dev.ket

import dev.ket.wire.CODEC_DEFLATE_RAW
import dev.ket.wire.CODEC_NONE
import dev.ket.wire.EncodeReport
import dev.ket.wire.KpkBatch
import dev.ket.wire.KpkEvent
import dev.ket.wire.KpkIdentity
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

// A frozen record (frame bytes + its events as JSON) stays under the 2 MB Android CursorWindow, so it can be read back.
private const val MAX_RECORD = 1_800_000

/** A frozen batch: the encoded frame next to its logical events (SDK_SPEC.md §4). */
internal class Frame(
    val id: String,
    val created: Long,
    val events: List<KpkEvent>,
    val bytes: ByteArray,
    val codec: Int,
    val identity: List<KpkIdentity>,
    /** The SDK_STATS delta written into the frame, handed back to the counters if it is dropped. */
    val stats: Map<String, Long>?,
) {
    fun record(): QueueStore.Record = QueueStore.Record(id, created, events.size, bytes, meta())

    fun meta(): String = toJson(
        linkedMapOf(
            "codec" to codec,
            "events" to events.map(::eventToMap),
            "identity" to identity.map { mapOf("app_user_id" to it.appUserId, "token" to it.token) },
            "stats" to stats,
        ),
    )

    fun copy(created: Long) = Frame(id, created, events, bytes, codec, identity, stats)

    companion object {
        fun from(r: QueueStore.Record): Frame {
            val m = jsonObject(r.meta) ?: throw IllegalArgumentException("corrupt frame ${r.id}")
            return Frame(
                r.id,
                r.created,
                (m["events"] as List<*>).map { eventFromMap(it as Map<*, *>) },
                r.bytes,
                (m["codec"] as Number).toInt(),
                (m["identity"] as? List<*>).orEmpty().map {
                    val x = it as Map<*, *>
                    KpkIdentity(x["app_user_id"] as String, x["token"] as String)
                },
                (m["stats"] as? Map<*, *>)?.entries?.associate { (k, v) -> k.toString() to (v as Number).toLong() },
            )
        }
    }
}

/** The JSON batch shape of an event (02 §5.2), the same object the JSON fallback sends. */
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

@Suppress("UNCHECKED_CAST")
internal fun eventFromMap(m: Map<*, *>): KpkEvent = KpkEvent(
    event = m["event"] as String,
    ts = (m["ts"] as Number).toLong(),
    uuid = m["uuid"] as String?,
    anonymousId = m["anonymous_id"] as String?,
    appUserId = m["app_user_id"] as String?,
    sessionId = m["session_id"] as String?,
    context = m["context"] as Map<String, Any?>?,
    consent = (m["consent"] as Number?)?.toInt() ?: 0,
    properties = m["properties"] as Map<String, Any?>?,
    set = m["set"] as Map<String, Any?>?,
    setOnce = m["set_once"] as Map<String, Any?>?,
    unset = (m["unset"] as List<*>?)?.map { it as String },
    groups = m["groups"] as Map<String, String>?,
)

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

/** The frame for [events], or null when a limit says the batch has to be split. */
internal fun buildFrame(
    events: List<KpkEvent>,
    id: String,
    identity: List<KpkIdentity>,
    stats: Map<String, Long>?,
    now: Long,
    deflate: Boolean,
    report: EncodeReport = EncodeReport(),
): Frame? {
    val body = encodeBody(KpkBatch(events, identity, stats), report)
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
    val bytes = encodeFrame(body, id, now, events.size, codec, data)
    val f = Frame(id, now, events, bytes, codec, identity, stats)
    if (bytes.size + utf8Len(f.meta()) > MAX_RECORD) return null
    return f
}

/** Every event with an explicit uuid: its own, else the one the server derives (SPEC.md §8). */
internal fun withUuids(events: List<KpkEvent>, batchId: String): List<KpkEvent> =
    events.mapIndexed { i, e -> if (e.uuid != null) e else e.copy(uuid = deriveUuid(e.ts, batchId, i)) }

/** The JSON fallback body (`wire: "json"`, 02 §5.2). */
internal fun jsonBody(f: Frame, now: Long): ByteArray = toJson(
    LinkedHashMap<String, Any?>().apply {
        put("batch_id", f.id)
        put("sent_at", isoUtc(now))
        f.identity.firstOrNull()?.let { put("user_token", it.token) }
        put("events", withUuids(f.events, f.id).map(::eventToMap))
        f.stats?.let { put("sdk_stats", it) }
    },
).toByteArray(Charsets.UTF_8)

/** Patches `sent_at_ms` of a frame in place; [retry] also sets the RETRY flag (SPEC.md §8). */
internal fun stamp(bytes: ByteArray, now: Long, retry: Boolean) {
    if (retry) markRetry(bytes, now) else ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).putLong(24, now)
}
