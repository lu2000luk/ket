// packages/flag-vectors conformance (05 §3.8): the same files the Elixir evaluator and flags-core pass.
package dev.ket.flags

import org.junit.jupiter.api.DynamicTest
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.TestFactory
import java.io.File
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class ConformanceTest {
    private fun read(file: String): Map<*, *> =
        Json.parse(File(System.getProperty("ket.flagVectors"), file).readText(Charsets.UTF_8)) as Map<*, *>

    private fun list(m: Map<*, *>, k: String) = m[k] as List<*>

    @TestFactory
    fun hash(): List<DynamicTest> {
        val v = read("hash.json")
        return list(v, "murmur3").map { it as Map<*, *> }.map { c ->
            DynamicTest.dynamicTest("murmur3 ${c["input"]}") {
                assertEquals((c["h"] as Double).toLong(), murmur3(c["input"] as String))
            }
        } + list(v, "bucket").map { it as Map<*, *> }.map { c ->
            DynamicTest.dynamicTest("bucket ${c["input"]}") {
                assertEquals((c["h"] as Double).toLong(), murmur3(c["input"] as String))
                assertEquals(
                    (c["bucket"] as Double).toInt(),
                    bucket(c["salt"] as String, c["purpose"] as String, c["unit"] as String),
                )
            }
        }
    }

    private fun loadCase(c: Map<*, *>): LoadResult = if (c.containsKey("payload")) load(c["payload"]) else load()

    @TestFactory
    fun kexCases(): List<DynamicTest> {
        val v = read("kex.json")
        val cases = list(v, "cases").map { it as Map<*, *> }
        assertTrue(cases.size > 100)
        val contexts = v["contexts"] as Map<*, *>
        val now = (v["now"] as Double).toLong()
        return cases.map { c ->
            DynamicTest.dynamicTest(c["name"] as String) {
                // a payload or tree the loader refuses is "error", like on the server
                val l = loadCase(c)
                val r = if (l is LoadResult.Ok && validate(c["kir"], l.loaded) == null) {
                    evalCondition(c["kir"], contexts[c["context"]], l.loaded, now, c["unit"] as String?)
                } else {
                    ConditionResult.Err("rejected at load")
                }
                assertEquals(c["expect"], if (r is ConditionResult.Ok) r.value else "error", "${c["name"]}: $r")
            }
        }
    }

    @TestFactory
    fun kexRejects(): List<DynamicTest> {
        val rejects = list(read("kex.json"), "rejects").map { it as Map<*, *> }
        assertTrue(rejects.size > 10)
        return rejects.map { c ->
            DynamicTest.dynamicTest(c["name"] as String) {
                val l = loadCase(c)
                assertTrue(l !is LoadResult.Ok || validate(c["kir"], l.loaded) != null)
            }
        }
    }

    @Test
    fun loadNeverThrowsOnMalformedPayloads() {
        for (bad in listOf(
            "null", "1", "\"x\"", "[]", """{"regex":1}""", """{"sets":{"a":1}}""", """{"segments":"s"}""",
            """{"regex":{"a":1}}""",
        )) {
            load(Json.parse(bad))
        }
        assertIs<LoadResult.Err>(load(Json.parse("""{"regex":[]}""")))
    }

    @Test
    fun serverOnlyNodesFail() {
        val r = evalCondition(Json.parse("""["==",["srv","geo","country"],"IT"]"""), Json.parse("""{"geo":{"country":"IT"}}"""))
        assertEquals(ConditionResult.Err("unknown opcode srv"), r)
    }

    @Test
    fun cyclicSegmentsHitTheDepthLimit() {
        val l = load(Json.parse("""{"segments":{"c1":["seg","c1"]}}"""))
        assertIs<LoadResult.Ok>(l)
        val kir = Json.parse("""["seg","c1"]""")
        assertNotNull(validate(kir, l.loaded))
        assertIs<ConditionResult.Err>(evalCondition(kir, emptyMap<String, Any?>(), l.loaded))
    }

    @Test
    fun kotlinNumbersInContextsCompareByValue() {
        val ctx = mapOf("n" to 1, "l" to listOf(2L))
        assertEquals(ConditionResult.Ok(true), evalCondition(Json.parse("""["==",["v","n"],1]"""), ctx))
        val l = (load(Json.parse("""{"sets":{"s":[1,-0]}}""")) as LoadResult.Ok).loaded
        assertEquals(ConditionResult.Ok(true), evalCondition(Json.parse("""["in",["v","n"],["set","s"]]"""), ctx, l))
        assertEquals(ConditionResult.Ok(true), evalCondition(Json.parse("""["in",0,["set","s"]]"""), ctx, l))
        assertEquals(ConditionResult.Ok(true), evalCondition(Json.parse("""["in",2,["v","l"]]"""), ctx))
    }
}
