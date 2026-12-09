package dev.ket

import java.io.IOException

/** A manual clock and one task queue for both SDK threads: tests run everything deterministically. */
class FakeScheduler : Scheduler, Clock {
    var time = 1_700_000_000_000L
    private var seq = 0L
    private val tasks = ArrayList<Triple<Long, Long, Runnable>>()

    override fun now(): Long = time

    override fun execute(task: Runnable) {
        tasks.add(Triple(time, seq++, task))
    }

    override fun schedule(delayMs: Long, task: Runnable): Cancellable {
        val t = Triple(time + delayMs, seq++, task)
        tasks.add(t)
        return Cancellable { tasks.remove(t) }
    }

    /** Runs every task due now, including the ones they post. */
    fun run() {
        while (true) {
            val t = tasks.filter { it.first <= time }.minWithOrNull(compareBy({ it.first }, { it.second })) ?: return
            tasks.remove(t)
            t.third.run()
        }
    }

    fun advance(ms: Long) {
        val end = time + ms
        while (true) {
            val next = tasks.filter { it.first <= end }.minOfOrNull { it.first } ?: break
            time = maxOf(time, next)
            run()
        }
        time = end
        run()
    }
}

class Req(val method: String, val url: String, val headers: Map<String, String>, val body: ByteArray?) {
    /** A JSON body (flags, JSON wire). */
    @Suppress("UNCHECKED_CAST")
    fun json(): Map<String, Any?> = parseJson(String(body!!, Charsets.UTF_8)) as Map<String, Any?>

    val eventCount get() = (body!![6].toInt() and 0xff) or ((body[7].toInt() and 0xff) shl 8)
    val retry get() = body!![5].toInt() and 4 != 0
    val codec get() = body!![4].toInt()
    val batchId get() = body!!.copyOfRange(8, 24).joinToString("") { "%02x".format(it) }
}

/** Answers by path; `null` from a handler is a network error. Unhandled paths answer 200 `{}`. */
class FakeHttp : HttpTransport {
    val requests = ArrayList<Req>()
    val batch = ArrayDeque<(Req) -> HttpResponse?>()
    var flags: (Req) -> HttpResponse? = { ok("{\"flags\":{}}") }
    var caps: (Req) -> HttpResponse? = { ok("{\"kpk_versions\":[1],\"codecs\":[\"none\",\"deflate-raw\"]}") }
    var envelope: (Req) -> HttpResponse? = { ok("{\"accepted\":1}") }
    var computed: (Req) -> HttpResponse? = { ok("{}") }
    var ui: (Req) -> HttpResponse? = { status(404) }
    var other: (Req) -> HttpResponse? = { ok("{}") }

    val batches get() = requests.filter { it.url.endsWith("/i/v1/batch") }
    val evaluations get() = requests.filter { it.url.endsWith("/f/v1/evaluate") }
    val envelopes get() = requests.filter { it.url.endsWith("/i/v1/envelope") }

    override fun request(method: String, url: String, headers: Map<String, String>, body: ByteArray?): HttpResponse {
        val r = Req(method, url, headers, body)
        requests.add(r)
        val res = when {
            url.endsWith("/i/v1/batch") -> (batch.removeFirstOrNull() ?: { _: Req -> ok("{}") })(r)
            url.endsWith("/f/v1/evaluate") -> flags(r)
            url.endsWith("/i/v1/capabilities") -> caps(r)
            url.endsWith("/i/v1/envelope") -> envelope(r)
            "/c/v1/" in url -> computed(r)
            "/u/v1/" in url -> ui(r)
            else -> other(r)
        }
        return res ?: throw IOException("network down")
    }

    companion object {
        fun ok(body: String) = HttpResponse(200, emptyMap(), body.toByteArray())

        fun status(s: Int, body: String = "", headers: Map<String, String> = emptyMap()) = HttpResponse(s, headers, body.toByteArray())
    }
}

/** One app install: the stores outlive [Ket] instances, like the disk does across restarts. */
class MapPrefs : KeyValueStore {
    val m = HashMap<String, String>()

    override fun get(key: String): String? = m[key]

    override fun set(key: String, value: String?) {
        if (value == null) m.remove(key) else m[key] = value
    }
}

class Env(val store: QueueStore = MemoryQueueStore(), val prefs: MapPrefs = MapPrefs()) {
    val s = FakeScheduler()
    val http = FakeHttp()
    val logs = ArrayList<String>()
    var online: () -> Boolean = { true }

    fun ket(config: KetConfig = KetConfig(host = HOST), crashDir: java.io.File? = null, uiDir: java.io.File? = null): Ket = Ket(
        "ket_pk_test",
        config,
        KetPlatform(
            queue = store,
            prefs = prefs,
            http = http,
            clock = s,
            io = s,
            net = s,
            context = mapOf("\$lib" to "test"),
            logger = { logs.add(it) },
            random = { 0.5 },
            online = { online() },
            crashDir = crashDir,
            uiDir = uiDir,
        ),
    ).also { s.run() }

    companion object {
        const val HOST = "https://ket.example.test"

        fun cfg(
            wire: Wire = Wire.KPK,
            flushAt: Int = 50,
            consent: ConsentMode = ConsentMode.AUTO,
            provider: UserTokenProvider? = null,
            beforeSend: ((dev.ket.wire.KpkEvent) -> dev.ket.wire.KpkEvent?)? = null,
        ) = KetConfig(host = HOST, wire = wire, flushAt = flushAt, consent = consent, userTokenProvider = provider, beforeSend = beforeSend, debug = true)
    }
}

@Suppress("UNCHECKED_CAST")
fun Req.events(): List<Map<String, Any?>> = json()["events"] as List<Map<String, Any?>>

fun Req.names(): List<String> = events().map { it["event"] as String }
