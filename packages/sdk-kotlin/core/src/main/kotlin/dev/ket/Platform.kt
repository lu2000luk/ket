package dev.ket

import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

// The seams between the SDK logic and the platform. The Android module supplies SQLite, SharedPreferences
// and lifecycle; tests supply fakes.

/**
 * The durable event queue (SDK_SPEC.md §4): unfrozen events as JSON text, and frozen frames. Implementations
 * must be thread-safe; every method may throw when storage fails.
 */
public interface QueueStore {
    /** A frozen batch: its frame bytes, plus [meta] (its logical events and identity, as JSON). */
    public class Record(
        public val id: String,
        /** Epoch ms when the batch was frozen; the 7-day retry cap counts from here. */
        public val created: Long,
        public val eventCount: Int,
        public val bytes: ByteArray,
        public val meta: String,
    )

    /** Appends an event; returns how many of the oldest queued events the persisted caps removed. */
    public fun put(event: String): Int

    /**
     * The oldest unfrozen events with their keys, oldest first: at most [max], and no more once their JSON reaches
     * [maxBytes] (at least one event is returned).
     */
    public fun pending(max: Int, maxBytes: Long = Long.MAX_VALUE): List<Pair<Long, String>>

    /** The number of unfrozen events. */
    public fun count(): Int

    /** Removes the events under [keys] and stores [frame], in one transaction; false if any key is gone. */
    public fun freeze(keys: List<Long>, frame: Record): Boolean

    /** The oldest frame (by `created`, then insertion order). */
    public fun head(): Record?

    /**
     * Replaces one frame by zero or more in one transaction (ack, drop, split, re-encode). False, storing nothing,
     * when [id] is gone (a cap eviction removed it while it was being sent).
     */
    public fun replace(id: String, next: List<Record>): Boolean

    public fun clear()

    public companion object {
        /** Mobile caps (SDK_SPEC.md §4): on overflow the oldest are dropped and counted. */
        public const val MAX_EVENTS: Int = 50_000
        public const val MAX_BYTES: Long = 20L * 1024 * 1024

        /** The size a record counts for against [MAX_BYTES]. */
        public fun size(r: Record): Long = r.bytes.size.toLong() + r.meta.length
    }
}

/** Small string preferences (identity, session, flag cache). */
public interface KeyValueStore {
    public fun get(key: String): String?

    /** null removes the key. */
    public fun set(key: String, value: String?)
}

public class HttpResponse(
    public val status: Int,
    /** Lower-case names. */
    public val headers: Map<String, String>,
    public val body: ByteArray,
)

public fun interface HttpTransport {
    /** Throws [IOException] on a network error or timeout. */
    public fun request(method: String, url: String, headers: Map<String, String>, body: ByteArray?): HttpResponse
}

public fun interface Clock {
    public fun now(): Long

    public companion object {
        public val SYSTEM: Clock = Clock { System.currentTimeMillis() }
    }
}

public fun interface Cancellable {
    public fun cancel()
}

/** Runs tasks one at a time, in order. */
public interface Scheduler {
    public fun execute(task: Runnable)

    public fun schedule(delayMs: Long, task: Runnable): Cancellable

    /** Ends the thread after the queued tasks; later tasks are ignored. */
    public fun close() {}
}

/** A [Scheduler] on one daemon thread. */
public class ExecutorScheduler(name: String) : Scheduler {
    private val ex = ScheduledThreadPoolExecutor(1) { r -> Thread(r, name).apply { isDaemon = true } }

    override fun execute(task: Runnable) {
        try {
            ex.execute(task)
        } catch (e: RejectedExecutionException) {
            // closed
        }
    }

    override fun schedule(delayMs: Long, task: Runnable): Cancellable = try {
        val f = ex.schedule(task, maxOf(0L, delayMs), TimeUnit.MILLISECONDS)
        Cancellable { f.cancel(false) }
    } catch (e: RejectedExecutionException) {
        Cancellable {}
    }

    override fun close() {
        ex.executeExistingDelayedTasksAfterShutdownPolicy = false
        ex.shutdown()
    }
}

/** `HttpURLConnection` with connect and read timeouts, so a black-holed request cannot block the send loop. */
public class UrlConnectionTransport(private val timeoutMs: Int = 30_000) : HttpTransport {
    override fun request(method: String, url: String, headers: Map<String, String>, body: ByteArray?): HttpResponse {
        val c = URL(url).openConnection() as HttpURLConnection
        try {
            c.connectTimeout = timeoutMs
            c.readTimeout = timeoutMs
            c.requestMethod = method
            c.useCaches = false
            for ((k, v) in headers) c.setRequestProperty(k, v)
            if (body != null) {
                c.doOutput = true
                c.setFixedLengthStreamingMode(body.size)
                c.outputStream.use { it.write(body) }
            }
            val status = c.responseCode
            val stream = if (status >= 400) c.errorStream else c.inputStream
            val bytes = stream?.use { it.readBytes() } ?: ByteArray(0)
            val h = HashMap<String, String>()
            for ((k, v) in c.headerFields) if (k != null && v.isNotEmpty()) h[k.lowercase()] = v[0]
            return HttpResponse(status, h, bytes)
        } finally {
            c.disconnect()
        }
    }
}

/** A memory queue: `persistence = false`, and the fallback when the platform store cannot open. */
public class MemoryQueueStore(
    private val maxEvents: Int = QueueStore.MAX_EVENTS,
    private val maxBytes: Long = QueueStore.MAX_BYTES,
) : QueueStore {
    private var seq = 0L
    private val events = ArrayList<Pair<Long, String>>()
    private val frames = ArrayList<QueueStore.Record>()
    private var n = 0
    private var bytes = 0L

    @Synchronized override fun put(event: String): Int {
        events.add(++seq to event)
        n++
        bytes += event.length
        var dropped = 0
        while ((n > maxEvents || bytes > maxBytes) && (frames.isNotEmpty() || events.isNotEmpty())) {
            if (frames.isNotEmpty()) {
                val f = frames.removeAt(0)
                n -= f.eventCount
                bytes -= QueueStore.size(f)
                dropped += f.eventCount
            } else {
                val e = events.removeAt(0)
                n--
                bytes -= e.second.length
                dropped++
            }
        }
        return dropped
    }

    @Synchronized override fun pending(max: Int, maxBytes: Long): List<Pair<Long, String>> {
        val out = ArrayList<Pair<Long, String>>()
        var size = 0L
        for (e in events) {
            if (out.size >= max || (out.isNotEmpty() && size + e.second.length > maxBytes)) break
            out.add(e)
            size += e.second.length
        }
        return out
    }

    @Synchronized override fun count(): Int = events.size

    @Synchronized override fun freeze(keys: List<Long>, frame: QueueStore.Record): Boolean {
        val ks = keys.toHashSet()
        val moved = events.filter { it.first in ks }
        if (moved.size != ks.size) return false
        events.removeAll(moved.toSet())
        frames.add(frame)
        n += frame.eventCount - moved.size
        bytes += QueueStore.size(frame) - moved.sumOf { it.second.length.toLong() }
        return true
    }

    // The list is kept in queue order: frames are appended when frozen and replaced in place.
    @Synchronized override fun head(): QueueStore.Record? = frames.firstOrNull()

    @Synchronized override fun replace(id: String, next: List<QueueStore.Record>): Boolean {
        val i = frames.indexOfFirst { it.id == id }
        if (i < 0) return false
        val old = frames.removeAt(i)
        n -= old.eventCount
        bytes -= QueueStore.size(old)
        frames.addAll(i, next)
        for (f in next) {
            n += f.eventCount
            bytes += QueueStore.size(f)
        }
        return true
    }

    @Synchronized override fun clear() {
        events.clear()
        frames.clear()
        n = 0
        bytes = 0
    }
}

public class MemoryKeyValueStore : KeyValueStore {
    private val m = HashMap<String, String>()

    @Synchronized override fun get(key: String): String? = m[key]

    @Synchronized override fun set(key: String, value: String?) {
        if (value == null) m.remove(key) else m[key] = value
    }
}
