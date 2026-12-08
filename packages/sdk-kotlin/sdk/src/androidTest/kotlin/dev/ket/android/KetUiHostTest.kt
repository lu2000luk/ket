package dev.ket.android

import android.app.Activity
import android.os.Bundle
import android.util.Base64
import android.webkit.WebView
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import dev.ket.ConsentMode
import dev.ket.HttpResponse
import dev.ket.HttpTransport
import dev.ket.Ket
import dev.ket.KetConfig
import dev.ket.KetPlatform
import dev.ket.MemoryKeyValueStore
import dev.ket.MemoryQueueStore
import dev.ket.Purpose
import dev.ket.PurposeState
import dev.ket.Wire
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.Collections

/** A plain host activity for the test. */
class UiHostActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
    }
}

/**
 * 19 §15 Android: `KetUiHost` renders the fixture consent banner and survey from the same chunks (one shared runtime
 * chunk, files checked by hash and SRI) in its WebView, submits through the `@JavascriptInterface` bridge against a
 * fake Ket server (an in-process transport: evaluate, `/u/v1` files, the feedback envelope), and shows offline after
 * the first show. Run with `./gradlew :sdk:connectedAndroidTest` on a device or an emulator.
 */
@RunWith(AndroidJUnit4::class)
class KetUiHostTest {
    private val host = "https://ket.example.test"
    private val pk = "ket_pk_test"
    private val files = LinkedHashMap<String, ByteArray>()
    private val envelopes = Collections.synchronizedList(ArrayList<String>())
    private lateinit var ui: JSONObject
    private lateinit var dir: File
    private val prefs = MemoryKeyValueStore()

    private fun hex(b: ByteArray) = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }

    private fun sri(b: ByteArray) = "sha384-" + Base64.encodeToString(MessageDigest.getInstance("SHA-384").digest(b), Base64.NO_WRAP)

    private fun add(ext: String, text: String): String {
        val b = text.toByteArray()
        return "${hex(b)}.$ext".also { files[it] = b }
    }

    @Before
    fun fixture() {
        dir = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir, "ket-ui-test").apply { deleteRecursively() }
        // a stand-in for the kit runtime: renders `ui(props, o)` as HTML and wires `data-ket-action` buttons
        val rt = add(
            "js",
            """export function mountUi(ui, o) {
  const s = document.createElement("style"); s.textContent = o.css || "";
  const el = document.createElement("div");
  const render = (p) => { el.innerHTML = ui(p, o);
    el.querySelectorAll("[data-ket-action]").forEach((b) => { b.onclick = () => o.actions[b.dataset.ketAction](...JSON.parse(b.dataset.args || "[]")); }); };
  render(o.props); (o.target || document.body).append(s, el);
  return { update: render, unmount: () => { el.remove(); s.remove(); } };
}""",
        )
        val banner = add(
            "js",
            """import { mountUi } from "./$rt";
export default (p, o) => '<p id="t">' + o.strings.title + ' ' + o.env.platform + '</p><button id="accept" data-ket-action="grantAll">Accept</button>';
export { mountUi as __ket_mount };""",
        )
        val survey = add(
            "js",
            """import { mountUi } from "./$rt";
export default (p) => '<p>' + p.survey.id + ' ' + p.step + '</p><button id="nine" data-ket-action="answer" data-args=\'["q1",9]\'>9</button><button id="send" data-ket-action="submit">Send</button>';
export { mountUi as __ket_mount };""",
        )
        val css = add("css", "p{color:var(--ket-fg)}")
        val str = add("json", "{\"title\":\"We use cookies\"}")
        fun desc(id: String, kind: String, js: String) = JSONObject()
            .put("id", id).put("kind", kind).put("v", "uiv_$id").put("rt", "preact@11.2.0").put("js", js).put("css", css)
            .put("sri", JSONObject().put("js", sri(files.getValue(js))).put("css", sri(files.getValue(css))))
            .put("pre", JSONArray().put(JSONArray().put(rt).put(sri(files.getValue(rt)))).put(JSONArray().put(js).put(sri(files.getValue(js)))))
            .put("sandbox", "shadow").put("prefetch", "show").put("props", "static").put("locale", "en").put("dir", "ltr")
        ui = JSONObject()
            .put("consent_banner", desc("uik_banner", "consent_banner", banner).put("str", JSONArray().put(str).put(sri(files.getValue(str)))))
            .put("survey", desc("uik_survey", "survey", survey))
    }

    @After
    fun cleanup() {
        dir.deleteRecursively()
    }

    private fun ket(online: Boolean): Ket {
        val http = HttpTransport { _, url, _, body ->
            if (!online) throw IOException("offline")
            when {
                url.endsWith("/f/v1/evaluate") -> ok(JSONObject().put("version", 1).put("flags", JSONObject()).put("ui", ui).put("ui_look", JSONObject().put("accent", "#047857")).toString().toByteArray())
                "/u/v1/$pk/" in url -> files[url.substringAfterLast('/')]?.let { ok(it) } ?: HttpResponse(404, emptyMap(), ByteArray(0))
                url.endsWith("/i/v1/envelope") -> {
                    envelopes.add(String(body!!, Charsets.UTF_8))
                    ok("{\"feedback\":[{\"id\":\"fb_1\"}]}".toByteArray())
                }
                else -> ok("{}".toByteArray())
            }
        }
        val config = KetConfig(host = host, consent = ConsentMode.PENDING, wire = Wire.JSON, captureCrashes = false, captureLifecycle = false)
        return Ket(pk, config, KetPlatform(queue = MemoryQueueStore(), prefs = prefs, http = http, uiDir = dir))
    }

    private fun ok(b: ByteArray) = HttpResponse(200, emptyMap(), b)

    private fun waitFor(what: String, cond: () -> Boolean) {
        val end = System.currentTimeMillis() + 15_000
        while (!cond()) {
            check(System.currentTimeMillis() < end) { "timed out waiting for $what" }
            Thread.sleep(50)
        }
    }

    private fun js(h: KetUiHost, code: String) {
        InstrumentationRegistry.getInstrumentation().runOnMainSync { (h.getChildAt(0) as WebView).evaluateJavascript(code, null) }
    }

    private fun text(h: KetUiHost, selector: String): String {
        var out: String? = null
        waitFor("text of $selector") {
            InstrumentationRegistry.getInstrumentation().runOnMainSync {
                (h.getChildAt(0) as? WebView)?.evaluateJavascript("document.querySelector('$selector')?.textContent || ''") { out = it }
            }
            Thread.sleep(50)
            out != null && out != "\"\""
        }
        return out!!.trim('"')
    }

    @Test
    fun rendersTheBannerAndSurveyFromTheSameChunksAndSubmitsThroughTheBridge() {
        val k = ket(online = true)
        ActivityScenario.launch(UiHostActivity::class.java).use { sc ->
            lateinit var h: KetUiHost
            var fellBack = false
            sc.onActivity { a ->
                h = KetUiHost(a, k)
                a.setContentView(h)
                h.showConsentBanner(fallback = { fellBack = true })
            }
            waitFor("the banner") { h.current?.shown == true }
            assertEquals("We use cookies android", text(h, "#t"))
            js(h, "document.getElementById('accept').click()")
            waitFor("the consent decision") { k.consent()[Purpose.ANALYTICS] == PurposeState.GRANTED }
            waitFor("the banner to close") { h.current == null }

            sc.onActivity { h.showSurvey(mapOf("id" to "srv_1", "questions" to emptyList<Any>()), fallback = { fellBack = true }) }
            waitFor("the survey") { h.current?.shown == true }
            assertEquals("srv_1 0", text(h, "p"))
            js(h, "document.getElementById('nine').click(); document.getElementById('send').click()")
            waitFor("the survey response") { envelopes.isNotEmpty() }
            val item = JSONObject(envelopes.single().split('\n')[2])
            assertEquals("survey", item.getString("source"))
            assertEquals("srv_1", item.getJSONObject("metadata").getString("survey_id"))
            assertEquals(9, item.getJSONObject("metadata").getJSONObject("answers").getInt("q1"))
            assertTrue(!fellBack)
        }
        k.shutdown()

        // offline after the first show: cached descriptors (same prefs) and files (same disk)
        val off = ket(online = false)
        ActivityScenario.launch(UiHostActivity::class.java).use { sc ->
            lateinit var h: KetUiHost
            sc.onActivity { a ->
                h = KetUiHost(a, off)
                a.setContentView(h)
                h.showConsentBanner()
            }
            waitFor("the banner offline") { h.current?.shown == true }
            assertEquals("We use cookies android", text(h, "#t"))
        }
        off.shutdown()
    }
}
