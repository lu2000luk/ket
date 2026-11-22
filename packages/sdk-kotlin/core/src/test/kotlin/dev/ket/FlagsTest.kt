package dev.ket

import dev.ket.FakeHttp.Companion.ok
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

@Suppress("UNCHECKED_CAST")
class FlagsTest {
    private val payload = """
        {"version": 7, "flags": {
          "b": {"value": true, "variant": "on", "reason": "RULE_MATCH", "ruleId": "r1", "fv": 3},
          "s": {"value": "blue", "reason": "STATIC"},
          "n": {"value": 1.5, "reason": "STATIC"},
          "i": {"value": 42, "reason": "STATIC"},
          "e": {"value": "large", "reason": "STATIC", "members": ["small", "large"]},
          "bad-e": {"value": "huge", "reason": "STATIC", "members": ["small", "large"]},
          "j": {"value": {"a": [1, 2]}, "reason": "STATIC"},
          "u": {"value": true, "reason": "UNVERIFIED"}
        }}
    """.trimIndent()

    private fun env(): Env = Env().also { e -> e.http.flags = { ok(payload) } }

    private fun exposures(e: Env, k: Ket): List<Map<String, Any?>> {
        k.flush()
        e.s.run()
        return e.http.batches.flatMap { it.events() }.filter { it["event"] == "\$flag_exposure" }.map { it["properties"] as Map<String, Any?> }
    }

    @Test
    fun `typed getters, with the default on a type mismatch`() {
        val e = env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        val f = k.flags
        assertEquals(false, f.getBool("b", false)) // nothing loaded yet: the default
        e.s.run()
        assertEquals(true, f.getBool("b", false))
        assertTrue(f.isEnabled("b"))
        assertEquals("blue", f.getString("s", "red"))
        assertEquals(1.5, f.getNumber("n", 0.0))
        assertEquals(42L, f.getInt("i", 0))
        assertEquals(-1L, f.getInt("n", -1)) // not a whole number
        assertEquals("large", f.getEnum("e", "small"))
        assertEquals("small", f.getEnum("bad-e", "small")) // not a declared member
        assertEquals(mapOf("a" to listOf(1.0, 2.0)), f.getJson("j", null))
        assertEquals("red", f.getString("b", "red"))
        assertEquals(0.0, f.getNumber("missing", 0.0))

        val body = e.http.evaluations.single().json()
        assertEquals("none", body["exposures"])
        assertEquals(k.anonymousId, ((body["context"] as Map<String, Any?>)["user"] as Map<String, Any?>)["anonymousId"])
    }

    @Test
    fun `exposures are logged once per hour per unit and variant, never for UNVERIFIED`() {
        val e = env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.flags
        e.s.run()
        k.flags.getBool("b", false)
        k.flags.getBool("b", false)
        k.flags.getBool("u", false)
        val x = exposures(e, k).single()
        assertEquals("b", x["\$flag"])
        assertEquals("on", x["\$variant"])
        assertEquals("r1", x["\$rule_id"])
        assertEquals(3.0, x["\$flag_version"])
        assertEquals(k.anonymousId, x["\$unit"])
        assertEquals("remote", x["\$eval_source"])
        e.s.advance(HOUR)
        k.flags.getBool("b", false)
        assertEquals(2, exposures(e, k).size)
    }

    @Test
    fun `cached values serve an offline start, nothing cached gives defaults and a retry`() {
        val e = env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.identify("u1", userToken = "t.o.k")
        k.flags
        e.s.run()
        val req = e.http.evaluations.single()
        assertEquals("t.o.k", req.headers["ket-user-token"])

        val e2 = Env(e.store, e.prefs).also { it.http.flags = { null } }
        val k2 = e2.ket(Env.cfg(wire = Wire.JSON))
        assertEquals(true, k2.flags.getBool("b", false))
        assertEquals("large", k2.flags.getEnum("e", "small"))
        assertEquals("cache", exposures(e2, k2).first()["\$eval_source"])

        val e3 = Env().also { it.http.flags = { null } }
        val k3 = e3.ket(Env.cfg())
        assertEquals(false, k3.flags.getBool("b", false))
        e3.s.run()
        assertEquals(1, e3.http.evaluations.size)
        e3.http.flags = { ok(payload) }
        e3.s.advance(2_000)
        assertEquals(2, e3.http.evaluations.size)
        assertEquals(true, k3.flags.getBool("b", false))
    }

    @Test
    fun `reset forgets the active flags of the previous user`() {
        val e = env()
        val k = e.ket(Env.cfg())
        k.flags.getBool("b", false) // starts the load
        e.s.run()
        assertTrue(k.flags.getBool("b", false))
        assertEquals(setOf("b"), k.flags.active().keys)
        k.reset()
        assertTrue(k.flags.active().isEmpty())
    }

    @Test
    fun `listeners see loads, changes and removals on reset`() {
        val e = env()
        val k = e.ket(Env.cfg())
        val seen = ArrayList<FlagDetails>()
        k.flags.onChange("b") { seen.add(it) }
        e.s.run()
        assertEquals(listOf(true), seen.map { it.value })
        k.flags.refresh()
        e.s.run()
        assertEquals(1, seen.size) // unchanged values do not notify
        k.reset()
        assertEquals("flag_not_found", seen.last().errorCode)
        e.s.run()
        assertEquals(3, seen.size) // the refetch for the new anonymous id
        assertTrue(k.flags.getBool("b", false))
    }

    @Test
    fun `an archived flag serves its frozen value with reason STATIC, then the default once Ket drops it (OD-49)`() {
        val e = Env()
        var archived = true
        e.http.flags = {
            ok(if (archived) """{"version": 1, "flags": {"old": {"value": "B", "variant": "b", "reason": "STATIC", "ruleId": "r1", "fv": 3}}}""" else """{"version": 2, "flags": {}}""")
        }
        val k = e.ket(Env.cfg())
        assertEquals("mine", k.flags.getString("old", "mine")) // starts the load
        e.s.run()
        assertEquals("B", k.flags.getString("old", "mine"))
        val d = k.flags.getDetails("old", "mine")
        assertEquals("STATIC", d.reason)
        assertEquals("b", d.variant)
        archived = false
        k.flags.refresh()
        e.s.run()
        assertEquals("mine", k.flags.getString("old", "mine"))
    }
}
