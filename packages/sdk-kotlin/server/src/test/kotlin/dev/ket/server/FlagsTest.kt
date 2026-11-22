package dev.ket.server

import dev.ket.flags.FlagType
import dev.ket.flags.Json
import dev.ket.server.FakeHttp.Companion.ok
import dev.ket.server.FakeHttp.Companion.sse
import dev.ket.server.FakeHttp.Companion.status
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.http.HttpTimeoutException
import java.nio.file.Files
import java.util.zip.GZIPOutputStream
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class FlagsTest {
    @Suppress("UNCHECKED_CAST")
    private val sdk = ((Json.parse(File(System.getProperty("ket.flagVectors"), "flags.json").readText()) as Map<*, *>)["payloads"] as Map<*, *>)["sdk"] as Map<String, Any?>
    private val payload = toJson(sdk)
    private val pro = mapOf("user" to mapOf("appId" to "user-42", "props" to mapOf("plan" to "pro")))
    private val free = mapOf("user" to mapOf("appId" to "user-42", "props" to mapOf("plan" to "free")))

    private val basicOn =
        """{"key":"bool-basic","id":"flg_bool-basic","fv":4,"type":"boolean","salt":"k7Qz2mPa","enabled":true,""" +
            """"variants":[["off",false],["on",true]],"off":"off","prereq":[],"targets":[],"rules":[{"id":"r1","if":true,"serve":"on"}],""" +
            """"default":{"serve":"off"},"bucketBy":"user","track":true,"locality":"local","exp":null}"""

    private fun gzip(s: String): ByteArray = ByteArrayOutputStream().also { o -> GZIPOutputStream(o).use { it.write(s.toByteArray()) } }.toByteArray()

    /** A client whose rules answer the vectors' SDK payload (version 7). */
    private fun ready(configure: KetServerOptions.() -> Unit = {}): Pair<Env, KetFlags> {
        val e = Env(configure)
        e.http.rules = { ok(payload, mapOf("etag" to "\"e7\"")) }
        val f = e.ket.flags
        f.step()
        assertTrue(f.isReady)
        return e to f
    }

    @Test
    fun `before the first payload every read is the default with NOT_READY`() {
        val e = Env()
        val f = e.ket.flags
        assertFalse(f.isReady)
        assertFalse(f.getBool(pro, "bool-basic", false))
        val r = f.evaluate(pro, "bool-basic", "d")
        assertEquals("d", r.value)
        assertEquals("ERROR", r.reason)
        assertEquals("NOT_READY", r.errorCode)
        assertFalse(f.awaitReady(0))
        e.ket.flush()
        assertEquals(0, e.http.batches.size, "no exposure for a default")
    }

    @Test
    fun `typed getters over the rules payload (R-14)`() {
        val (_, f) = ready()
        assertTrue(f.getBool(pro, "bool-basic", false))
        assertEquals("B", f.getString(pro, "targets", "x"))
        assertEquals(9007199254740991L, f.getInt(pro, "int", 0))
        assertEquals(3L, f.getInt(pro, "num", 0), "3.0 is an integer")
        assertEquals(7L, f.getInt(free, "num", 7), "2.5 is not")
        assertEquals(2.5, f.getNumber(free, "num", 0.0))
        assertEquals("large", f.getEnum(pro, "size", "small"))
        assertEquals("huge", f.getEnum(pro, "size", "huge"), "a default outside the members")
        assertEquals("small", f.getEnum(free, "str", "small"), "not an enum flag")
        assertEquals(mapOf("color" to "red", "n" to listOf(1.0, 2.0)), f.getJson(free, "cfg", null))
        assertEquals("x", f.getString(pro, "bool-basic", "x"))
        val miss = f.evaluate(pro, "missing", 3L, FlagType.INTEGER)
        assertEquals(3L, miss.value)
        assertEquals("FLAG_NOT_FOUND", miss.errorCode)
        assertEquals(f.evaluateAll(pro).keys, sdk["flags"].let { l -> (l as List<*>).map { (it as Map<*, *>)["key"] }.toSet() })
    }

    @Test
    fun `rules are fetched gzip with an ETag, and polled with If-None-Match after 3 failed connects`() {
        val e = Env()
        e.http.rules = { r ->
            if (r.headers["if-none-match"] == "\"e7\"") status(304) else HttpResponse(200, mapOf("etag" to "\"e7\"", "content-encoding" to "gzip"), gzip(payload))
        }
        val f = e.ket.flags
        f.step() // rules, then the stream fails
        assertEquals("gzip", e.http.rulesCalls[0].headers["accept-encoding"])
        assertEquals("Bearer ket_sk_test", e.http.rulesCalls[0].headers["authorization"])
        assertNull(e.http.rulesCalls[0].headers["if-none-match"])
        assertTrue(f.getBool(pro, "bool-basic", false))
        f.step()
        f.step()
        assertEquals(3, f.failures)
        assertEquals(1, e.http.rulesCalls.size, "no poll before 3 failures and 30 s")
        e.t.advance(30_000)
        f.step()
        assertEquals(2, e.http.rulesCalls.size)
        assertEquals("\"e7\"", e.http.rulesCalls[1].headers["if-none-match"])
        assertTrue(f.getBool(pro, "bool-basic", false), "304 keeps the rules")
        // a stream that opens ends the polling
        e.http.streams.add { sse("event: ping\ndata: {\"t\":1}\n\n") }
        f.step()
        assertEquals(0, f.failures)
        e.t.advance(30_000)
        f.step()
        assertEquals(2, e.http.rulesCalls.size)
        assertEquals(6, e.http.streamCalls.size)
    }

    @Test
    fun `stream patches, then a put mid-stream replaces the whole rule set`() {
        val (e, f) = ready()
        e.http.streams.add {
            sse(
                "retry: 2000\n\n: padding\n\n" +
                    "id: 8\nevent: patch\ndata: {\"version\":8,\"base\":7,\"upsert\":[$basicOn],\"delete\":[\"kill\"],\"sets\":{\"s0\":[\"user-9\"]},\"setsDelete\":[\"s3\"]}\n\n" +
                    "event: ping\ndata: {\"t\":1}\n\n",
            )
        }
        f.step()
        // streamCalls[0] is ready()'s failed connect
        assertEquals("Bearer ket_sk_test", e.http.streamCalls[1].headers["authorization"])
        assertEquals("7", e.http.streamCalls[1].headers["last-event-id"])
        assertTrue(f.getBool(free, "bool-basic", false), "upserted")
        assertEquals("FLAG_NOT_FOUND", f.evaluate(pro, "kill", false).errorCode, "deleted")
        assertEquals("C", f.getString(pro, "targets", "x"), "s0 replaced: user-42 now matches the rule")

        e.http.streams.add {
            sse("id: 9\nevent: put\ndata: {\"v\":1,\"version\":9,\"flags\":[$basicOn],\"sets\":{},\"regex\":{},\"segments\":{}}\n\nevent: ping\ndata: {}\n\n")
        }
        f.step()
        assertEquals("8", e.http.streamCalls[2].headers["last-event-id"])
        assertEquals(setOf("bool-basic"), f.evaluateAll(pro).keys)
        assertEquals(1, e.http.rulesCalls.size)
        assertEquals(0, f.failures)
    }

    @Test
    fun `an archived flag keeps its rules with reason STATIC until Ket drops it after 30 days (OD-49)`() {
        val (e, f) = ready()
        val on = f.evaluate(pro, "archived", false)
        assertEquals(true, on.value)
        assertEquals("on", on.variant)
        assertEquals("STATIC", on.reason)
        assertEquals("r1", on.ruleId)
        assertEquals("STATIC", f.evaluate(free, "archived", true).reason)
        assertFalse(f.getBool(free, "archived", true), "per-user variants do not flip")

        // the payload without it: the caller's default
        e.http.streams.add { sse("id: 8\nevent: patch\ndata: {\"version\":8,\"base\":7,\"upsert\":[],\"delete\":[\"archived\"]}\n\nevent: ping\ndata: {}\n\n") }
        f.step()
        val gone = f.evaluate(pro, "archived", false)
        assertEquals(false, gone.value)
        assertEquals("FLAG_NOT_FOUND", gone.errorCode)
        assertTrue(f.getBool(pro, "archived", true))
    }

    @Test
    fun `a patch on another base drops the stream and refetches the rules`() {
        val (e, f) = ready()
        e.http.streams.add {
            sse("event: patch\ndata: {\"version\":9,\"base\":8,\"upsert\":[$basicOn],\"delete\":[],\"sets\":{},\"setsDelete\":[]}\n\nevent: put\ndata: {}\n\n")
        }
        f.step()
        assertFalse(f.getBool(free, "bool-basic", false), "not applied")
        assertEquals(1, e.http.rulesCalls.size)
        f.step()
        assertEquals(2, e.http.rulesCalls.size)
        assertTrue(e.logs.any { "another version" in it })
    }

    @Test
    fun `malformed stream events are ignored`() {
        val (e, f) = ready()
        e.http.streams.add { sse("event: put\ndata: {not json\n\nevent: put\ndata: {\"flags\":7}\n\n") }
        f.step()
        assertTrue(f.getBool(pro, "bool-basic", false))
        assertTrue(e.logs.any { "ignored" in it } && e.logs.any { "rejected" in it })
    }

    @Test
    fun `60 s without data drops the connection`() {
        val (e, f) = ready()
        var closed = false
        val idle = object : InputStream() {
            var fired = false

            override fun read(): Int {
                if (!fired) {
                    fired = true
                    e.t.advance(70_000) // the watchdog (every 10 s) runs while the read blocks
                }
                if (closed) throw IOException("closed")
                return -1
            }

            override fun close() {
                closed = true
            }
        }
        e.http.streams.add { StreamResponse(200, emptyMap(), idle) }
        f.step()
        assertTrue(closed)
        assertTrue(e.logs.any { "idle for 60 s" in it })
    }

    @Test
    fun `server-locality flags are evaluated by Ket once per context and cached for 30 s`() {
        val (e, f) = ready()
        e.http.evaluate = {
            ok(
                """{"version":7,"flags":{"remote":{"value":true,"variant":"on","reason":"TARGETING_MATCH","ruleId":"r1","fv":4,"id":"flg_remote"},""" +
                    """"remote-size":{"value":"large","variant":"l","reason":"DEFAULT","fv":2}}}""",
            )
        }
        assertTrue(f.getBool(pro, "remote", false))
        val req = e.http.evaluations.single()
        assertEquals(listOf("remote", "remote-size"), req.json()["keys"])
        assertEquals("none", req.json()["exposures"])
        assertEquals(pro, req.json()["context"])
        assertEquals(50L, e.http.timeouts.last())
        assertEquals("large", f.getEnum(pro, "remote-size", "small"))
        assertEquals(1, e.http.evaluations.size, "one call for both")
        assertTrue(f.getBool(free, "remote", false))
        assertEquals(2, e.http.evaluations.size, "per context")
        e.t.advance(30_000)
        f.getBool(pro, "remote", false)
        assertEquals(3, e.http.evaluations.size, "expired")

        // a stream patch that touches a server flag invalidates the cache
        e.http.streams.add {
            sse("event: patch\ndata: {\"version\":8,\"base\":7,\"upsert\":[{\"key\":\"remote\",\"type\":\"boolean\",\"fv\":5,\"locality\":\"server\"}],\"delete\":[],\"sets\":{},\"setsDelete\":[]}\n\n")
        }
        f.step()
        f.getBool(pro, "remote", false)
        assertEquals(4, e.http.evaluations.size)

        e.t.advance(30_000)
        e.http.evaluate = { throw HttpTimeoutException("slow") }
        val t = f.evaluate(pro, "remote", false)
        assertEquals(false, t.value)
        assertEquals("REMOTE_TIMEOUT", t.errorCode)
        e.http.evaluate = { null }
        assertEquals("NEEDS_REMOTE", f.evaluate(pro, "remote", false).errorCode)
    }

    @Test
    fun `reads log one exposure per unit, flag and variant per hour`() {
        val (e, f) = ready()
        e.http.batch.add { status(400, "unsupported_wire_version") } // JSON from the first send on
        repeat(3) { f.getBool(pro, "bool-basic", false) }
        f.getBool(free, "bool-basic", false) // another variant
        f.getBool(pro, "missing", false) // errors are not exposures
        f.getBool(mapOf("user" to mapOf("props" to mapOf("plan" to "pro"))), "bool-basic", false) // nobody to attribute
        e.t.advance(HOUR)
        f.getBool(pro, "bool-basic", false)
        e.ket.flush()
        val evs = e.http.batches.filter { it.isJson }.flatMap { it.events() }
        assertEquals(listOf("on", "off", "on"), evs.map { (it["properties"] as Map<*, *>)["\$variant"] })
        assertTrue(evs.all { it["event"] == "\$flag_exposure" && it["app_user_id"] == "user-42" })
        assertEquals(
            mapOf(
                "\$flag" to "bool-basic", "\$flag_id" to "flg_bool-basic", "\$variant" to "on", "\$reason" to "TARGETING_MATCH",
                "\$rule_id" to "r1", "\$flag_version" to 3.0, "\$unit" to "user-42", "\$eval_source" to "local",
            ),
            evs[0]["properties"],
        )
    }

    @Test
    fun `rulesPath evaluates offline`() {
        val file = Files.createTempFile("ket-rules", ".json").toFile()
        try {
            file.writeText(payload)
            val e = Env { rulesPath = file.path }
            assertTrue(e.ket.flags.getBool(pro, "bool-basic", false))
            assertEquals(0, e.http.rulesCalls.size + e.http.streamCalls.size)
        } finally {
            file.delete()
        }
    }

    @Test
    fun `shutdown stops the flag stream`() {
        val (e, f) = ready()
        e.ket.shutdown()
        f.step()
        assertEquals(1, e.http.streamCalls.size, "the step after close opens nothing new")
    }
}
