package dev.ket.server

import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class TokenTest {
    // The same literal is minted by packages/sdk-js/test/server.test.ts and verified by
    // server/test/ket/user_token_golden_test.exs.
    private val secret = IdentitySecret("env_golden", "kid_golden", "ket_idsec_golden_0123456789abcdef")
    private val golden =
        "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImtpZF9nb2xkZW4ifQ." +
            "eyJzdWIiOiJ1c2VyXzQyIiwiZW52IjoiZW52X2dvbGRlbiIsImlhdCI6MTc5NTE2ODgwMCwiZXhwIjoxNzk1MTcyNDAwLCJraWQiOiJraWRfZ29sZGVuIn0." +
            "VenI7eL8xPm6_a8-IRXLSwtF0g4vcK8XPhmKg94vRSQ"

    @Test
    fun `mints the golden token`() {
        assertEquals(golden, UserTokens.mint(secret, "user_42", 3600, 1_795_168_800))
        val e = Env { identitySecret = secret }
        assertEquals(golden, e.ket.mintUserToken("user_42", 3600, 1_795_168_800))
    }

    @Test
    fun `is a plain HS256 JWS with the default 24 h lifetime`() {
        val t = UserTokens.mint(secret, "u", nowS = 100)
        val (h, p, s) = t.split('.')
        val mac = Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(secret.secret.toByteArray(), "HmacSHA256")) }
        assertEquals(Base64.getUrlEncoder().withoutPadding().encodeToString(mac.doFinal("$h.$p".toByteArray())), s)
        val d = Base64.getUrlDecoder()
        assertEquals("""{"alg":"HS256","typ":"JWT","kid":"kid_golden"}""", String(d.decode(h)))
        assertEquals("""{"sub":"u","env":"env_golden","iat":100,"exp":86500,"kid":"kid_golden"}""", String(d.decode(p)))
    }

    @Test
    fun `rejects a bad ttl or user id, and needs a secret`() {
        assertFailsWith<IllegalArgumentException> { UserTokens.mint(secret, "u", 7 * 86_400 + 1) }
        assertFailsWith<IllegalArgumentException> { UserTokens.mint(secret, "u", 0) }
        assertFailsWith<IllegalArgumentException> { UserTokens.mint(secret, "") }
        assertFailsWith<IllegalArgumentException> { UserTokens.mint(secret, "x".repeat(201)) }
        assertFailsWith<IllegalStateException> { Env().ket.mintUserToken("u") }
    }
}
