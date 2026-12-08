package dev.ket

import dev.ket.FakeHttp.Companion.ok
import dev.ket.FakeHttp.Companion.status
import java.nio.file.Files
import java.security.MessageDigest
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The Android webview host's protocol (19 §7.7) against a fake Ket server: descriptors for `ui_platform: android`,
 * content-addressed files checked by hash and SRI and cached on disk, the init message (look, strings, env), the
 * action bridge (the consent banner's decision, a survey submitted as `ket.feedback`), `$ui_*` events, and offline
 * shows after the first one.
 */
@Suppress("UNCHECKED_CAST")
class UiTest {
    private fun sha256(b: ByteArray) = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }

    private fun sri(b: ByteArray) = "sha384-" + Base64.getEncoder().encodeToString(MessageDigest.getInstance("SHA-384").digest(b))

    /** The files a Ket server would have compiled: one runtime chunk shared by the banner and the survey. */
    private class Fixture(val files: Map<String, ByteArray>, val ui: Map<String, Any?>)

    private fun fixture(): Fixture {
        val files = LinkedHashMap<String, ByteArray>()
        fun add(ext: String, text: String): String {
            val b = text.toByteArray()
            val n = "${sha256(b)}.$ext"
            files[n] = b
            return n
        }
        val rt = add("js", "export function mountUi(){}")
        val banner = add("js", "import { mountUi } from \"./$rt\"; export default 1; export { mountUi as __ket_mount };")
        val survey = add("js", "import { mountUi } from \"./$rt\"; export default 2; export { mountUi as __ket_mount };")
        val css = add("css", ".card{color:var(--ket-fg)}")
        val str = add("json", "{\"title\":\"We use cookies\"}")
        fun desc(id: String, kind: String, js: String, extra: Map<String, Any?> = emptyMap()) = linkedMapOf<String, Any?>(
            "id" to id,
            "kind" to kind,
            "v" to "uiv_$id",
            "rt" to "preact@11.2.0",
            "js" to js,
            "css" to css,
            "sri" to mapOf("js" to sri(files.getValue(js)), "css" to sri(files.getValue(css))),
            "pre" to listOf(listOf(rt, sri(files.getValue(rt))), listOf(js, sri(files.getValue(js)))),
            "sandbox" to "shadow",
            "prefetch" to "show",
            "props" to "static",
            "locale" to "en",
            "dir" to "ltr",
        ).apply { putAll(extra) }
        return Fixture(
            files,
            mapOf(
                "consent_banner" to desc("uik_banner", "consent_banner", banner, mapOf("str" to listOf(str, sri(files.getValue(str))), "modal" to true)),
                "survey" to desc("uik_survey", "survey", survey),
            ),
        )
    }

    private fun env(f: Fixture): Env = Env().also { e ->
        e.http.flags = { ok(toJson(mapOf("version" to 1, "flags" to emptyMap<String, Any?>(), "ui" to f.ui, "ui_look" to mapOf("accent" to "#047857")))) }
        e.http.ui = { r -> f.files[r.url.substringAfterLast('/')]?.let { HttpResponse(200, emptyMap(), it) } ?: status(404) }
        e.http.envelope = { ok("{\"feedback\":[{\"id\":\"fb_1\"}]}") }
    }

    private fun events(e: Env, k: Ket): List<Map<String, Any?>> {
        k.flush()
        e.s.run()
        return e.http.batches.flatMap { it.events() }
    }

    @Test
    fun `descriptors are asked for android and cached with the identity`() {
        val f = fixture()
        val e = env(f)
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        val ui = k.ui
        e.s.run()
        val body = e.http.evaluations.single().json()
        assertEquals("android", body["ui_platform"])
        assertEquals(listOf("ui"), body["include"])
        assertEquals("none", body["exposures"])
        assertEquals(setOf("consent_banner", "survey"), ui.slots())
        assertTrue(ui.awaitReady(0))
        // a survey slot falls back to the env default, keeping the slot it was asked for
        assertEquals("uik_survey", ui.descriptor("survey:srv_1")?.id)
        assertEquals("survey:srv_1", ui.descriptor("survey:srv_1")?.slot)
        assertNull(ui.descriptor("in_app"))
        assertTrue(e.prefs.m.keys.any { it.endsWith(":ui") })
        assertEquals("${Env.HOST}/u/v1/ket_pk_test/", ui.base)
    }

    @Test
    fun `open downloads the graph once, checked by hash and SRI, and builds the init message`() {
        val f = fixture()
        val e = env(f)
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.ui
        e.s.run()
        val posted = ArrayList<String>()
        val s = assertNotNull(k.ui.open("consent_banner", env = UiEnv(dark = true, fontScale = 1.3f, locale = "de-DE")) { posted.add(it) })
        val init = parseJson(s.initMessage()) as Map<String, Any?>
        assertEquals("ket-ui:init", init["t"])
        assertEquals(k.ui.base, init["base"])
        assertEquals(mapOf("title" to "We use cookies"), init["strings"])
        assertEquals(".card{color:var(--ket-fg)}", init["css"])
        val env = init["env"] as Map<String, Any?>
        assertEquals("android", env["platform"])
        assertEquals("dark", env["scheme"])
        assertEquals("en", env["locale"]) // the descriptor's chosen locale wins
        assertEquals(1.3, (env["fontScale"] as Double), 1e-6)
        val look = init["look"] as Map<String, Any?>
        assertEquals("#047857", (look["light"] as Map<String, Any?>)["accent"])
        assertEquals("#0f0f0f", (look["dark"] as Map<String, Any?>)["surface"])
        assertTrue((init["actions"] as List<String>).containsAll(listOf("grantAll", "denyAll", "save", "dismiss")))
        val purposes = (init["props"] as Map<String, Any?>)["purposes"] as List<Map<String, Any?>>
        assertEquals(Purpose.entries.map { it.key }, purposes.map { it["key"] })
        assertEquals(true, init["modal"])

        val uiGets = e.http.requests.filter { "/u/v1/" in it.url }
        assertEquals(4, uiGets.size) // runtime, entry, css, strings
        // a second open and the WebView's requests come from the cache
        k.ui.open("consent_banner") {}
        val entry = (init["js"] as String)
        assertNotNull(k.ui.serve(k.ui.base + entry))
        assertEquals(4, e.http.requests.count { "/u/v1/" in it.url })
        assertNull(k.ui.serve("https://evil.example/x.js"))
        assertNull(k.ui.serve(k.ui.base + "../../f/v1/evaluate"))
    }

    @Test
    fun `a tampered file fails its check, no session and ui_failed`() {
        val f = fixture()
        val e = env(f)
        e.http.ui = { r -> f.files[r.url.substringAfterLast('/')]?.let { HttpResponse(200, emptyMap(), it + "\n//x".toByteArray()) } }
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.ui
        e.s.run()
        assertNull(k.ui.open("consent_banner") {})
        val failed = events(e, k).single { it["event"] == "\$ui_failed" }["properties"] as Map<String, Any?>
        assertEquals("uik_banner", failed["\$ui_id"])
        assertEquals("consent_banner", failed["\$ui_kind"])
        assertTrue((failed["\$ui_reason"] as String).startsWith("file "))
    }

    @Test
    fun `the banner's actions record the decision through the bridge and close it`() {
        val f = fixture()
        val e = env(f)
        val k = e.ket(Env.cfg(wire = Wire.JSON, consent = ConsentMode.PENDING))
        k.ui
        e.s.run()
        val posted = ArrayList<Map<String, Any?>>()
        val s = assertNotNull(k.ui.open("consent_banner") { posted.add(parseJson(it) as Map<String, Any?>) })
        var closed: Boolean? = null
        s.onClose = { closed = it }
        s.onMessage("""{"t":"ket-ui:ready"}""")
        assertEquals("ket-ui:init", posted.last()["t"])
        s.onMessage("""{"t":"ket-ui:mounted"}""")
        assertTrue(s.shown)
        s.onMessage("""{"t":"ket-ui:action","id":1,"name":"save","args":[["analytics"]]}""")
        assertEquals(mapOf("t" to "ket-ui:result", "id" to 1.0, "ok" to true, "value" to null), posted[1])
        assertEquals("ket-ui:close", posted[2]["t"])
        assertEquals(false, closed)
        assertEquals(PurposeState.GRANTED, k.consent()[Purpose.ANALYTICS])
        assertEquals(PurposeState.DENIED, k.consent()[Purpose.MARKETING])
        // an unknown action is refused, not called
        s.onMessage("""{"t":"ket-ui:action","id":2,"name":"wipe","args":[]}""")
        assertEquals(false, posted.last()["ok"])

        val names = events(e, k).map { it["event"] }
        assertTrue("\$ui_shown" in names && "\$ui_action" in names && "\$consent" in names, names.toString())
    }

    @Test
    fun `a survey collects answers and submits them as a ket feedback envelope`() {
        val f = fixture()
        val e = env(f)
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.ui
        e.s.run()
        val posted = ArrayList<Map<String, Any?>>()
        val survey = mapOf("id" to "srv_1", "questions" to listOf(mapOf("id" to "q1", "type" to "nps"), mapOf("id" to "q2", "type" to "open_text")))
        val s = assertNotNull(k.ui.open("survey:srv_1", UiShowOptions(props = mapOf("survey" to survey))) { posted.add(parseJson(it) as Map<String, Any?>) })
        assertEquals(survey["id"], ((parseJson(s.initMessage()) as Map<String, Any?>)["props"] as Map<String, Any?>)["survey"].let { (it as Map<*, *>)["id"] })
        s.onMessage("""{"t":"ket-ui:action","id":1,"name":"answer","args":["q1",9]}""")
        assertEquals(mapOf("q1" to 9.0), (posted.first { it["t"] == "ket-ui:update" }["props"] as Map<String, Any?>)["answers"])
        s.onMessage("""{"t":"ket-ui:action","id":2,"name":"next","args":[]}""")
        assertEquals(1, (posted.last { it["t"] == "ket-ui:update" }["props"] as Map<String, Any?>)["step"].let { (it as Number).toInt() })
        s.onMessage("""{"t":"ket-ui:action","id":3,"name":"answer","args":["q2","Great app"]}""")
        s.onMessage("""{"t":"ket-ui:action","id":4,"name":"submit","args":[]}""")
        val result = posted.last { it["t"] == "ket-ui:result" && it["id"] == 4.0 }
        assertEquals(mapOf("id" to "fb_1"), result["value"])
        assertTrue(s.closed)

        val env = String(e.http.envelopes.single().body!!, Charsets.UTF_8).split('\n')
        assertEquals("ket.feedback", (parseJson(env[1]) as Map<String, Any?>)["type"])
        val item = parseJson(env[2]) as Map<String, Any?>
        assertEquals("survey", item["source"])
        assertNull(item["message"])
        assertEquals(mapOf("survey_id" to "srv_1", "answers" to mapOf("q1" to 9.0, "q2" to "Great app")), item["metadata"])
        assertEquals(k.anonymousId, (item["user"] as Map<String, Any?>)["anonymous_id"])
    }

    @Test
    fun `survey next checks required, follows logic jumps, goes back on the trail and submits after the last`() {
        val f = fixture()
        val e = env(f)
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.ui
        e.s.run()
        val posted = ArrayList<Map<String, Any?>>()
        val qs = listOf(
            mapOf("id" to "q1", "type" to "nps", "required" to true, "logic" to listOf(mapOf("if" to "gte", "value" to 9, "goto" to "q3"))),
            mapOf("id" to "q2", "type" to "open_text"),
            mapOf("id" to "q3", "type" to "single_choice", "logic" to listOf(mapOf("if" to "is", "value" to "no", "goto" to "end"))),
            mapOf("id" to "q4", "type" to "open_text"),
        )
        val s = assertNotNull(k.ui.open("survey:srv_1", UiShowOptions(props = mapOf("survey" to mapOf("id" to "srv_1", "questions" to qs)))) { posted.add(parseJson(it) as Map<String, Any?>) })
        fun props() = posted.last { it["t"] == "ket-ui:update" }["props"] as Map<String, Any?>
        fun act(name: String, vararg args: Any?) = s.onMessage(toJson(mapOf("t" to "ket-ui:action", "id" to 1, "name" to name, "args" to args.toList())))

        act("next")
        assertEquals("required", props()["error"])
        assertEquals(0, (props()["step"] as Number).toInt())
        act("answer", "q1", 10)
        assertNull(props()["error"])
        act("answer", "q2", "stale")
        act("next")
        assertEquals(2, (props()["step"] as Number).toInt())
        act("back")
        assertEquals(0, (props()["step"] as Number).toInt())
        act("next")
        act("answer", "q3", "no")
        act("next")
        assertTrue(s.closed)

        val item = parseJson(String(e.http.envelopes.single().body!!, Charsets.UTF_8).split('\n')[2]) as Map<String, Any?>
        assertNull(item["message"])
        // q2 is off the logic path, so its answer is not sent
        assertEquals(mapOf("survey_id" to "srv_1", "answers" to mapOf("q1" to 10.0, "q3" to "no")), item["metadata"])
    }

    @Test
    fun `offline after the first show from cached descriptors and files`() {
        val f = fixture()
        val dir = Files.createTempDirectory("ket-ui").toFile()
        try {
            val e = env(f)
            val k = e.ket(Env.cfg(wire = Wire.JSON), uiDir = dir)
            k.ui
            e.s.run()
            assertNotNull(k.ui.open("consent_banner") {})
            k.shutdown()
            e.s.run()

            // a new start with the same disk and no network
            val e2 = Env(prefs = e.prefs)
            e2.http.flags = { null }
            e2.http.ui = { null }
            val k2 = e2.ket(Env.cfg(wire = Wire.JSON), uiDir = dir)
            val ui = k2.ui
            e2.s.run()
            assertEquals("uik_banner", ui.descriptor("consent_banner")?.id)
            assertNotNull(ui.open("consent_banner") {})
            assertEquals(0, e2.http.requests.count { "/u/v1/" in it.url })

            // a corrupted cache entry is dropped and fetched again (here: offline, so the UI falls back)
            val entry = ui.descriptor("consent_banner")!!.js
            java.io.File(dir, entry).writeText("tampered")
            assertNull(ui.open("consent_banner") {})
            assertTrue(!java.io.File(dir, entry).exists())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `a page that fails or misses the deadline falls back once`() {
        val f = fixture()
        val e = env(f)
        val k = e.ket(Env.cfg(wire = Wire.JSON))
        k.ui
        e.s.run()
        val s = assertNotNull(k.ui.open("survey") {})
        val calls = ArrayList<Boolean>()
        s.onClose = { calls.add(it) }
        s.onMessage("""{"t":"ket-ui:failed","reason":"boom"}""")
        s.fail("timeout")
        s.onMessage("""{"t":"ket-ui:mounted"}""")
        assertEquals(listOf(true), calls)
        val failed = events(e, k).filter { it["event"] == "\$ui_failed" }
        assertEquals(listOf("boom"), failed.map { (it["properties"] as Map<String, Any?>)["\$ui_reason"] })
        assertTrue(events(e, k).none { it["event"] == "\$ui_shown" })
    }

    @Test
    fun `look tokens match the web derive`() {
        val a = mapOf("background" to "#101418", "contrast" to 60, "accent" to "#e11d48")
        assertEquals(
            mapOf("bg" to "#f4faff", "fg" to "#000000", "muted" to "#3f4348", "border" to "#6e7378", "line" to "#cacfd5", "accent" to "#e11d48", "accent-fg" to "#ffffff", "error" to "#b71824"),
            UiLook.derive(a, false),
        )
        assertEquals(
            mapOf("bg" to "#101418", "fg" to "#ffffff", "muted" to "#b5bbc1", "border" to "#81868b", "line" to "#2e3337", "accent" to "#e11d48", "accent-fg" to "#ffffff", "error" to "#fc978f"),
            UiLook.derive(a, true),
        )
        assertEquals(
            mapOf("bg" to "#ffffff", "fg" to "#1b1b1b", "muted" to "#747474", "border" to "#929292", "line" to "#e1e1e1", "accent" to "#1d4ed8", "accent-fg" to "#ffffff", "error" to "#b71824"),
            UiLook.derive(emptyMap<String, Any?>(), false),
        )
    }
}
