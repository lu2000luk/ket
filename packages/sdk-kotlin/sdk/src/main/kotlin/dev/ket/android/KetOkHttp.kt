package dev.ket.android

import dev.ket.KetTracing
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Response

/**
 * OkHttp client spans (21 §6.3): `KetOkHttp.install(builder)` adds an interceptor that records an `HTTP <method>`
 * span per request and adds `traceparent` for Ket's host and the env's `propagate_origins`. The `dev.ket.tracing`
 * Gradle plugin rewrites every `OkHttpClient.Builder.build()` to [build], so no code change is needed. OkHttp is not
 * a dependency of the SDK: the app brings it.
 */
public object KetOkHttp {
    @JvmStatic
    public fun install(builder: OkHttpClient.Builder): OkHttpClient.Builder {
        if (builder.interceptors().none { it is KetInterceptor }) builder.addInterceptor(KetInterceptor())
        return builder
    }

    /** `install(builder).build()`: the call the Gradle plugin puts in place of `OkHttpClient.Builder.build()`. */
    @JvmStatic
    public fun build(builder: OkHttpClient.Builder): OkHttpClient = install(builder).build()
}

internal class KetInterceptor : Interceptor {
    override fun intercept(chain: Interceptor.Chain): Response {
        val req = chain.request()
        val t = KetTracing.current
        val url = req.url.toString()
        if (t == null || !t.isRecording || !t.part("http") || t.isOwn(url)) return chain.proceed(req)
        val s = t.startSpan(
            "HTTP ${req.method}",
            mapOf("http.request.method" to req.method, "url.full" to url.substringBefore('?'), "server.address" to req.url.host),
            kind = KetTracing.CLIENT,
            part = "http",
        )
        val b = req.newBuilder()
        for ((k, v) in t.headers(url, s)) b.header(k, v)
        try {
            val res = chain.proceed(b.build())
            s.setAttribute("http.response.status_code", res.code)
            if (res.code >= 500) s.fail()
            return res
        } catch (e: Exception) {
            s.setAttribute("error.type", e.javaClass.simpleName).fail()
            throw e
        } finally {
            s.end()
        }
    }
}
