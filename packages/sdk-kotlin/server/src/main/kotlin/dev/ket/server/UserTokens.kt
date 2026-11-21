package dev.ket.server

import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** One env identity secret (01 §4.7), as revealed in the dashboard. */
public class IdentitySecret(
    /** The environment id the token is for (`env_…`). */
    public val env: String,
    public val kid: String,
    public val secret: String,
) {
    override fun toString(): String = "IdentitySecret(env=$env, kid=$kid)"
}

/** Ket user tokens (01 §4.7): compact JWS, HS256 over the secret's bytes, `kid` in the header and the claims. */
public object UserTokens {
    private const val MAX_TTL = 7 * 86_400L
    private val B64 = Base64.getUrlEncoder().withoutPadding()

    private fun part(m: Map<String, Any?>) = B64.encodeToString(toJson(m).toByteArray(Charsets.UTF_8))

    /**
     * The token `Ket.Keys.UserToken.verify/4` accepts for [appUserId], byte-identical to @ket/js `mintUserToken`.
     * [ttlS] is 1 s to 7 days (default 24 h); [nowS] the issue time in unix seconds (default now).
     */
    @JvmStatic
    @JvmOverloads
    public fun mint(secret: IdentitySecret, appUserId: String, ttlS: Long = 86_400, nowS: Long? = null): String {
        require(ttlS in 1..MAX_TTL) { "ttlS must be an integer from 1 to 604800 (7 days)" }
        require(appUserId.isNotEmpty() && utf8Len(appUserId) <= 200) { "appUserId must be a string of 1 to 200 bytes" }
        val iat = nowS ?: (System.currentTimeMillis() / 1000)
        val header = linkedMapOf<String, Any?>("alg" to "HS256", "typ" to "JWT", "kid" to secret.kid)
        val claims = linkedMapOf<String, Any?>("sub" to appUserId, "env" to secret.env, "iat" to iat, "exp" to iat + ttlS, "kid" to secret.kid)
        val input = "${part(header)}.${part(claims)}"
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret.secret.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        return "$input.${B64.encodeToString(mac.doFinal(input.toByteArray(Charsets.UTF_8)))}"
    }
}
