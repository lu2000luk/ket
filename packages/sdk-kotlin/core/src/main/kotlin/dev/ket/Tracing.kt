package dev.ket

import java.net.URI
import java.security.SecureRandom

private val TRNG = SecureRandom()

private fun randomHex(bytes: Int): String {
    val b = ByteArray(bytes)
    do TRNG.nextBytes(b) while (b.all { it.toInt() == 0 })
    return b.joinToString("") { "%02x".format(it) }
}

internal class SpanData(
    val traceId: String,
    val spanId: String,
    val parentId: String?,
    val name: String,
    val kind: Int,
    val start: Long,
    val part: String?,
) {
    val attrs = LinkedHashMap<String, Any?>()
    @Volatile var end: Long = -1
    @Volatile var error = false
}

/** A span of [KetTracing]; [end] records it. Safe to use from any thread. */
public class KetSpan internal constructor(private val t: KetTracing, internal val d: SpanData) {
    public val traceId: String get() = d.traceId
    public val spanId: String get() = d.spanId

    public fun setAttribute(key: String, value: Any?): KetSpan = apply { synchronized(d) { d.attrs[key] = value } }

    /** Marks the span as failed (OTLP status error). */
    public fun fail(): KetSpan = apply { d.error = true }

    /** The W3C header naming this span as the parent. */
    public fun traceparent(): String = "00-${d.traceId}-${d.spanId}-01"

    public fun end(atMs: Long = t.now()) {
        synchronized(d) {
            if (d.end >= 0) return
            d.end = atMs
        }
        t.record(d)
    }
}

/**
 * Zero-config tracing for the app SDKs (21 §6.3): the env's tracing settings come from `GET /f/v1/bootstrap`; spans
 * go to the OTLP receiver (#235) as OTLP/HTTP JSON with the SDK's key, `ket.source = sdk:<platform>`, the 21 §6.1
 * resource attributes and the session's sampling bucket. Nothing is recorded while analytics consent is missing or the
 * env (or [KetConfig.tracing]) has tracing off. A batch that cannot be sent waits on disk (the 02 §4.13 retry rules)
 * and goes first on the next start.
 */
public class KetTracing internal constructor(private val i: Ket.Internals, private val allowed: Boolean) {
    public companion object {
        public const val INTERNAL: Int = 1
        public const val SERVER: Int = 2
        public const val CLIENT: Int = 3

        /** The last started instance: what `KetOkHttp` and the other integrations use. */
        @Volatile
        public var current: KetTracing? = null
            private set

        internal const val MAX_SPANS = 300
        internal const val FLUSH_AT = 50
        internal const val FLUSH_MS = 5_000L
        internal const val MAX_STORED = 20
        private val RETRYABLE = setOf(0, 408, 429)
    }

    private val lock = Any()
    private val buf = ArrayList<SpanData>()
    private val active = ThreadLocal<KetSpan?>()
    private var started = false
    private var source = "sdk:jvm"
    private var sdkName = "ket-jvm"
    private var flushTask: Cancellable? = null
    private var attempts = 0

    /** null until the bootstrap answered. */
    @Volatile
    private var settings: Map<String, Any?>? = null
    @Volatile
    private var on = allowed
    @Volatile
    private var sampled = true
    private var origins: List<Regex> = emptyList()

    private val storeKey = "ket:" + Ket.storageId(i.key, i.host) + ":traces"

    /** The SDK clock (ms), the time base of every span. */
    public fun now(): Long = i.clock.now()

    /**
     * Starts tracing: [boot] is the bootstrap's `tracing` object when the platform already has it, else it is fetched.
     * Spans started before the answer are kept and sent once the env says tracing is on.
     */
    public fun start(source: String, sdkName: String, boot: Map<String, Any?>? = null) {
        synchronized(lock) {
            if (!allowed || started) return
            started = true
            this.source = source
            this.sdkName = sdkName
        }
        current = this
        // consent withdrawn: what was recorded is dropped (02 §14.2)
        i.ket.onConsentChange { if (!i.recording()) synchronized(lock) { buf.clear() } }
        i.net.execute { apply(boot ?: fetch()) }
    }

    @Suppress("UNCHECKED_CAST")
    private fun fetch(): Map<String, Any?>? = try {
        val r = i.http.request("GET", "${i.host}/f/v1/bootstrap", mapOf("authorization" to "Bearer ${i.key}"), null)
        if (r.status == 200) (parseJson(String(r.body, Charsets.UTF_8)) as? Map<String, Any?>)?.get("tracing") as? Map<String, Any?> else null
    } catch (e: Exception) {
        i.log("tracing settings unavailable: $e")
        null
    }

    internal fun apply(t: Map<String, Any?>?) {
        if (t == null || t["enabled"] != true) {
            on = false
            synchronized(lock) { buf.clear() }
            return
        }
        val sample = (t["sample"] as? Number)?.toDouble() ?: 1.0
        // per session, the same bucket as the web SDK (21 §6.1)
        sampled = i.session().takeLast(8).toLongOrNull(16)?.let { it / 4294967296.0 < sample } ?: true
        @Suppress("UNCHECKED_CAST")
        val extra = (t["propagate_origins"] as? List<String>).orEmpty().filter { it != "self" }
        origins = (listOf(origin(i.host)) + extra).map(::originRegex)
        settings = t
        i.net.execute { sendStored() }
        flush()
    }

    /** Recording now: on in the env and this config, the session sampled in, analytics consent granted. */
    public val isRecording: Boolean get() = on && sampled && i.recording()

    /** A part switch of the env's `mobile` settings (`app_start`, `screens`, `http`, `frames`); true until known. */
    public fun part(name: String): Boolean = on && ((settings?.get("mobile") as? Map<*, *>)?.get(name) != false)

    /** The span active on this thread ([withSpan]). */
    public fun active(): KetSpan? = active.get()

    public fun startSpan(
        name: String,
        attrs: Map<String, Any?> = emptyMap(),
        parent: KetSpan? = active(),
        kind: Int = INTERNAL,
        startMs: Long = now(),
        part: String? = null,
    ): KetSpan {
        val d = SpanData(parent?.traceId ?: randomHex(16), randomHex(8), parent?.spanId, name, kind, startMs, part)
        d.attrs.putAll(attrs)
        return KetSpan(this, d)
    }

    /** Runs [block] with a new span active on this thread; the span ends when it returns or throws. */
    public fun <T> withSpan(name: String, attrs: Map<String, Any?> = emptyMap(), block: (KetSpan) -> T): T {
        val s = startSpan(name, attrs)
        val prev = active.get()
        active.set(s)
        try {
            return block(s)
        } catch (e: Throwable) {
            s.fail()
            throw e
        } finally {
            active.set(prev)
            s.end()
        }
    }

    /** `traceparent` for a request to [url] made under [span]: only Ket's host and the env's `propagate_origins`. */
    public fun headers(url: String, span: KetSpan?): Map<String, String> =
        if (span != null && on && allowedOrigin(url)) mapOf("traceparent" to span.traceparent()) else emptyMap()

    internal fun allowedOrigin(url: String): Boolean {
        val o = try {
            origin(url)
        } catch (e: Exception) {
            return false
        }
        return (if (settings == null) listOf(originRegex(origin(i.host))) else origins).any { it.matches(o) }
    }

    /** A request to Ket's ingest or trace endpoints is never traced (it would trace itself). */
    public fun isOwn(url: String): Boolean =
        url.startsWith(i.host) && ("/i/v1/" in url || "/otlp/v1/" in url || "/f/v1/bootstrap" in url)

    internal fun record(d: SpanData) {
        if (!on || !i.recording() || (settings != null && !sampled)) return
        val n = synchronized(lock) {
            if (buf.size >= MAX_SPANS) buf.removeAt(0)
            buf.add(d)
            if (flushTask == null) flushTask = i.io.schedule(FLUSH_MS) { flush() }
            buf.size
        }
        if (n >= FLUSH_AT) flush()
    }

    /** Sends the recorded spans now (once the env's settings are in). */
    public fun flush() {
        i.net.execute { export() }
    }

    private fun export() {
        val spans = synchronized(lock) {
            flushTask?.cancel()
            flushTask = null
            if (settings == null) return
            val out = buf.filter { it.part == null || part(it.part) }
            buf.clear()
            out
        }
        if (spans.isEmpty() || !sampled) return
        val body = otlp(spans)
        if (!send(body)) store(body)
    }

    private fun send(body: String): Boolean {
        val status = try {
            i.http.request(
                "POST",
                "${i.host}/otlp/v1/traces?k=${java.net.URLEncoder.encode(i.key, "UTF-8")}",
                mapOf("content-type" to "application/json"),
                body.toByteArray(Charsets.UTF_8),
            ).status
        } catch (e: Exception) {
            0
        }
        if (status in 200..299) {
            attempts = 0
            return true
        }
        // 4xx other than the retryable ones: the batch is dropped (02 §4.13)
        if (status !in RETRYABLE && status < 500) return true
        val delay = minOf(300_000L, 1_000L shl minOf(attempts++, 8))
        i.io.schedule((delay * (0.5 + i.random() / 2)).toLong()) { i.net.execute { sendStored() } }
        return false
    }

    @Suppress("UNCHECKED_CAST")
    private fun stored(): MutableList<String> =
        ((i.prefs.get(storeKey)?.let { parseJson(it) } as? List<String>) ?: emptyList()).toMutableList()

    private fun store(body: String) {
        if (!i.mayStore()) return
        val l = stored()
        l.add(body)
        while (l.size > MAX_STORED) l.removeAt(0)
        i.prefs.set(storeKey, toJson(l))
    }

    private fun sendStored() {
        val l = stored()
        if (l.isEmpty()) return
        i.prefs.set(storeKey, null)
        for ((n, b) in l.withIndex()) {
            if (!send(b)) {
                for (rest in l.drop(n)) store(rest)
                return
            }
        }
    }

    private fun resource(): Map<String, Any?> {
        val (aid, uid) = i.identity()
        val c = i.context
        return linkedMapOf(
            "service.name" to (settings?.get("service") as? String ?: i.client ?: c["\$app_namespace"] ?: "app"),
            "service.version" to i.appVersion,
            "telemetry.sdk.name" to sdkName,
            "telemetry.sdk.language" to "kotlin",
            "telemetry.sdk.version" to LIB_VERSION,
            "ket.source" to source,
            "session.id" to i.session(),
            "ket.distinct_id" to (uid ?: aid),
            "user.id" to uid,
            "os.name" to i.device["os"],
            "os.version" to i.device["osVersion"],
            "device.model.identifier" to c["\$device_model"],
        ).filterValues { it != null }
    }

    internal fun otlp(spans: List<SpanData>): String = toJson(
        mapOf(
            "resourceSpans" to listOf(
                mapOf(
                    "resource" to mapOf("attributes" to kv(resource())),
                    "scopeSpans" to listOf(
                        mapOf(
                            "scope" to mapOf("name" to sdkName, "version" to LIB_VERSION),
                            "spans" to spans.map { d ->
                                val m = linkedMapOf<String, Any?>(
                                    "traceId" to d.traceId,
                                    "spanId" to d.spanId,
                                    "name" to d.name,
                                    "kind" to d.kind,
                                    "startTimeUnixNano" to "${d.start}000000",
                                    "endTimeUnixNano" to "${d.end}000000",
                                    "attributes" to kv(synchronized(d) { LinkedHashMap(d.attrs) }),
                                )
                                if (d.parentId != null) m["parentSpanId"] = d.parentId
                                if (d.error) m["status"] = mapOf("code" to 2)
                                m
                            },
                        ),
                    ),
                ),
            ),
        ),
    )

    private fun kv(m: Map<String, Any?>): List<Map<String, Any?>> = m.filterValues { it != null }.map { (k, v) ->
        mapOf(
            "key" to k,
            "value" to when (v) {
                is Boolean -> mapOf("boolValue" to v)
                is Int, is Long -> mapOf("intValue" to v.toString())
                is Number -> mapOf("doubleValue" to v.toDouble())
                else -> mapOf("stringValue" to v.toString())
            },
        )
    }
}

internal fun origin(url: String): String {
    val u = URI(url)
    val port = if (u.port == -1) "" else ":${u.port}"
    return "${u.scheme}://${u.host}$port".lowercase()
}

// `https://*.example.com` matches any subdomain (21 §6.1)
internal fun originRegex(o: String): Regex =
    Regex(o.trimEnd('/').lowercase().split("*.").joinToString("(?:[a-z0-9-]+\\.)+") { Regex.escape(it) })
