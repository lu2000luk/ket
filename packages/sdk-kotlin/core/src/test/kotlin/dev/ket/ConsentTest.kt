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
        assertEquals(listOf("\$identify", "a", "\$consent", "\$opt_in"), evs.map { it["event"] })
        assertEquals(List(4) { all.toDouble() }, evs.map { it["consent"] })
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
        // only the decision is kept
        val kept = e.prefs.m.values.single()
        assertTrue(kept.startsWith("{\"dec\":\"denied\",\"cd\":{\"p\":{\"analytics\":false"), kept)
        assertFalse("anon" in kept)
        // the denial's proof record went out on its own
        assertEquals(1, e.http.requests.count { it.url.endsWith("/i/v1/e") })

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

    @Test
    fun `setConsent records per purpose, the bitmask follows, a marketing revoke keeps analytics`() {
        val e = Env()
        val k = e.ket(Env.cfg(wire = Wire.JSON, consent = ConsentMode.PENDING))
        k.track("held")
        k.setConsent(mapOf(Purpose.ANALYTICS to true), source = "settings", policyVersion = "3")
        assertEquals(PurposeState.GRANTED, k.consent()[Purpose.ANALYTICS])
        assertEquals(PurposeState.DENIED, k.consent()[Purpose.MARKETING])
        val aid = k.anonymousId
        k.setConsent(mapOf(Purpose.MARKETING to true))
        k.setConsent(mapOf(Purpose.MARKETING to false))
        k.track("b")
        k.flush()
        e.s.run()
        val evs = e.http.batches.flatMap { it.events() }
        assertEquals(listOf("held", "\$consent", "\$consent", "\$consent", "b"), evs.map { it["event"] })
        assertEquals(
            listOf(0x4001, 0x4001, 0x4003, 0x4001, 0x4001).map { it.toDouble() },
            evs.map { it["consent"] },
        )
        @Suppress("UNCHECKED_CAST")
        val props = evs[1]["properties"] as Map<String, Any?>
        assertEquals("settings", props["source"])
        assertEquals("3", props["policy_version"])
        assertEquals(mapOf("analytics" to "granted", "marketing" to "denied", "personalization" to "denied",
            "replay" to "denied", "ai_logging" to "denied"), props["purposes"])
        assertEquals(aid, k.anonymousId)
    }

    @Test
    fun `revoking analytics sends only the proof, wipes the identity, and listeners hear it`() {
        val e = Env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        val seen = ArrayList<PurposeState?>()
        val off = k.onConsentChange { seen.add(it[Purpose.ANALYTICS]) }
        k.grantAll()
        k.identify("u1")
        val aid = k.anonymousId
        k.denyAll(source = "banner")
        off()
        k.grantAll()
        k.track("x")
        k.flush()
        e.s.run()
        assertEquals(listOf<PurposeState?>(PurposeState.GRANTED, PurposeState.DENIED), seen)
        assertTrue(aid != k.anonymousId)
        assertNull(k.appUserId)
        val proof = e.http.requests.single { it.url.endsWith("/i/v1/e") }
        assertTrue("\"source\":\"banner\"" in String(proof.body!!), String(proof.body!!))
        assertEquals((0x4000).toDouble(), proof.json()["consent"])
        // the withdrawal is recorded for the user who withdrew, not the fresh identity
        assertEquals(listOf(aid, "u1"), listOf(proof.json()["anonymous_id"], proof.json()["app_user_id"]))
        assertFalse(e.http.batches.flatMap { it.events() }.any { it["app_user_id"] == "u1" })
    }

    @Test
    fun `a stored per-purpose decision survives a restart`() {
        val e = Env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.setConsent(mapOf(Purpose.ANALYTICS to true, Purpose.PERSONALIZATION to true, Purpose.MARKETING to false))
        e.s.run()
        val k2 = Env(e.store, e.prefs).ket(Env.cfg(wire = Wire.JSON))
        assertEquals(PurposeState.GRANTED, k2.consent()[Purpose.PERSONALIZATION])
        assertEquals(PurposeState.DENIED, k2.consent()[Purpose.MARKETING])
    }
}
