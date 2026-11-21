package dev.ket

import java.io.IOException
import java.net.URLEncoder

/** A computed value (02 §11.2). [updatedAt] and [expiresAt] are as Ket sends them. */
public class ComputedValue(
    public val key: String,
    public val value: Any?,
    public val version: Long?,
    public val updatedAt: Any? = null,
    public val expiresAt: Any? = null,
) {
    override fun toString(): String = "ComputedValue($key=$value, version=$version)"
}

/** Called on an SDK thread with the result, or with the error (network, or a non-2xx answer). */
public fun interface ComputedCallback<T> {
    public fun onResult(result: T?, error: Exception?)
}

private const val CACHE_MAX = 100

/**
 * Computed values over `/c/v1` with the public key (02 §11.2): global values and the current user's values (with
 * the Ket user token, so `public_verified` values are readable). Each read revalidates with its last `ETag`, so
 * polling costs a 304. User KV writes need a server key and are not here. `secret` values read as missing.
 */
public class KetComputed internal constructor(private val k: Ket.Internals) {
    private class Entry(val etag: String, val result: Any?)

    private val cache = object : LinkedHashMap<String, Entry>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Entry>?) = size > CACHE_MAX
    }

    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8").replace("+", "%20")

    private fun <T> get(path: String, cb: ComputedCallback<T>, parse: (Map<String, Any?>?) -> T?) {
        k.net.execute {
            val url = "${k.host}/c/v1/$path"
            val result: T?
            try {
                val h = LinkedHashMap<String, String>()
                h["authorization"] = "Bearer ${k.key}"
                k.token()?.let { h["ket-user-token"] = it }
                val prev = synchronized(cache) { cache[url] }
                prev?.let { h["if-none-match"] = it.etag }
                val res = k.http.request("GET", url, h, null)
                @Suppress("UNCHECKED_CAST")
                result = when {
                    res.status == 304 && prev != null -> prev.result as T?
                    res.status == 404 && path.startsWith("values/") -> null
                    res.status in 200..299 -> parse(jsonObject(String(res.body, Charsets.UTF_8)) ?: throw IOException("$path: not JSON")).also { r ->
                        res.headers["etag"]?.let { synchronized(cache) { cache[url] = Entry(it, r) } }
                    }
                    else -> throw IOException("/c/v1/$path answered ${res.status}")
                }
            } catch (e: Exception) {
                k.log("computed read failed: $e")
                call(cb, null, e)
                return@execute
            }
            call(cb, result, null)
        }
    }

    private fun <T> call(cb: ComputedCallback<T>, r: T?, e: Exception?) {
        try {
            cb.onResult(r, e)
        } catch (x: Exception) {
            k.log("computed callback threw: $x")
        }
    }

    private fun value(key: String, m: Map<*, *>?): ComputedValue? =
        m?.let { ComputedValue(key, it["value"], (it["version"] as? Number)?.toLong(), it["updated_at"], it["expires_at"]) }

    /** A global computed value; null when it does not exist. */
    public fun getValue(key: String, callback: ComputedCallback<ComputedValue>) {
        get("values/${enc(key)}", callback) { value(key, it) }
    }

    /** The current user's values of [keys]; a key that is undefined or not readable maps to null. Needs [Ket.identify]. */
    public fun getUserValues(keys: List<String>, callback: ComputedCallback<Map<String, ComputedValue?>>) {
        val uid = k.identity().second
        if (uid == null) {
            k.net.execute { call(callback, null, IllegalStateException("getUserValues needs an identified user")) }
            return
        }
        get("users/${enc(uid)}/values?keys=${keys.joinToString(",") { enc(it) }}", callback) { j ->
            (j?.get("values") as? Map<*, *>).orEmpty().entries.associate { (key, v) -> key.toString() to value(key.toString(), v as? Map<*, *>) }
        }
    }
}
