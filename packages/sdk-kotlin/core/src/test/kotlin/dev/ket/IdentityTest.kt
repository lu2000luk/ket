package dev.ket

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

@Suppress("UNCHECKED_CAST")
class IdentityTest {
    private fun sent(e: Env, k: Ket): List<Map<String, Any?>> {
        k.flush()
        e.s.run()
        return e.http.batches.flatMap { it.events() }
    }

    private fun Map<String, Any?>.props() = this["properties"] as Map<String, Any?>

    @Test
    fun `identify links events and survives a restart`() {
        val e = Env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        val anon = k.anonymousId
        assertTrue(anon.startsWith("anon_"))
        k.identify("u1", set = mapOf("plan" to "pro"))
        k.track("a")
        val evs = sent(e, k)
        assertEquals(listOf("\$identify", "a"), evs.map { it["event"] })
        assertEquals(listOf("u1", "u1"), evs.map { it["app_user_id"] })
        assertEquals(listOf(anon, anon), evs.map { it["anonymous_id"] })
        assertEquals(mapOf("plan" to "pro"), evs[0]["set"])
        assertTrue((evs[1]["uuid"] as String).matches(Regex("[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")))

        val k2 = Env(e.store, e.prefs).ket(Env.cfg())
        assertEquals("u1", k2.appUserId)
        assertEquals(anon, k2.anonymousId)
        assertEquals(k.sessionId, k2.sessionId)
    }

    @Test
    fun `reset starts a new anonymous id and session, and queued events keep their user token`() {
        val e = Env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.identify("u1", userToken = "h.p.s")
        k.track("checkout")
        val ses = k.sessionId
        val anon = k.anonymousId
        k.reset()
        k.track("after")
        val b = e.run { k.flush(); s.run(); http.batches.single() }
        assertEquals("h.p.s", b.json()["user_token"])
        val (_, checkout, after) = b.events()
        assertEquals("u1", checkout["app_user_id"])
        assertNull(after["app_user_id"])
        assertNotEquals(anon, after["anonymous_id"])
        assertNull(k.appUserId)
        assertNotEquals(ses, k.sessionId)
    }

    @Test
    fun `the token provider mints a token for the identified user`() {
        val e = Env()
        val asked = ArrayList<String>()
        val k = e.ket(Env.cfg(wire = Wire.JSON, provider = { asked.add(it); "minted-$it" }))
        k.identify("u2")
        k.track("a")
        val b = e.run { k.flush(); s.run(); http.batches.single() }
        assertEquals("minted-u2", b.json()["user_token"])
        assertEquals(listOf("u2"), asked)
    }

    @Test
    fun `alias, group, super properties and screen`() {
        val e = Env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.register(mapOf("tier" to "gold"))
        k.alias("new-id")
        k.group("company", "c1", mapOf("name" to "Acme"))
        k.screen("Home")
        k.unregister("tier")
        k.track("x")
        val evs = sent(e, k)
        assertEquals(listOf("\$create_alias", "\$groupidentify", "\$screen", "x"), evs.map { it["event"] })
        assertEquals("new-id", evs[0]["app_user_id"])
        assertEquals(k.anonymousId, evs[0].props()["\$previous_id"])
        assertEquals("gold", evs[0].props()["tier"])
        assertEquals(mapOf("company" to "c1"), evs[1]["groups"])
        assertEquals(mapOf("name" to "Acme"), evs[1]["set"])
        assertEquals("Home", evs[2].props()["\$screen_name"])
        assertFalse("tier" in evs[3].props())
        assertEquals("test", (evs[3]["context"] as Map<String, Any?>)["\$lib"])
    }

    @Test
    fun `reserved names, limits and beforeSend`() {
        val e = Env()
        val k = e.ket(
            Env.cfg(wire = Wire.JSON, beforeSend = { ev ->
                if (ev.event == "secret") null else ev.copy(properties = ev.properties.orEmpty() - "email")
            }),
        )
        k.track("\$pageview")
        k.track("n".repeat(201))
        k.track("secret")
        k.track(
            "ok",
            mapOf(
                "email" to "a@b.c",
                "big" to Long.MAX_VALUE,
                "s" to "z".repeat(70_000),
                "deep" to (1..10).fold<Int, Any?>("leaf") { acc, _ -> listOf(acc) },
                "bad" to Any(),
            ) + (1..600).associate { "p$it" to it },
        )
        val evs = sent(e, k)
        assertEquals(listOf("ok"), evs.map { it["event"] })
        val p = evs[0].props()
        assertFalse("email" in p)
        assertFalse("bad" in p)
        assertEquals(Long.MAX_VALUE.toString(), p["big"])
        assertEquals(65_536, (p["s"] as String).length)
        assertEquals(511, p.size) // 512 kept, then beforeSend removed "email"
        var d: Any? = p["deep"]
        repeat(8) { d = (d as List<*>)[0] }
        assertEquals("[[\"leaf\"]]", d) // the subtree at depth 8 becomes its JSON text
        val stats = e.http.batches.single().json()["sdk_stats"] as Map<String, Any?>
        assertEquals(1.0, stats["dropped_values"])
        assertEquals(1.0, stats["dropped"]) // the 201-byte name
    }
}
