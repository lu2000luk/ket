package dev.ket.server

import dev.ket.wire.KpkEvent
import java.io.Closeable
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.function.DoubleSupplier

public const val LIB_VERSION: String = "0.1.0"

private const val LIB = "ket-jvm"
private const val KPK = "application/vnd.ket.kpk"
private const val MAX_BATCH = 1000
private const val BACKOFF_BASE = 1000.0
private const val BACKOFF_CAP = 300_000.0
private const val MAX_AGE = 7 * DAY
private val RETRYABLE = setOf(404, 405, 408, 421, 429)

public fun interface Logger {
    public fun log(message: String)
}

/** Runs last on every event, for redaction; null drops it. */
public fun interface BeforeSend {
    public fun apply(event: KpkEvent): KpkEvent?
}

/** Client options; every field has a default except [host]. */
public class KetServerOptions(
    /** Required: there is no default Ket host (OD-75). */
    public val host: String,
) {
    /** Events per batch trigger; default 500 (1..1000). */
    public var flushAt: Int = 500

    /** Batch interval; default 1000 ms. */
    public var flushIntervalMs: Long = 1000

    /** Events held in memory; past it the oldest are dropped and counted. Default 10,000. */
    public var maxQueue: Int = 10_000

    /** Per-request timeout; default 10 s. */
    public var timeoutMs: Long = 10_000

    /** The env identity secret, for [KetServer.mintUserToken]. */
    public var identitySecret: IdentitySecret? = null
    public var beforeSend: BeforeSend? = null
    public var debug: Boolean = false
    public var logger: Logger = Logger { System.err.println("[ket] $it") }

    /** Default: [JdkHttpTransport]. */
    public var transport: HttpTransport? = null
    public var clock: Clock = Clock.SYSTEM

    /** Timers (batching, retries, the stream watchdog). Default: one [DaemonScheduler], closed by shutdown. */
    public var scheduler: Scheduler? = null

    /** In [0, 1): backoff jitter. */
    public var random: DoubleSupplier = DoubleSupplier { Math.random() }

    // ---- local flag evaluation (05 §6.3) ----

    /** How long evaluations wait for the first rules payload after start; then `ERROR` / `NOT_READY`. */
    public var initTimeoutMs: Long = 2000

    /** Cache lifetime of `server`-locality results per context. */
    public var serverFlagTtlMs: Long = 30_000

    /** Timeout of the `POST /f/v1/evaluate` call for `server`-locality flags; then `ERROR` / `REMOTE_TIMEOUT`. */
    public var remoteTimeoutMs: Long = 50

    /** A rules payload file (`ket flags export`): flags evaluate from it with no network (air-gapped). */
    public var rulesPath: String? = null

    /** Tests drive the flag stream loop themselves. */
    internal var flagThread: Boolean = true
}

/**
 * One event. Who it is about: [userId] (the app user id), [anonymousId], or both (at least one).
 * Kotlin: `Capture("order_paid").apply { userId = "u_1"; properties = mapOf("total" to 42.5) }`.
 */
public class Capture(public val event: String) {
    public var userId: String? = null
    public var anonymousId: String? = null
    public var properties: Map<String, Any?>? = null

    /** Person properties. */
    public var set: Map<String, Any?>? = null
    public var setOnce: Map<String, Any?>? = null
    public var unset: List<String>? = null

    /** Group type → group key. */
    public var groups: Map<String, String>? = null

    /** Event time in epoch ms; default now. Server keys carry trusted timestamps. */
    public var timestamp: Long? = null
    public var uuid: String? = null

    /** A browser session id (canonical uuid) to join. */
    public var sessionId: String? = null
}

/**
 * The stateless server client (02 §14.1, SDK_SPEC.md §4), authenticated with an env `ket_sk_` key: a memory
 * queue, frozen KPK frames, one request in flight, local flag evaluation in [flags]. Thread-safe; capture never
 * blocks on the network.
 */
public class KetServer(private val key: String, options: KetServerOptions) : Closeable {
    init {
        require(key.startsWith("ket_sk_")) { "a ket_sk_ server key is required" }
        require(options.host.isNotBlank()) { "host is required" }
    }

    internal val o = options
    internal val host = options.host.trimEnd('/')
    internal val http: HttpTransport = options.transport ?: JdkHttpTransport()
    internal val clock = options.clock
    private val ownScheduler = options.scheduler == null
    internal val scheduler: Scheduler = options.scheduler ?: DaemonScheduler()
    private val flushAt = options.flushAt.coerceIn(1, MAX_BATCH)
    private val context = mapOf("\$lib" to LIB, "\$lib_version" to LIB_VERSION)
    internal val auth = "Bearer $key"

    // guarded by lock
    private val lock = Any()
    private val counters = Counters()
    private val queue = ArrayDeque<KpkEvent>()
    private var timer: Cancellable? = null
    private var posted = false
    internal var closed = false
        get() = synchronized(lock) { field }
        private set

    // guarded by sendLock: only the pass touches them, so one request is in flight
    private val sendLock = Any()
    private val frames = ArrayList<Frame>()
    private val sent = HashSet<String>()
    private var attempts = 0
    private var nextAt = 0L
    private var pausedUntil = 0L
    private var json = false
    private var zipOk = true

    internal fun log(msg: String) {
        if (o.debug) o.logger.log(msg)
    }

    // ---- capture --------------------------------------------------------------------------------

    /** Queues [c]; invalid events are dropped (and counted) with a debug log, never thrown. */
    public fun capture(c: Capture) {
        val ev = KpkEvent(
            event = c.event,
            ts = c.timestamp ?: clock.now(),
            uuid = c.uuid,
            anonymousId = c.anonymousId,
            appUserId = c.userId,
            sessionId = c.sessionId,
            context = context,
            properties = c.properties.orEmpty(),
            set = c.set,
            setOnce = c.setOnce,
            unset = c.unset,
            groups = c.groups,
        )
        enqueue(ev)
    }

    @JvmOverloads
    public fun capture(userId: String, event: String, properties: Map<String, Any?>? = null) {
        capture(Capture(event).also { it.userId = userId; it.properties = properties })
    }

    /** `$identify`: links [anonymousId] (if given) to [userId], with person properties. */
    @JvmOverloads
    public fun identify(userId: String, set: Map<String, Any?>? = null, setOnce: Map<String, Any?>? = null, anonymousId: String? = null) {
        capture(Capture("\$identify").also { it.userId = userId; it.anonymousId = anonymousId; it.set = set; it.setOnce = setOnce })
    }

    /** `$create_alias`: [userId] becomes an alias of [previousId]. */
    public fun alias(userId: String, previousId: String) {
        capture(Capture("\$create_alias").also { it.userId = userId; it.properties = mapOf("\$previous_id" to previousId) })
    }

    /** `$groupidentify` with group properties, attributed to [userId]. */
    @JvmOverloads
    public fun group(userId: String, groupType: String, groupKey: String, properties: Map<String, Any?>? = null) {
        capture(
            Capture("\$groupidentify").also {
                it.userId = userId
                it.properties = mapOf("\$group_type" to groupType, "\$group_key" to groupKey)
                it.set = properties
            },
        )
    }

    private fun enqueue(ev: KpkEvent) {
        if (closed) return log("event after shutdown dropped")
        var out = synchronized(lock) { sanitize(ev, counters, ::log) }
        val bs = o.beforeSend
        if (out != null && bs != null) {
            try {
                out = bs.apply(out!!) ?: return log("event dropped by beforeSend")
            } catch (e: Exception) {
                log("beforeSend threw; event kept: $e")
            }
            out = synchronized(lock) { sanitize(out!!, counters, ::log) }
        }
        val send: Boolean
        synchronized(lock) {
            if (out == null) {
                counters.dropped++
                return
            }
            queue.addLast(out!!)
            if (queue.size > o.maxQueue) {
                queue.removeFirst()
                counters.dropped++
                log("queue full: oldest event dropped")
            }
            send = queue.size >= flushAt && !posted
            if (send) posted = true
        }
        if (send) scheduler.execute { synchronized(lock) { posted = false }; drain() } else arm(o.flushIntervalMs)
    }

    // ---- sending --------------------------------------------------------------------------------

    private fun arm(ms: Long) {
        synchronized(lock) {
            if (timer != null || closed) return
            timer = scheduler.schedule(maxOf(0L, ms)) {
                synchronized(lock) { timer = null }
                drain()
            }
        }
    }

    private fun pending() = frames.isNotEmpty() || synchronized(lock) { queue.isNotEmpty() }

    private fun blockedFor() = maxOf(nextAt, pausedUntil) - clock.now()

    /** One send pass, then the timer again while anything is left. */
    private fun drain() {
        val wait = synchronized(sendLock) {
            try {
                pass()
            } catch (e: Exception) {
                log("send loop failed: $e")
            }
            if (pending()) maxOf(blockedFor(), o.flushIntervalMs) else -1L
        }
        if (wait >= 0) arm(wait)
    }

    private fun reset() {
        attempts = 0
        nextAt = 0
    }

    /** Drops the head frame; its events count as dropped and its stats delta goes back. */
    private fun drop(why: String) {
        val f = frames.removeAt(0)
        log("batch ${f.id} dropped: $why")
        synchronized(lock) {
            counters.dropped += f.events.size
            f.stats?.let { s ->
                counters.dropped += s["dropped"] ?: 0
                counters.retries += s["retries"] ?: 0
                counters.droppedValues += s["dropped_values"] ?: 0
            }
        }
        sent.remove(f.id)
        reset()
    }

    /** Moves up to 1000 queued events into a frozen frame (fewer when a limit says split); false when empty. */
    private fun freeze(): Boolean {
        val now = clock.now()
        val evs0 = synchronized(lock) {
            if (queue.isEmpty()) return false
            // out of the queue while encoding, so an overflow drop cannot remove them too
            List(minOf(MAX_BATCH, queue.size)) { queue.removeFirst() }
        }
        val id = uuidv7(now)
        var n = evs0.size
        while (true) {
            val evs = evs0.subList(0, n)
            val (snap, queued) = synchronized(lock) { counters.copy() to queue.size }
            val stats = LinkedHashMap<String, Long>(snap.nonZero())
            val attach = stats.isNotEmpty()
            if (attach) {
                stats["queue_len"] = (queued + evs0.size).toLong()
                stats["oldest_ms"] = maxOf(0L, now - evs.minOf { it.ts })
            }
            val f = buildFrame(evs, id, if (attach) stats else null, now, zipOk && !json)
            if (f == null && n > 1) {
                n = (n + 1) / 2
                continue
            }
            synchronized(lock) {
                queue.addAll(0, evs0.subList(n, evs0.size))
                if (f == null) {
                    log("event dropped: no frame can hold it")
                    counters.dropped++
                } else {
                    counters.subtract(snap)
                    counters.droppedValues += f.droppedValues
                }
            }
            if (f != null) frames.add(f)
            return true
        }
    }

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
        val body = if (json) {
            jsonBody(f, now)
        } else {
            stamp(f.bytes, now, f.id in sent)
            f.bytes
        }
        sent.add(f.id)
        val headers = mapOf("authorization" to auth, "content-type" to if (json) "application/json" else KPK)
        return try {
            http.request("POST", "$host/i/v1/batch", headers, body, o.timeoutMs)
        } catch (e: Exception) {
            log("send failed: $e")
            null
        }
    }

    private fun pass() {
        while (true) {
            val now = clock.now()
            if (now < pausedUntil || now < nextAt) return
            val f = frames.firstOrNull()
            if (f == null) {
                if (!freeze()) return
                continue
            }
            if (now - f.created > MAX_AGE) {
                drop("older than 7 days")
                continue
            }
            val res = post(f)
            val status = res?.status ?: 0
            if (status in 200..299) {
                frames.removeAt(0)
                sent.remove(f.id)
                reset()
                continue
            }
            if (status == 413) {
                if (f.events.size < 2) {
                    drop("a single event is over the size limit")
                    continue
                }
                // new batch ids with the original derived uuids made explicit, so dedup holds (SDK_SPEC §4)
                val evs = withUuids(f.events, f.id)
                val mid = (evs.size + 1) / 2
                val halves = listOf(evs.subList(0, mid), evs.subList(mid, evs.size)).mapIndexed { i, part ->
                    buildFrame(part, uuidv7(now), if (i == 0) f.stats else null, now, zipOk && !json)?.copy(f.created + i)
                }
                if (halves.any { it == null }) {
                    drop("cannot be split further")
                    continue
                }
                frames.removeAt(0)
                frames.addAll(0, halves.map { it!! })
                sent.remove(f.id)
                reset()
                continue
            }
            if (status == 415) {
                zipOk = false
                if (f.codec == 0 || json) {
                    drop("unsupported codec")
                    continue
                }
                val r = buildFrame(withUuids(f.events, f.id), f.id, f.stats, now, false)
                if (r == null) drop("cannot re-encode") else frames[0] = r.copy(f.created)
                continue
            }
            if (status == 400 && !json && String(res!!.body, Charsets.UTF_8).contains("unsupported_wire_version")) {
                json = true // for the life of this client; this batch is resent as JSON
                continue
            }
            if (status == 401 || status == 403) {
                pausedUntil = clock.now() + HOUR
                log("ingest answered $status: sending paused for 1 h")
                return
            }
            if (status == 0 || status >= 500 || status in RETRYABLE) {
                val jitter = (o.random.asDouble * minOf(BACKOFF_CAP, BACKOFF_BASE * Math.pow(2.0, attempts.toDouble()))).toLong()
                attempts++
                synchronized(lock) { counters.retries++ }
                nextAt = clock.now() + maxOf(jitter, if (res != null) retryAfterMs(res) else 0)
                continue
            }
            drop("rejected with $status")
        }
    }

    /** Sends what can be sent now, on the calling thread; returns when the queue is empty or waiting out a backoff. */
    public fun flush() {
        drain()
    }

    /**
     * Stops accepting events and the flag stream, then drains, waiting out backoffs for up to [timeoutMs]. Events
     * still queued after it are lost (logged with `debug`).
     */
    @JvmOverloads
    public fun shutdown(timeoutMs: Long = 30_000) {
        synchronized(lock) {
            closed = true
            timer?.cancel()
            timer = null
        }
        flagsInstance?.close()
        val deadline = clock.now() + timeoutMs
        while (true) {
            drain()
            val stop = synchronized(sendLock) {
                val wait = minOf(blockedFor(), deadline - clock.now())
                if (!pending() || wait <= 0 || clock.now() < pausedUntil) null else wait
            } ?: break
            clock.sleep(stop)
        }
        val lost = synchronized(sendLock) { frames.sumOf { it.events.size } + synchronized(lock) { queue.size } }
        if (lost > 0) log("shutdown: $lost events not delivered")
        if (ownScheduler) scheduler.close()
    }

    /** [shutdown] with its default timeout. */
    override fun close() {
        shutdown()
    }

    /** A Ket user token (01 §4.7) for [appUserId], signed with [KetServerOptions.identitySecret]. */
    @JvmOverloads
    public fun mintUserToken(appUserId: String, ttlS: Long = 86_400, nowS: Long? = null): String {
        val s = o.identitySecret ?: throw IllegalStateException("identitySecret is not configured")
        return UserTokens.mint(s, appUserId, ttlS, nowS)
    }

    @Volatile private var flagsInstance: KetFlags? = null

    /**
     * Local flag evaluation (05 §6.3). The first access starts it: rules from [KetServerOptions.rulesPath], or
     * `GET /f/v1/rules` and the `GET /f/v1/stream` updates on a daemon thread.
     */
    public val flags: KetFlags
        get() = flagsInstance ?: synchronized(lock) {
            flagsInstance ?: KetFlags(this).also { flagsInstance = it }
        }.also { it.start() }

    /** Exposures from [KetFlags] go on the event queue. */
    internal fun emit(c: Capture) {
        capture(c)
    }
}
