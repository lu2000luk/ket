package dev.ket.server

import dev.ket.flags.Json
import dev.ket.server.FakeHttp.Companion.ok
import dev.ket.server.FakeHttp.Companion.status
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

@Suppress("UNCHECKED_CAST")
class CrashTest {
    private fun crash(r: Req): Pair<Map<String, Any?>, Map<String, Any?>> {
        val lines = String(r.body!!, Charsets.UTF_8).split('\n')
        val item = Json.parse(lines[1]) as Map<String, Any?>
        assertEquals("ket.crash", item["type"])
        assertEquals(lines[2].toByteArray().size.toDouble(), item["length"])
        return Json.parse(lines[0]) as Map<String, Any?> to Json.parse(lines[2]) as Map<String, Any?>
    }

    @Test
    fun `captureException sends a ket_crash envelope before the events, retrying like a batch`() {
        val e = Env { release = "api@1.2.3" }
        e.http.batch.add { status(503) } // the envelope's first attempt
        e.ket.capture("u", "a")
        val id = e.ket.captureException(IllegalStateException("boom", RuntimeException("root")), "u_1", mapOf("order" to 7), mapOf("route" to "/pay"))
        e.ket.flush()
        assertEquals(1, e.http.requests.size, "the failed envelope blocks the events behind it")
        e.t.advance(1000)
        val (env, batch) = e.http.requests.drop(1)
        assertTrue(env.url.endsWith("/i/v1/envelope"))
        assertEquals("application/x-ket-envelope", env.headers["content-type"])
        assertEquals("Bearer ket_sk_test", env.headers["authorization"])
        assertTrue(batch.url.endsWith("/i/v1/batch"))
        val (header, c) = crash(env)
        assertEquals(id, c["event_id"])
        assertEquals(id, header["event_id"])
        assertEquals(mapOf("name" to "ket-jvm", "version" to LIB_VERSION), header["sdk"])
        assertEquals("java", c["platform"])
        assertEquals("error", c["level"])
        assertEquals(true, c["handled"])
        assertEquals("api@1.2.3", c["release"])
        assertEquals(mapOf("app_user_id" to "u_1"), c["user"])
        assertEquals(mapOf("order" to 7.0), c["extra"])
        assertEquals(mapOf("route" to "/pay"), c["tags"])
        val ex = c["exception"] as List<Map<String, Any?>>
        assertEquals(listOf("java.lang.RuntimeException", "java.lang.IllegalStateException"), ex.map { it["type"] })
        val frames = (ex[1]["stacktrace"] as Map<*, *>)["frames"] as List<Map<String, Any?>>
        assertEquals("CrashTest.kt", frames.last()["filename"])
    }

    @Test
    fun `sampling, ignoreErrors and beforeSendCrash drop crashes`() {
        val e = Env {
            ignoreErrors = listOf("""^java\.lang\.IllegalArgumentException: secret""")
            beforeSendCrash = BeforeSendCrash { c -> if ((c["extra"] as? Map<*, *>)?.get("drop") == true) null else c + ("tags" to mapOf("seen" to "1")) }
        }
        assertNull(e.ket.captureException(IllegalArgumentException("secret token")))
        assertNull(e.ket.captureException(RuntimeException("x"), extra = mapOf("drop" to true)))
        e.ket.captureException(RuntimeException("kept"))
        e.ket.flush()
        assertEquals(mapOf("seen" to "1"), crash(e.http.envelopes.single()).second["tags"])
        val sampled = Env { crashSampleRate = 0.25 } // random is 0.5
        assertNull(sampled.ket.captureException(RuntimeException("x")))
    }

    @Test
    fun `a rejected envelope is dropped, not retried`() {
        val e = Env()
        e.http.batch.add { status(400) }
        e.ket.captureException(RuntimeException("x"))
        e.ket.flush()
        e.t.advance(60_000)
        assertEquals(1, e.http.envelopes.size)
    }

    @Test
    fun `the uncaught handler reports, sends at once and chains to the previous one`() {
        val before = Thread.getDefaultUncaughtExceptionHandler()
        val seen = ArrayList<Throwable>()
        Thread.setDefaultUncaughtExceptionHandler { _, t -> seen.add(t) }
        val prev = Thread.getDefaultUncaughtExceptionHandler()
        try {
            val e = Env { captureUncaught = true }
            val h = Thread.getDefaultUncaughtExceptionHandler()
            val boom = IllegalStateException("fatal")
            h.uncaughtException(Thread.currentThread(), boom)
            val c = crash(e.http.envelopes.single()).second
            assertEquals("fatal", c["level"])
            assertEquals(false, c["handled"])
            assertEquals(Thread.currentThread().name, (c["extra"] as Map<*, *>)["thread"])
            assertEquals(listOf<Throwable>(boom), seen)
            e.ket.shutdown()
            assertSame(prev, Thread.getDefaultUncaughtExceptionHandler())
        } finally {
            Thread.setDefaultUncaughtExceptionHandler(before)
        }
    }

    @Test
    fun `computed reads and user KV writes`() {
        val e = Env()
        e.http.computed = { r ->
            when {
                r.url.endsWith("/values/missing") -> status(404)
                r.url.endsWith("/values/price") -> ok("""{"key":"price","value":9.5,"version":3,"updated_at":"2026-11-01T00:00:00Z"}""")
                r.method == "PUT" && r.headers["if-match"] == "0" -> status(409, """{"code":"conflict","message":"exists"}""")
                r.method == "PUT" -> ok("""{"key":"plan","value":"pro","version":4}""")
                else -> ok("""{"values":{"a":{"value":1,"version":2},"b":null}}""")
            }
        }
        val c = e.ket.computed
        assertEquals(ComputedValue("price", 9.5, 3, "2026-11-01T00:00:00Z"), c.getValue("price"))
        assertNull(c.getValue("missing"))
        val v = c.getUserValues("u 1", listOf("a", "b"))
        assertTrue(e.http.requests.last().url.endsWith("/c/v1/users/u%201/values?keys=a,b"))
        assertEquals(2L, v["a"]!!.version)
        assertNull(v["b"])
        c.getUserKv("u_1", listOf("a"))
        assertTrue(e.http.requests.last().url.endsWith("/c/v1/users/u_1/kv?keys=a"))
        assertEquals(4L, c.setUserKv("u_1", "plan", "pro", ttlMs = 60_000).version)
        val put = e.http.requests.last()
        assertEquals(mapOf("value" to "pro", "ttl_ms" to 60_000.0), put.json())
        val x = assertFailsWith<KetApiException> { c.setUserKv("u_1", "plan", "pro", ifMatch = 0) }
        assertEquals(409, x.status)
        assertEquals("conflict", x.code)
    }
}
