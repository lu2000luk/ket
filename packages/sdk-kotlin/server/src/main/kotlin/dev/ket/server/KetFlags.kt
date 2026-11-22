package dev.ket.server

import dev.ket.flags.FlagResult
import dev.ket.flags.FlagType
import dev.ket.flags.Json
import dev.ket.flags.LoadedFlags
import dev.ket.flags.checkType
import dev.ket.flags.evaluateAllFlags
import dev.ket.flags.evaluateFlag
import dev.ket.flags.loadFlags
import java.io.BufferedReader
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.InputStreamReader
import java.net.SocketTimeoutException
import java.net.http.HttpTimeoutException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPInputStream

private const val EXPOSED_MAX = 50_000
private const val REMOTE_MAX = 10_000
private const val POLL_MS = 30_000L
private const val IDLE_MS = 60_000L
private const val WATCH_MS = 10_000L
private const val BACKOFF_MIN = 500.0
private const val BACKOFF_MAX = 30_000.0
private const val POLL_AFTER_FAILURES = 3

private class Lru<V>(private val max: Int) : LinkedHashMap<String, V>() {
    override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, V>?) = size > max
}

/**
 * Local flag evaluation for server SDKs (05 §6.3–§6.4, §19): the §4.3 rules payload from `GET /f/v1/rules` (ETag),
 * kept current by `GET /f/v1/stream` (`put`, `patch`, a `put` mid-stream), with reconnects (jittered 0.5 s → 30 s,
 * also after 60 s without data) and `/f/v1/rules` polling every 30 s after 3 failed connects. `server`-locality
 * flags are evaluated by Ket (`POST /f/v1/evaluate`), cached per context. Reads log `$flag_exposure` events on the
 * client's queue, deduplicated per (unit, flag, variant) for an hour.
 *
 * Contexts are JSON-shaped maps (05 §3.5): `{"user": {"appId", "anonymousId", "props": {…}}, "group": …, "ctx": …}`.
 */
public class KetFlags internal constructor(private val k: KetServer) {
    @Volatile private var flags: LoadedFlags? = null
    private val ready = CountDownLatch(1)
    private val startedAt = k.clock.now()
    private val lock = Any()
    private var started = false

    // guarded by lock
    private var raw: Map<String, Any?>? = null
    private val remote = Lru<Pair<Long, Map<String, FlagResult>>>(REMOTE_MAX)
    private val exposed = Lru<Long>(EXPOSED_MAX)

    // the stream thread's state
    @Volatile private var closed = false
    @Volatile private var current: StreamResponse? = null
    @Volatile private var lastData = 0L
    @Volatile private var etag: String? = null
    private var needRules = true
    internal var failures = 0
    private var attempt = 0
    private var lastPoll = 0L
    private var thread: Thread? = null
    private var watchdog: Cancellable? = null

    internal fun start() {
        synchronized(lock) {
            if (started || k.closed) return
            started = true
        }
        val path = k.o.rulesPath
        if (path != null) {
            try {
                install(Json.parse(File(path).readText(Charsets.UTF_8)), true)
            } catch (e: Exception) {
                k.log("rulesPath $path unreadable: $e")
            }
            return
        }
        if (k.o.flagThread) {
            thread = Thread({ run() }, "ket-flags").apply {
                isDaemon = true
                start()
            }
        }
        watch()
    }

    private fun run() {
        while (!closed) {
            try {
                step()
            } catch (e: InterruptedException) {
                if (closed) return
            } catch (e: Exception) {
                k.log("flag stream failed: $e")
            }
        }
    }

    // ---- delivery ---------------------------------------------------------------------------------

    /** One connect cycle: rules when needed (or polled), the stream until it ends, then the backoff. */
    internal fun step() {
        if (closed) return
        var live = false
        try {
            if (needRules || (failures >= POLL_AFTER_FAILURES && k.clock.now() - lastPoll >= POLL_MS)) fetchRules()
            live = streamOnce()
        } catch (e: RuntimeException) {
            k.log("flag stream failed: $e")
        }
        if (closed) return
        Thread.interrupted() // a watchdog kick is not a shutdown
        if (live) failures = 0 else failures++
        val cap = minOf(BACKOFF_MAX, BACKOFF_MIN * Math.pow(2.0, attempt.toDouble()))
        attempt++
        k.clock.sleep((cap * (0.5 + k.o.random.asDouble / 2)).toLong())
    }

    private fun fetchRules() {
        lastPoll = k.clock.now()
        val headers = LinkedHashMap<String, String>()
        headers["authorization"] = k.auth
        headers["accept-encoding"] = "gzip"
        etag?.takeIf { flags != null }?.let { headers["if-none-match"] = it }
        try {
            val res = k.http.request("GET", "${k.host}/f/v1/rules", headers, null, k.o.timeoutMs)
            when (res.status) {
                304 -> needRules = false
                200 -> {
                    val gz = res.headers["content-encoding"]?.contains("gzip", ignoreCase = true) == true
                    val body = if (gz) GZIPInputStream(res.body.inputStream()).use { it.readBytes() } else res.body
                    if (install(Json.parse(String(body, Charsets.UTF_8)), true)) {
                        etag = res.headers["etag"]
                        needRules = false
                    }
                }
                else -> k.log("flag rules answered ${res.status}")
            }
        } catch (e: Exception) {
            k.log("flag rules unavailable: $e")
        }
    }

    /** True when the stream opened; reads it until it ends, is dropped (`base` mismatch) or is closed. */
    private fun streamOnce(): Boolean {
        val headers = LinkedHashMap<String, String>()
        headers["authorization"] = k.auth
        headers["accept"] = "text/event-stream"
        flags?.version?.let { headers["last-event-id"] = it.toString() }
        val s = try {
            k.http.stream("${k.host}/f/v1/stream", headers, k.o.timeoutMs)
        } catch (e: IOException) {
            k.log("flag stream unavailable: $e")
            return false
        }
        if (s.status != 200) {
            k.log("flag stream answered ${s.status}")
            s.close()
            return false
        }
        current = s
        lastData = k.clock.now()
        try {
            if (closed) return true
            read(s.body)
        } catch (e: IOException) {
            k.log("flag stream ended: $e")
        } finally {
            current = null
            try {
                s.close()
            } catch (e: IOException) {
                // already gone
            }
        }
        return true
    }

    /** SSE (`event:` / `data:` / blank line); returns when the stream ends or must be dropped. */
    internal fun read(input: InputStream) {
        val r = BufferedReader(InputStreamReader(input, Charsets.UTF_8))
        var event = "message"
        val data = StringBuilder()
        while (!closed) {
            val line = r.readLine() ?: return
            lastData = k.clock.now()
            when {
                line.isEmpty() -> {
                    if (data.isNotEmpty() && !handle(event, data.toString())) return
                    event = "message"
                    data.setLength(0)
                }
                line.startsWith(":") -> {} // padding and comments
                else -> {
                    val i = line.indexOf(':')
                    val field = if (i < 0) line else line.substring(0, i)
                    val value = if (i < 0) "" else line.substring(i + 1).removePrefix(" ")
                    when (field) {
                        "event" -> event = value
                        "data" -> {
                            if (data.isNotEmpty()) data.append('\n')
                            data.append(value)
                        }
                        // `id` repeats the payload version, `retry` is superseded by the 0.5 s → 30 s backoff
                    }
                }
            }
        }
    }

    /** False: drop the stream (a patch on another base: refetch the rules). */
    private fun handle(event: String, data: String): Boolean = try {
        onEvent(event, data)
    } catch (e: IllegalArgumentException) {
        k.log("bad flag stream event ignored: ${e.message}")
        true
    }

    private fun onEvent(event: String, data: String): Boolean {
        when (event) {
            "put" -> {
                // a put can arrive mid-stream (regex or segment changes): it replaces the whole rule set
                install(Json.parse(data), true)
                etag = null
                attempt = 0
            }
            "patch" -> {
                val p = Json.parse(data) as? Map<*, *> ?: return true
                val base = synchronized(lock) { raw }
                if (base == null || (p["base"] as? Number)?.toLong() != (base["version"] as? Number)?.toLong()) {
                    k.log("flag patch on another version: refetching rules")
                    needRules = true
                    return false
                }
                val (next, touched) = patch(base, p)
                val old = flags?.serverKeys.orEmpty()
                if (!install(next, false)) {
                    needRules = true
                    return false
                }
                etag = null
                attempt = 0
                // results of server-locality flags this patch changed are stale
                if (touched.any { it in old || it in flags!!.serverKeys }) synchronized(lock) { remote.clear() }
            }
            "ping" -> attempt = 0
        }
        return true
    }

    private fun patch(base: Map<String, Any?>, p: Map<*, *>): Pair<Map<String, Any?>, Set<String>> {
        val byKey = LinkedHashMap<String, Any?>()
        for (f in base["flags"] as? List<*> ?: emptyList<Any?>()) ((f as? Map<*, *>)?.get("key") as? String)?.let { byKey[it] = f }
        val touched = HashSet<String>()
        for (f in p["upsert"] as? List<*> ?: emptyList<Any?>()) {
            ((f as? Map<*, *>)?.get("key") as? String)?.let {
                byKey[it] = f
                touched.add(it)
            }
        }
        for (key in p["delete"] as? List<*> ?: emptyList<Any?>()) if (key is String && byKey.remove(key) != null) touched.add(key)
        val sets = LinkedHashMap<Any?, Any?>(base["sets"] as? Map<*, *> ?: emptyMap<Any?, Any?>())
        (p["sets"] as? Map<*, *>)?.let { sets.putAll(it) }
        for (id in p["setsDelete"] as? List<*> ?: emptyList<Any?>()) sets.remove(id)
        val next = LinkedHashMap(base)
        next["version"] = p["version"]
        next["flags"] = byKey.values.toList()
        next["sets"] = sets
        return next to touched
    }

    /** Loads [payload]; false (state kept) when it is malformed. */
    private fun install(payload: Any?, clearRemote: Boolean): Boolean {
        val l = try {
            loadFlags(payload)
        } catch (e: IllegalArgumentException) {
            k.log("flag payload rejected: ${e.message}")
            return false
        }
        @Suppress("UNCHECKED_CAST")
        val m = payload as Map<String, Any?>
        synchronized(lock) {
            raw = m
            flags = l
            if (clearRemote) remote.clear()
        }
        ready.countDown()
        return true
    }

    /** The stream watchdog: 60 s without data (pings come every 25 s) drops the connection, which reconnects. */
    private fun watch() {
        watchdog = k.scheduler.schedule(WATCH_MS) {
            checkIdle()
            if (!closed) watch()
        }
    }

    internal fun checkIdle() {
        val s = current ?: return
        if (k.clock.now() - lastData < IDLE_MS) return
        k.log("flag stream idle for 60 s: reconnecting")
        try {
            s.close()
        } catch (e: IOException) {
            // already gone
        }
        // a read blocked inside java.net.http does not always see the close
        thread?.interrupt()
    }

    internal fun close() {
        closed = true
        watchdog?.cancel()
        try {
            current?.close()
        } catch (e: IOException) {
            // already gone
        }
        thread?.interrupt()
    }

    // ---- evaluation -------------------------------------------------------------------------------

    /** True once a rules payload is loaded. */
    public val isReady: Boolean get() = flags != null

    /** Waits for the first rules payload; false when [timeoutMs] passes first. */
    @JvmOverloads
    public fun awaitReady(timeoutMs: Long = k.o.initTimeoutMs): Boolean = ready.await(timeoutMs, TimeUnit.MILLISECONDS)

    private fun loaded(): LoadedFlags? {
        flags?.let { return it }
        val left = startedAt + k.o.initTimeoutMs - k.clock.now()
        if (left > 0) awaitReady(left)
        return flags
    }

    /**
     * Evaluates [key] for [ctx] and logs an exposure. [type] is the typed check (R-14); every error returns
     * [default] with reason `ERROR` and an errorCode (`NOT_READY`, `FLAG_NOT_FOUND`, `TYPE_MISMATCH`,
     * `REMOTE_TIMEOUT`, …). `server`-locality flags are evaluated by Ket, cached per context.
     */
    @JvmOverloads
    public fun evaluate(ctx: Map<String, Any?>, key: String, default: Any?, type: FlagType? = null): FlagResult {
        val l = loaded() ?: return FlagResult(key, default, reason = "ERROR", errorCode = "NOT_READY")
        var r = evaluateFlag(l, key, ctx, default, type, k.clock.now())
        var source = "local"
        if (r.errorCode == "NEEDS_REMOTE") {
            r = evaluateRemote(l, ctx, key, default, type, r)
            source = "remote"
        }
        expose(ctx, r, source)
        return r
    }

    public fun getBool(ctx: Map<String, Any?>, key: String, default: Boolean): Boolean = evaluate(ctx, key, default, FlagType.BOOLEAN).value as Boolean

    public fun getString(ctx: Map<String, Any?>, key: String, default: String): String = evaluate(ctx, key, default, FlagType.STRING).value as String

    public fun getNumber(ctx: Map<String, Any?>, key: String, default: Double): Double =
        (evaluate(ctx, key, default, FlagType.NUMBER).value as Number).toDouble()

    /** Integer flags (R-14): a value that is not a whole number in ±(2^53 − 1) returns [default]. */
    public fun getInt(ctx: Map<String, Any?>, key: String, default: Long): Long = (evaluate(ctx, key, default, FlagType.INTEGER).value as Number).toLong()

    /** Enum flags (R-14): a value or [default] outside the flag's members returns [default]. */
    public fun getEnum(ctx: Map<String, Any?>, key: String, default: String): String = evaluate(ctx, key, default, FlagType.ENUM).value as String

    /** Any JSON value (Map, List, String, Double, Boolean or null). */
    public fun getJson(ctx: Map<String, Any?>, key: String, default: Any?): Any? = evaluate(ctx, key, default, FlagType.JSON).value

    /** Every locally evaluated flag for [ctx], without exposures (`server`-locality flags: `NEEDS_REMOTE`). */
    public fun evaluateAll(ctx: Map<String, Any?>): Map<String, FlagResult> = loaded()?.let { evaluateAllFlags(it, ctx, k.clock.now()) }.orEmpty()

    private fun evaluateRemote(l: LoadedFlags, ctx: Map<String, Any?>, key: String, default: Any?, type: FlagType?, stub: FlagResult): FlagResult {
        val ck = try {
            toJson(ctx)
        } catch (e: IllegalArgumentException) {
            return stub
        }
        val now = k.clock.now()
        val cached = synchronized(lock) { remote[ck]?.takeIf { now - it.first < k.o.serverFlagTtlMs }?.second }
        val all = cached ?: try {
            fetchRemote(ctx, l.serverKeys).also { synchronized(lock) { remote[ck] = now to it } }
        } catch (e: Exception) {
            k.log("remote flag evaluation failed: $e")
            val timeout = e is HttpTimeoutException || e is SocketTimeoutException
            return if (timeout) stub.copy(errorCode = "REMOTE_TIMEOUT") else stub
        }
        val x = all[key] ?: return FlagResult(key, default, reason = "ERROR", errorCode = "FLAG_NOT_FOUND")
        return checkType(if (x.reason == "ERROR") x.copy(value = default) else x, type, default, l.members(key))
    }

    // one call per context for every server-locality flag (05 §6.3 "batched per context")
    private fun fetchRemote(ctx: Map<String, Any?>, keys: Set<String>): Map<String, FlagResult> {
        val body = toJson(mapOf("context" to ctx, "keys" to keys.toList(), "exposures" to "none")).toByteArray(Charsets.UTF_8)
        val headers = mapOf("authorization" to k.auth, "content-type" to "application/json")
        val res = k.http.request("POST", "${k.host}/f/v1/evaluate", headers, body, k.o.remoteTimeoutMs)
        if (res.status !in 200..299) throw IOException("evaluate answered ${res.status}")
        val j = jsonObject(String(res.body, Charsets.UTF_8)) ?: throw IOException("evaluate: not JSON")
        val out = HashMap<String, FlagResult>()
        for ((key, v) in j["flags"] as? Map<*, *> ?: emptyMap<Any?, Any?>()) {
            val f = v as? Map<*, *> ?: continue
            out[key.toString()] = FlagResult(
                key = key.toString(),
                value = f["value"],
                variant = f["variant"] as? String,
                reason = f["reason"] as? String ?: "STATIC",
                reasonDetail = f["reasonDetail"] as? String,
                ruleId = f["ruleId"] as? String,
                flagVersion = (f["fv"] as? Number)?.toLong(),
                errorCode = f["errorCode"] as? String,
                flagId = f["id"] as? String,
                experimentId = f["experimentId"] as? String,
            )
        }
        return out
    }

    // 05 §7.1: on read, never for errors or untracked flags
    private fun expose(ctx: Map<String, Any?>, r: FlagResult, source: String) {
        if (r.reason == "ERROR" || r.reason == "UNVERIFIED" || !r.track) return
        val user = ctx["user"] as? Map<*, *>
        val appId = (user?.get("appId") as? String)?.takeIf { it.isNotEmpty() }
        val anon = (user?.get("anonymousId") as? String)?.takeIf { it.isNotEmpty() }
        if (appId == null && anon == null) return
        val unit = r.unit ?: appId ?: anon
        val id = "$unit|${r.key}|${r.variant ?: toJson(r.value)}"
        val now = k.clock.now()
        synchronized(lock) {
            val last = exposed[id]
            if (last != null && now - last < HOUR) return
            exposed.remove(id) // re-insert: the map is an LRU in insertion order
            exposed[id] = now
        }
        val props = LinkedHashMap<String, Any?>()
        props["\$flag"] = r.key
        r.flagId?.let { props["\$flag_id"] = it }
        r.variant?.let { props["\$variant"] = it }
        props["\$reason"] = r.reason
        r.reasonDetail?.let { props["\$reason_detail"] = it }
        r.ruleId?.let { props["\$rule_id"] = it }
        r.flagVersion?.let { props["\$flag_version"] = it }
        r.experimentId?.let { props["\$experiment_id"] = it }
        props["\$unit"] = unit
        props["\$eval_source"] = source
        k.emit(Capture("\$flag_exposure").also { it.userId = appId; it.anonymousId = anon; it.properties = props })
    }
}
