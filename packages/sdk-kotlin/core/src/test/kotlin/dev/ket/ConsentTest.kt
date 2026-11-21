package dev.ket

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ConsentTest {
    private val all = 0x4000 or 0x1f

    @Test
    fun `pending stores nothing, then optIn releases held events with the consent bits`() {
        val e = Env()
        val k = e.ket(Env.cfg(wire = Wire.JSON, consent = ConsentMode.PENDING))
        k.identify("u1")
        k.track("a")
        k.flush()
        e.s.advance(20_000) // held events live 30 s
        assertEquals(0, e.store.count())
        assertTrue(e.prefs.m.isEmpty())
        assertEquals(0, e.http.batches.size)

        k.optIn()
        k.flush()
        e.s.run()
        val evs = e.http.batches.single().events()
        assertEquals(listOf("\$identify", "a", "\$opt_in"), evs.map { it["event"] })
        assertEquals(List(3) { all.toDouble() }, evs.map { it["consent"] })
        assertFalse(k.hasOptedOut())
        assertTrue(e.prefs.m.values.any { "\"dec\":\"granted\"" in it })
    }

    @Test
    fun `optOut stops capture, clears the queue and keeps only the decision`() {
        val e = Env()
        val k = e.ket(Env.cfg())
        k.identify("u1")
        k.track("a")
        e.s.run()
        k.optOut()
        k.track("b")
        k.flush()
        e.s.advance(60_000)
        assertEquals(0, e.http.batches.size)
        assertEquals(0, e.store.count())
        assertTrue(k.hasOptedOut())
        assertEquals(listOf("{\"dec\":\"denied\"}"), e.prefs.m.values.toList())

        val e2 = Env(e.store, e.prefs)
        val k2 = e2.ket(Env.cfg())
        assertTrue(k2.hasOptedOut())
        assertNull(k2.appUserId)
        k2.track("c")
        k2.flush()
        e2.s.advance(60_000)
        assertEquals(0, e2.http.batches.size)
    }

    @Test
    fun `consent bits are none recorded under AUTO, all purposes when granted by config`() {
        for ((mode, bits) in listOf(ConsentMode.AUTO to 0, ConsentMode.GRANTED to all)) {
            val e = Env()
            val k = e.ket(Env.cfg(wire = Wire.JSON, consent = mode))
            k.track("a")
            k.flush()
            e.s.run()
            assertEquals(bits.toDouble(), e.http.batches.single().events()[0]["consent"])
        }
    }

    @Test
    fun `denied by config captures nothing`() {
        val e = Env()
        val k = e.ket(Env.cfg(consent = ConsentMode.DENIED))
        k.track("a")
        k.flush()
        e.s.advance(60_000)
        assertEquals(0, e.store.count())
        assertEquals(0, e.http.requests.size)
    }
}
