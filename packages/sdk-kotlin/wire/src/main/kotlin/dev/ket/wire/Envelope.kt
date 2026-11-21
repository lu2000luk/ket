// Crash envelopes (docs/plan/06 §2.2): the framing of `POST /i/v1/envelope` and the `exception` list of a
// `ket.crash` item built from a JVM Throwable. Values are JSON-shaped maps; each SDK serializes them.
@file:JvmName("Envelope")

package dev.ket.wire

import java.io.ByteArrayOutputStream

public const val ENVELOPE_CONTENT_TYPE: String = "application/x-ket-envelope"

/** One envelope item: its `type` (`ket.crash`, `client_report`, …), JSON or raw payload, and content type. */
public class EnvelopeItem(
    public val type: String,
    public val payload: ByteArray,
    public val contentType: String = "application/json",
)

private const val MAX_CHAIN = 10
private const val MAX_FRAMES = 250

// JVM, Kotlin and Android runtime frames are not the app's code
private val RUNTIME = listOf(
    "java.", "javax.", "jdk.", "sun.", "com.sun.", "kotlin.", "kotlinx.", "android.", "androidx.", "com.android.",
    "dalvik.", "libcore.", "org.jetbrains.", "dev.ket.",
)

/** Whether a frame of class [className] is app code (`in_app`). */
public fun inApp(className: String): Boolean = RUNTIME.none { className.startsWith(it) }

private fun ascii(s: String): String {
    require(s.all { it in ' '..'~' && it != '"' && it != '\\' }) { "envelope item fields must be plain ASCII" }
    return s
}

/**
 * The envelope body: [header] (a single-line JSON object), then each item as its header line with `length`
 * (required for Ket SDKs) and its payload, each followed by `\n`.
 */
public fun encodeEnvelope(header: String, items: List<EnvelopeItem>): ByteArray {
    require('\n' !in header) { "the envelope header must be one line" }
    val out = ByteArrayOutputStream()
    out.write(header.toByteArray(Charsets.UTF_8))
    out.write('\n'.code)
    for (it in items) {
        val h = "{\"type\":\"${ascii(it.type)}\",\"length\":${it.payload.size},\"content_type\":\"${ascii(it.contentType)}\"}"
        out.write(h.toByteArray(Charsets.UTF_8))
        out.write('\n'.code)
        out.write(it.payload)
        out.write('\n'.code)
    }
    return out.toByteArray()
}

/** A stack trace as `stacktrace.frames`: oldest call first, the crashing frame last (Sentry order). */
public fun stackFrames(trace: Array<StackTraceElement>): List<Map<String, Any?>> {
    // keep the newest frames; the server keeps 50 oldest + 200 newest of what it gets
    val t = if (trace.size > MAX_FRAMES) trace.copyOfRange(0, MAX_FRAMES) else trace
    return t.reversed().map { e ->
        LinkedHashMap<String, Any?>().apply {
            put("function", e.methodName)
            put("module", e.className)
            e.fileName?.let { put("filename", it) }
            if (e.lineNumber >= 0) put("lineno", e.lineNumber)
            put("in_app", inApp(e.className))
        }
    }
}

/** One `exception[]` entry. */
public fun exceptionEntry(
    type: String,
    value: String?,
    trace: Array<StackTraceElement>,
    mechanism: String,
    handled: Boolean,
): Map<String, Any?> = LinkedHashMap<String, Any?>().apply {
    put("type", type)
    put("value", value)
    put("mechanism", mapOf("type" to mechanism, "handled" to handled))
    put("stacktrace", mapOf("frames" to stackFrames(trace)))
}

/**
 * The `exception` list of a `ket.crash` item for [t] and its causes (suppressed exceptions are left out),
 * innermost cause first and [t] last, at most 10.
 */
public fun exceptionList(t: Throwable, mechanism: String, handled: Boolean): List<Map<String, Any?>> {
    val chain = ArrayList<Throwable>()
    var cur: Throwable? = t
    while (cur != null && chain.size < MAX_CHAIN && chain.none { it === cur }) {
        chain.add(cur)
        cur = cur.cause
    }
    return chain.reversed().map { exceptionEntry(it.javaClass.name, it.message, it.stackTrace, mechanism, handled) }
}
