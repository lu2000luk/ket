package dev.ket.server

import java.io.Closeable
import java.io.IOException
import java.io.InputStream
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.time.Duration
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

// The seams between the client and the JVM (the same shape as :core's, which carries mobile behaviour): tests
// supply fakes, production uses java.net.http and one daemon thread.

public class HttpResponse(
    public val status: Int,
    /** Lower-case names. */
    public val headers: Map<String, String>,
    public val body: ByteArray,
)

/** An open streaming response (SSE); closing it ends the read. */
public class StreamResponse(
    public val status: Int,
    /** Lower-case names. */
    public val headers: Map<String, String>,
    public val body: InputStream,
) : Closeable {
    override fun close() {
        body.close()
    }
}

public interface HttpTransport {
    /** Throws [IOException] on a network error or when [timeoutMs] passes. */
    @Throws(IOException::class)
    public fun request(method: String, url: String, headers: Map<String, String>, body: ByteArray?, timeoutMs: Long): HttpResponse

    /** A streaming GET: [timeoutMs] bounds the connect and the response headers, not the body. */
    @Throws(IOException::class)
    public fun stream(url: String, headers: Map<String, String>, timeoutMs: Long): StreamResponse
}

public fun interface Clock {
    public fun now(): Long

    /** Waits [ms] (shutdown and the flag stream's backoff); a fake clock advances instead. */
    public fun sleep(ms: Long) {
        if (ms > 0) Thread.sleep(ms)
    }

    public companion object {
        @JvmField
        public val SYSTEM: Clock = Clock { System.currentTimeMillis() }
    }
}

public fun interface Cancellable {
    public fun cancel()
}

/** Runs timer tasks one at a time, in order. */
public interface Scheduler {
    public fun execute(task: Runnable)

    public fun schedule(delayMs: Long, task: Runnable): Cancellable

    /** Stops the thread; pending tasks are dropped. */
    public fun close() {}
}

/** A [Scheduler] on one daemon thread, so a forgotten client never keeps the JVM alive. */
public class DaemonScheduler(name: String = "ket-send") : Scheduler {
    private val ex = ScheduledThreadPoolExecutor(1) { r -> Thread(r, name).apply { isDaemon = true } }

    override fun execute(task: Runnable) {
        ex.execute(task)
    }

    override fun schedule(delayMs: Long, task: Runnable): Cancellable {
        val f = ex.schedule(task, maxOf(0L, delayMs), TimeUnit.MILLISECONDS)
        return Cancellable { f.cancel(false) }
    }

    override fun close() {
        ex.shutdownNow()
    }
}

/** `java.net.http` (JDK 11+). Bodies are not decompressed here; the client asks for and handles gzip itself. */
public class JdkHttpTransport @JvmOverloads public constructor(
    private val client: HttpClient = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(10)).build(),
) : HttpTransport {
    private fun build(method: String, url: String, headers: Map<String, String>, body: ByteArray?, timeoutMs: Long): HttpRequest {
        val b = HttpRequest.newBuilder(URI.create(url)).timeout(Duration.ofMillis(maxOf(1L, timeoutMs)))
        for ((k, v) in headers) b.header(k, v)
        return b.method(method, if (body == null) HttpRequest.BodyPublishers.noBody() else HttpRequest.BodyPublishers.ofByteArray(body)).build()
    }

    private fun lower(h: java.net.http.HttpHeaders): Map<String, String> =
        h.map().entries.filter { it.value.isNotEmpty() }.associate { it.key.lowercase() to it.value[0] }

    override fun request(method: String, url: String, headers: Map<String, String>, body: ByteArray?, timeoutMs: Long): HttpResponse {
        val res = try {
            client.send(build(method, url, headers, body, timeoutMs), java.net.http.HttpResponse.BodyHandlers.ofByteArray())
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            throw IOException("interrupted", e)
        }
        return HttpResponse(res.statusCode(), lower(res.headers()), res.body() ?: ByteArray(0))
    }

    override fun stream(url: String, headers: Map<String, String>, timeoutMs: Long): StreamResponse {
        val res = try {
            client.send(build("GET", url, headers, null, timeoutMs), java.net.http.HttpResponse.BodyHandlers.ofInputStream())
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            throw IOException("interrupted", e)
        }
        return StreamResponse(res.statusCode(), lower(res.headers()), res.body())
    }
}
