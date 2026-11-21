package dev.ket

import dev.ket.wire.KpkBatch
import dev.ket.wire.KpkEvent
import dev.ket.wire.encodeBody
import java.util.Date
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class UtilTest {
    @Test
    fun `cleanUrl strips denied params from the query and fragment`() {
        assertEquals("app://open/reset?ok=1", cleanUrl("app://open/reset?token=abc&ok=1&email=a%40b.c"))
        assertEquals("https://x.test/cb?a=1#state=s", cleanUrl("https://x.test/cb?a=1#access_token=t&state=s"))
        assertEquals("https://x.test/p#section", cleanUrl("https://x.test/p#section"))
        assertEquals("https://x.test/p", cleanUrl("https://x.test/p?Password=1"))
        assertEquals("mailto:", cleanUrl("mailto:jane@corp.test"))
    }

    @Test
    fun `session display form, derived uuids and tokens`() {
        val ses = sesForm("01890a5d-ac96-774b-bcce-b302099a8057")
        assertEquals(30, ses.length)
        assertTrue(ses.startsWith("ses_"))
        val id = uuidv7(1_700_000_000_000)
        val d0 = deriveUuid(1_700_000_000_123, id, 0)
        val d1 = deriveUuid(1_700_000_000_123, id, 1)
        assertEquals(d0.substring(0, 13), d1.substring(0, 13))
        assertTrue(d0 != d1 && d0[14] == '7')
        // {"exp":1700000000}
        assertEquals(1_700_000_000_000, tokenExp("h.eyJleHAiOjE3MDAwMDAwMDB9.s"))
        assertEquals(Long.MAX_VALUE, tokenExp("opaque"))
    }

    @Test
    fun `a stored event encodes to the same bytes as the captured one`() {
        val c = Counters()
        val e = sanitize(
            KpkEvent(
                event = "buy",
                ts = 1_700_000_000_000,
                uuid = uuidv7(1_700_000_000_000),
                anonymousId = "anon_1",
                properties = linkedMapOf(
                    "n" to 3,
                    "f" to 2.5f,
                    "when" to Date(1_700_000_000_000),
                    "nested" to mapOf("l" to listOf(1L, "x", null, true)),
                    "lone" to "\uD800",
                ),
            ),
            c,
        ) { }!!
        val stored = eventFromMap(parseJson(toJson(eventToMap(e))) as Map<*, *>)
        assertContentEquals(encodeBody(KpkBatch(listOf(e))), encodeBody(KpkBatch(listOf(stored))))
        assertEquals("2023-11-14T22:13:20.000Z", stored.properties!!["when"])
    }
}
