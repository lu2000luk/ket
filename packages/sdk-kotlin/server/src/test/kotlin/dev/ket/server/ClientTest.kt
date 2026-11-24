package dev.ket.server

import dev.ket.server.FakeHttp.Companion.status
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ClientTest {
    /** The next batch answers `unsupported_wire_version`, so the resend is JSON the test can read. */
    private fun FakeHttp.thenJson() = batch.add { status(400, """{"error":{"code":"unsupported_wire_version"}}""") }

    private fun Map<String, Any?>.long(k: String) = (this[k] as Number).toLong()

    @Test
    fun `needs a server key and a host`() {
        assertFailsWith<IllegalArgumentException> { KetServer("ket_pk_x", KetServerOptions("https://h")) }
        assertFailsWith<IllegalArgumentException> { KetServer("ket_sk_x", KetServerOptions(" ")) }
    }

    @Test
    fun `setConsent records a decision and consent per event sets the bitmask`() {
        val e = Env()
        e.http.thenJson()
        e.ket.setConsent("u_1", mapOf("analytics" to true, "marketing" to false), source = "settings", policyVersion = "3")
        e.ket.capture(Capture("a").apply { userId = "u_1"; consent = mapOf("analytics" to true, "personalization" to true) })
        e.ket.capture("u_1", "b")
        e.ket.flush()
        val evs = e.http.batches[1].events()
        assertEquals(listOf("\$consent", "a", "b"), evs.map { it["event"] })
        assertEquals(listOf(0x4001L, 0x4005L, 0L), evs.map { it.long("consent") })
        @Suppress("UNCHECKED_CAST")
        val props = evs[0]["properties"] as Map<String, Any?>
        assertEquals("settings", props["source"])
        assertEquals("3", props["policy_version"])
        assertEquals(
            mapOf("analytics" to "granted", "marketing" to "denied", "personalization" to "denied", "replay" to "denied", "ai_logging" to "denied"),
            props["purposes"],
        )
    }

    @Test
    fun `capture, identify, alias and group decode to the expected events`() {
        val e = Env()
        e.http.thenJson()
        val ses = "019a9f3c-0000-7000-8000-000000000001"
        e.ket.capture(
            Capture("order_paid").apply {
                userId = "u_1"
                properties = mapOf("total" to 42.5)
                timestamp = 1_795_168_800_000
                groups = mapOf("company" to "acme")
                sessionId = ses
                set = mapOf("plan" to "pro")
            },
        )
        e.ket.identify("u_1", set = mapOf("email" to "a@b.c"), anonymousId = "anon_1")
        e.ket.alias("u_2", "u_1")
        e.ket.group("u_1", "company", "acme", mapOf("name" to "Acme"))
        e.ket.flush()
        val (kpk, json) = e.http.batches
        assertEquals(4, kpk.eventCount)
        assertEquals("application/vnd.ket.kpk", kpk.headers["content-type"])
        assertEquals("Bearer ket_sk_test", kpk.headers["authorization"])
        assertTrue(json.isJson)
        assertEquals(kpk.batchId, json.batchId)
        val evs = json.events()
        assertEquals(listOf("order_paid", "\$identify", "\$create_alias", "\$groupidentify"), evs.map { it["event"] })
        val paid = evs[0]
        assertEquals("u_1", paid["app_user_id"])
        assertEquals(1_795_168_800_000, paid.long("ts"))
        assertEquals(mapOf("total" to 42.5), paid["properties"])
        assertEquals(mapOf("company" to "acme"), paid["groups"])
        assertEquals(ses, paid["session_id"])
        assertEquals(mapOf("plan" to "pro"), paid["set"])
        assertEquals(mapOf("\$lib" to "ket-jvm", "\$lib_version" to LIB_VERSION), paid["context"])
        // the JSON resend carries the derived uuids explicitly (SDK_SPEC §4)
        assertEquals(evs.indices.map { deriveUuid(evs[it].long("ts"), kpk.batchId, it) }, evs.map { it["uuid"] })
        assertEquals("anon_1", evs[1]["anonymous_id"])
        assertEquals(mapOf("email" to "a@b.c"), evs[1]["set"])
        assertEquals(mapOf("\$previous_id" to "u_1"), evs[2]["properties"])
        assertEquals("u_2", evs[2]["app_user_id"])
        assertEquals(mapOf("\$group_type" to "company", "\$group_key" to "acme"), evs[3]["properties"])
        assertEquals(mapOf("name" to "Acme"), evs[3]["set"])
    }

    @Test
    fun `sends at flushAt events or after the interval`() {
        val e = Env { flushAt = 3 }
        e.ket.capture("u", "a")
        e.ket.capture("u", "b")
        e.t.run()
        assertEquals(0, e.http.batches.size)
        e.ket.capture("u", "c")
        e.t.run()
        assertEquals(1, e.http.batches.size)
        assertEquals(3, e.http.batches[0].eventCount)
        assertFalse(e.http.batches[0].retry)
        e.ket.capture("u", "d")
        e.t.advance(999)
        assertEquals(1, e.http.batches.size)
        e.t.advance(1)
        assertEquals(2, e.http.batches.size)
    }

    @Test
    fun `default triggers are 500 events or 1 s, and a frame holds at most 1000 events`() {
        val e = Env()
        repeat(499) { e.ket.capture("u", "e") }
        e.t.run()
        assertEquals(0, e.http.batches.size)
        e.ket.capture("u", "e")
        e.t.run()
        assertEquals(listOf(500), e.http.batches.map { it.eventCount })

        val big = Env { flushAt = 100_000 }
        repeat(2500) { big.ket.capture("u", "e", mapOf("i" to it)) }
        big.ket.flush()
        assertEquals(listOf(1000, 1000, 500), big.http.batches.map { it.eventCount })
    }

    @Test
    fun `the queue holds maxQueue events, drops the oldest and reports them in SDK_STATS`() {
        val e = Env { maxQueue = 3 }
        e.http.thenJson()
        repeat(5) { e.ket.capture("u", "e$it") }
        e.ket.flush()
        val json = e.http.batches[1]
        assertEquals(listOf("e2", "e3", "e4"), json.events().map { it["event"] })
        val s = json.stats()!!
        assertEquals(2.0, s["dropped"])
        assertEquals(3.0, s["queue_len"])
    }

    @Test
    fun `invalid events and beforeSend drops never reach the network`() {
        val e = Env {
            beforeSend = BeforeSend { ev -> if (ev.event == "secret") null else ev.copy(properties = mapOf("redacted" to true)) }
        }
        e.http.thenJson()
        e.ket.capture("u", "")
        e.ket.capture(Capture("nobody"))
        e.ket.capture("u", "secret")
        e.ket.capture("u", "kept", mapOf("email" to "a@b.c"))
        e.ket.flush()
        val json = e.http.batches.last()
        assertEquals(listOf("kept"), json.events().map { it["event"] })
        assertEquals(mapOf("redacted" to true), json.events()[0]["properties"])
        assertEquals(2.0, json.stats()!!["dropped"]) // the two invalid ones; a beforeSend drop is the app's choice
    }

    @Test
    fun `retryable answers back off with full jitter and resend the same bytes marked RETRY`() {
        for (s in listOf(404, 405, 408, 421, 429, 500, 503, 0)) {
            val e = Env()
            e.http.batch.add { if (s == 0) null else status(s) }
            e.http.batch.add { if (s == 0) null else status(s) }
            e.ket.capture("u", "a")
            e.ket.flush()
            assertEquals(1, e.http.batches.size, "$s")
            // jitter 0.5 × 1 s, but the timer never runs sooner than the 1 s interval
            e.t.advance(999)
            assertEquals(1, e.http.batches.size, "$s")
            e.t.advance(1)
            assertEquals(2, e.http.batches.size, "$s")
            // second attempt: 0.5 × 2 s
            e.t.advance(999)
            assertEquals(2, e.http.batches.size, "$s")
            e.t.advance(1)
            val (first, second, third) = e.http.batches
            assertFalse(first.retry)
            assertTrue(second.retry && third.retry, "$s")
            assertEquals(first.batchId, third.batchId)
            assertEquals(first.body!!.copyOfRange(32, first.body.size).toList(), third.body!!.copyOfRange(32, third.body.size).toList())
            e.t.advance(60_000)
            assertEquals(3, e.http.batches.size, "$s: acknowledged")
        }
    }

    @Test
    fun `Retry-After is honored and retries are counted in the next frame`() {
        val e = Env()
        e.http.batch.add { status(503, headers = mapOf("retry-after" to "120")) }
        e.ket.capture("u", "a")
        e.ket.flush()
        e.t.advance(119_999)
        assertEquals(1, e.http.batches.size)
        e.t.advance(1)
        assertEquals(2, e.http.batches.size)
        e.http.thenJson()
        e.ket.capture("u", "b")
        e.ket.flush()
        assertEquals(1.0, e.http.batches.last().stats()!!["retries"])
    }

    @Test
    fun `other 4xx drop the batch and count its events`() {
        for (s in listOf(400, 409, 410, 422)) {
            val e = Env()
            e.http.batch.add { status(s, """{"error":{"code":"invalid_input"}}""") }
            e.ket.capture("u", "a")
            e.ket.capture("u", "b")
            e.ket.flush()
            e.http.thenJson()
            e.ket.capture("u", "c")
            e.ket.flush()
            val json = e.http.batches.last()
            assertEquals(listOf("c"), json.events().map { it["event"] }, "$s")
            assertEquals(2.0, json.stats()!!["dropped"], "$s")
        }
    }

    @Test
    fun `401 and 403 pause sending for an hour`() {
        for (s in listOf(401, 403)) {
            val e = Env()
            e.http.batch.add { status(s) }
            e.ket.capture("u", "a")
            e.ket.flush()
            e.ket.flush()
            e.t.advance(HOUR - 1)
            assertEquals(1, e.http.batches.size)
            e.t.advance(1)
            assertEquals(2, e.http.batches.size)
            assertTrue(e.http.batches[1].retry)
        }
    }

    @Test
    fun `413 splits in two new batches with the derived uuids explicit, a single event is dropped`() {
        val e = Env()
        e.http.batch.add { status(413) }
        e.http.thenJson()
        repeat(3) { e.ket.capture("u", "e$it") }
        e.ket.flush()
        val (whole, half) = e.http.batches
        val json = e.http.batches[2]
        assertNotEquals(whole.batchId, half.batchId)
        assertEquals(2, half.eventCount)
        assertEquals(half.batchId, json.batchId)
        val evs = json.events()
        assertEquals((0..1).map { deriveUuid(evs[it].long("ts"), whole.batchId, it) }, evs.map { it["uuid"] })
        // the second half follows, as JSON now
        assertEquals(1, e.http.batches[3].events().size)
        assertEquals(4, e.http.batches.size)

        val one = Env()
        one.http.batch.add { status(413) }
        one.ket.capture("u", "huge")
        one.ket.flush()
        one.http.thenJson()
        one.ket.capture("u", "next")
        one.ket.flush()
        assertEquals(1.0, one.http.batches.last().stats()!!["dropped"])
    }

    @Test
    fun `415 re-encodes without compression under the same batch id`() {
        val e = Env()
        e.http.batch.add { status(415) }
        e.ket.capture("u", "big", mapOf("blob" to "x".repeat(10_000)))
        e.ket.flush()
        val (deflated, plain) = e.http.batches
        assertEquals(1, deflated.codec)
        assertEquals(0, plain.codec)
        assertEquals(deflated.batchId, plain.batchId)
        e.ket.capture("u", "big", mapOf("blob" to "x".repeat(10_000)))
        e.ket.flush()
        assertEquals(0, e.http.batches.last().codec, "no compression after a 415")
    }

    @Test
    fun `a batch older than 7 days is dropped`() {
        val e = Env()
        repeat(5000) { e.http.batch.add { status(503) } }
        e.ket.capture("u", "a")
        e.ket.flush()
        e.t.advance(7 * DAY + 600_000)
        e.http.batch.clear()
        e.http.thenJson()
        e.ket.capture("u", "b")
        e.ket.flush()
        val json = e.http.batches.last()
        assertEquals(listOf("b"), json.events().map { it["event"] })
        assertEquals(1.0, json.stats()!!["dropped"])
    }

    @Test
    fun `shutdown drains through a backoff and later events are dropped`() {
        val e = Env()
        e.http.batch.add { status(503) }
        e.ket.capture("u", "a")
        e.ket.shutdown()
        assertEquals(2, e.http.batches.size)
        e.ket.capture("u", "late")
        e.ket.flush()
        assertEquals(2, e.http.batches.size)
        assertTrue(e.logs.any { "after shutdown" in it })
    }

    @Test
    fun `shutdown gives up at its timeout`() {
        val e = Env()
        repeat(100) { e.http.batch.add { status(503) } }
        e.ket.capture("u", "a")
        e.ket.shutdown(10_000)
        assertTrue(e.logs.any { "1 events not delivered" in it })
        assertNull(e.logs.firstOrNull { "send loop failed" in it })
    }
}
