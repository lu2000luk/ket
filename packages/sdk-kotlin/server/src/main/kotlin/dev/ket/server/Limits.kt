package dev.ket.server

import dev.ket.wire.KpkEvent
import java.math.BigDecimal
import java.math.BigInteger
import java.util.Date
import java.util.UUID

// SDK_SPEC.md §2 / 02 §2.2: bad events never reach the network. The same rules as :core's Limits.kt.
private const val MAX_NAME = 200
private const val MAX_STR = 64 * 1024
private const val MAX_PROPS = 512
private const val MAX_EVENT = 256 * 1024
private const val MAX_DEPTH = 8

/** SDK_SPEC.md §4 SDK_STATS counters (deltas since the last frozen frame). */
internal class Counters {
    var dropped = 0L
    var retries = 0L
    var droppedValues = 0L

    fun add(o: Counters) {
        dropped += o.dropped
        retries += o.retries
        droppedValues += o.droppedValues
    }

    fun copy() = Counters().also { it.add(this) }

    fun subtract(o: Counters) {
        dropped -= o.dropped
        retries -= o.retries
        droppedValues -= o.droppedValues
    }

    fun nonZero(): Map<String, Long> = LinkedHashMap<String, Long>().apply {
        if (dropped != 0L) put("dropped", dropped)
        if (retries != 0L) put("retries", retries)
        if (droppedValues != 0L) put("dropped_values", droppedValues)
    }
}

private object Drop

private fun truncate(s: String): String {
    if (s.length <= MAX_STR / 3 || utf8Len(s) <= MAX_STR) return s
    var n = minOf(s.length, MAX_STR)
    while (utf8Len(s.substring(0, n)) > MAX_STR) n = (n * 0.9).toInt()
    return s.substring(0, n)
}

private fun double(d: Double): Any? = if (d.isFinite()) d else null

/** A JSON-safe copy under the limits; [Drop] when the value cannot be represented. */
private fun plain(v: Any?, depth: Int, c: Counters, log: (String) -> Unit): Any? = when (v) {
    null -> null
    is String -> truncate(v)
    is Boolean -> v
    is Byte, is Short, is Int -> (v as Number).toLong()
    // Stored as JSON, whose numbers are doubles: integers outside ±(2^53 − 1) keep their digits as a string.
    is Long -> if (v in -MAX_SAFE..MAX_SAFE) v else v.toString()
    is BigInteger -> if (v.bitLength() <= 53) v.toLong() else v.toString()
    is Float -> double(v.toString().toDouble())
    is Double -> double(v)
    is BigDecimal -> double(v.toDouble())
    is UUID -> v.toString()
    is Date -> isoUtc(v.time)
    is Map<*, *>, is List<*>, is Array<*> ->
        if (depth >= MAX_DEPTH) {
            try {
                truncate(toJson(v))
            } catch (e: IllegalArgumentException) {
                c.droppedValues++
                log("dropped an unserializable value")
                Drop
            }
        } else if (v is Map<*, *>) {
            map(v, depth + 1, c, log, false)
        } else {
            (if (v is Array<*>) v.asList() else v as List<*>).map { x -> plain(x, depth + 1, c, log).let { if (it === Drop) null else it } }
        }
    else -> {
        c.droppedValues++
        log("dropped a value of type ${v.javaClass.name}")
        Drop
    }
}

internal fun map(o: Map<*, *>, depth: Int, c: Counters, log: (String) -> Unit, top: Boolean): Map<String, Any?> {
    val out = LinkedHashMap<String, Any?>()
    for ((key, raw) in o) {
        val k = key.toString()
        if (utf8Len(k) > MAX_NAME) {
            log("property key over 200 bytes dropped")
            continue
        }
        if (top && out.size >= MAX_PROPS) {
            log("more than 512 properties: extra keys dropped")
            break
        }
        if (k in out) continue
        val v = plain(raw, depth, c, log)
        if (v !== Drop) out[k] = v
    }
    return out
}

private fun idOk(s: String?) = s == null || (s.isNotEmpty() && utf8Len(s) <= MAX_NAME)

/** Applies the client-side limits; null when the event must be dropped. */
internal fun sanitize(e: KpkEvent, c: Counters, log: (String) -> Unit): KpkEvent? {
    if (e.event.isEmpty() || utf8Len(e.event) > MAX_NAME) {
        log("event dropped: bad name")
        return null
    }
    if (!idOk(e.anonymousId) || !idOk(e.appUserId) || (e.anonymousId == null && e.appUserId == null)) {
        log("event dropped: missing or oversized distinct id")
        return null
    }
    if (e.ts < 0) {
        log("event dropped: bad ts")
        return null
    }
    val out = e.copy(
        context = e.context?.let { map(it, 0, c, log, false) },
        properties = e.properties?.let { map(it, 0, c, log, true) },
        set = e.set?.let { map(it, 0, c, log, true) },
        setOnce = e.setOnce?.let { map(it, 0, c, log, true) },
        unset = e.unset?.filter { utf8Len(it) <= MAX_NAME },
    )
    if (utf8Len(toJson(eventToMap(out))) > MAX_EVENT) {
        log("event dropped: over 256 KiB")
        return null
    }
    return out
}
