package dev.ket

import dev.ket.flags.FlagResult
import dev.ket.flags.FlagType
import dev.ket.flags.checkType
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
    /** The detail of [reason], e.g. a policy's explore/exploit split (05 §8). */
    public val reasonDetail: String? = null,
) {
    override fun toString(): String = "FlagDetails($key=$value, variant=$variant, reason=$reason)"
}

public fun interface FlagListener {
    /** Called on an SDK thread; a removed flag arrives with reason `ERROR` and errorCode `flag_not_found`. */
    public fun onChange(details: FlagDetails)
}

private const val POLL_AFTER = 60_000L
private const val EXPOSED_MAX = 50_000
private const val ACTIVE_MAX = 50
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

    // `$active_flags` (05 §7.1): key → variant of the flags read, the first 50 keys
    private val active = LinkedHashMap<String, String>()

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
        read(f)
        return when (val v = f.value) {
            null -> false
            is Boolean -> v
            is Number -> v.toDouble().let { it != 0.0 && !it.isNaN() }
            is String -> v.isNotEmpty()
            else -> true
        }
    }

    public fun getBool(key: String, defaultValue: Boolean): Boolean = typed(key, defaultValue, FlagType.BOOLEAN) as Boolean

    public fun getString(key: String, defaultValue: String): String = typed(key, defaultValue, FlagType.STRING) as String

    public fun getNumber(key: String, defaultValue: Double): Double = (typed(key, defaultValue, FlagType.NUMBER) as Number).toDouble()

    /** Integer flags (R-14): a value that is not a whole number in ±(2^53 − 1) returns the default. */
    public fun getInt(key: String, defaultValue: Long): Long = (typed(key, defaultValue, FlagType.INTEGER) as Number).toLong()

    /** Enum flags (R-14): a value or default outside the flag's declared members returns the default. */
    public fun getEnum(key: String, defaultValue: String): String = typed(key, defaultValue, FlagType.ENUM) as String

    /** JSON flags: an object (Map) or array (List) value, else the default. */
    public fun getJson(key: String, defaultValue: Any?): Any? =
        typed(key, defaultValue, FlagType.JSON).takeIf { it is Map<*, *> || it is List<*> } ?: defaultValue

    /**
     * The details of [key] under the typed check of [type] (R-14, the evaluator's own `checkType`), without an
     * exposure: a missing flag is `ERROR` / `FLAG_NOT_FOUND`, a mismatch `ERROR` / `TYPE_MISMATCH`, both with [defaultValue].
     */
    @JvmOverloads
    public fun getDetails(key: String, defaultValue: Any?, type: FlagType? = null): FlagResult {
        val f = find(key) ?: return FlagResult(key, defaultValue, reason = "ERROR", errorCode = "FLAG_NOT_FOUND")
        return checkType(result(f), type, defaultValue, synchronized(lock) { members[key] })
    }

    private fun result(f: FlagDetails) =
        FlagResult(f.key, f.value, f.variant, f.reason, ruleId = f.ruleId, flagVersion = f.flagVersion, errorCode = f.errorCode)

    /** The value under the typed check, logging an exposure; else the default (not found, type mismatch, error). */
    private fun typed(key: String, def: Any?, type: FlagType): Any? {
        val f = find(key) ?: return def
        val r = checkType(result(f), type, def, synchronized(lock) { members[key] })
        if (r.reason == "ERROR") return def
        expose(f)
        read(f)
        return r.value
    }

    private fun read(f: FlagDetails) {
        synchronized(lock) {
            if (active.size < ACTIVE_MAX || f.key in active) active[f.key] = f.variant ?: toJson(f.value)
        }
    }

    /** `$active_flags` for crashes. */
    internal fun active(): Map<String, String> = synchronized(lock) { LinkedHashMap(active) }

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
                f.reasonDetail?.let { put("\$reason_detail", it) }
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
                reasonDetail = f["reasonDetail"] as? String,
            )
            ((f["enum"] ?: f["members"] ?: cacheMembers?.get(key)) as? List<*>)?.let { m -> mem[key] = m.filterIsInstance<String>() }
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
            active.clear() // `$active_flags` of the previous user must not tag the next one's crashes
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
