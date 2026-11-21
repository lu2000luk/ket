// KIR interpreter (05 §3.6–3.7): a port of packages/flags-core, proven by packages/flag-vectors.
// KEX is compiled on the server; SDKs only evaluate KIR. Any runtime error makes the condition fail (OD-47).
// Values are JSON-shaped: null, Boolean, Number (evaluated as Double), String, List<Any?>, Map<String, Any?>.
@file:JvmName("Kir")

package dev.ket.flags

import java.util.regex.Pattern

/** A KIR or payload error; its message is the reason. */
public class KexException(message: String) : RuntimeException(message)

/** Payload sets, regexes and segments prepared once by [load]. */
public class Loaded internal constructor(
    internal val sets: Map<String, Set<Any?>>,
    /** null: the payload holds this regex but it does not compile; [validate] rejects trees that use it. */
    internal val regex: Map<String, Pattern?>,
    internal val segments: Map<String, Any?>,
) {
    public companion object {
        @JvmField
        public val EMPTY: Loaded = Loaded(emptyMap(), emptyMap(), emptyMap())
    }
}

public sealed class LoadResult {
    public data class Ok(val loaded: Loaded) : LoadResult()

    public data class Err(val error: String) : LoadResult()
}

public sealed class ConditionResult {
    public data class Ok(val value: Boolean) : ConditionResult()

    public data class Err(val error: String) : ConditionResult()
}

private const val MAX_DEPTH = 600
private const val MAX_NODES = 5000
private const val MAX_STEPS = 10_000
private const val MAX_ITER = 100
private const val MAX_REGEX_SUBJECT = 1024

private fun fail(msg: String): Nothing = throw KexException(msg)

/**
 * Prepares the payload (05 §4.3: `sets`, `regex`, `segments`) once; pass the result to [validate] for every rule
 * tree and to every evaluation. Never throws: a malformed payload is [LoadResult.Err].
 */
public fun load(payload: Any? = emptyMap<String, Any?>()): LoadResult =
    try {
        if (payload !is Map<*, *>) {
            LoadResult.Err("payload is not an object")
        } else {
            fun table(k: String): Map<*, *> = when (val t = payload[k]) {
                null -> emptyMap<String, Any?>()
                is Map<*, *> -> t
                else -> fail("payload $k is not an object")
            }
            val regex = table("regex").entries.associate { (id, src) ->
                id.toString() to (src as? String)?.let { runCatching { Pattern.compile(javaRegex(it)) }.getOrNull() }
            }
            val sets = table("sets").entries.associate { (id, v) ->
                if (v !is List<*>) fail("set $id is not a list")
                id.toString() to v.filter { it !is List<*> && it !is Map<*, *> }.mapTo(HashSet()) { setKey(it) }
            }
            val segments = table("segments").entries.associate { (id, v) -> id.toString() to v }
            LoadResult.Ok(Loaded(sets, regex, segments))
        }
    } catch (e: KexException) {
        LoadResult.Err(e.message!!)
    } catch (e: Exception) {
        LoadResult.Err("malformed payload")
    }

// JS Set membership (SameValueZero): numbers by value with -0 == 0; lists and maps never match.
private fun setKey(v: Any?): Any? = if (v is Number) v.toDouble() + 0.0 else v

// Payload regexes are canonical ECMAScript (u flag). java.util.regex differs in three places outside escapes:
// `$` also matches before a final \n (→ \z), and inside [...] `[` nests and `&&` intersects (→ escaped).
private fun javaRegex(src: String): String {
    val out = StringBuilder()
    var inClass = false
    var i = 0
    while (i < src.length) {
        val c = src[i]
        when {
            c == '\\' && i + 1 < src.length -> out.append(c).append(src[++i])
            inClass && c == ']' -> out.append(c).also { inClass = false }
            inClass && (c == '[' || c == '&') -> out.append('\\').append(c)
            c == '[' -> out.append(c).also { inClass = true }
            !inClass && c == '$' -> out.append("\\z")
            else -> out.append(c)
        }
        i++
    }
    return out.toString()
}

/**
 * One-time check of a rule tree against its loaded payload, with the same rejections as the server's `KIR.load`:
 * unknown opcodes, wrong arity, bad paths, missing sets/regexes/segments, depth over 600 and more than 5000 nodes
 * once segment references are expanded. Returns an error message, or null when the tree is safe to evaluate.
 * `srv` nodes are rejected as well: server-only data never reaches an SDK.
 */
public fun validate(kir: Any?, loaded: Loaded): String? =
    try {
        check(kir, loaded, 0, intArrayOf(0))
        null
    } catch (e: KexException) {
        e.message
    } catch (e: Exception) {
        "malformed KIR"
    }

private fun isInteger(v: Any?): Boolean = v is Number && v.toDouble().let { it.isFinite() && it == Math.floor(it) }

private fun check(n: Any?, l: Loaded, depth: Int, c: IntArray) {
    if (depth > MAX_DEPTH) fail("KIR nested deeper than $MAX_DEPTH")
    if (++c[0] > MAX_NODES) fail("KIR has more than $MAX_NODES nodes")
    if (n == null || n is Boolean || n is String) return
    if (n is Number) {
        if (!n.toDouble().isFinite()) fail("number out of range")
        return
    }
    if (n !is List<*> || n.firstOrNull() !is String) fail("not a KIR node")
    val op = n[0] as String
    val sub = { x: Any? -> check(x, l, depth + 1, c) }
    val args = n.drop(1)
    fun arity(k: Int) {
        if (args.size != k) fail("wrong arity for $op")
    }
    when (op) {
        "v", "has" -> {
            arity(1)
            path(n[1])
        }
        "list" -> args.forEach(sub)
        "in" -> {
            arity(2)
            sub(n[1])
            val r = n[2]
            if (r is List<*> && r.firstOrNull() == "set") {
                if (r.size != 2 || r[1] !is String || !l.sets.containsKey(r[1])) fail("unknown set")
            } else {
                sub(r)
            }
        }
        "and", "or" -> {
            if (args.isEmpty()) fail("$op needs arguments")
            args.forEach(sub)
        }
        "fn" -> {
            val name = n.getOrNull(1)
            val k = FN_ARITY[name] ?: fail("bad fn")
            if (args.size != k + 1) fail("fn $name takes $k arguments")
            args.drop(1).forEach(sub)
        }
        "re" -> {
            arity(2)
            sub(n[1])
            if (l.regex[n[2]] == null) fail("unknown or invalid regex")
        }
        "exists", "all" -> {
            arity(3)
            if (n[2] !is String) fail("$op needs a variable name")
            sub(n[1])
            sub(n[3])
        }
        "bucket" -> {
            arity(1)
            if (n[1] !is String) fail("bucket needs a salt")
        }
        "layer" -> {
            arity(3)
            if (n[1] !is String || !isInteger(n[2]) || !isInteger(n[3])) fail("bad layer")
        }
        "seg" -> {
            arity(1)
            val id = n[1]
            if (id !is String || !l.segments.containsKey(id)) fail("unknown segment")
            sub(l.segments[id])
        }
        else -> {
            // includes "set" outside `in` and "srv"
            arity(ARITY[op] ?: fail("unknown opcode $op"))
            args.forEach(sub)
        }
    }
}

private class Env(val ctx: Any?, val loaded: Loaded, val now: Long, val unit: String?) {
    val bound = HashMap<String, Any?>()
    var steps = 0
}

/**
 * Evaluates [node] against [ctx] to its value (numbers come back as Double); throws [KexException] on any runtime
 * error. [now] is the epoch ms for `now()`; [unit] is the bucketing unit (from the flag's bucketBy).
 */
@JvmOverloads
public fun evaluate(
    node: Any?,
    ctx: Any?,
    loaded: Loaded = Loaded.EMPTY,
    now: Long = System.currentTimeMillis(),
    unit: String? = null,
): Any? = ev(node, Env(ctx, loaded, now, unit), 0)

/** A rule condition: [ConditionResult.Ok] or [ConditionResult.Err] (the rule does not match). Never throws. */
@JvmOverloads
public fun evalCondition(
    node: Any?,
    ctx: Any?,
    loaded: Loaded = Loaded.EMPTY,
    now: Long = System.currentTimeMillis(),
    unit: String? = null,
): ConditionResult =
    try {
        val value = evaluate(node, ctx, loaded, now, unit)
        if (value is Boolean) ConditionResult.Ok(value) else ConditionResult.Err("condition is not a bool")
    } catch (e: KexException) {
        ConditionResult.Err(e.message!!)
    } catch (e: Exception) {
        ConditionResult.Err("internal evaluator error")
    }

private val ARITY = mapOf(
    "v" to 1, "has" to 1, "==" to 2, "!=" to 2, "<" to 2, "<=" to 2, ">" to 2, ">=" to 2,
    "v<" to 2, "v<=" to 2, "v>" to 2, "v>=" to 2, "v==" to 2, "in" to 2, "not" to 1, "?:" to 3,
    "+" to 2, "-" to 2, "*" to 2, "/" to 2, "%" to 2, "neg" to 1, "re" to 2, "exists" to 3, "all" to 3,
    "bucket" to 1, "layer" to 3, "seg" to 1,
)
private val FN_ARITY = mapOf<Any?, Int>(
    "size" to 1, "startsWith" to 2, "endsWith" to 2, "contains" to 2, "lower" to 1, "upper" to 1, "now" to 0,
)

private fun ev(n: Any?, e: Env, depth: Int): Any? {
    if (n !is List<*>) return n
    if (depth > MAX_DEPTH) fail("KIR nested deeper than $MAX_DEPTH")
    if (++e.steps > MAX_STEPS) fail("evaluation budget of $MAX_STEPS steps exceeded")
    val op = n.firstOrNull() as? String ?: fail("not a KIR node")
    ARITY[op]?.let { if (n.size != it + 1) fail("wrong arity for $op") }
    val d = depth + 1
    fun arg(i: Int) = ev(n[i], e, d)
    return when (op) {
        "v" -> lookup(n[1], e)
        "has" -> lookup(n[1], e) != null
        "list" -> n.drop(1).map { ev(it, e, d) }
        "==" -> equal(arg(1), arg(2))
        "!=" -> !equal(arg(1), arg(2))
        "<", "<=", ">", ">=" -> order(op, compare(arg(1), arg(2)))
        "v<", "v<=", "v>", "v>=", "v==" -> order(op.substring(1), compareSemver(semver(arg(1)), semver(arg(2))))
        "in" -> member(n, e, d)
        "and", "or" -> {
            if (n.size < 2) fail("$op needs arguments")
            val stop = op == "or"
            for (i in 1 until n.size) if (bool(arg(i)) == stop) return stop
            !stop
        }
        "not" -> !bool(arg(1))
        "?:" -> if (bool(arg(1))) arg(2) else arg(3)
        "+", "-", "*", "/", "%" -> arith(op, arg(1), arg(2))
        "neg" -> arith("-", 0.0, arg(1))
        "fn" -> fn(n, e, d)
        "re" -> {
            val s = arg(1)
            val re = e.loaded.regex[n[2]] ?: fail("unknown regex ${n[2]}")
            if (s !is String) fail("matches() needs a string")
            if (s.codePointCount(0, s.length) > MAX_REGEX_SUBJECT) {
                fail("matches() subject is longer than $MAX_REGEX_SUBJECT characters")
            }
            re.matcher(s).find()
        }
        "exists", "all" -> iterate(op, n, e, d)
        "bucket" -> bucket(str(n[1]), "b", unit(e)).toDouble()
        "layer" -> {
            val b = bucket(str(n[1]), "l", unit(e)).toDouble()
            b >= num(n[2]) && b < num(n[3])
        }
        "seg" -> {
            val id = str(n[1])
            if (!e.loaded.segments.containsKey(id)) fail("unknown segment $id")
            ev(e.loaded.segments[id], e, d)
        }
        // includes "set" outside `in` and "srv" (server-only data never reaches an SDK)
        else -> fail("unknown opcode $op")
    }
}

private fun path(p: Any?): List<String> {
    if (p is String && p.isNotEmpty()) return p.split('.')
    if (p is List<*> && p.isNotEmpty() && p.all { it is String }) {
        @Suppress("UNCHECKED_CAST")
        return p as List<String>
    }
    fail("bad path")
}

private fun lookup(p: Any?, e: Env): Any? {
    val segs = path(p)
    var i = 0
    var cur = e.ctx
    if (e.bound.containsKey(segs[0])) {
        cur = e.bound[segs[0]]
        i = 1
    }
    while (i < segs.size) {
        if (cur !is Map<*, *> || !cur.containsKey(segs[i])) return null
        cur = cur[segs[i]]
        i++
    }
    return cur
}

private fun equal(a: Any?, b: Any?): Boolean = when {
    a is Number && b is Number -> a.toDouble() == b.toDouble()
    a == null || b == null -> a == null && b == null
    a is List<*> -> b is List<*> && a.size == b.size && a.indices.all { equal(a[it], b[it]) }
    a is Map<*, *> ->
        b is Map<*, *> && a.size == b.size && a.all { (k, v) -> b.containsKey(k) && equal(v, b[k]) }
    else -> a == b
}

private fun compare(a: Any?, b: Any?): Int = when {
    a is Number && b is Number -> a.toDouble().let { x -> b.toDouble().let { y -> if (x < y) -1 else if (x > y) 1 else 0 } }
    a is String && b is String -> codePointCompare(a, b)
    else -> fail("cannot order ${typeOf(a)} and ${typeOf(b)}")
}

// UTF-16 order differs from code point order only where a surrogate meets U+E000..U+FFFF
private fun codePointCompare(a: String, b: String): Int {
    for (i in 0 until minOf(a.length, b.length)) {
        val x = a[i]
        val y = b[i]
        if (x != y) {
            val sx = x.isSurrogate()
            val sy = y.isSurrogate()
            return if (sx == sy) x - y else if (sx) 1 else -1
        }
    }
    return a.length - b.length
}

private fun order(op: String, c: Int): Boolean = when (op) {
    "<" -> c < 0
    "<=" -> c <= 0
    ">" -> c > 0
    ">=" -> c >= 0
    else -> c == 0
}

private fun semver(v: Any?): Semver = parseSemver(v) ?: fail("invalid semver ${if (v is String) "\"$v\"" else v}")

private fun member(n: List<*>, e: Env, d: Int): Boolean {
    val a = ev(n[1], e, d)
    val r = n[2]
    if (r is List<*> && r.firstOrNull() == "set") {
        val set = e.loaded.sets[str(r.getOrNull(1))] ?: fail("unknown set ${r.getOrNull(1)}")
        return a !is List<*> && a !is Map<*, *> && setKey(a) in set
    }
    val l = ev(r, e, d)
    val list = l as? List<*> ?: fail("in needs a list, got ${typeOf(l)}")
    return list.any { equal(it, a) }
}

private fun bool(v: Any?): Boolean = v as? Boolean ?: fail("expected a bool, got ${typeOf(v)}")

private fun str(v: Any?): String = v as? String ?: fail("expected a string argument")

private fun num(v: Any?): Double = (v as? Number)?.toDouble() ?: fail("expected a number argument")

private fun arith(op: String, a: Any?, b: Any?): Any {
    if (op == "+" && a is String && b is String) return a + b
    if (a !is Number || b !is Number) fail("cannot apply $op to ${typeOf(a)} and ${typeOf(b)}")
    val x = a.toDouble()
    val y = b.toDouble()
    val r = when {
        op == "+" -> x + y
        op == "-" -> x - y
        op == "*" -> x * y
        y == 0.0 -> fail(if (op == "/") "division by zero" else "modulo by zero")
        op == "/" -> x / y
        isInteger(x) && isInteger(y) -> x % y
        else -> fail("% needs integers")
    }
    return if (r.isFinite()) r else fail("number overflow")
}

private fun fn(n: List<*>, e: Env, d: Int): Any? {
    val name = n[1]
    val k = FN_ARITY[name]
    if (k == null || n.size != k + 2) fail("bad fn $name")
    if (name == "now") return e.now.toDouble()
    val a = ev(n[2], e, d)
    if (name == "size") {
        if (a is List<*>) return a.size.toDouble()
        if (a !is String) fail("size() needs a string or list")
        return a.codePointCount(0, a.length).toDouble()
    }
    if (a !is String) fail("$name() needs a string")
    if (name == "lower" || name == "upper") return caseMap(a, name == "upper")
    val p = ev(n[3], e, d) as? String ?: fail("$name() needs a string argument")
    return when (name) {
        "startsWith" -> a.startsWith(p)
        "endsWith" -> a.endsWith(p)
        else -> a.contains(p)
    }
}

// per code point, full Unicode mapping without locale; a mapping that expands to several code points (ß → SS)
// leaves the code point as is
private fun caseMap(s: String, up: Boolean): String {
    val out = StringBuilder(s.length)
    var i = 0
    while (i < s.length) {
        val cp = s.codePointAt(i)
        val ch = String(Character.toChars(cp))
        val m = if (up) ch.uppercase() else ch.lowercase()
        out.append(if (m.codePointCount(0, m.length) == 1) m else ch)
        i += ch.length
    }
    return out.toString()
}

private fun iterate(op: String, n: List<*>, e: Env, d: Int): Boolean {
    val l = ev(n[1], e, d)
    val list = l as? List<*> ?: fail("$op needs a list, got ${typeOf(l)}")
    if (list.size > MAX_ITER) fail("$op over more than $MAX_ITER elements")
    val x = str(n[2])
    val had = e.bound.containsKey(x)
    val prev = e.bound[x]
    val want = op == "exists"
    try {
        for (el in list) {
            e.bound[x] = el
            if (bool(ev(n[3], e, d)) == want) return want
        }
        return !want
    } finally {
        if (had) e.bound[x] = prev else e.bound.remove(x)
    }
}

private fun unit(e: Env): String = e.unit?.takeIf { it.isNotEmpty() } ?: fail("missing bucketing unit")

private fun typeOf(v: Any?): String = when (v) {
    null -> "null"
    is List<*> -> "list"
    is Map<*, *> -> "map"
    is Number -> "number"
    is String -> "string"
    is Boolean -> "boolean"
    else -> "object"
}
