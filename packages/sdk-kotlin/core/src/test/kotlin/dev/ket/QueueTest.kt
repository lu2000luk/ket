package dev.ket

import dev.ket.FakeHttp.Companion.ok
import dev.ket.FakeHttp.Companion.status
import java.io.IOException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class QueueTest {
    @Suppress("UNCHECKED_CAST")
    private fun Req.stats() = json()["sdk_stats"] as Map<String, Any?>?

    @Test
    fun `sends at flushAt events or on the timer`() {
        val e = Env()
        val k = e.ket(Env.cfg())
        repeat(49) { k.track("e$it") }
        e.s.run()
        assertEquals(0, e.http.batches.size)
        k.track("e49")
        e.s.run()
        assertEquals(1, e.http.batches.size)
        assertEquals(50, e.http.batches[0].eventCount)
        assertFalse(e.http.batches[0].retry)
        assertEquals("application/vnd.ket.kpk", e.http.batches[0].headers["content-type"])
        assertEquals("Bearer ket_pk_test", e.http.batches[0].headers["authorization"])

        k.track("late")
        e.s.run()
        assertEquals(1, e.http.batches.size)
        e.s.advance(30_000)
        assertEquals(2, e.http.batches.size)
        assertEquals(1, e.http.batches[1].eventCount)
    }

    @Test
    fun `an empty queue sends nothing`() {
        val e = Env()
        val k = e.ket(Env.cfg())
        k.flush()
        e.s.advance(60_000)
        assertEquals(0, e.http.batches.size)
    }

    @Test
    fun `batches hold at most 1000 events`() {
        val e = Env()
        val k = e.ket(KetConfig(host = Env.HOST, flushAt = 100_000))
        repeat(2500) { k.track("e", mapOf("i" to it)) }
        k.flush()
        e.s.run()
        assertEquals(listOf(1000, 1000, 500), e.http.batches.map { it.eventCount })
    }

    @Test
    fun `frames and events survive a restart and the resend is marked RETRY with the same batch id`() {
        val e = Env()
        e.http.batch.add { null }
        val k1 = e.ket(Env.cfg())
        k1.track("a")
        k1.track("b")
        k1.flush()
        e.s.run()
        k1.track("c")
        e.s.run()
        val first = e.http.batches.single()
        assertEquals(2, first.eventCount)

        val e2 = Env(e.store, e.prefs) // the process restarts: same disk, new threads and timers
        val k2 = e2.ket(Env.cfg())
        assertEquals(k1.anonymousId, k2.anonymousId)
        val resent = e2.http.batches.single()
        assertTrue(resent.retry)
        assertEquals(first.batchId, resent.batchId)
        assertEquals(2, resent.eventCount)
        e2.s.advance(30_000)
        assertEquals(1, e2.http.batches[1].eventCount) // "c", queued before the restart
    }

    @Test
    fun `retries with backoff and Retry-After, keeping the batch id, and reports retries`() {
        val e = Env()
        e.http.batch.add { status(503) }
        e.http.batch.add { status(429, headers = mapOf("retry-after" to "10")) }
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.track("a")
        k.flush()
        e.s.run()
        assertEquals(1, e.http.batches.size)
        e.s.advance(499) // jitter 0.5 × 1 s
        assertEquals(1, e.http.batches.size)
        e.s.advance(1)
        assertEquals(2, e.http.batches.size)
        e.s.advance(9_999) // Retry-After beats the 1 s jitter
        assertEquals(2, e.http.batches.size)
        e.s.advance(1)
        assertEquals(3, e.http.batches.size)
        assertEquals(1, e.http.batches.map { it.json()["batch_id"] }.toSet().size)

        k.track("b")
        k.flush()
        e.s.run()
        assertEquals(2.0, e.http.batches[3].stats()!!["retries"])
    }

    @Test
    fun `Retry-After is capped at 5 min`() {
        val e = Env()
        e.http.batch.add { status(503, headers = mapOf("retry-after" to "86400")) }
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.track("a")
        k.flush()
        e.s.run()
        e.s.advance(300_000)
        assertEquals(2, e.http.batches.size)
        k.shutdown()
    }

    @Test
    fun `413 splits a batch in two with new batch ids and the same uuids`() {
        val e = Env()
        e.http.batch.add { status(413) }
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        listOf("a", "b", "c", "d").forEach { k.track(it) }
        k.flush()
        e.s.run()
        val (all, x, y) = e.http.batches
        assertEquals(listOf("a", "b"), x.names())
        assertEquals(listOf("c", "d"), y.names())
        assertEquals(3, e.http.batches.map { it.json()["batch_id"] }.toSet().size)
        assertEquals(all.events().map { it["uuid"] }, (x.events() + y.events()).map { it["uuid"] })
    }

    @Test
    fun `a single event answered 413 or a 4xx is dropped and counted`() {
        val e = Env()
        e.http.batch.add { status(413) }
        e.http.batch.add { status(422) }
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.track("a")
        k.flush()
        e.s.run()
        k.track("b")
        k.flush()
        e.s.run()
        k.track("c")
        k.flush()
        e.s.run()
        assertEquals(3, e.http.batches.size)
        assertEquals(2.0, e.http.batches[2].stats()!!["dropped"])
    }

    @Test
    fun `401 pauses sending for an hour`() {
        val e = Env()
        e.http.batch.add { status(401) }
        val k = e.ket(Env.cfg())
        k.track("a")
        k.flush()
        e.s.run()
        e.s.advance(HOUR - 1)
        k.flush()
        e.s.run()
        assertEquals(1, e.http.batches.size)
        e.s.advance(1)
        assertEquals(2, e.http.batches.size)
    }

    @Test
    fun `415 re-encodes the same batch uncompressed and stops compressing`() {
        val e = Env()
        e.http.batch.add { status(415) }
        val k = e.ket(Env.cfg())
        k.track("big", mapOf("s" to "x".repeat(6000)))
        k.flush()
        e.s.run()
        val (a, b) = e.http.batches
        assertEquals(1, a.codec)
        assertEquals(0, b.codec)
        assertEquals(a.batchId, b.batchId)
        k.track("big", mapOf("s" to "y".repeat(6000)))
        k.flush()
        e.s.run()
        assertEquals(0, e.http.batches[2].codec)
    }

    @Test
    fun `unsupported_wire_version resends the batch as JSON`() {
        val e = Env()
        e.http.batch.add { status(400, "{\"error\":\"unsupported_wire_version\"}") }
        val k = e.ket(Env.cfg())
        k.track("a")
        k.flush()
        e.s.run()
        val (kpk, json) = e.http.batches
        assertEquals("application/json", json.headers["content-type"])
        assertEquals(kpk.batchId, (json.json()["batch_id"] as String).replace("-", ""))
        assertEquals(listOf("a"), json.names())
    }

    @Test
    fun `a batch older than 7 days is dropped and counted`() {
        val e = Env()
        e.http.batch.add { null }
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.track("a")
        k.flush()
        e.s.run()
        e.s.time += 8 * DAY
        k.track("b")
        k.flush()
        e.s.run()
        val last = e.http.batches.last()
        assertEquals(2, e.http.batches.size)
        assertEquals(listOf("b"), last.names())
        assertEquals(1.0, last.stats()!!["dropped"])
    }

    @Test
    fun `the persisted cap drops the oldest events and counts them`() {
        val e = Env(MemoryQueueStore(maxEvents = 3))
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        repeat(5) { k.track("e$it") }
        k.flush()
        e.s.run()
        val b = e.http.batches.single()
        assertEquals(listOf("e2", "e3", "e4"), b.names())
        assertEquals(2.0, b.stats()!!["dropped"])
        assertEquals(3.0, b.stats()!!["queue_len"])
    }

    private class FailingStore(private val inner: QueueStore = MemoryQueueStore()) : QueueStore by inner {
        var fail = true

        override fun put(event: String): Int = if (fail) throw IOException("disk full") else inner.put(event)
    }

    @Test
    fun `a failed store write is counted as dropped`() {
        val store = FailingStore()
        val e = Env(store)
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.track("lost")
        e.s.run()
        store.fail = false
        k.track("kept")
        k.flush()
        e.s.run()
        val b = e.http.batches.single()
        assertEquals(listOf("kept"), b.names())
        assertEquals(1.0, b.stats()!!["dropped"])
    }

    @Test
    fun `a network error is retried like a 5xx`() {
        val e = Env()
        e.http.batch.add { throw java.net.SocketTimeoutException("read timed out") }
        val k = e.ket(Env.cfg())
        k.track("a")
        k.flush()
        e.s.run()
        e.s.advance(500)
        assertEquals(2, e.http.batches.size)
        assertTrue(e.http.batches[1].retry)
        assertNull(e.store.head())
    }

    @Test
    fun `an ingest cfg_version change refetches flags`() {
        val e = Env()
        e.http.batch.add { ok("{\"cfg_version\":1}") }
        e.http.batch.add { ok("{\"cfg_version\":2}") }
        val k = e.ket(Env.cfg())
        k.flags
        e.s.run()
        assertEquals(1, e.http.evaluations.size)
        k.track("a")
        k.flush()
        e.s.run()
        assertEquals(1, e.http.evaluations.size)
        k.track("b")
        k.flush()
        e.s.run()
        assertEquals(2, e.http.evaluations.size)
        assertNotEquals(e.http.batches[0].batchId, e.http.batches[1].batchId)
    }
}
