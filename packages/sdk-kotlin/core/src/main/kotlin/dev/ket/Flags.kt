package dev.ket

import java.util.concurrent.CopyOnWriteArraySet

/** One flag's evaluation (05 §19 `EvaluationDetails`). JSON numbers are Doubles, objects Maps, arrays Lists. */
public class FlagDetails(
    public val key: String,
    public val value: Any?,
    public val variant: String? = null,
    public val reason: String,
    public val ruleId: String? = null,
    public val flagVersion: Long? = null,
    public val errorCode: String? = null,
) {
    override fun toString(): String = "FlagDetails($key=$value, variant=$variant, reason=$reason)"
}

public fun interface FlagListener {
    /** Called on an SDK thread; a removed flag arrives with reason `ERROR` and errorCode `flag_not_found`. */
    public fun onChange(details: FlagDetails)
}

private const val POLL_AFTER = 60_000L
private const val EXPOSED_MAX = 50_000
private const val RETRY_MIN = 2_000L
private const val RETRY_MAX = 300_000L

/**
 * Remote-evaluated flags with a persisted value cache for offline starts (05 §6.2, §6.5, §19). Values come
 * from `POST /f/v1/evaluate`; reads are local. With nothing cached and no network every getter returns its default.
 */
public class KetFlags internal constructor(private val k: Ket.Internals) {
    private val lock = Any()
    private var vals: Map<String, FlagDetails> = emptyMap()

    // R-14: the declared members of enum flags, when the payload carries them.
    private var members: Map<String, List<String>> = emptyMap()
    private var source = "remote"
    private val listeners = HashMap<String, CopyOnWriteArraySet<FlagListener>>()
    private val exposed = object : LinkedHashMap<String, Long>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Long>?) = size > EXPOSED_MAX
    }
    private var lastFetch = 0L
    private var cfg: Any? = null
    private var cfgSeen = false
    private var posted = false
    private var retryMs = RETRY_MIN
    private var retryTask: Cancellable? = null

    private fun ctxKey(): String = k.identity().let { (anon, uid) -> "$anon|${uid ?: ""}" }

    init {
        // Hydrate from the cache written for this identity, then evaluate remotely.
        if (k.mayStore()) {
            val c = jsonObject(k.prefs.get(k.flagsKey))
            if (c != null && c["ctx"] == ctxKey()) {
                try {
                    @Suppress("UNCHECKED_CAST")
                    load(c["flags"] as Map<String, Any?>, c["members"] as? Map<*, *>, "cache", null, null)
                } catch (e: RuntimeException) {
                    k.log("corrupt flag cache ignored")
                }
            }
        }
        refresh()
    }

    // ---- reads -------------------------------------------------------------------------------

    /** Truthiness of the value; logs an exposure. */
    public fun isEnabled(key: String, defaultValue: Boolean = false): Boolean {
        val f = find(key) ?: return defaultValue
        expose(f)
        return when (val v = f.value) {
            null -> false
            is Boolean -> v
            is Number -> v.toDouble().let { it != 0.0 && !it.isNaN() }
            is String -> v.isNotEmpty()
            else -> true
        }
    }

    public fun getBool(key: String, defaultValue: Boolean): Boolean = read(key, defaultValue) { it as? Boolean }

    public fun getString(key: String, defaultValue: String): String = read(key, defaultValue) { it as? String }

    public fun getNumber(key: String, defaultValue: Double): Double = read(key, defaultValue) { (it as? Number)?.toDouble() }

    /** Integer flags (R-14): a value that is not a whole number in ±(2^53 − 1) returns the default. */
    public fun getInt(key: String, defaultValue: Long): Long = read(key, defaultValue) {
        val d = (it as? Number)?.toDouble()
        if (d != null && d == Math.rint(d) && Math.abs(d) <= MAX_SAFE) d.toLong() else null
    }

    /** Enum flags (R-14): a value outside the flag's declared members returns the default. */
    public fun getEnum(key: String, defaultValue: String): String {
        val m = synchronized(lock) { members[key] }
        return read(key, defaultValue) { v -> (v as? String)?.takeIf { m == null || it in m } }
    }

    /** JSON flags: an object (Map) or array (List) value, else the default. */
    public fun getJson(key: String, defaultValue: Any?): Any? = read(key, defaultValue) { it.takeIf { v -> v is Map<*, *> || v is List<*> } }

    /** Every value, without exposures. */
    public fun getAll(): Map<String, FlagDetails> = synchronized(lock) { vals }

    /** [key] or "*" for every flag; returns the unsubscribe function. */
    public fun onChange(key: String, listener: FlagListener): () -> Unit {
        val s = synchronized(lock) { listeners.getOrPut(key) { CopyOnWriteArraySet() } }
        s.add(listener)
        return { s.remove(listener) }
    }

    /** Re-evaluates remotely (identify, reset, a changed `cfg_version` and the foreground do it on their own). */
    public fun refresh() {
        synchronized(lock) {
            if (posted) return
            posted = true
            retryTask?.cancel()
        }
        k.net.execute { fetch() }
    }

    private fun find(key: String): FlagDetails? = synchronized(lock) { vals[key] }

    /** The value when it has the getter's type, logging an exposure; else the default (type mismatch, not found). */
    private inline fun <T> read(key: String, def: T, cast: (Any?) -> T?): T {
        val f = find(key) ?: return def
        val v = cast(f.value) ?: return def
        expose(f)
        return v
    }

    private fun expose(f: FlagDetails) {
        if (f.reason == "OVERRIDE" || f.reason.startsWith("ERROR") || f.reason.startsWith("UNVERIFIED")) return
        val (anon, uid) = k.identity()
        val unit = uid ?: anon
        val id = "$unit|${f.key}|${f.variant ?: toJson(f.value)}"
        val now = k.clock.now()
        val src: String
        synchronized(lock) {
            val last = exposed[id]
            if (last != null && now - last < HOUR) return
            exposed.remove(id) // re-insert: the map is an LRU in insertion order (05 §6.3)
            exposed[id] = now
            src = source
        }
        k.emit(
            "\$flag_exposure",
            LinkedHashMap<String, Any?>().apply {
                put("\$flag", f.key)
                f.variant?.let { put("\$variant", it) }
                put("\$reason", f.reason)
                f.ruleId?.let { put("\$rule_id", it) }
                f.flagVersion?.let { put("\$flag_version", it) }
                put("\$unit", unit)
                put("\$eval_source", src)
            },
        )
    }

    // ---- loading -----------------------------------------------------------------------------

    private fun fetch() {
        synchronized(lock) { posted = false }
        val ctx = ctxKey()
        val (anon, uid) = k.identity()
        try {
            val context = LinkedHashMap<String, Any?>()
            context["user"] = LinkedHashMap<String, Any?>().apply {
                put("anonymousId", anon)
                uid?.let { put("appId", it) }
            }
            k.appVersion?.let { context["app"] = mapOf("version" to it) }
            if (k.device.isNotEmpty()) context["device"] = k.device
            val headers = LinkedHashMap<String, String>()
            headers["authorization"] = "Bearer ${k.key}"
            headers["content-type"] = "application/json"
            k.token()?.let { headers["ket-user-token"] = it }
            // Exposures are logged by the SDK on read, through the event queue.
            val body = toJson(mapOf("context" to context, "exposures" to "none")).toByteArray(Charsets.UTF_8)
            val res = k.http.request("POST", "${k.host}/f/v1/evaluate", headers, body)
            if (res.status !in 200..299) throw java.io.IOException("evaluate ${res.status}")
            val j = jsonObject(String(res.body, Charsets.UTF_8)) ?: throw java.io.IOException("evaluate: not JSON")
            if (ctx != ctxKey()) return // the identity moved on; the next run replaces this
            @Suppress("UNCHECKED_CAST")
            val flags = (j["flags"] as? Map<String, Any?>).orEmpty()
            synchronized(lock) {
                lastFetch = k.clock.now()
                retryMs = RETRY_MIN
            }
            load(flags, null, "remote", ctx, j["version"])
        } catch (e: Exception) {
            k.log("flag evaluation failed: $e")
            // Retried with backoff, so an app that started offline does not stay on defaults.
            synchronized(lock) {
                retryTask?.cancel()
                retryTask = k.net.schedule(retryMs) { refresh() }
                retryMs = minOf(RETRY_MAX, retryMs * 2)
            }
        }
    }

    /** [cacheMembers]: the cached members map (the payload carries them per flag otherwise). */
    private fun load(flags: Map<String, Any?>, cacheMembers: Map<*, *>?, src: String, ctx: String?, version: Any?) {
        val next = LinkedHashMap<String, FlagDetails>()
        val mem = HashMap<String, List<String>>()
        for ((key, raw) in flags) {
            val f = raw as? Map<*, *> ?: continue
            next[key] = FlagDetails(
                key = key,
                value = f["value"],
                variant = f["variant"] as? String,
                reason = f["reason"] as? String ?: "STATIC",
                ruleId = f["ruleId"] as? String,
                flagVersion = (f["fv"] as? Number)?.toLong(),
            )
            ((f["members"] ?: cacheMembers?.get(key)) as? List<*>)?.let { m -> mem[key] = m.filterIsInstance<String>() }
        }
        val prev = synchronized(lock) {
            val p = vals
            vals = next
            members = mem
            source = src
            p
        }
        if (src == "remote" && k.mayStore()) {
            val cached = next.mapValues { (_, d) ->
                LinkedHashMap<String, Any?>().apply {
                    put("value", d.value)
                    d.variant?.let { put("variant", it) }
                    put("reason", d.reason)
                    d.ruleId?.let { put("ruleId", it) }
                    d.flagVersion?.let { put("fv", it) }
                }
            }
            k.prefs.set(k.flagsKey, toJson(mapOf("ctx" to ctx, "version" to version, "flags" to cached, "members" to mem)))
        }
        notify(prev, next)
    }

    // Keys of either state: a flag that is gone (reset, unpublished) notifies as not found.
    private fun notify(prev: Map<String, FlagDetails>, next: Map<String, FlagDetails>) {
        for (key in prev.keys + next.keys) {
            val p = prev[key]
            val n = next[key]
            if (p != null && n != null && p.variant == n.variant && p.flagVersion == n.flagVersion && p.value == n.value) continue
            val d = n ?: FlagDetails(key, null, reason = "ERROR", errorCode = "flag_not_found")
            val ls = synchronized(lock) { listeners[key].orEmpty() + listeners["*"].orEmpty() }
            for (l in ls) {
                try {
                    l.onChange(d)
                } catch (e: Exception) {
                    k.log("flag listener threw: $e")
                }
            }
        }
    }

    // ---- hooks from Ket ----------------------------------------------------------------------

    /** reset(): forgets every value and the cache. */
    internal fun clear() {
        val prev = synchronized(lock) {
            val p = vals
            vals = emptyMap()
            members = emptyMap()
            p
        }
        k.prefs.set(k.flagsKey, null)
        notify(prev, emptyMap())
    }

    /** A `cfg_version` seen on an ingest response; a change means the flags changed. */
    internal fun cfgVersion(v: Any?) {
        val changed = synchronized(lock) {
            val c = cfgSeen && v != cfg
            cfg = v
            cfgSeen = true
            c
        }
        if (changed) refresh()
    }

    internal fun foreground() {
        if (k.clock.now() - synchronized(lock) { lastFetch } > POLL_AFTER) refresh()
    }
}
