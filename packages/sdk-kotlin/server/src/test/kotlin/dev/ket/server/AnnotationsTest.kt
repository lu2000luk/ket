package dev.ket.server

import dev.ket.server.FakeHttp.Companion.ok
import dev.ket.server.FakeHttp.Companion.status
import java.net.URLDecoder
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class AnnotationsTest {
    @Test
    fun `create posts to the key's project and list reads one page`() {
        val e = Env()
        val row = """{"id":"ann_1","text":"Deployed","tags":["ci"]}"""
        e.http.annotations = { r -> if (r.method == "POST") status(201, row) else ok("""{"annotations":[$row],"next":null}""") }
        val a = e.ket.annotations.create("Deployed", at = Instant.parse("2026-12-01T10:00:00Z"), allEnvs = true, tags = listOf("ci"))
        assertEquals("ann_1", a["id"])
        val post = e.http.requests.last()
        assertTrue(post.url.endsWith("/api/v1/projects/current/annotations"))
        assertEquals("Bearer ket_sk_test", post.headers["authorization"])
        assertEquals(mapOf("text" to "Deployed", "starts_at" to "2026-12-01T10:00:00Z", "env_id" to null, "tags" to listOf("ci")), post.json())

        val list = e.ket.annotations.list(env = "production", tags = listOf("a,b"))
        assertEquals(listOf("ann_1"), list.map { it["id"] })
        val url = URLDecoder.decode(e.http.requests.last().url, "UTF-8")
        assertTrue(url.endsWith("/annotations?env_id=production&tags=[\"a,b\"]"), url)
        e.ket.shutdown()
    }

    @Test
    fun `an error status throws with the detail`() {
        val e = Env()
        e.http.annotations = { status(403, """{"detail":"missing insights:write"}""") }
        val x = assertFailsWith<KetApiException> { e.ket.annotations.create("x") }
        assertEquals(403, x.status)
        assertTrue(x.message!!.contains("missing insights:write"))
        e.ket.shutdown()
    }
}
