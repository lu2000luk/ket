package dev.ket.server

import java.io.ByteArrayInputStream
import java.io.IOException

/** A manual clock and timer queue: `sleep` advances time and runs what falls due, so nothing waits for real. */
class FakeTime : Scheduler, Clock {
    var time = 1_800_000_000_000L
    private var seq = 0L
    private val tasks = ArrayList<Triple<Long, Long, Runnable>>()

    override fun now(): Long = time

    override fun sleep(ms: Long) = advance(ms)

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
    @Suppress("UNCHECKED_CAST")
    fun json(): Map<String, Any?> = dev.ket.flags.Json.parse(String(body!!, Charsets.UTF_8)) as Map<String, Any?>

    val isJson get() = headers["content-type"] == "application/json"
    val eventCount get() = (body!![6].toInt() and 0xff) or ((body[7].toInt() and 0xff) shl 8)
    val retry get() = body!![5].toInt() and 4 != 0
    val codec get() = body!![4].toInt()
    val batchId get() = if (isJson) json()["batch_id"] as String else dashedHex(body!!.copyOfRange(8, 24))

    @Suppress("UNCHECKED_CAST")
    fun events(): List<Map<String, Any?>> = json()["events"] as List<Map<String, Any?>>

    @Suppress("UNCHECKED_CAST")
    fun stats(): Map<String, Any?>? = json()["sdk_stats"] as Map<String, Any?>?

    private fun dashedHex(b: ByteArray): String {
        val h = b.joinToString("") { "%02x".format(it) }
        return "${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}"
    }
}

/** Answers by path; a handler returning null is a network error. Unhandled paths answer 200 `{}`. */
class FakeHttp : HttpTransport {
    val requests = ArrayList<Req>()
    val batch = ArrayDeque<(Req) -> HttpResponse?>()
    var rules: (Req) -> HttpResponse? = { status(500) }
    var evaluate: (Req) -> HttpResponse? = { ok("""{"version":1,"flags":{}}""") }
    val streams = ArrayDeque<(Req) -> StreamResponse?>()
    val timeouts = ArrayList<Long>()

    val batches get() = requests.filter { it.url.endsWith("/i/v1/batch") }
    val rulesCalls get() = requests.filter { it.url.endsWith("/f/v1/rules") }
    val evaluations get() = requests.filter { it.url.endsWith("/f/v1/evaluate") }
    val streamCalls get() = requests.filter { it.url.endsWith("/f/v1/stream") }
    val envelopes get() = requests.filter { it.url.endsWith("/i/v1/envelope") }
    var computed: (Req) -> HttpResponse? = { ok("{}") }
    var annotations: (Req) -> HttpResponse? = { ok("{}") }

    override fun request(method: String, url: String, headers: Map<String, String>, body: ByteArray?, timeoutMs: Long): HttpResponse {
        val r = Req(method, url, headers, body?.copyOf())
        requests.add(r)
        timeouts.add(timeoutMs)
        val res = when {
            url.endsWith("/i/v1/batch") -> (batch.removeFirstOrNull() ?: { _: Req -> ok("{}") })(r)
            url.endsWith("/f/v1/rules") -> rules(r)
            url.endsWith("/f/v1/evaluate") -> evaluate(r)
            url.endsWith("/i/v1/envelope") -> (batch.removeFirstOrNull() ?: { _: Req -> ok("{}") })(r)
            "/c/v1/" in url -> computed(r)
            "/annotations" in url -> annotations(r)
            else -> ok("{}")
        }
        return res ?: throw IOException("network down")
    }

    override fun stream(url: String, headers: Map<String, String>, timeoutMs: Long): StreamResponse {
        val r = Req("GET", url, headers, null)
        requests.add(r)
        return streams.removeFirstOrNull()?.invoke(r) ?: throw IOException("network down")
    }

    companion object {
        fun ok(body: String, headers: Map<String, String> = emptyMap()) = HttpResponse(200, headers, body.toByteArray())

        fun status(s: Int, body: String = "", headers: Map<String, String> = emptyMap()) = HttpResponse(s, headers, body.toByteArray())

        /** A finished SSE body: the read ends at EOF, like a dropped connection. */
        fun sse(text: String) = StreamResponse(200, mapOf("content-type" to "text/event-stream"), ByteArrayInputStream(text.toByteArray()))
    }
}

class Env(configure: KetServerOptions.() -> Unit = {}) {
    val t = FakeTime()
    val http = FakeHttp()
    val logs = ArrayList<String>()
    val ket = KetServer(
        "ket_sk_test",
        KetServerOptions(HOST).apply {
            transport = http
            clock = t
            scheduler = t
            random = java.util.function.DoubleSupplier { 0.5 }
            debug = true
            logger = Logger { logs.add(it) }
            initTimeoutMs = 0
            flagThread = false
            captureUncaught = false
            configure()
        },
    )

    companion object {
        const val HOST = "https://ket.example.test"
    }
}
