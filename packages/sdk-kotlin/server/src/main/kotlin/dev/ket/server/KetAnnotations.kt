package dev.ket.server

import java.io.IOException
import java.net.URLEncoder
import java.time.Instant

/**
 * Chart annotations of the key's project (22 §20), blocking on the calling thread with the client's request
 * timeout: a deploy marker from CI, a note on a campaign. The key needs `insights:write` to create and
 * `insights:read` to list. Rows are the API's JSON objects (`id`, `text`, `starts_at`, `ends_at`, `kind`, `tags`…).
 */
public class KetAnnotations internal constructor(private val k: KetServer) {
    private val base get() = "${k.host}/api/v1/projects/current/annotations"

    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8").replace("+", "%20")

    private fun call(method: String, url: String, body: Any? = null): Map<String, Any?> {
        val h = LinkedHashMap<String, String>()
        h["authorization"] = k.auth
        if (body != null) h["content-type"] = "application/json"
        val res = k.http.request(method, url, h, body?.let { toJson(it).toByteArray(Charsets.UTF_8) }, k.o.timeoutMs)
        val j = jsonObject(String(res.body, Charsets.UTF_8))
        if (res.status !in 200..299) {
            val detail = (j?.get("detail") ?: j?.get("title")) as? String
            throw KetApiException(res.status, j?.get("code") as? String, "annotations answered ${res.status}${detail?.let { ": $it" } ?: ""}")
        }
        return j ?: throw IOException("annotations: not JSON")
    }

    /**
     * Adds an annotation: a moment at [at] (default now) or a range to [endAt]. [env] is an env id or slug
     * (default the key's env); [allEnvs] marks every env of the project.
     */
    @JvmOverloads
    @Throws(IOException::class)
    public fun create(
        text: String,
        at: Instant? = null,
        endAt: Instant? = null,
        env: String? = null,
        allEnvs: Boolean = false,
        tags: List<String> = emptyList(),
        scope: String? = null,
        scopeId: String? = null,
        url: String? = null,
    ): Map<String, Any?> {
        val body = LinkedHashMap<String, Any?>()
        body["text"] = text
        at?.let { body["starts_at"] = it.toString() }
        endAt?.let { body["ends_at"] = it.toString() }
        if (allEnvs) body["env_id"] = null else env?.let { body["env_id"] = it }
        if (tags.isNotEmpty()) body["tags"] = tags
        scope?.let { body["scope"] = it }
        scopeId?.let { body["scope_id"] = it }
        url?.let { body["url"] = it }
        return call("POST", base, body)
    }

    /** One page of visible annotations overlapping [from]..[to], newest first. */
    @JvmOverloads
    @Throws(IOException::class)
    public fun list(
        from: Instant? = null,
        to: Instant? = null,
        env: String? = null,
        kinds: List<String> = emptyList(),
        tags: List<String> = emptyList(),
    ): List<Map<String, Any?>> {
        val q = ArrayList<String>()
        from?.let { q.add("from=${enc(it.toString())}") }
        to?.let { q.add("to=${enc(it.toString())}") }
        env?.let { q.add("env_id=${enc(it)}") }
        // arrays go as JSON text (a tag may hold a comma)
        if (kinds.isNotEmpty()) q.add("kinds=${enc(toJson(kinds))}")
        if (tags.isNotEmpty()) q.add("tags=${enc(toJson(tags))}")
        val j = call("GET", if (q.isEmpty()) base else "$base?${q.joinToString("&")}")
        @Suppress("UNCHECKED_CAST")
        return (j["annotations"] as? List<Map<String, Any?>>).orEmpty()
    }
}
