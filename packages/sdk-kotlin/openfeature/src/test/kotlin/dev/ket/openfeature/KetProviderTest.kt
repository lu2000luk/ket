package dev.ket.openfeature

import dev.ket.server.HttpResponse
import dev.ket.server.HttpTransport
import dev.ket.server.KetServer
import dev.ket.server.KetServerOptions
import dev.ket.server.StreamResponse
import dev.openfeature.sdk.ErrorCode
import dev.openfeature.sdk.MutableContext
import dev.openfeature.sdk.OpenFeatureAPI
import dev.openfeature.sdk.Value
import java.io.IOException
import java.nio.file.Files
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals

class KetProviderTest {
    private fun flag(key: String, type: String, variants: String, serve: String) =
        """{"key":"$key","id":"flg_$key","fv":2,"type":"$type","salt":"s","enabled":true,"variants":$variants,"off":"a",""" +
            """"prereq":[],"targets":[],"rules":[{"id":"r1","if":["==",["v","user.props.plan"],"pro"],"serve":"$serve"}],""" +
            """"default":{"serve":"a"},"bucketBy":"user","track":true,"locality":"local","exp":null}"""

    private val rules = "{\"v\":1,\"version\":3,\"flags\":[" + listOf(
        flag("beta", "boolean", """[["a",false],["b",true]]""", "b"),
        flag("tier", "string", """[["a","free"],["b","gold"]]""", "b"),
        flag("limit", "integer", """[["a",10],["b",9007199254740991]]""", "b"),
        flag("ratio", "number", """[["a",0.5],["b",1.5]]""", "b"),
        flag("cfg", "json", """[["a",{"color":"red","n":[1,2]}],["b",null]]""", "a"),
    ).joinToString(",") + "],\"sets\":{},\"regex\":{},\"segments\":{}}"

    private val file = Files.createTempFile("ket-rules", ".json").toFile()
    private val batches = ArrayList<String>()
    private lateinit var ket: KetServer

    @BeforeTest
    fun setUp() {
        file.writeText(rules)
        ket = KetServer(
            "ket_sk_test",
            KetServerOptions("https://ket.example.test").apply {
                rulesPath = file.path
                captureUncaught = false
                flushIntervalMs = 3_600_000
                transport = object : HttpTransport {
                    override fun request(method: String, url: String, headers: Map<String, String>, body: ByteArray?, timeoutMs: Long): HttpResponse {
                        batches.add(url)
                        return HttpResponse(200, emptyMap(), "{}".toByteArray())
                    }

                    override fun stream(url: String, headers: Map<String, String>, timeoutMs: Long): StreamResponse = throw IOException("none")
                }
            },
        )
        OpenFeatureAPI.getInstance().setProviderAndWait(KetProvider(ket))
    }

    @AfterTest
    fun tearDown() {
        OpenFeatureAPI.getInstance().shutdown()
        ket.shutdown()
        file.delete()
    }

    @Test
    fun `evaluates through the OpenFeature client`() {
        val client = OpenFeatureAPI.getInstance().client
        val pro = MutableContext("user-42").add("plan", "pro")
        val free = MutableContext("user-42").add("plan", "free")
        assertEquals(true, client.getBooleanValue("beta", false, pro))
        assertEquals(false, client.getBooleanValue("beta", true, free))
        val d = client.getBooleanDetails("beta", false, pro)
        assertEquals("b", d.variant)
        assertEquals("TARGETING_MATCH", d.reason)
        assertEquals("r1", d.flagMetadata.getString("ruleId"))
        assertEquals("gold", client.getStringValue("tier", "x", pro))
        assertEquals(10, client.getIntegerValue("limit", 0, free))
        assertEquals(9007199254740991L, client.getLongValue("limit", 0L, pro))
        val big = client.getIntegerDetails("limit", 7, pro)
        assertEquals(7, big.value)
        assertEquals(ErrorCode.TYPE_MISMATCH, big.errorCode)
        assertEquals(1.5, client.getDoubleValue("ratio", 0.0, pro))
        val cfg = client.getObjectValue("cfg", Value(), pro).asStructure().asObjectMap()
        assertEquals("red", cfg["color"])
        val miss = client.getBooleanDetails("missing", true, pro)
        assertEquals(true, miss.value)
        assertEquals(ErrorCode.FLAG_NOT_FOUND, miss.errorCode)
        assertEquals("x", client.getStringValue("beta", "x", pro), "type mismatch")
    }

    @Test
    fun `maps the context to Ket's roots`() {
        val c = MutableContext("u_1").add("plan", "pro").add("anonymousId", "anon_1")
            .add("group", dev.openfeature.sdk.MutableStructure().add("company", dev.openfeature.sdk.MutableStructure().add("id", "acme")))
        assertEquals(
            mapOf(
                "group" to mapOf("company" to mapOf("id" to "acme")),
                "user" to mapOf("appId" to "u_1", "anonymousId" to "anon_1", "props" to mapOf("plan" to "pro")),
            ),
            KetProvider.context(c),
        )
    }
}
