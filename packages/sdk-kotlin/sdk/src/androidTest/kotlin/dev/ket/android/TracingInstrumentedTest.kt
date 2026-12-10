package dev.ket.android

import android.app.Activity
import android.app.Application
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import dev.ket.HttpResponse
import dev.ket.HttpTransport
import dev.ket.Ket
import dev.ket.KetConfig
import dev.ket.KetPlatform
import dev.ket.MemoryKeyValueStore
import dev.ket.MemoryQueueStore
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.Collections

class TracedActivity : Activity()

// 21 §6.3 on a device: app start, screen loads and OkHttp spans reach the (fake) OTLP endpoint. connectedAndroidTest.
@RunWith(AndroidJUnit4::class)
class TracingInstrumentedTest {
    private val sent = Collections.synchronizedList(ArrayList<Pair<String, String>>())
    private var ket: Ket? = null

    @After
    fun stop() {
        ket?.shutdown()
    }

    private fun ket(): Ket {
        val app = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as Application
        val http = HttpTransport { _, url, _, body ->
            sent.add(url to (body?.toString(Charsets.UTF_8) ?: ""))
            val out = if (url.endsWith("/f/v1/bootstrap")) """{"tracing":{"enabled":true,"sample":1,"propagate_origins":["https://*.example.test"]}}""" else "{}"
            HttpResponse(200, emptyMap(), out.toByteArray())
        }
        val k = Ket("ket_pk_instr", KetConfig(host = "https://ket.example.test", captureCrashes = false), KetPlatform(queue = MemoryQueueStore(), prefs = MemoryKeyValueStore(), http = http))
        installTracing(app, k)
        ket = k
        wait { k.tracing.isRecording }
        return k
    }

    private fun wait(what: () -> Boolean) {
        val end = System.currentTimeMillis() + 10_000
        while (!what()) {
            check(System.currentTimeMillis() < end) { "timed out" }
            Thread.sleep(20)
        }
    }

    private fun names(): List<String> = synchronized(sent) { sent.filter { "/otlp/v1/traces" in it.first } }.flatMap { (_, b) ->
        val ss = JSONObject(b).getJSONArray("resourceSpans").getJSONObject(0).getJSONArray("scopeSpans").getJSONObject(0).getJSONArray("spans")
        (0 until ss.length()).map { ss.getJSONObject(it).getString("name") }
    }

    @Test
    fun screenLoadAndOkHttpSpans() {
        val k = ket()
        ActivityScenario.launch(TracedActivity::class.java).use {
            var traceparent: String? = null
            val client = KetOkHttp.build(
                OkHttpClient.Builder().addInterceptor { c ->
                    traceparent = c.request().header("traceparent")
                    Response.Builder().request(c.request()).protocol(Protocol.HTTP_1_1).code(200).message("OK").body("ok".toResponseBody()).build()
                },
            )
            client.newCall(Request.Builder().url("https://shop.example.test/cart").build()).execute().close()
            assertTrue(traceparent.toString(), traceparent!!.startsWith("00-"))
            k.tracing.flush()
            wait { names().containsAll(listOf("screen_load", "HTTP GET")) }
        }
        assertEquals(1, names().count { it == "HTTP GET" })
    }
}
