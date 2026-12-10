package dev.ket

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

// 21 §6.1, §6.3: the app SDK tracer against a fake Ket (bootstrap + OTLP receiver).
class TracingTest {
    private val on = """{"tracing":{"enabled":true,"sample":1,"service":"shop-android","propagate_origins":["https://*.api.test"],"mobile":{"app_start":true,"screens":true,"http":true,"frames":false}}}"""

    private fun Env.serve(boot: String, otlp: (Req) -> HttpResponse? = { FakeHttp.ok("{}") }) {
        http.other = { r ->
            when {
                r.url.endsWith("/f/v1/bootstrap") -> FakeHttp.ok(boot)
                "/otlp/v1/traces" in r.url -> otlp(r)
                else -> FakeHttp.ok("{}")
            }
        }
    }

    private val Env.exports get() = http.requests.filter { "/otlp/v1/traces" in it.url }

    @Suppress("UNCHECKED_CAST")
    private fun Req.spans(): List<Map<String, Any?>> =
        ((json()["resourceSpans"] as List<Map<String, Any?>>)[0]["scopeSpans"] as List<Map<String, Any?>>)
            .flatMap { it["spans"] as List<Map<String, Any?>> }

    @Suppress("UNCHECKED_CAST")
    private fun Req.resource(): Map<String, Any?> =
        (((json()["resourceSpans"] as List<Map<String, Any?>>)[0]["resource"] as Map<String, Any?>)["attributes"] as List<Map<String, Any?>>)
            .associate { it["key"] as String to (it["value"] as Map<String, Any?>).values.first() }

    @Test
    fun `spans go to the OTLP receiver with the key, the resource and the parent chain`() {
        val e = Env()
        e.serve(on)
        val k = e.ket(Env.cfg())
        k.tracing.start("sdk:android", "ket-android")
        e.s.run()
        assertTrue(k.tracing.isRecording)
        val root = k.tracing.startSpan("app_start.cold", part = "app_start")
        val child = k.tracing.startSpan("screen_load", mapOf("screen.name" to "Home"), parent = root, part = "screens")
        e.s.time += 120
        child.end()
        root.end()
        k.tracing.startSpan("frames", part = "frames").end() // the env turned frames off
        k.tracing.flush()
        e.s.run()

        val r = e.exports.single()
        assertEquals("${Env.HOST}/otlp/v1/traces?k=ket_pk_test", r.url)
        val spans = r.spans()
        assertEquals(listOf("screen_load", "app_start.cold"), spans.map { it["name"] })
        assertEquals(spans[1]["spanId"], spans[0]["parentSpanId"])
        assertEquals(spans[1]["traceId"], spans[0]["traceId"])
        val res = r.resource()
        assertEquals("sdk:android", res["ket.source"])
        assertEquals("shop-android", res["service.name"])
        assertEquals("ket-android", res["telemetry.sdk.name"])
        assertNotNull(res["session.id"])
        assertNotNull(res["ket.distinct_id"])
        assertEquals("${Env.HOST}/f/v1/bootstrap", e.http.requests.first { it.url.endsWith("/bootstrap") }.url)
        assertEquals("Bearer ket_pk_test", e.http.requests.first { it.url.endsWith("/bootstrap") }.headers["authorization"])
    }

    @Test
    fun `traceparent only on Ket's host and the env's propagate_origins`() {
        val e = Env()
        e.serve(on)
        val k = e.ket(Env.cfg())
        k.tracing.start("sdk:android", "ket-android")
        e.s.run()
        val s = k.tracing.startSpan("HTTP GET", kind = KetTracing.CLIENT)
        assertEquals(s.traceparent(), k.tracing.headers("https://eu.api.test/v1/cart", s)["traceparent"])
        assertEquals(s.traceparent(), k.tracing.headers("${Env.HOST}/f/v1/evaluate", s)["traceparent"])
        assertTrue(k.tracing.headers("https://api.test.evil.com/x", s).isEmpty())
        assertTrue(k.tracing.headers("https://other.test/x", s).isEmpty())
        assertTrue(k.tracing.isOwn("${Env.HOST}/i/v1/batch"))
        assertTrue(Regex("^00-[0-9a-f]{32}-[0-9a-f]{16}-01$").matches(s.traceparent()))
    }

    @Test
    fun `off in the env, in the config, or without analytics consent, nothing is sent`() {
        val off = Env()
        off.serve("""{"tracing":{"enabled":false}}""")
        val k1 = off.ket(Env.cfg())
        k1.tracing.start("sdk:android", "ket-android")
        off.s.run()
        k1.tracing.startSpan("x").end()
        k1.tracing.flush()
        off.s.advance(10_000)
        assertTrue(off.exports.isEmpty())

        val cfgOff = Env()
        cfgOff.serve(on)
        val k2 = cfgOff.ket(KetConfig(host = Env.HOST, tracing = false))
        k2.tracing.start("sdk:android", "ket-android")
        cfgOff.s.run()
        k2.tracing.startSpan("x").end()
        cfgOff.s.advance(10_000)
        assertTrue(cfgOff.http.requests.none { it.url.endsWith("/f/v1/bootstrap") || "/otlp/" in it.url })

        val denied = Env()
        denied.serve(on)
        val k3 = denied.ket(Env.cfg(consent = ConsentMode.DENIED))
        k3.tracing.start("sdk:android", "ket-android")
        denied.s.run()
        k3.tracing.startSpan("x").end()
        k3.tracing.flush()
        denied.s.advance(10_000)
        assertTrue(denied.exports.isEmpty())
    }

    @Test
    fun `a batch Ket could not take waits on disk and goes first on the next start`() {
        val prefs = MapPrefs()
        val e = Env(prefs = prefs)
        var up = false
        e.serve(on) { if (up) FakeHttp.ok("{}") else FakeHttp.status(503) }
        val k = e.ket(Env.cfg())
        k.tracing.start("sdk:android", "ket-android")
        e.s.run()
        k.tracing.startSpan("offline").end()
        k.tracing.flush()
        e.s.run()
        assertEquals(1, e.exports.size)
        assertTrue(prefs.m.keys.any { it.endsWith(":traces") })

        val e2 = Env(prefs = prefs)
        up = true
        e2.serve(on)
        val k2 = e2.ket(Env.cfg())
        k2.tracing.start("sdk:android", "ket-android")
        e2.s.run()
        assertEquals(listOf("offline"), e2.exports.single().spans().map { it["name"] })
        assertTrue(prefs.m.keys.none { it.endsWith(":traces") })
        k.shutdown()
        k2.shutdown()
    }

    @Test
    fun `spans started before the bootstrap answer are kept until it says on`() {
        val e = Env()
        e.serve(on)
        val k = e.ket(Env.cfg())
        k.tracing.start("sdk:android", "ket-android")
        k.tracing.startSpan("app_start.cold", part = "app_start").end()
        e.s.run()
        e.s.advance(KetTracing.FLUSH_MS)
        assertEquals(listOf("app_start.cold"), e.exports.single().spans().map { it["name"] })
    }

    @Test
    fun `origin wildcards`() {
        assertTrue(originRegex("https://*.example.com").matches("https://a.b.example.com"))
        assertTrue(!originRegex("https://*.example.com").matches("https://example.com.evil.io"))
        assertEquals("https://h.test:8443", origin("https://H.test:8443/p?q"))
    }
}
