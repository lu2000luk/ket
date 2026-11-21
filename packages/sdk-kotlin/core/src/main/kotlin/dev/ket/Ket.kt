package dev.ket

import dev.ket.wire.CONSENT_AI_LOGGING
import dev.ket.wire.CONSENT_ANALYTICS
import dev.ket.wire.CONSENT_MARKETING
import dev.ket.wire.CONSENT_PERSONALIZATION
import dev.ket.wire.CONSENT_PRESENT
import dev.ket.wire.CONSENT_REPLAY
import dev.ket.wire.EncodeReport
import dev.ket.wire.KpkEvent
import dev.ket.wire.KpkIdentity
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.concurrent.Callable
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

public const val LIB_VERSION: String = "0.1.0"

private const val KPK = "application/vnd.ket.kpk"
private const val MAX_BATCH = 1000
private const val HOLD_MAX = 100
private const val HOLD_MS = 30_000L
private const val BACKOFF_BASE = 1000.0
private const val BACKOFF_CAP = 300_000.0
private const val MAX_AGE = 7 * DAY
private const val TOKEN_TIMEOUT = 10_000L
private const val STORE_RETRY = 30_000L
private val RETRYABLE = setOf(404, 405, 408, 421, 429)
private val ASCII_TOKEN = Regex("^[\\x21-\\x7e]{1,4096}$")

/** Default `AUTO` is granted with no recorded decision (consent bits 0) until optIn / optOut. */
public enum class ConsentMode { AUTO, GRANTED, PENDING, DENIED }

public enum class Wire { KPK, JSON }

/** Mints a Ket user token (01 §4.7) for [appUserId]; called on an SDK thread, bounded by a 10 s timeout. */
public fun interface UserTokenProvider {
    public fun token(appUserId: String): String?
}

public class KetConfig(
    /** Required: there is no default Ket domain (OD-75). One host serves /i, /f, /c and /ai. */
    public val host: String,
    public val consent: ConsentMode = ConsentMode.AUTO,
    /** false: identity, queue and flag cache live in memory only. */
    public val persistence: Boolean = true,
    /** Events that trigger a send. */
    public val flushAt: Int = 50,
    public val flushIntervalMs: Long = 30_000,
    /** 5..240. */
    public val sessionIdleMinutes: Int = 30,
    public val appVersion: String? = null,
    /** Client slug, e.g. "android". */
    public val client: String? = null,
    public val wire: Wire = Wire.KPK,
    public val debug: Boolean = false,
    /** The Ket user token for the identified user (01 §4.7). */
    public val userToken: String? = null,
    /** Called when no token is set for the current user or it expires within a minute. */
    public val userTokenProvider: UserTokenProvider? = null,
    /** Runs last, for redaction; return null to drop the event. */
    public val beforeSend: ((KpkEvent) -> KpkEvent?)? = null,
    /** `$app_installed`, `$app_updated`, `$app_opened`, `$app_backgrounded`, `$deep_link_opened`. */
    public val captureLifecycle: Boolean = true,
    /** `$screen` per resumed Activity, named after its class (opt-in: automatic names are often ugly). */
    public val captureScreens: Boolean = false,
)

/** What the platform supplies: storage, transport, threads and the device context. */
public class KetPlatform(
    public val queue: QueueStore,
    public val prefs: KeyValueStore,
    public val http: HttpTransport = UrlConnectionTransport(),
    public val clock: Clock = Clock.SYSTEM,
    /** Store writes, in capture order. */
    public val io: Scheduler = ExecutorScheduler("ket-io"),
    /** The send loop and flag fetches: one request in flight. */
    public val net: Scheduler = ExecutorScheduler("ket-net"),
    /** Event context (`$os`, `$lib`, …), merged into every event. */
    public val context: Map<String, Any?> = emptyMap(),
    /** `context.device` of flag evaluations (05 §6.2), e.g. os and osVersion. */
    public val device: Map<String, Any?> = emptyMap(),
    /** Reachability: the send timer waits while this is false. */
    public val online: () -> Boolean = { true },
    public val logger: (String) -> Unit = { System.err.println("[ket] $it") },
    /** In [0, 1): the backoff jitter. */
    public val random: () -> Double = { Math.random() },
)

private class Session(val id: String, val start: Long, var last: Long)

/**
 * The Ket client (SDK_SPEC.md): events, identity, consent, the offline queue with KPK transport, and flags.
 * Every method is safe to call from any thread and never blocks on storage or the network.
 */
public class Ket(private val key: String, config: KetConfig, platform: KetPlatform) {
    public companion object {
        /** The name of this instance's storage (a hash of key and host), as the platform layer names files. */
        public fun storageId(key: String, host: String): String = fnv("$key@${host.trimEnd('/')}")
    }

    private val c = config
    private val host = config.host.trimEnd('/')
    private val store = platform.queue
    private val prefs = platform.prefs
    private val http = platform.http
    private val clock = platform.clock
    private val io = platform.io
    private val net = platform.net
    private val online = platform.online
    private val random = platform.random
    private val logger = platform.logger
    private val persist = config.persistence
    private val flushAt = maxOf(1, config.flushAt)
    private val idleMs = config.sessionIdleMinutes.coerceIn(5, 240) * 60_000L
    private val h = storageId(key, host)
    private val psKey = "ket:$h:s"
    private val sesKey = "ket:$h:ses"
    private val appKey = "ket:$h:app"
    private val context: Map<String, Any?> = LinkedHashMap(platform.context).apply {
        putIfAbsent("\$lib_version", LIB_VERSION)
        config.appVersion?.let { put("\$app_version", it) }
        config.client?.let { put("\$client", it) }
    }

    @Volatile private var debugOn = config.debug

    private fun log(msg: String) {
        if (debugOn) logger(msg)
    }

    // Everything below is guarded by `lock`; storage and network run on `io` / `net`, never under it.
    private val lock = Any()
    private val counters = Counters()
    private var aid: String
    private var uid: String? = null
    private var sp: Map<String, Any?> = emptyMap()
    private var groups: Map<String, String> = emptyMap()

    /** The consent decision of optIn (true) / optOut (false). */
    private var dec: Boolean? = null
    private val tokens = HashMap<String, String>()
    private var ses: Session? = null
    private var sesSaved = 0L
    private var held = ArrayList<Pair<KpkEvent, Long>>()
    private var hint = 0
    private var flushTask: Cancellable? = null
    private var retryTask: Cancellable? = null
    private var drainPosted = false
    private var forceNext = false
    private var backgrounded = false
    private var flagsInst: KetFlags? = null
    private var tokenPool: ExecutorService? = null
    private val platformDevice = platform.device

    // Send-loop state: only touched on `net`.
    private var pausedUntil = 0L
    private var forceJson = false
    private var deflateOk = true
    private var capsAt = Long.MIN_VALUE / 2
    private val nextAt = HashMap<String, Long>()
    private val attempts = HashMap<String, Int>()

    /** Frames created by this instance; any other frame in the store has had a send before. */
    private val fresh = HashSet<String>()

    init {
        require(key.startsWith("ket_pk_")) { "Ket: init needs a public key (ket_pk_…)" }
        require(host.isNotBlank()) { "Ket: `host` is required (there is no default Ket domain)" }
        val ps = if (persist) jsonObject(prefs.get(psKey)) else null
        aid = ps?.get("aid") as? String ?: newAnonymousId()
        uid = ps?.get("uid") as? String
        @Suppress("UNCHECKED_CAST")
        sp = (ps?.get("sp") as? Map<String, Any?>).orEmpty()
        @Suppress("UNCHECKED_CAST")
        groups = (ps?.get("groups") as? Map<String, String>).orEmpty()
        dec = when (ps?.get("dec")) {
            "granted" -> true
            "denied" -> false
            else -> null
        }
        uid?.let { u -> config.userToken?.let { tokens[u] = it } }
        if (mayStore()) {
            val p = prefs.get(sesKey)?.split('.')
            val start = p?.getOrNull(1)?.toLongOrNull() ?: 0
            val last = p?.getOrNull(2)?.toLongOrNull() ?: 0
            if (p != null && p[0].isNotEmpty() && start > 0 && last > 0) ses = Session(p[0], start, last)
        }
        // Persisted frames from an earlier run are sent now; a denied state wipes what is left.
        when (consentState()) {
            ConsentMode.DENIED -> io.execute { guard { store.clear() } }
            ConsentMode.GRANTED -> io.execute {
                guard {
                    if (store.count() > 0 || store.head() != null) {
                        armFlush()
                        drain(false)
                    }
                }
            }
            else -> Unit
        }
        save()
    }

    private inline fun guard(f: () -> Unit) {
        try {
            f()
        } catch (e: Exception) {
            log("storage failed: $e")
        }
    }

    // ---- identity, consent, session ---------------------------------------------------------

    private fun consentState(): ConsentMode = when (dec) {
        true -> ConsentMode.GRANTED
        false -> ConsentMode.DENIED
        null -> if (c.consent == ConsentMode.AUTO) ConsentMode.GRANTED else c.consent
    }

    /** Nothing is stored before the user has decided, and nothing after a denial. */
    private fun mayStore() = persist && consentState() == ConsentMode.GRANTED

    private fun save() {
        if (!persist) return
        if (mayStore()) {
            prefs.set(
                psKey,
                toJson(
                    mapOf(
                        "aid" to aid,
                        "uid" to uid,
                        "sp" to sp,
                        "groups" to groups,
                        "dec" to dec?.let { if (it) "granted" else "denied" },
                    ),
                ),
            )
        } else {
            prefs.set(psKey, dec?.let { toJson(mapOf("dec" to if (it) "granted" else "denied")) })
        }
    }

    private fun consentBits(): Int {
        val s = consentState()
        if (s == ConsentMode.DENIED) return CONSENT_PRESENT
        if (s == ConsentMode.GRANTED && (dec != null || c.consent == ConsentMode.GRANTED)) {
            return CONSENT_PRESENT or CONSENT_ANALYTICS or CONSENT_MARKETING or CONSENT_PERSONALIZATION or
                CONSENT_REPLAY or CONSENT_AI_LOGGING
        }
        return 0
    }

    private fun touch(now: Long): String {
        var s = ses
        val renew = s == null || now - s.last > idleMs || now - s.start > DAY
        if (renew) {
            s = Session(uuidv7(now), now, now)
            ses = s
        } else {
            s.last = now
        }
        // The idle check survives a restart to within a few seconds, without a write per event.
        if (mayStore() && (renew || now - sesSaved > 5_000)) {
            prefs.set(sesKey, "${s.id}.${s.start}.${s.last}")
            sesSaved = now
        }
        return s.id
    }

    private fun forgetSession() {
        ses = null
        if (persist) prefs.set(sesKey, null)
    }

    // ---- capture ----------------------------------------------------------------------------

    internal fun emit(
        name: String,
        props: Map<String, Any?>? = null,
        set: Map<String, Any?>? = null,
        setOnce: Map<String, Any?>? = null,
        unset: List<String>? = null,
        appUserId: String? = null,
    ) {
        val state: ConsentMode
        val ev: KpkEvent
        synchronized(lock) {
            state = consentState()
            if (state == ConsentMode.DENIED) return
            val now = clock.now()
            ev = KpkEvent(
                event = name,
                ts = now,
                // Mobile persists events one by one and may re-batch them: every event gets a uuid (SDK_SPEC.md §4).
                uuid = uuidv7(now),
                anonymousId = aid,
                appUserId = appUserId ?: uid,
                sessionId = touch(now),
                context = context,
                consent = consentBits(),
                properties = LinkedHashMap(sp).apply { props?.let { putAll(it) } },
                set = set,
                setOnce = setOnce,
                unset = unset,
                groups = if (groups.isEmpty()) null else LinkedHashMap(groups),
            )
        }
        val cs = Counters()
        var out = sanitize(ev, cs, ::log)
        val before = c.beforeSend
        if (out != null && before != null) {
            out = try {
                before(out)
            } catch (e: Exception) {
                log("beforeSend threw; event kept: $e")
                out
            }
            if (out == null) {
                log("event dropped by beforeSend")
                return
            }
            out = sanitize(out, cs, ::log)
        }
        synchronized(lock) {
            counters.add(cs)
            if (out == null) {
                counters.dropped++
                return
            }
            if (state == ConsentMode.PENDING) {
                val now = clock.now()
                held = ArrayList(held.filter { now - it.second < HOLD_MS }.takeLast(HOLD_MAX - 1))
                held.add(out to now)
                return
            }
        }
        enqueue(out!!)
    }

    private fun enqueue(ev: KpkEvent) {
        val json = toJson(eventToMap(ev))
        io.execute {
            try {
                val d = store.put(json)
                val send = synchronized(lock) {
                    counters.dropped += d
                    ++hint >= flushAt
                }
                armFlush()
                if (send) drain(false)
            } catch (e: Exception) {
                log("could not persist an event: $e")
                synchronized(lock) { counters.dropped++ }
            }
        }
    }

    // ---- sending ----------------------------------------------------------------------------

    private fun armFlush() {
        synchronized(lock) {
            if (flushTask != null) return
            flushTask = net.schedule(c.flushIntervalMs) {
                synchronized(lock) { flushTask = null }
                // Offline: the timer waits for the next interval instead of trying.
                if (online()) drain(true) else armFlush()
            }
        }
    }

    private fun armRetry(ms: Long) {
        synchronized(lock) {
            retryTask?.cancel()
            retryTask = net.schedule(ms) {
                synchronized(lock) { retryTask = null }
                drain(true)
            }
        }
    }

    private fun drain(force: Boolean) {
        synchronized(lock) {
            if (consentState() != ConsentMode.GRANTED) return
            forceNext = forceNext || force
            if (drainPosted) return
            drainPosted = true
        }
        net.execute {
            val f = synchronized(lock) {
                drainPosted = false
                forceNext.also { forceNext = false }
            }
            try {
                pass(f)
                // Events a blocked or paused pass left behind are picked up by the next interval.
                if (store.count() > 0) armFlush()
            } catch (e: Exception) {
                // A failed store write: back off instead of spinning on the same frame.
                log("send loop failed: $e")
                armRetry(STORE_RETRY)
            }
        }
    }

    private fun give(f: Frame) {
        val s = f.stats ?: return
        synchronized(lock) {
            counters.dropped += s["dropped"] ?: 0
            counters.retries += s["retries"] ?: 0
            counters.droppedValues += s["dropped_values"] ?: 0
        }
    }

    private fun drop(f: Frame, why: String) {
        log("batch ${f.id} dropped: $why")
        store.replace(f.id, emptyList())
        synchronized(lock) { counters.dropped += f.events.size }
        give(f)
        nextAt.remove(f.id)
        attempts.remove(f.id)
    }

    private fun identityFor(evs: List<KpkEvent>): List<KpkIdentity> = synchronized(lock) {
        val out = ArrayList<KpkIdentity>()
        for (e in evs) {
            val u = e.appUserId ?: continue
            val t = tokens[u] ?: continue
            if (ASCII_TOKEN.matches(t) && out.none { it.appUserId == u }) out.add(KpkIdentity(u, t))
        }
        out
    }


    private fun ensureToken() {
        val provider = c.userTokenProvider ?: return
        // The token is filed under the user it was asked for, even if identify() races.
        val (u, t) = synchronized(lock) { uid to uid?.let { tokens[it] } }
        if (u == null || (t != null && tokenExp(t) - clock.now() > 60_000)) return
        try {
            val pool = synchronized(lock) {
                tokenPool ?: Executors.newSingleThreadExecutor { r -> Thread(r, "ket-token").apply { isDaemon = true } }.also { tokenPool = it }
            }
            // Bounded: it runs on the send thread.
            val minted = pool.submit(Callable { provider.token(u) }).get(TOKEN_TIMEOUT, TimeUnit.MILLISECONDS)
            if (minted != null) synchronized(lock) { tokens[u] = minted }
        } catch (e: Exception) {
            log("userTokenProvider failed: $e")
        }
    }

    private enum class Freeze { OK, EMPTY, RETRY }

    /** Removes queued events through an empty frame (the store's only delete), counting them as dropped. */
    private fun discard(keys: List<Long>, now: Long) {
        val id = uuidv7(now)
        val tomb = Frame(id, now, emptyList(), ByteArray(0), 0, emptyList(), null)
        if (store.freeze(keys, tomb.record())) {
            store.replace(id, emptyList())
            synchronized(lock) { counters.dropped += keys.size }
        }
    }

    /** Moves the oldest events into a frozen frame. */
    private fun freeze(): Freeze {
        val pending = store.pending(MAX_BATCH)
        if (pending.isEmpty()) return Freeze.EMPTY
        ensureToken()
        val queueLen = store.count()
        val now = clock.now()
        val keys = ArrayList<Long>()
        val events = ArrayList<KpkEvent>()
        for ((k, s) in pending) {
            val e = try {
                eventFromMap(jsonObject(s) ?: throw IllegalArgumentException("not JSON"))
            } catch (e: RuntimeException) {
                null
            }
            if (e != null) {
                keys.add(k)
                events.add(e)
            } else {
                log("corrupt queued event dropped")
                discard(listOf(k), now)
            }
        }
        if (events.isEmpty()) return Freeze.RETRY
        val id = uuidv7(now)
        var n = events.size
        while (true) {
            val evs = events.subList(0, n)
            val snap = synchronized(lock) { counters.copy() }
            val stats = LinkedHashMap<String, Long>(snap.nonZero())
            val attach = stats.isNotEmpty()
            if (attach) {
                stats["queue_len"] = queueLen.toLong()
                stats["oldest_ms"] = maxOf(0L, now - evs.minOf { it.ts })
            }
            val report = EncodeReport()
            val f = buildFrame(evs, id, identityFor(evs), if (attach) stats else null, now, deflateOk && c.wire != Wire.JSON, report)
            if (f == null) {
                if (n > 1) {
                    n = (n + 1) / 2
                    continue
                }
                // One event that no frame can hold: remove it instead of blocking the queue.
                discard(keys.subList(0, 1), now)
                return Freeze.RETRY
            }
            if (!store.freeze(keys.subList(0, n), f.record())) return Freeze.RETRY
            synchronized(lock) {
                counters.subtract(snap)
                counters.droppedValues += report.droppedValues
                hint = 0
            }
            fresh.add(id)
            return Freeze.OK
        }
    }

    private fun useJson() = c.wire == Wire.JSON || forceJson

    private fun retryAfterMs(res: HttpResponse): Long {
        val v = res.headers["retry-after"] ?: return 0
        v.trim().toLongOrNull()?.let { return maxOf(0, it * 1000) }
        return try {
            val at = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss zzz", Locale.US).parse(v)?.time ?: return 0
            maxOf(0, at - clock.now())
        } catch (e: java.text.ParseException) {
            0
        }
    }

    private fun post(f: Frame): HttpResponse? {
        val now = clock.now()
        val json = useJson()
        val body = if (json) {
            jsonBody(f, now)
        } else {
            f.bytes.copyOf().also { stamp(it, now, (attempts[f.id] ?: 0) > 0 || f.id !in fresh) }
        }
        val headers = mapOf("authorization" to "Bearer $key", "content-type" to if (json) "application/json" else KPK)
        return try {
            http.request("POST", "$host/i/v1/batch", headers, body)
        } catch (e: Exception) {
            log("send failed: $e")
            null
        }
    }

    private fun refreshCaps() {
        capsAt = clock.now()
        try {
            val res = http.request("GET", "$host/i/v1/capabilities", emptyMap(), null)
            val j = jsonObject(String(res.body, Charsets.UTF_8)) ?: return
            (j["kpk_versions"] as? List<*>)?.let { v -> forceJson = v.none { (it as? Number)?.toInt() == 1 } }
            (j["codecs"] as? List<*>)?.let { deflateOk = "deflate-raw" in it }
        } catch (e: Exception) {
            log("capabilities unavailable: $e")
        }
    }

    private fun sendable() = synchronized(lock) { consentState() == ConsentMode.GRANTED }

    private fun pass(force: Boolean) {
        if (c.wire != Wire.JSON && clock.now() - capsAt > DAY) refreshCaps()
        var aborts = 0
        while (true) {
            if (!sendable() || !online() || clock.now() < pausedUntil) return
            val rec = store.head()
            if (rec == null) {
                val n = store.count()
                if (n == 0 || (!force && n < flushAt)) return
                val r = freeze()
                if (r == Freeze.EMPTY) return
                if (r == Freeze.RETRY && ++aborts > 3) return
                continue
            }
            val f = try {
                Frame.from(rec)
            } catch (e: RuntimeException) {
                log("corrupt frame ${rec.id} dropped")
                store.replace(rec.id, emptyList())
                synchronized(lock) { counters.dropped += rec.eventCount }
                continue
            }
            val now = clock.now()
            if (now - f.created > MAX_AGE) {
                drop(f, "older than 7 days")
                continue
            }
            if (f.bytes.isEmpty()) {
                // A tombstone left by a crash between freeze and replace.
                drop(f, "empty frame")
                continue
            }
            val wait = (nextAt[f.id] ?: 0) - now
            if (wait > 0) return armRetry(wait)

            val res = post(f)
            val status = res?.status ?: 0
            if (status in 200..299) {
                store.replace(f.id, emptyList())
                nextAt.remove(f.id)
                attempts.remove(f.id)
                val j = jsonObject(String(res!!.body, Charsets.UTF_8))
                if (j != null && j.containsKey("cfg_version")) synchronized(lock) { flagsInst }?.cfgVersion(j["cfg_version"])
                continue
            }
            if (status == 413) {
                if (f.events.size < 2) {
                    drop(f, "a single event is over the size limit")
                    continue
                }
                val evs = withUuids(f.events, f.id)
                val mid = (evs.size + 1) / 2
                val halves = listOf(evs.subList(0, mid), evs.subList(mid, evs.size)).mapIndexed { i, part ->
                    buildFrame(
                        part,
                        uuidv7(now),
                        f.identity.filter { x -> part.any { it.appUserId == x.appUserId } },
                        if (i == 0) f.stats else null,
                        now,
                        deflateOk && !useJson(),
                    )?.copy(f.created + i)
                }
                if (halves.any { it == null }) {
                    drop(f, "cannot be split further")
                    continue
                }
                store.replace(f.id, halves.map { it!!.record() })
                halves.forEach { fresh.add(it!!.id) }
                nextAt.remove(f.id)
                attempts.remove(f.id)
                continue
            }
            if (status == 415) {
                deflateOk = false // until the next capabilities refresh
                if (f.codec == 0 || useJson()) {
                    drop(f, "unsupported codec")
                    continue
                }
                val r = buildFrame(withUuids(f.events, f.id), f.id, f.identity, f.stats, now, false)
                if (r == null) drop(f, "cannot re-encode") else store.replace(f.id, listOf(r.copy(f.created).record()))
                continue
            }
            if (status == 400 && !useJson() && String(res!!.body, Charsets.UTF_8).contains("unsupported_wire_version")) {
                forceJson = true // until the next capabilities refresh; this batch is resent as JSON
                capsAt = clock.now()
                continue
            }
            if (status == 401 || status == 403) {
                pausedUntil = clock.now() + HOUR
                log("ingest answered $status: sending paused for 1 h")
                armRetry(HOUR)
                return
            }
            if (status == 0 || status >= 500 || status in RETRYABLE) {
                val a = attempts[f.id] ?: 0
                attempts[f.id] = a + 1
                synchronized(lock) { counters.retries++ }
                val jitter = (random() * minOf(BACKOFF_CAP, BACKOFF_BASE * Math.pow(2.0, a.toDouble()))).toLong()
                nextAt[f.id] = clock.now() + maxOf(jitter, if (res != null) retryAfterMs(res) else 0)
                continue
            }
            drop(f, "rejected with $status")
        }
    }

    private fun release() {
        val now = clock.now()
        val bits = consentBits()
        val evs = held.filter { now - it.second < HOLD_MS }.map { it.first.copy(consent = bits) }
        held = ArrayList()
        for (e in evs) enqueue(e)
    }

    // ---- flags ------------------------------------------------------------------------------

    /** Platform access for [KetFlags]. */
    internal inner class Internals {
        val key get() = this@Ket.key
        val host get() = this@Ket.host
        val http get() = this@Ket.http
        val net get() = this@Ket.net
        val clock get() = this@Ket.clock
        val prefs get() = this@Ket.prefs
        val flagsKey = "ket:$h:flags"
        val appVersion get() = context["\$app_version"] as? String
        val device get() = platformDevice

        fun mayStore() = synchronized(lock) { this@Ket.mayStore() }

        fun identity(): Pair<String, String?> = synchronized(lock) { aid to uid }

        fun token(): String? = synchronized(lock) { uid?.let { tokens[it] } }

        fun log(msg: String) = this@Ket.log(msg)

        fun emit(name: String, props: Map<String, Any?>) = this@Ket.emit(name, props)
    }

    /** Remote-evaluated flags; created on first use (the first access fetches them). */
    public val flags: KetFlags
        get() = synchronized(lock) { flagsInst ?: KetFlags(Internals()).also { flagsInst = it } }

    private fun identityChanged(clear: Boolean) {
        val f = synchronized(lock) { flagsInst } ?: return
        if (clear) f.clear()
        net.execute {
            ensureToken()
            f.refresh()
        }
    }

    // ---- public API -------------------------------------------------------------------------

    /** A custom event; names starting with `$` are reserved for built-in events. */
    public fun track(event: String, properties: Map<String, Any?>? = null) {
        if (event.startsWith("$")) return log("\"$event\": names starting with \$ are reserved")
        emit(event, properties)
    }

    /** The same as [track]. */
    public fun capture(event: String, properties: Map<String, Any?>?): Unit = track(event, properties)

    /** `$identify`; the previous anonymous id is kept. [userToken] verifies the user (01 §4.7). */
    public fun identify(
        appUserId: String,
        set: Map<String, Any?>? = null,
        setOnce: Map<String, Any?>? = null,
        userToken: String? = null,
    ) {
        if (appUserId.isEmpty()) return log("identify needs an app user id")
        val changed = synchronized(lock) {
            if (uid != null && uid != appUserId) log("identify as a different user without reset(): call reset() on logout")
            userToken?.let { tokens[appUserId] = it }
            val ch = uid != appUserId
            uid = appUserId
            save()
            ch
        }
        if (changed || set != null || setOnce != null) emit("\$identify", emptyMap(), set = set, setOnce = setOnce)
        if (changed) identityChanged(false)
    }

    public fun alias(newId: String, previousId: String? = null) {
        emit("\$create_alias", mapOf("\$previous_id" to (previousId ?: anonymousId)), appUserId = newId)
    }

    public fun group(type: String, key: String, properties: Map<String, Any?>? = null) {
        synchronized(lock) {
            groups = LinkedHashMap(groups).apply { put(type, key) }
            save()
        }
        emit("\$groupidentify", mapOf("\$group_type" to type, "\$group_key" to key), set = properties)
    }

    public fun screen(name: String, properties: Map<String, Any?>? = null) {
        emit("\$screen", LinkedHashMap<String, Any?>().apply {
            put("\$screen_name", name)
            properties?.let { putAll(it) }
        })
    }

    public fun setUserProperties(set: Map<String, Any?>? = null, setOnce: Map<String, Any?>? = null, unset: List<String>? = null) {
        emit("\$set", emptyMap(), set = set, setOnce = setOnce, unset = unset)
    }

    /** Super properties, sent with every event and persisted. */
    public fun register(properties: Map<String, Any?>) {
        synchronized(lock) {
            sp = LinkedHashMap(sp).apply { putAll(map(properties, 0, counters, ::log, true)) }
            save()
        }
    }

    public fun unregister(key: String) {
        synchronized(lock) {
            sp = LinkedHashMap(sp).apply { remove(key) }
            save()
        }
    }

    /** Call on logout: new anonymous id and session, no app user (OD-41). */
    public fun reset() {
        synchronized(lock) {
            uid = null
            aid = newAnonymousId()
            sp = emptyMap()
            groups = emptyMap()
            // Tokens stay: events of the old user still queued are verified with them when frozen.
            forgetSession()
            save()
        }
        identityChanged(true)
    }

    public fun optIn() {
        synchronized(lock) {
            dec = true
            save()
            release()
        }
        emit("\$opt_in")
        drain(false)
    }

    /** Stops capture, clears the queue, session and flag cache; only the decision is kept. */
    public fun optOut() {
        synchronized(lock) {
            dec = false
            held = ArrayList()
            forgetSession()
            save()
        }
        if (persist) prefs.set("ket:$h:flags", null)
        io.execute { guard { store.clear() } }
    }

    public fun hasOptedOut(): Boolean = synchronized(lock) { consentState() == ConsentMode.DENIED }

    /** Sends everything queued so far (after the pending store writes), in the background. */
    public fun flush() {
        io.execute { drain(true) }
    }

    public fun debug(on: Boolean = true) {
        debugOn = on
    }

    /** Sets the Ket user token for the current user (also `identify(..., userToken)`). */
    public fun setUserToken(token: String?) {
        synchronized(lock) {
            val u = uid ?: return
            if (token != null) tokens[u] = token else tokens.remove(u)
        }
    }

    public val anonymousId: String get() = synchronized(lock) { aid }

    public val appUserId: String? get() = synchronized(lock) { uid }

    /** "ses_…" */
    public val sessionId: String get() = synchronized(lock) { sesForm((ses ?: Session(uuidv7(clock.now()), clock.now(), clock.now()).also { ses = it }).id) }

    // ---- platform hooks (called by the Android layer) -----------------------------------------

    /** Install / update detection from the stored previous version and build (02 §3.1). */
    public fun appVersionSeen(version: String?, build: String?) {
        if (!c.captureLifecycle) return
        val prev = jsonObject(prefs.get(appKey))
        val cur = mapOf("v" to version, "b" to build)
        when {
            prev == null -> emit("\$app_installed", mapOf("\$app_version" to version, "\$app_build" to build))
            prev["v"] != version || prev["b"] != build -> emit(
                "\$app_updated",
                mapOf(
                    "\$previous_version" to prev["v"],
                    "\$previous_build" to prev["b"],
                    "\$app_version" to version,
                    "\$app_build" to build,
                ),
            )
            else -> return
        }
        if (synchronized(lock) { mayStore() }) prefs.set(appKey, toJson(cur))
    }

    /** The first activity started. */
    public fun appForegrounded() {
        val fromBackground = synchronized(lock) { backgrounded }
        if (c.captureLifecycle) emit("\$app_opened", mapOf("\$from_background" to fromBackground))
        if (fromBackground) synchronized(lock) { flagsInst }?.foreground()
    }

    /** The last activity stopped: flush what is queued. */
    public fun appBackgrounded() {
        synchronized(lock) { backgrounded = true }
        if (c.captureLifecycle) emit("\$app_backgrounded")
        flush()
    }

    public fun deepLinkOpened(url: String) {
        if (c.captureLifecycle) emit("\$deep_link_opened", mapOf("\$url" to cleanUrl(url)))
    }
}
