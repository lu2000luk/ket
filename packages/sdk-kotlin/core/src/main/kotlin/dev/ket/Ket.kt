package dev.ket

import dev.ket.wire.CONSENT_AI_LOGGING
import dev.ket.wire.CONSENT_COOKIELESS
import dev.ket.wire.ENVELOPE_CONTENT_TYPE
import dev.ket.wire.EnvelopeItem
import dev.ket.wire.encodeEnvelope
import dev.ket.wire.exceptionEntry
import dev.ket.wire.exceptionList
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

/** The JSON a freeze reads at once: about one 4 MiB request body, so the first build usually fits. */
private const val FREEZE_BYTES = 4L * 1024 * 1024

/** 06 §2.1: the same handled exception at most once per 5 s, and at most 30 per minute. */
private const val CRASH_REPEAT_MS = 5_000L
private const val CRASHES_PER_MINUTE = 30

/** How long the crashing thread waits for an unpersisted crash to be sent (06 §2.1). */
private const val CRASH_SEND_WAIT = 2_000L
private val RETRYABLE = setOf(404, 405, 408, 421, 429)
private val ASCII_TOKEN = Regex("^[\\x21-\\x7e]{1,4096}$")

/** Default `AUTO` is granted with no recorded decision (consent bits 0) until a decision (setConsent, optIn / optOut). */
public enum class ConsentMode { AUTO, GRANTED, PENDING, DENIED }

/** 06 §5.3.1: the consent purposes, in bit order; [key] is the wire name. */
public enum class Purpose(internal val bit: Int, public val key: String) {
    ANALYTICS(CONSENT_ANALYTICS, "analytics"),
    MARKETING(CONSENT_MARKETING, "marketing"),
    PERSONALIZATION(CONSENT_PERSONALIZATION, "personalization"),
    REPLAY(CONSENT_REPLAY, "replay"),
    AI_LOGGING(CONSENT_AI_LOGGING, "ai_logging"),
}

public enum class PurposeState { GRANTED, DENIED, PENDING }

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
    /**
     * Cookieless mode (02 §3.1): no persistent identifiers. Identity, queue and flag cache stay in memory, events
     * carry consent bit 15 (Ket derives a daily anonymous id), and identify / alias are disabled.
     */
    public val cookieless: Boolean = false,
    /**
     * Crash reporting (06 §2.1): uncaught exceptions are written to disk on the crashing thread and sent on the next
     * start; the Android layer adds the ANR watchdog and `ApplicationExitInfo`.
     */
    public val captureCrashes: Boolean = true,
    /** Share of crashes kept, 0..1 (06 §2.1). */
    public val crashSampleRate: Double = 1.0,
    /** Regexes; a crash whose `Type: message` (of any exception in the chain) matches one is not stored or sent. */
    public val ignoreErrors: List<String> = emptyList(),
    /** Runs on the crash item (06 §2.2) before it is stored, for redaction; return null to drop the crash. */
    public val beforeSendCrash: ((Map<String, Any?>) -> Map<String, Any?>?)? = null,
    /** Zero-config tracing (21 §6.3): false keeps it off whatever the env's tracing settings say. */
    public val tracing: Boolean = true,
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
    /** Where crash envelopes wait for the next start; null keeps them in memory (no persistence, cookieless). */
    public val crashDir: java.io.File? = null,
    /** Where custom UI files (19 §7.7, content-addressed) are cached; null keeps them in memory. */
    public val uiDir: java.io.File? = null,
    /** Called by [Ket.shutdown] (the Android layer unregisters its callbacks). */
    public val onShutdown: () -> Unit = {},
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
    private val persist = config.persistence && !config.cookieless
    private val onShutdown = platform.onShutdown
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

    /** The per-purpose consent decision (06 §5.3.2), null before one; optIn / optOut grant or deny every purpose. */
    private var pur: Map<Purpose, Boolean>? = null
    private var decAt = 0L
    private val consentListeners = java.util.concurrent.CopyOnWriteArrayList<(Map<Purpose, PurposeState>) -> Unit>()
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
    private val uiDir = platform.uiDir

    // Send-loop state: only touched on `net`.
    private var pausedUntil = 0L
    private var forceJson = false
    private var deflateOk = true
    private var capsAt = Long.MIN_VALUE / 2
    private val nextAt = HashMap<String, Long>()
    private val attempts = HashMap<String, Int>()

    /** Frames created by this instance; any other frame in the store has had a send before. */
    private val fresh = HashSet<String>()

    private var stopped = false
    private val crashes: CrashStore = platform.crashDir?.takeIf { persist }?.let { FileCrashStore(it) } ?: MemoryCrashStore()
    private var previousHandler: Thread.UncaughtExceptionHandler? = null
    private val crashHandler = Thread.UncaughtExceptionHandler { t, e -> uncaught(t, e) }
    private val ignore = config.ignoreErrors.map { Regex(it) }

    /** One crash send at a time, so the crashing thread and `net` never post the same envelope. */
    private val crashSend = Any()

    // captureException repeat limits, under `lock`
    private val crashSeen = HashMap<String, Long>()
    private var crashMinute = Long.MIN_VALUE / 2
    private var crashCount = 0

    /** The app version and build seen at start, written once storing is allowed (a consent granted later). */
    private var appSeen: String? = null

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
        val cd = ps?.get("cd") as? Map<*, *>
        val cp = cd?.get("p") as? Map<*, *>
        pur = if (cp != null) {
            decAt = (cd["at"] as? Number)?.toLong() ?: 0L
            Purpose.entries.associateWith { cp[it.key] == true }
        } else {
            when (ps?.get("dec")) {
                "granted" -> Purpose.entries.associateWith { true }
                "denied" -> Purpose.entries.associateWith { false }
                else -> null
            }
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
        if (config.captureCrashes) {
            previousHandler = Thread.getDefaultUncaughtExceptionHandler()
            Thread.setDefaultUncaughtExceptionHandler(crashHandler)
        }
        // crashes of an earlier run
        if (crashes.ids().isNotEmpty()) net.execute { sendCrashes() }
    }

    private inline fun guard(f: () -> Unit) {
        try {
            f()
        } catch (e: Exception) {
            log("storage failed: $e")
        }
    }

    // ---- identity, consent, session ---------------------------------------------------------

    /** The analytics state: what capture, storage and sending follow. */
    private fun consentState(): ConsentMode = when (pur?.get(Purpose.ANALYTICS)) {
        true -> ConsentMode.GRANTED
        false -> ConsentMode.DENIED
        null -> if (c.consent == ConsentMode.AUTO) ConsentMode.GRANTED else c.consent
    }

    private fun purposeState(p: Purpose): PurposeState {
        if (c.cookieless && p != Purpose.ANALYTICS) return PurposeState.DENIED
        pur?.let { return if (it[p] == true) PurposeState.GRANTED else PurposeState.DENIED }
        return when (consentState()) {
            ConsentMode.GRANTED -> PurposeState.GRANTED
            ConsentMode.DENIED -> PurposeState.DENIED
            else -> PurposeState.PENDING
        }
    }

    private fun consentStates(): Map<Purpose, PurposeState> = Purpose.entries.associateWith { purposeState(it) }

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
                    ) + decision(),
                ),
            )
            appSeen?.let { prefs.set(appKey, it) }
            appSeen = null
        } else {
            prefs.set(psKey, pur?.let { toJson(decision()) })
        }
    }

    /** The stored decision: `dec` (the analytics state, read by older versions) and `cd` (every purpose). */
    private fun decision(): Map<String, Any?> = pur?.let { p ->
        mapOf(
            "dec" to if (p[Purpose.ANALYTICS] == true) "granted" else "denied",
            "cd" to mapOf("p" to p.mapKeys { it.key.key }, "at" to decAt),
        )
    }.orEmpty()

    private fun consentBits(): Int = consentBase() or (if (c.cookieless) CONSENT_COOKIELESS else 0)

    private fun consentBase(): Int {
        if (pur != null) {
            return Purpose.entries.fold(CONSENT_PRESENT) { b, p ->
                if (purposeState(p) == PurposeState.GRANTED) b or p.bit else b
            }
        }
        val s = consentState()
        if (s == ConsentMode.DENIED) return CONSENT_PRESENT
        if (s == ConsentMode.GRANTED && c.consent == ConsentMode.GRANTED) {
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
        anonymousId: String? = null,
    ) {
        val state: ConsentMode
        val ev: KpkEvent
        // `$consent` is strictly necessary (06 §5.3.2): recorded even while analytics is denied
        val proof = name == "\$consent"
        synchronized(lock) {
            state = consentState()
            if ((state == ConsentMode.DENIED && !proof) || stopped) return
            val now = clock.now()
            ev = KpkEvent(
                event = name,
                ts = now,
                // Mobile persists events one by one and may re-batch them: every event gets a uuid (SDK_SPEC.md §4).
                uuid = uuidv7(now),
                anonymousId = anonymousId ?: aid,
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
        if (out != null && before != null && !proof) {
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
            if (proof && state != ConsentMode.GRANTED) {
                sendProof(out!!)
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

    // shortcut: one attempt, memory only; a lost record is re-sent with the next decision, not retried
    private fun sendProof(ev: KpkEvent) {
        val body = toJson(eventToMap(ev)).toByteArray(Charsets.UTF_8)
        net.execute {
            try {
                http.request(
                    "POST",
                    "$host/i/v1/e",
                    mapOf("authorization" to "Bearer $key", "content-type" to "application/json"),
                    body,
                )
            } catch (e: Exception) {
                log("consent record not sent: $e")
            }
        }
    }

    private fun enqueue(ev: KpkEvent) {
        val json = toJson(eventToMap(ev))
        io.execute {
            try {
                // optOut between capture and this write: its clear() already ran, so nothing may be stored now
                if (synchronized(lock) { consentState() == ConsentMode.DENIED }) return@execute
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
                if (store.count() > 0 || store.head() != null) armFlush()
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
        fresh.remove(f.id)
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
        val pending = store.pending(MAX_BATCH, FREEZE_BYTES)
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

    /** Capped at [BACKOFF_CAP]: a proxy in front of Ket must not stall the whole queue for hours. */
    private fun retryAfterMs(res: HttpResponse): Long {
        val v = res.headers["retry-after"] ?: return 0
        val ms = v.trim().toLongOrNull()?.let { if (it > Long.MAX_VALUE / 1000) Long.MAX_VALUE else it * 1000 } ?: try {
            val at = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss zzz", Locale.US).parse(v)?.time ?: return 0
            at - clock.now()
        } catch (e: java.text.ParseException) {
            0
        }
        return ms.coerceIn(0, BACKOFF_CAP.toLong())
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
                fresh.remove(f.id)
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
                // false: a cap eviction removed the frame (its events are counted as dropped), so it stays gone
                if (store.replace(f.id, halves.map { it!!.record() })) halves.forEach { fresh.add(it!!.id) }
                nextAt.remove(f.id)
                attempts.remove(f.id)
                fresh.remove(f.id)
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
        val uiKey = "ket:$h:ui"
        val ket get() = this@Ket
        val appVersion get() = context["\$app_version"] as? String
        val device get() = platformDevice

        fun mayStore() = synchronized(lock) { this@Ket.mayStore() }

        fun identity(): Pair<String, String?> = synchronized(lock) { aid to uid }

        fun token(): String? = synchronized(lock) { uid?.let { tokens[it] } }

        fun log(msg: String) = this@Ket.log(msg)

        fun emit(name: String, props: Map<String, Any?>) = this@Ket.emit(name, props)

        val io get() = this@Ket.io
        val random get() = this@Ket.random
        val context get() = this@Ket.context
        val client get() = c.client

        /** The current session id, without counting as activity. */
        fun session(): String = synchronized(lock) { ses?.id ?: touch(clock.now()) }

        /** Analytics consent granted: spans are recorded (21 §6.1). */
        fun recording(): Boolean = synchronized(lock) { consentState() == ConsentMode.GRANTED }
    }

    private var tracingInst: KetTracing? = null

    /** Zero-config tracing (21 §6.3); the platform layer starts it after init. */
    public val tracing: KetTracing
        get() = synchronized(lock) { tracingInst ?: KetTracing(Internals(), c.tracing).also { tracingInst = it } }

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
        if (c.cookieless) return log("identify is disabled in cookieless mode")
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
        if (c.cookieless) return log("alias is disabled in cookieless mode")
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

    /** Grants every purpose (a `$consent` record), then sends `$opt_in`. */
    public fun optIn() {
        grantAll()
        emit("\$opt_in")
    }

    /** Denies every purpose: stops capture, clears the queue, stored crashes, session and flag cache. */
    public fun optOut(): Unit = denyAll()

    /**
     * Records a consent decision (06 §5.3.2): purposes not named keep their granted / denied state. A `$consent` proof
     * record is sent even when analytics is denied. Revoking analytics wipes what it allowed: held and queued events,
     * stored crashes, the session, the flag cache and the identity (a new anonymous id, no app user).
     */
    public fun setConsent(update: Map<Purpose, Boolean>, source: String = "api", policyVersion: String? = null) {
        val before: ConsentMode
        val after: ConsentMode
        val states: Map<Purpose, PurposeState>
        // the proof names who decided: a revoke below wipes the identity
        val whoAid: String
        val whoUid: String?
        synchronized(lock) {
            whoAid = aid
            whoUid = uid
            before = consentState()
            pur = Purpose.entries.associateWith { update[it] ?: (purposeState(it) == PurposeState.GRANTED) }
            decAt = clock.now()
            after = consentState()
            if (after == ConsentMode.DENIED && before != ConsentMode.DENIED) {
                held = ArrayList()
                forgetSession()
                aid = newAnonymousId()
                uid = null
                sp = emptyMap()
                groups = emptyMap()
            }
            save()
            if (after == ConsentMode.GRANTED && before != ConsentMode.GRANTED) release()
            states = consentStates()
        }
        if (after == ConsentMode.DENIED && before != ConsentMode.DENIED) {
            if (persist) prefs.set("ket:$h:flags", null)
            io.execute {
                guard { store.clear() }
                // stored crashes carry the user's identity and token, recorded while consent was granted
                guard { synchronized(crashSend) { crashes.ids().forEach(crashes::delete) } }
            }
        }
        emit(
            "\$consent",
            buildMap {
                put("purposes", states.entries.associate { (p, s) -> p.key to s.name.lowercase() })
                policyVersion?.let { put("policy_version", it) }
                put("source", source)
            },
            appUserId = whoUid,
            anonymousId = whoAid,
        )
        for (l in consentListeners) {
            try {
                l(states)
            } catch (e: Exception) {
                log("consent listener threw: $e")
            }
        }
        if (after == ConsentMode.GRANTED) drain(false)
    }

    public fun grantAll(source: String = "api"): Unit = setConsent(Purpose.entries.associateWith { true }, source)

    public fun denyAll(source: String = "api"): Unit = setConsent(Purpose.entries.associateWith { false }, source)

    /** Every purpose's state now. */
    public fun consent(): Map<Purpose, PurposeState> = synchronized(lock) { consentStates() }

    /** Called after every decision; returns a function that removes the listener. */
    public fun onConsentChange(listener: (Map<Purpose, PurposeState>) -> Unit): () -> Unit {
        consentListeners.add(listener)
        return { consentListeners.remove(listener) }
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
        // Nothing stored (no persistence, cookieless): no previous version to compare, so installs cannot be told apart.
        if (!c.captureLifecycle || !persist) return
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
        synchronized(lock) {
            appSeen = toJson(cur)
            // pending consent: save() writes it once granted, so a later start does not report the install again
            if (mayStore()) save()
        }
    }

    // ---- crashes (06 §2) -----------------------------------------------------------------------

    private fun uncaught(thread: Thread, e: Throwable) {
        try {
            crash(exceptionList(e, "UncaughtExceptionHandler", false), "fatal", false, null, mapOf("thread" to thread.name))?.let { (id, env) ->
                crashes.put(id, env)
                // Without a crash directory the report dies with the process: send it now, on a fresh thread (the
                // crashing one may be the main thread, where Android forbids network I/O), waiting at most 2 s.
                if (!crashes.durable) {
                    val t = Thread({ sendCrashes() }, "ket-crash").apply { isDaemon = true }
                    t.start()
                    t.join(CRASH_SEND_WAIT)
                }
            }
        } catch (x: Throwable) {
            log("crash report failed: $x")
        }
        val prev = previousHandler
        if (prev != null) {
            prev.uncaughtException(thread, e)
        } else {
            System.err.print("Exception in thread \"${thread.name}\" ")
            e.printStackTrace()
        }
    }

    /**
     * Builds the envelope (06 §2.2): its id and bytes; null when stopped, ignored, sampled out or dropped by
     * `beforeSendCrash`. Runs on any thread, the crashing one too.
     */
    private fun crash(
        exceptions: List<Map<String, Any?>>,
        level: String,
        handled: Boolean,
        timestamp: Long?,
        extra: Map<String, Any?>?,
    ): Pair<String, ByteArray>? {
        if (exceptions.any { x -> ignore.any { it.containsMatchIn("${x["type"]}: ${x["value"]}") } }) return null
        if (c.crashSampleRate < 1.0 && random() >= c.crashSampleRate) return null
        val now = clock.now()
        val id = uuidv7(now)
        val item = LinkedHashMap<String, Any?>()
        val header = LinkedHashMap<String, Any?>()
        header["sdk"] = mapOf("name" to (context["\$lib"] ?: "ket-kotlin"), "version" to LIB_VERSION)
        header["sent_at"] = isoUtc(now)
        header["event_id"] = id
        val f: KetFlags?
        item["event_id"] = id
        item["timestamp"] = timestamp ?: now
        item["platform"] = "java"
        item["level"] = level
        item["handled"] = handled
        synchronized(lock) {
            if (stopped) return null
            f = flagsInst
            header["consent"] = consentBits()
            // identity follows consent (06 §2.1): only with analytics granted
            if (consentState() == ConsentMode.GRANTED) {
                item["user"] = LinkedHashMap<String, Any?>().apply {
                    uid?.let { put("app_user_id", it) }
                    if (!c.cookieless) put("anonymous_id", aid)
                }
                ses?.let { item["session_id"] = it.id }
                uid?.let { tokens[it] }?.let { header["user_token"] = it }
            }
        }
        (context["\$app_version"] as? String)?.let { v -> item["release"] = (context["\$app_namespace"] as? String)?.let { "$it@$v" } ?: v }
        (context["\$app_build"] as? String)?.let { item["dist"] = it }
        c.client?.let { item["client"] = it }
        item["exception"] = exceptions
        item["contexts"] = mapOf(
            "os" to mapOf("name" to context["\$os"], "version" to context["\$os_version"]),
            "device" to mapOf("model" to context["\$device_model"], "manufacturer" to context["\$device_manufacturer"]),
            "app" to mapOf("app_version" to context["\$app_version"], "app_build" to context["\$app_build"]),
        )
        // 05 §7.1: crashes by variant
        val x = LinkedHashMap<String, Any?>(extra.orEmpty())
        f?.active()?.takeIf { it.isNotEmpty() }?.let { x["\$active_flags"] = it }
        if (x.isNotEmpty()) item["extra"] = x
        val bs = c.beforeSendCrash
        val out = if (bs == null) {
            item
        } else {
            try {
                bs(item)
            } catch (e: Exception) {
                log("beforeSendCrash threw; crash kept: $e")
                item
            }
        }
        if (out == null) {
            log("crash dropped by beforeSendCrash")
            return null
        }
        return id to encodeEnvelope(toJson(header), listOf(EnvelopeItem("ket.crash", toJson(out).toByteArray(Charsets.UTF_8))))
    }

    /** False when this handled exception repeats within 5 s, or 30 were recorded this minute (06 §2.1). */
    private fun admit(exceptions: List<Map<String, Any?>>): Boolean {
        val top = exceptions.lastOrNull()
        val frame = ((top?.get("stacktrace") as? Map<*, *>)?.get("frames") as? List<*>)?.lastOrNull()
        val k = "${top?.get("type")}|${top?.get("value")}|$frame"
        val now = clock.now()
        synchronized(lock) {
            if (now - crashMinute >= 60_000) {
                crashMinute = now
                crashCount = 0
            }
            crashSeen.entries.removeAll { now - it.value >= CRASH_REPEAT_MS }
            if (k in crashSeen || crashCount >= CRASHES_PER_MINUTE) return false
            crashSeen[k] = now
            crashCount++
            return true
        }
    }

    /** Builds the crash on the caller's thread and stores it on `io` (never on the caller's), then sends it. */
    private fun record(exceptions: List<Map<String, Any?>>, level: String, handled: Boolean, timestamp: Long?, extra: Map<String, Any?>?): String? {
        val (id, env) = try {
            crash(exceptions, level, handled, timestamp, extra)
        } catch (e: Exception) {
            log("could not build a crash: $e")
            null
        } ?: return null
        io.execute {
            try {
                crashes.put(id, env)
                net.execute { sendCrashes() }
            } catch (e: Exception) {
                log("could not store a crash: $e")
            }
        }
        return id
    }

    /** Sends stored envelopes, oldest first; a retryable failure leaves the rest for the next start or crash. */
    private fun sendCrashes() {
        synchronized(crashSend) { sendStoredCrashes() }
    }

    private fun sendStoredCrashes() {
        for (id in crashes.ids()) {
            val body = crashes.read(id) ?: continue
            val res = try {
                http.request("POST", "$host/i/v1/envelope", mapOf("authorization" to "Bearer $key", "content-type" to ENVELOPE_CONTENT_TYPE), body)
            } catch (e: Exception) {
                log("crash send failed: $e")
                return
            }
            val s = res.status
            if (s == 401 || s == 403 || s >= 500 || s in RETRYABLE) return
            if (s !in 200..299) log("crash $id dropped: rejected with $s")
            crashes.delete(id)
        }
    }

    /** A handled exception as a `ket.crash` with `$active_flags`, sent in the background. Returns its id. */
    public fun captureException(t: Throwable, extra: Map<String, Any?>? = null): String? {
        val ex = exceptionList(t, "captureException", true)
        if (!admit(ex)) {
            log("repeated handled exception dropped (06 §2.1 rate limit)")
            return null
        }
        return record(ex, "error", true, null, extra)
    }

    /**
     * Platform hook (the ANR watchdog, `ApplicationExitInfo`): a crash with an explicit [type], [message] and
     * [stack] (the crashing thread's, newest frame first as the JVM gives it).
     */
    public fun reportCrash(
        type: String,
        message: String?,
        stack: Array<StackTraceElement>,
        mechanism: String,
        handled: Boolean = false,
        level: String = "error",
        timestamp: Long? = null,
    ): String? = record(listOf(exceptionEntry(type, message, stack, mechanism, handled)), level, handled, timestamp, null)

    /**
     * Stops the client: later calls capture nothing, what is queued is sent in the background, then the SDK threads
     * end and the crash handler is removed. The instance cannot be used again.
     */
    public fun shutdown() {
        synchronized(lock) {
            if (stopped) return
            stopped = true
            flushTask?.cancel()
            flushTask = null
        }
        if (Thread.getDefaultUncaughtExceptionHandler() === crashHandler) Thread.setDefaultUncaughtExceptionHandler(previousHandler)
        io.execute {
            drain(true)
            net.execute {
                synchronized(lock) {
                    retryTask?.cancel()
                    tokenPool?.shutdown()
                }
                io.close()
                net.close()
            }
        }
        onShutdown()
    }

    // ---- feedback (06 §3.6) and custom UIs (19 §7.7) -------------------------------------------

    /**
     * Sends a `ket.feedback` item in an envelope to `/i/v1/envelope` and returns its server id. Blocking: call it off
     * the main thread ([sendFeedback] is the asynchronous form). A survey response has `source = "survey"` and
     * `metadata = {survey_id, answers}`. Throws [java.io.IOException] on a network error or a refusal.
     */
    public fun postFeedback(
        message: String,
        source: String? = null,
        metadata: Map<String, Any?>? = null,
        kind: String? = null,
        email: String? = null,
        sentiment: String? = null,
        /** `crash_id`, `event_id`, … (06 §3.6). */
        links: Map<String, Any?>? = null,
    ): String? {
        require(message.isNotBlank() || source == "survey") { "a message is required" }
        val now = clock.now()
        val item = LinkedHashMap<String, Any?>()
        val header = LinkedHashMap<String, Any?>()
        header["sent_at"] = isoUtc(now)
        header["sdk"] = mapOf("name" to (context["\$lib"] ?: "ket-kotlin"), "version" to LIB_VERSION)
        item["feedback_id"] = uuidv7(now)
        item["timestamp"] = now
        kind?.let { item["kind"] = it }
        sentiment?.let { item["sentiment"] = it }
        if (message.isNotEmpty()) item["message"] = message
        email?.let { item["email"] = it }
        metadata?.let { item["metadata"] = it }
        links?.let { item["links"] = it }
        source?.let { item["source"] = it }
        c.client?.let { item["client"] = it }
        (context["\$app_version"] as? String)?.let { item["release"] = it }
        synchronized(lock) {
            check(!stopped) { "Ket was shut down" }
            header["consent"] = consentBits()
            if (consentState() == ConsentMode.GRANTED) {
                ses?.let { item["session_id"] = it.id }
                item["user"] = LinkedHashMap<String, Any?>().apply {
                    if (!c.cookieless) put("anonymous_id", aid)
                    uid?.let { put("app_user_id", it) }
                }
                uid?.let { tokens[it] }?.let { header["user_token"] = it }
            }
        }
        val body = encodeEnvelope(toJson(header), listOf(EnvelopeItem("ket.feedback", toJson(item).toByteArray(Charsets.UTF_8))))
        val res = http.request("POST", "$host/i/v1/envelope", mapOf("authorization" to "Bearer $key", "content-type" to ENVELOPE_CONTENT_TYPE), body)
        if (res.status !in 200..299) throw java.io.IOException("feedback refused (${res.status})")
        val fb = (jsonObject(String(res.body, Charsets.UTF_8))?.get("feedback") as? List<*>)?.firstOrNull() as? Map<*, *>
        return fb?.get("id") as? String
    }

    /** [postFeedback] on an SDK thread; [callback] gets the id or the error. */
    public fun sendFeedback(
        message: String,
        source: String? = null,
        metadata: Map<String, Any?>? = null,
        kind: String? = null,
        callback: ((String?, Exception?) -> Unit)? = null,
    ) {
        net.execute {
            val r = try {
                postFeedback(message, source, metadata, kind) to null
            } catch (e: Exception) {
                log("feedback send failed: $e")
                null to e
            }
            callback?.invoke(r.first, r.second)
        }
    }

    /** Custom UIs from the UI Kit (19 §7.7): descriptors, the file cache, and sessions for the webview host. */
    public val ui: KetUi by lazy { KetUi(Internals(), uiDir) }

    /** Computed values (`/c/v1`, 02 §11.2) for the app and the current user. */
    public val computed: KetComputed by lazy { KetComputed(Internals()) }

    /** The first activity started. */
    public fun appForegrounded() {
        if (crashes.ids().isNotEmpty()) net.execute { sendCrashes() }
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
