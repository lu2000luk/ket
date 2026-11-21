package dev.ket.server

import java.io.IOException
import java.net.URLEncoder

/** A computed value or user KV entry (02 §11.2). [updatedAt] and [expiresAt] are as Ket sends them. */
public data class ComputedValue(
    public val key: String,
    public val value: Any?,
    public val version: Long?,
    public val updatedAt: Any? = null,
    public val expiresAt: Any? = null,
)

/** A non-2xx answer of `/c/v1`; [code] is the problem's `code` when Ket sent one. */
public class KetApiException(public val status: Int, public val code: String?, message: String) : IOException(message)

/**
 * `/c/v1` reads and writes with the server key (02 §11.2), blocking on the calling thread with the client's
 * request timeout. The server key may read `secret` values, which a `ket_pk_` never sees.
 */
public class KetComputed internal constructor(private val k: KetServer) {
    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8").replace("+", "%20")

    private fun call(method: String, path: String, body: Any? = null, headers: Map<String, String> = emptyMap()): Map<String, Any?>? {
        val h = LinkedHashMap<String, String>()
        h["authorization"] = k.auth
        if (body != null) h["content-type"] = "application/json"
        h.putAll(headers)
        val res = k.http.request(method, "${k.host}/c/v1/$path", h, body?.let { toJson(it).toByteArray(Charsets.UTF_8) }, k.o.timeoutMs)
        if (res.status == 404 && method == "GET" && path.startsWith("values/")) return null
        val j = jsonObject(String(res.body, Charsets.UTF_8))
        if (res.status !in 200..299) {
            val code = j?.get("code") as? String
            throw KetApiException(res.status, code, "/c/v1/$path answered ${res.status}${code?.let { " ($it)" } ?: ""}")
        }
        return j ?: throw IOException("/c/v1/$path: not JSON")
    }

    private fun value(key: String, m: Map<*, *>?): ComputedValue? =
        m?.let { ComputedValue(key, it["value"], (it["version"] as? Number)?.toLong(), it["updated_at"], it["expires_at"]) }

    private fun values(j: Map<String, Any?>?): Map<String, ComputedValue?> =
        (j?.get("values") as? Map<*, *>).orEmpty().entries.associate { (key, v) -> key.toString() to value(key.toString(), v as? Map<*, *>) }

    /** A global computed value, or null when it does not exist. */
    @Throws(IOException::class)
    public fun getValue(key: String): ComputedValue? = value(key, call("GET", "values/${enc(key)}"))

    /** Per-user computed values of [appUserId]; a key that is undefined (or not readable) maps to null. */
    @Throws(IOException::class)
    public fun getUserValues(appUserId: String, keys: List<String>): Map<String, ComputedValue?> =
        values(call("GET", "users/${enc(appUserId)}/values?keys=${keys.joinToString(",") { enc(it) }}"))

    /** User KV entries of [appUserId] (`$` keys are always null). */
    @Throws(IOException::class)
    public fun getUserKv(appUserId: String, keys: List<String>): Map<String, ComputedValue?> =
        values(call("GET", "users/${enc(appUserId)}/kv?keys=${keys.joinToString(",") { enc(it) }}"))

    /**
     * Sets a user KV entry (the `users.kv_set` Op). [ttlMs] expires it; [ifMatch] is optimistic concurrency
     * (`0`: the key must not exist yet; a mismatch throws [KetApiException] with status 409/412).
     */
    @JvmOverloads
    @Throws(IOException::class)
    public fun setUserKv(appUserId: String, key: String, value: Any?, ttlMs: Long? = null, ifMatch: Long? = null): ComputedValue {
        val body = LinkedHashMap<String, Any?>()
        body["value"] = value
        ttlMs?.let { body["ttl_ms"] = it }
        val j = call("PUT", "users/${enc(appUserId)}/kv/${enc(key)}", body, ifMatch?.let { mapOf("if-match" to it.toString()) }.orEmpty())
        return value(key, j)!!
    }
}
