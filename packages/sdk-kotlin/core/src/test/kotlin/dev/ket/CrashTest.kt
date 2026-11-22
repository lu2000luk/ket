package dev.ket

import dev.ket.FakeHttp.Companion.ok
import dev.ket.FakeHttp.Companion.status
import dev.ket.flags.FlagType
import java.io.IOException
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotSame
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

@Suppress("UNCHECKED_CAST")
class CrashTest {
    private class Parsed(val header: Map<String, Any?>, val item: Map<String, Any?>, val crash: Map<String, Any?>)

    private fun parse(r: Req): Parsed {
        val lines = String(r.body!!, Charsets.UTF_8).split('\n')
        val item = parseJson(lines[1]) as Map<String, Any?>
        assertEquals(lines[2].toByteArray().size.toDouble(), item["length"])
        return Parsed(parseJson(lines[0]) as Map<String, Any?>, item, parseJson(lines[2]) as Map<String, Any?>)
    }

    private val flags = """{"version":1,"flags":{"b":{"value":true,"variant":"on","reason":"STATIC","fv":2}}}"""

    @Test
    fun `an uncaught exception is written to disk on the crashing thread and sent on the next start`() {
        val dir = Files.createTempDirectory("ket-crash").toFile()
        try {
            val before = Thread.getDefaultUncaughtExceptionHandler()
            val e = Env()
            e.http.flags = { ok(flags) }
            val k = e.ket(Env.cfg(), crashDir = dir)
            val handler = Thread.getDefaultUncaughtExceptionHandler()
            assertNotSame(before, handler)
            k.identify("u_1")
            k.flags.getBool("b", false)
            e.s.run()
            assertTrue(k.flags.getBool("b", false))
            // it chains to the previous handler afterwards (in this JVM: other test clients, then stderr)
            handler!!.uncaughtException(Thread.currentThread(), IllegalStateException("boom", IOException("disk")))
            assertEquals(1, dir.listFiles { f -> f.name.endsWith(".env") }!!.size)
            assertEquals(0, e.http.envelopes.size, "written, not sent: the process is ending")
            k.shutdown()
            e.s.run()
            assertSame(before, Thread.getDefaultUncaughtExceptionHandler(), "shutdown restores the previous handler")

            val e2 = Env(e.store, e.prefs) // the next start
            e2.ket(Env.cfg(), crashDir = dir).shutdown()
            e2.s.run()
            val req = e2.http.envelopes.single()
            assertEquals("application/x-ket-envelope", req.headers["content-type"])
            assertEquals("Bearer ket_pk_test", req.headers["authorization"])
            val p = parse(req)
            assertEquals("ket.crash", p.item["type"])
            assertEquals(p.crash["event_id"], p.header["event_id"])
            assertEquals("test", (p.header["sdk"] as Map<*, *>)["name"])
            assertEquals("fatal", p.crash["level"])
            assertEquals(false, p.crash["handled"])
            assertEquals("java", p.crash["platform"])
            val ex = p.crash["exception"] as List<Map<String, Any?>>
            assertEquals(listOf("java.io.IOException", "java.lang.IllegalStateException"), ex.map { it["type"] })
            assertEquals("boom", ex[1]["value"])
            assertEquals(mapOf("type" to "UncaughtExceptionHandler", "handled" to false), ex[1]["mechanism"])
            val frames = (ex[1]["stacktrace"] as Map<*, *>)["frames"] as List<Map<String, Any?>>
            assertEquals("CrashTest.kt", frames.last()["filename"], "the crashing frame is last")
            assertEquals(mapOf("app_user_id" to "u_1", "anonymous_id" to k.anonymousId), p.crash["user"])
            val extra = p.crash["extra"] as Map<String, Any?>
            assertEquals(mapOf("b" to "on"), extra["\$active_flags"])
            assertEquals(Thread.currentThread().name, extra["thread"])
            assertEquals(0, dir.listFiles { f -> f.name.endsWith(".env") }!!.size, "deleted once accepted")
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `captureException sends in the background, and a retryable failure keeps it for later`() {
        val e = Env()
        e.http.envelope = { status(503) }
        val k = e.ket(Env.cfg())
        val id = k.captureException(RuntimeException("x"), mapOf("order" to 7))
        e.s.run()
        assertEquals(1, e.http.envelopes.size)
        e.http.envelope = { ok("{}") }
        k.appForegrounded()
        e.s.run()
        assertEquals(2, e.http.envelopes.size)
        k.appForegrounded()
        e.s.run()
        assertEquals(2, e.http.envelopes.size, "sent once")
        val c = parse(e.http.envelopes.last()).crash
        assertEquals(id, c["event_id"])
        assertEquals(true, c["handled"])
        assertEquals("error", c["level"])
        assertEquals(mapOf("order" to 7.0), c["extra"])
        val ex = (c["exception"] as List<Map<String, Any?>>).single()
        assertEquals("captureException", (ex["mechanism"] as Map<*, *>)["type"])
        k.shutdown()
    }

    @Test
    fun `optOut deletes stored crashes, which hold the user's identity`() {
        val e = Env()
        e.http.envelope = { status(503) }
        val k = e.ket(Env.cfg())
        k.identify("u_1")
        k.captureException(RuntimeException("x"))
        e.s.run()
        assertEquals(1, e.http.envelopes.size)
        k.optOut()
        e.s.run()
        e.http.envelope = { ok("{}") }
        k.appForegrounded()
        e.s.run()
        assertEquals(1, e.http.envelopes.size, "the stored crash is gone")
        k.shutdown()
    }

    @Test
    fun `without granted consent a crash carries no identity`() {
        val e = Env()
        val k = e.ket(Env.cfg(consent = ConsentMode.PENDING))
        k.reportCrash("ApplicationNotResponding", "blocked", Thread.currentThread().stackTrace, "anr_watchdog")
        e.s.run()
        val p = parse(e.http.envelopes.single())
        assertNull(p.crash["user"])
        assertEquals(0.0, p.header["consent"])
        assertEquals("ApplicationNotResponding", (p.crash["exception"] as List<Map<String, Any?>>).single()["type"])
        k.shutdown()
    }

    @Test
    fun `cookieless mode stores nothing, refuses identify and alias, and marks events`() {
        val e = Env()
        val k = e.ket(KetConfig(host = Env.HOST, wire = Wire.JSON, cookieless = true, debug = true))
        k.identify("u_1")
        k.alias("u_2")
        k.track("a")
        k.flags.getBool("x", false)
        k.flush()
        e.s.run()
        assertNull(k.appUserId)
        val evs = e.http.batches.flatMap { it.events() }
        assertEquals(listOf("a"), evs.map { it["event"] })
        assertTrue(((evs[0]["consent"] as Number).toInt() and 0x8000) != 0)
        assertTrue(e.prefs.m.isEmpty(), "nothing persisted: ${e.prefs.m.keys}")
        assertTrue(e.logs.any { "cookieless" in it })
        k.shutdown()
    }

    @Test
    fun `shutdown sends what is queued, then captures nothing`() {
        val e = Env()
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.track("a")
        k.shutdown()
        k.track("late")
        e.s.run()
        e.s.advance(60_000)
        assertEquals(listOf("a"), e.http.batches.flatMap { it.events() }.map { it["event"] })
        assertNull(k.captureException(RuntimeException("after")))
    }

    @Test
    fun `typed details follow the evaluator's check (R-14)`() {
        val e = Env()
        e.http.flags = {
            ok("""{"flags":{"e":{"value":"large","variant":"l","reason":"DEFAULT","fv":1,"enum":["small","large"]},"i":{"value":3.0,"reason":"STATIC"}}}""")
        }
        val k = e.ket(Env.cfg())
        k.flags.getAll()
        e.s.run()
        assertEquals("large", k.flags.getEnum("e", "small"))
        assertEquals("huge", k.flags.getEnum("e", "huge"))
        assertEquals(3L, k.flags.getInt("i", 0))
        val d = k.flags.getDetails("i", "x", FlagType.STRING)
        assertEquals("TYPE_MISMATCH", d.errorCode)
        assertEquals("x", d.value)
        assertEquals("FLAG_NOT_FOUND", k.flags.getDetails("nope", 1L, FlagType.INTEGER).errorCode)
        assertIs<Long>(k.flags.getDetails("i", 0L, FlagType.INTEGER).value)
        k.shutdown()
    }

    @Test
    fun `computed values revalidate with their ETag and user reads send the user token`() {
        val e = Env()
        e.http.computed = { r ->
            when {
                r.url.endsWith("/values/missing") -> status(404)
                r.url.contains("/users/") -> ok("""{"values":{"a":{"value":1,"version":2},"b":null}}""")
                r.headers["if-none-match"] == "\"3\"" -> status(304)
                else -> HttpResponse(200, mapOf("etag" to "\"3\""), """{"key":"price","value":9.5,"version":3}""".toByteArray())
            }
        }
        val k = e.ket(Env.cfg())
        val got = ArrayList<Any?>()
        repeat(2) { k.computed.getValue("price") { v, err -> got.add(v?.value ?: err) } }
        k.computed.getValue("missing") { v, err -> got.add(v ?: err ?: "none") }
        k.computed.getUserValues(listOf("a")) { _, err -> got.add(err?.javaClass?.simpleName) }
        e.s.run()
        assertEquals(listOf<Any?>(9.5, 9.5, "none", "IllegalStateException"), got)
        val reads = e.http.requests.filter { "/c/v1/" in it.url }
        assertNull(reads[0].headers["if-none-match"])
        assertEquals("\"3\"", reads[1].headers["if-none-match"])

        k.identify("u 1", userToken = "tok")
        var values: Map<String, ComputedValue?>? = null
        k.computed.getUserValues(listOf("a", "b")) { v, _ -> values = v }
        e.s.run()
        val req = e.http.requests.last { "/users/" in it.url }
        assertTrue(req.url.endsWith("/c/v1/users/u%201/values?keys=a,b"), req.url)
        assertEquals("tok", req.headers["ket-user-token"])
        assertEquals(1.0, values!!["a"]!!.value)
        assertEquals(2L, values!!["a"]!!.version)
        assertNull(values!!["b"])
        assertFalse(values!!.isEmpty())
        k.shutdown()
    }
}
