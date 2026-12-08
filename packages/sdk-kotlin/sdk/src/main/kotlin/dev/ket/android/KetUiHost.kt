package dev.ket.android

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Color
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.AttributeSet
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import dev.ket.Ket
import dev.ket.UiDescriptor
import dev.ket.UiEnv
import dev.ket.UiSession
import dev.ket.UiShowOptions
import java.io.ByteArrayInputStream
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

private const val SHELL = "ket-ui/shell.html"

/**
 * Renders the env's custom UIs (19 §7.7) in a WebView: Ket's local shell page (an asset of this library) loaded under
 * `<host>/u/v1/<pk>/`, the same chunks as on the web served from the SDK's disk cache by hash (each checked against
 * its hash and SRI), props and actions over a `@JavascriptInterface` bridge, the env's look and the item's strings,
 * dark mode, font scale and reduced motion from the system. Nothing else loads: every other request is refused and
 * links open outside the app. A UI that fails to load or render, or does not mount within [deadlineMs], calls the
 * `fallback` given to [show], so the app shows its own (built-in) UI.
 *
 * Add the view over your content (it fills its parent and is transparent), then call [show]. Only items whose
 * `platforms` include `android` reach Android clients.
 */
public class KetUiHost @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
) : FrameLayout(context, attrs) {
    /** The client whose UIs this host shows; set it before [show]. */
    public var ket: Ket? = null

    /** How long a UI may take to mount before the fallback shows (19 §7.3: 3 s). */
    public var deadlineMs: Long = 3_000

    private val main = Handler(Looper.getMainLooper())
    private val bg: ExecutorService get() = BG
    private var web: WebView? = null
    @Volatile private var session: UiSession? = null

    init {
        setBackgroundColor(Color.TRANSPARENT)
    }

    public constructor(context: Context, ket: Ket) : this(context) {
        this.ket = ket
    }

    /** The current session, while a UI shows. */
    public val current: UiSession? get() = session

    /**
     * Shows the UI bound to [slot] (`consent_banner`, `survey:srv_…`, `in_app:…`, …). [fallback] runs on the main
     * thread when no custom UI is bound for Android or it fails; [onClose] when the shown UI closes.
     */
    @JvmOverloads
    public fun show(slot: String, options: UiShowOptions = UiShowOptions(), fallback: Runnable? = null, onClose: Runnable? = null) {
        val k = ket
        if (k == null) {
            main.post { fallback?.run() }
            return
        }
        bg.execute {
            k.ui.awaitReady()
            val d = k.ui.descriptor(slot)
            if (d == null) main.post { fallback?.run() } else start(k, d, options, fallback, onClose)
        }
    }

    /** Shows the consent banner bound to the env (its actions record the consent decision). */
    @JvmOverloads
    public fun showConsentBanner(fallback: Runnable? = null, onClose: Runnable? = null): Unit =
        show("consent_banner", UiShowOptions(), fallback, onClose)

    /**
     * Shows [survey], as served by `ket.ui.checkSurvey()` (its `ui.template`, else the `survey:<id>` or `survey`
     * slot): `answer`, `next`, `back`, `submit` and `dismiss` are handled, and `submit` sends the answers as a survey
     * response (`ket.feedback`, source `survey`).
     */
    @JvmOverloads
    public fun showSurvey(survey: Map<String, Any?>, fallback: Runnable? = null, onClose: Runnable? = null) {
        val k = ket
        if (k == null) {
            main.post { fallback?.run() }
            return
        }
        val id = survey["id"] as? String ?: ""
        val opts = UiShowOptions(props = mapOf("survey" to survey))
        bg.execute {
            k.ui.awaitReady()
            val tpl = (survey["ui"] as? Map<*, *>)?.get("template") as? Map<*, *>
            val d = tpl?.let { k.ui.descriptorOf("survey:$id", it) } ?: k.ui.descriptor("survey:$id")
            if (d == null) main.post { fallback?.run() } else start(k, d, opts, fallback, onClose)
        }
    }

    /** Closes the shown UI. */
    public fun close() {
        session?.let { s -> bg.execute { s.close() } }
    }

    // Runs on `bg`: files first (cache or network), then the WebView on the main thread.
    private fun start(k: Ket, d: UiDescriptor, options: UiShowOptions, fallback: Runnable?, onClose: Runnable?) {
        val s = k.ui.open(d, options, env()) { msg -> main.post { deliver(msg) } }
        if (s == null) {
            main.post { fallback?.run() }
            return
        }
        s.onClose = { failed ->
            main.post {
                if (session === s) teardown()
                if (failed) fallback?.run() else onClose?.run()
            }
        }
        main.post {
            session?.close()
            teardown()
            session = s
            web = webView(k, s)
            main.postDelayed({ if (!s.shown && !s.closed) bg.execute { if (!s.shown) s.fail("timeout") } }, deadlineMs)
        }
    }

    private fun deliver(msg: String) {
        web?.evaluateJavascript("window.__ketUi($msg)", null)
    }

    private fun env(): UiEnv {
        val c = resources.configuration
        val motion = try {
            Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f)
        } catch (e: Exception) {
            1f
        }
        return UiEnv(
            dark = (c.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES,
            fontScale = c.fontScale,
            reducedMotion = motion == 0f,
            device = if (c.smallestScreenWidthDp >= 600) "tablet" else "mobile",
        )
    }

    private inner class Bridge(private val s: UiSession) {
        // Called on the WebView's JavaBridge thread; actions may block (a survey submit), so they run on `bg`.
        @JavascriptInterface
        fun post(json: String) {
            bg.execute { if (session === s) s.onMessage(json) }
        }
    }

    @SuppressLint("SetJavaScriptEnabled", "JavascriptInterface")
    private fun webView(k: Ket, s: UiSession): WebView {
        val base = k.ui.base
        val w = WebView(context)
        w.setBackgroundColor(Color.TRANSPARENT)
        w.settings.apply {
            javaScriptEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            domStorageEnabled = false
            setGeolocationEnabled(false)
            textZoom = (resources.configuration.fontScale * 100).toInt()
        }
        w.addJavascriptInterface(Bridge(s), "KetBridge")
        w.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
                val url = request.url.toString()
                val bytes = if (url.startsWith(base)) k.ui.serve(url) else null
                return if (bytes == null) {
                    WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), ByteArrayInputStream(ByteArray(0)))
                } else {
                    WebResourceResponse(
                        mime(url),
                        null,
                        200,
                        "OK",
                        mapOf("Access-Control-Allow-Origin" to "*", "Cache-Control" to "public, max-age=31536000, immutable"),
                        ByteArrayInputStream(bytes),
                    )
                }
            }

            // a link in a UI (a privacy policy) opens outside the app; the page itself never navigates
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                val u = request.url
                if (u.scheme == "https" || u.scheme == "http") {
                    try {
                        context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(u.toString())).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    } catch (e: Exception) {
                        // no browser: the link does nothing
                    }
                }
                return true
            }
        }
        addView(w, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        val html = context.assets.open(SHELL).use { String(it.readBytes(), Charsets.UTF_8) }
        w.loadDataWithBaseURL(base, html, "text/html", "utf-8", null)
        return w
    }

    private fun teardown() {
        session = null
        web?.let {
            removeView(it)
            it.destroy()
        }
        web = null
    }

    override fun onDetachedFromWindow() {
        super.onDetachedFromWindow()
        session?.let { s -> bg.execute { s.close() } }
        teardown()
    }

    private companion object {
        // one thread for every host: a host per Activity recreation must not leave a thread behind
        val BG: ExecutorService = Executors.newSingleThreadExecutor { r -> Thread(r, "ket-ui").apply { isDaemon = true } }

        val TYPES = mapOf(
            "js" to "text/javascript",
            "css" to "text/css",
            "json" to "application/json",
            "png" to "image/png",
            "jpg" to "image/jpeg",
            "jpeg" to "image/jpeg",
            "gif" to "image/gif",
            "webp" to "image/webp",
            "avif" to "image/avif",
            "svg" to "image/svg+xml",
            "woff" to "font/woff",
            "woff2" to "font/woff2",
            "ttf" to "font/ttf",
            "otf" to "font/otf",
        )

        fun mime(url: String): String = TYPES[url.substringBefore('?').substringAfterLast('.')] ?: "application/octet-stream"
    }
}
