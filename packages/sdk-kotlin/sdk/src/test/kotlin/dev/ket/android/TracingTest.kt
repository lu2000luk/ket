package dev.ket.android

import android.app.Activity
import android.app.Application
import android.os.Bundle
import android.view.View
import android.widget.FrameLayout
import androidx.fragment.app.Fragment
import androidx.fragment.app.FragmentActivity
import androidx.test.core.app.ApplicationProvider
import dev.ket.Ket
import dev.ket.KetConfig
import dev.ket.KetTracing
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.concurrent.CopyOnWriteArrayList

class HomeActivity : Activity()

class ShopActivity : FragmentActivity() {
    override fun onCreate(saved: Bundle?) {
        super.onCreate(saved)
        setContentView(FrameLayout(this).apply { id = View.generateViewId() }.also { box = it.id })
        if (saved == null) supportFragmentManager.beginTransaction().add(box, CartFragment()).commitNow()
    }

    private var box = 0
}

class CartFragment : Fragment() {
    override fun onCreateView(i: android.view.LayoutInflater, c: android.view.ViewGroup?, s: Bundle?): View = View(requireContext())
}

// 21 §6.3: Android zero-config tracing (app start, screens, frames, OkHttp) against a mock Ket.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class TracingTest {
    private class Got(val path: String, val headers: Map<String, String>, val body: String)

    private val ket = MockWebServer()
    private val other = MockWebServer()
    private val got = CopyOnWriteArrayList<Got>()
    private var k: Ket? = null

    @Before
    fun start() {
        ket.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                got.add(Got(request.url.encodedPath, request.headers.toMap(), request.body?.utf8() ?: ""))
                val body = if (request.url.encodedPath == "/f/v1/bootstrap") {
                    """{"tracing":{"enabled":true,"sample":1,"service":"shop","propagate_origins":[],"mobile":{"app_start":true,"screens":true,"http":true,"frames":true}}}"""
                } else {
                    "{}"
                }
                return MockResponse.Builder().code(200).body(body).build()
            }
        }
        ket.start()
        other.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                got.add(Got("other:" + request.url.encodedPath, request.headers.toMap(), ""))
                return MockResponse.Builder().code(200).body("ok").build()
            }
        }
        other.start()
    }

    @After
    fun stop() {
        k?.shutdown()
        ket.close()
        other.close()
    }

    private fun init(): Ket {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val host = ket.url("/").toString().trimEnd('/')
        return Ket.init(app, "ket_pk_" + System.nanoTime(), KetConfig(host = host, captureCrashes = false, persistence = false)).also {
            k = it
            waitFor { got.any { g -> g.path == "/f/v1/bootstrap" } && it.tracing.isRecording }
        }
    }

    private fun waitFor(what: () -> Boolean) {
        val end = System.currentTimeMillis() + 10_000
        while (!what()) {
            check(System.currentTimeMillis() < end) { "timed out" }
            Thread.sleep(20)
        }
    }

    /** The exported spans so far: name → attributes. */
    private fun spans(): List<Pair<String, Map<String, Any?>>> = got.filter { it.path == "/otlp/v1/traces" }.flatMap { g ->
        val rs = JSONObject(g.body).getJSONArray("resourceSpans").getJSONObject(0)
        val ss = rs.getJSONArray("scopeSpans").getJSONObject(0).getJSONArray("spans")
        (0 until ss.length()).map { n ->
            val s = ss.getJSONObject(n)
            val a = s.getJSONArray("attributes")
            s.getString("name") to (0 until a.length()).associate { x ->
                val kv = a.getJSONObject(x)
                val v = kv.getJSONObject("value")
                kv.getString("key") to v.get(v.keys().next())
            }
        }
    }

    private fun exported(n: Int): List<Pair<String, Map<String, Any?>>> {
        k!!.tracing.flush()
        waitFor { spans().size >= n }
        return spans()
    }

    @Test
    fun appStartAndActivityScreenLoad() {
        init()
        Robolectric.buildActivity(HomeActivity::class.java).setup()
        val s = exported(2)
        val names = s.map { it.first }
        assertTrue(names.toString(), "app_start.cold" in names)
        val load = s.first { it.first == "screen_load" }
        assertEquals("HomeActivity", load.second["screen.name"])
        assertEquals("activity", load.second["screen.type"])
        val body = JSONObject(got.first { it.path == "/otlp/v1/traces" }.body)
        val res = body.getJSONArray("resourceSpans").getJSONObject(0).getJSONObject("resource").toString()
        assertTrue(res, res.contains("sdk:android") && res.contains("\"shop\"") && res.contains("session.id"))
    }

    @Test
    fun fragmentScreenLoad() {
        init()
        Robolectric.buildActivity(ShopActivity::class.java).setup()
        val s = exported(3)
        val f = s.firstOrNull { it.first == "screen_load" && it.second["screen.type"] == "fragment" }
        assertEquals("CartFragment", f?.second?.get("screen.name"))
    }

    @Test
    fun okHttpSpansAndTraceparentOnlyOnAllowedOrigins() {
        init()
        val client = KetOkHttp.build(OkHttpClient.Builder())
        assertEquals(1, KetOkHttp.install(client.newBuilder()).interceptors().count { it is KetInterceptor })
        client.newCall(Request.Builder().url(ket.url("/api/cart?token=x")).build()).execute().close()
        client.newCall(Request.Builder().url(other.url("/x")).build()).execute().close()
        val tp = got.first { it.path == "/api/cart" }.headers["traceparent"]
        assertTrue(tp.toString(), tp!!.matches(Regex("^00-[0-9a-f]{32}-[0-9a-f]{16}-01$")))
        assertNull(got.first { it.path == "other:/x" }.headers["traceparent"])

        val http = exported(2).filter { it.first == "HTTP GET" }
        assertEquals(2, http.size)
        val cart = http.first { (it.second["url.full"] as String).endsWith("/api/cart") }
        assertEquals("200", cart.second["http.response.status_code"].toString())
        // the propagated header names the exported span
        val ids = JSONObject(got.last { it.path == "/otlp/v1/traces" }.body).toString()
        assertTrue(ids.contains(tp.split("-")[2]))
    }

    @Test
    fun frameCounter() {
        val c = FrameCounter()
        listOf(8_000_000L, 20_000_000L, 800_000_000L).forEach(c::add)
        assertEquals(listOf(3, 1, 1), listOf(c.total, c.slow, c.frozen))
    }
}
