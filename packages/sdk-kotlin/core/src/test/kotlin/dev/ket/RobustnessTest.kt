package dev.ket

import dev.ket.FakeHttp.Companion.ok
import dev.ket.FakeHttp.Companion.status
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Review 6 / area 17 regressions: crash delivery and limits, install detection, queue edge cases. */
@Suppress("UNCHECKED_CAST")
class RobustnessTest {
    private fun crashOf(r: Req): Map<String, Any?> = parseJson(String(r.body!!, Charsets.UTF_8).split('\n')[2]) as Map<String, Any?>

    @Test
    fun `an uncaught crash with no crash directory is sent from another thread before the handler returns`() {
        val e = Env()
        var sentOn: String? = null
        e.http.envelope = { sentOn = Thread.currentThread().name; ok("{}") }
        val k = e.ket(KetConfig(host = Env.HOST, persistence = false))
        Thread.getDefaultUncaughtExceptionHandler()!!.uncaughtException(Thread.currentThread(), IllegalStateException("boom"))
        assertEquals(1, e.http.envelopes.size)
        assertEquals("ket-crash", sentOn, "never on the crashing thread (NetworkOnMainThreadException on Android)")
        k.shutdown()
    }

    @Test
    fun `ignoreErrors, crashSampleRate and beforeSendCrash filter and redact crashes`() {
        val e = Env()
        val k = e.ket(
            KetConfig(
                host = Env.HOST,
                ignoreErrors = listOf("^java\\.lang\\.IllegalStateException: noisy"),
                beforeSendCrash = { c ->
                    val ex = c["exception"] as List<Map<String, Any?>>
                    if (ex.any { it["value"] == "drop me" }) null else c + ("extra" to mapOf("redacted" to true))
                },
            ),
        )
        assertNull(k.captureException(IllegalStateException("noisy")))
        assertNull(k.captureException(RuntimeException("drop me")))
        val id = assertNotNull(k.captureException(RuntimeException("user@example.com")))
        e.s.run()
        val c = crashOf(e.http.envelopes.single())
        assertEquals(id, c["event_id"])
        assertEquals(mapOf("redacted" to true), c["extra"])
        k.shutdown()

        val e2 = Env()
        val k2 = e2.ket(KetConfig(host = Env.HOST, crashSampleRate = 0.4)) // the env's random() is 0.5
        assertNull(k2.captureException(RuntimeException("sampled out")))
        e2.s.run()
        assertTrue(e2.http.envelopes.isEmpty())
        k2.shutdown()
    }

    @Test
    fun `captureException writes on io, drops repeats within 5 s and caps at 30 per minute`() {
        val dir = Files.createTempDirectory("ket-crash").toFile()
        try {
            val e = Env()
            e.http.envelope = { status(503) } // keep them on disk
            val k = e.ket(KetConfig(host = Env.HOST), crashDir = dir)
            fun stored() = dir.listFiles { f -> f.name.endsWith(".env") }!!.size
            val x = RuntimeException("same")
            assertNotNull(k.captureException(x))
            assertEquals(0, stored(), "not written on the caller's thread")
            e.s.run()
            assertEquals(1, stored())
            assertNull(k.captureException(x), "a repeat within 5 s")
            e.s.advance(5_000)
            assertNotNull(k.captureException(x))
            val more = (1..40).count { k.captureException(RuntimeException("m$it")) != null }
            assertEquals(28, more, "30 per minute in all")
            e.s.advance(60_000)
            assertNotNull(k.captureException(RuntimeException("next minute")))
            k.shutdown()
            e.s.run()
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `no install is reported without storage, and a pending start records the version once consent is granted`() {
        val prefs = MapPrefs()
        repeat(2) {
            val e = Env(prefs = prefs)
            val k = e.ket(KetConfig(host = Env.HOST, wire = Wire.JSON, persistence = false))
            k.appVersionSeen("1.0", "1")
            k.track("x")
            k.flush()
            e.s.run()
            assertEquals(listOf("x"), e.http.batches.flatMap { it.names() })
            k.shutdown()
        }
        val p = Env()
        val k1 = p.ket(KetConfig(host = Env.HOST, wire = Wire.JSON, consent = ConsentMode.PENDING))
        k1.appVersionSeen("1.0", "1")
        k1.optIn()
        k1.flush()
        p.s.run()
        assertEquals(listOf("\$app_installed", "\$consent", "\$opt_in"), p.http.batches.flatMap { it.names() })
        k1.shutdown()
        p.s.run()
        val p2 = Env(p.store, p.prefs) // the next start
        val k2 = p2.ket(KetConfig(host = Env.HOST, wire = Wire.JSON, consent = ConsentMode.PENDING))
        k2.appVersionSeen("1.0", "1")
        k2.flush()
        p2.s.run()
        assertFalse(p2.http.batches.flatMap { it.names() }.contains("\$app_installed"))
        k2.shutdown()
    }

    @Test
    fun `an event captured while optOut runs is not persisted`() {
        val e = Env()
        lateinit var k: Ket
        k = e.ket(Env.cfg(wire = Wire.JSON, beforeSend = { ev -> k.optOut(); ev }))
        k.track("racing")
        e.s.run()
        assertEquals(0, e.store.count())
        assertNull(e.store.head())
        k.shutdown()
    }

    @Test
    fun `frames left when the network drops after a freeze are sent once it is back`() {
        val e = Env()
        var budget = 2
        var up = false
        e.online = { if (budget > 0) { budget--; true } else up }
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.track("a")
        e.s.run()
        e.s.advance(30_000) // the timer freezes "a", then the network is gone
        assertTrue(e.http.batches.isEmpty())
        assertNotNull(e.store.head())
        up = true
        e.s.advance(30_000)
        assertEquals(listOf("a"), e.http.batches.flatMap { it.names() })
        k.shutdown()
    }

    @Test
    fun `a 413 for a frame the cap evicted mid-send does not bring its events back`() {
        val store = MemoryQueueStore(maxEvents = 2)
        val e = Env(store)
        e.http.batch.add { store.put("{}"); status(413) } // the io thread's put evicts the in-flight frame
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.track("a")
        k.track("b")
        k.flush()
        e.s.run()
        e.s.advance(120_000)
        assertEquals(1, e.http.batches.size, "the evicted events are not resent: ${e.http.batches.flatMap { it.names() }}")
        k.shutdown()
    }

    @Test
    fun `replace of a gone frame stores nothing, and pending stops at its byte budget`() {
        val s = MemoryQueueStore()
        assertFalse(s.replace("gone", listOf(QueueStore.Record("x", 1, 1, ByteArray(1), "{}"))))
        assertNull(s.head())
        repeat(3) { s.put("0123456789") }
        assertEquals(1, s.pending(10, 15).size)
        assertEquals(1, s.pending(10, 1).size, "at least one")
        assertEquals(3, s.pending(10).size)
        assertEquals(2, s.pending(2).size)
    }
}
