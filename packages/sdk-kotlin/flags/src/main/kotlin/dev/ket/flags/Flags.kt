// Flag evaluation (05 §4.3–§4.4): a port of packages/flags-core/src/flags.ts, proven by packages/flag-vectors/flags.json.
// Steps 1–8 and the typed accessors (R-14); overrides (server form) and exposures belong to Ket and the SDKs.
@file:JvmName("Flags")

package dev.ket.flags

import java.util.Locale

/** Typed accessors (R-14); `null` means untyped. */
public enum class FlagType {
    BOOLEAN, STRING, NUMBER, INTEGER, ENUM, JSON;

    public companion object {
        /** `"boolean"`, `"integer"`, … as the vectors and the payload name them. */
        @JvmStatic
        public fun of(name: String): FlagType = valueOf(name.uppercase(Locale.ROOT))
    }
}

/**
 * One evaluation (05 §19 `EvaluationDetails` plus the exposure fields of §7.1). JSON numbers are Doubles, except
 * that an [FlagType.INTEGER] read returns a Long.
 */
public data class FlagResult(
    public val key: String,
    public val value: Any?,
    public val variant: String? = null,
    public val reason: String,
    public val reasonDetail: String? = null,
    public val ruleId: String? = null,
    public val flagVersion: Long? = null,
    /** `FLAG_NOT_FOUND`, `TYPE_MISMATCH`, `NEEDS_REMOTE`, …; set only with reason `ERROR`. */
    public val errorCode: String? = null,
    public val flagId: String? = null,
    public val experimentId: String? = null,
    /** The bucketing unit the flag used, when the context had one. */
    public val unit: String? = null,
    public val track: Boolean = true,
)

private const val MAX_PREREQ_DEPTH = 5
private const val FULL = 100_000.0

internal class Rule(
    val id: String,
    val ok: Boolean,
    val cond: Any?,
    val salt: String?,
    val serve: String?,
    val rollout: Double,
    val split: List<Pair<String, Double>>,
)

internal class Def(
    val key: String,
    val id: String?,
    val fv: Long?,
    val members: List<String>?,
    /** null: a `server`-locality stub. */
    val variants: Map<String, Any?>?,
    val enabled: Boolean,
    val salt: String,
    val off: String?,
    val prereq: List<Pair<String, List<*>>>,
    val targets: List<Pair<String, String>>,
    val rules: List<Rule>,
    val dflt: Rule?,
    val bucketBy: String,
    val track: Boolean,
    val exp: Pair<String?, String?>?,
    val archived: Boolean,
)

/** A payload prepared by [loadFlags]: immutable, safe to share between threads. */
public class LoadedFlags internal constructor(
    private val defs: Map<String, Def>,
    internal val loaded: Loaded,
    /** The payload's `version`, when it has one. */
    public val version: Long?,
) {
    /** Every flag key, in payload order. */
    public val keys: Set<String> get() = defs.keys

    /** Keys of `server`-locality stubs, which only Ket evaluates (`NEEDS_REMOTE`). */
    public val serverKeys: Set<String> = defs.values.filter { it.variants == null }.mapTo(LinkedHashSet()) { it.key }

    /** The members of an enum flag (R-14), or null. */
    public fun members(key: String): List<String>? = defs[key]?.members

    internal fun def(key: String): Def? = defs[key]
}

private fun Map<*, *>.str(k: String): String? = this[k] as? String

private fun num(v: Any?): Double = (v as? Number)?.toDouble() ?: throw IllegalArgumentException("not a number")

private fun rule(s: Map<*, *>, id: String, cond: Any?, ok: Boolean, salt: String?): Rule {
    val serve = s.str("serve")
    if (serve != null) return Rule(id, ok, cond, salt, serve, FULL, emptyList())
    val split = (s["split"] as? List<*>).orEmpty().map { val p = it as List<*>; (p[0] as String) to num(p[1]) }
    return Rule(id, ok, cond, salt, null, (s["rollout"] as? Number)?.toDouble() ?: FULL, split)
}

/**
 * Prepares a §4.3 payload (`/f/v1/rules`, a stream `put`, or a `rulesPath` file) once: sets, regexes and rule
 * validation. Throws [IllegalArgumentException] when it is not an object with a `flags` list of flag objects.
 */
public fun loadFlags(payload: Any?): LoadedFlags {
    val l = load(payload)
    if (l is LoadResult.Err) throw IllegalArgumentException(l.error)
    val loaded = (l as LoadResult.Ok).loaded
    val p = payload as Map<*, *>
    val list = p["flags"] as? List<*> ?: throw IllegalArgumentException("payload has no flags list")
    val defs = LinkedHashMap<String, Def>()
    try {
        for (raw in list) {
            val d = raw as Map<*, *>
            val key = d["key"] as String
            val variants = (d["variants"] as? List<*>)?.associateTo(LinkedHashMap()) {
                val v = it as List<*>
                (v[0] as String) to v.getOrNull(1)
            }
            // a rule whose KIR does not validate never matches (OD-47)
            val rules = (d["rules"] as? List<*>).orEmpty().map {
                val r = it as Map<*, *>
                rule(r, r["id"] as String, r["if"], validate(r["if"], loaded) == null, r.str("salt"))
            }
            val off = d.str("off")
            val exp = d["exp"] as? Map<*, *>
            defs[key] = Def(
                key = key,
                id = d.str("id"),
                fv = (d["fv"] as? Number)?.toLong(),
                members = (d["enum"] as? List<*>)?.filterIsInstance<String>(),
                variants = variants,
                enabled = d["enabled"] == true,
                salt = d.str("salt") ?: "",
                off = off,
                prereq = (d["prereq"] as? List<*>).orEmpty().map { val x = it as List<*>; (x[0] as String) to (x[1] as List<*>) },
                targets = (d["targets"] as? List<*>).orEmpty().map { val x = it as List<*>; (x[0] as String) to ((x[1] as List<*>)[1] as String) },
                rules = rules,
                dflt = if (variants == null) null else rule((d["default"] as? Map<*, *>) ?: mapOf("serve" to (off ?: "")), "\$default", true, true, null),
                bucketBy = d.str("bucketBy") ?: "user",
                track = d["track"] != false,
                exp = exp?.let { it.str("id") to it.str("rule") },
                archived = d["archived"] == true,
            )
        }
    } catch (e: ClassCastException) {
        throw IllegalArgumentException("malformed flag: $e")
    } catch (e: IndexOutOfBoundsException) {
        throw IllegalArgumentException("malformed flag: $e")
    } catch (e: NullPointerException) {
        throw IllegalArgumentException("malformed flag: $e")
    }
    return LoadedFlags(defs, loaded, (p["version"] as? Number)?.toLong())
}

private class FEnv(val l: LoadedFlags, val ctx: Any?, val now: Long, val dflt: Any?) {
    val memo = HashMap<String, FlagResult>()
}

/**
 * Evaluates flag [key] for [ctx] (a JSON-shaped context, 05 §3.5). Never throws: errors return [default] with
 * reason `ERROR`. [type] applies the typed accessor check (R-14) after a non-error result; [now] is `now()`.
 */
@JvmOverloads
public fun evaluateFlag(
    l: LoadedFlags,
    key: String,
    ctx: Any?,
    default: Any? = null,
    type: FlagType? = null,
    now: Long = System.currentTimeMillis(),
): FlagResult {
    val e = FEnv(l, ctx, now, default)
    return checkType(memo(e, key, 0), type, default, l.members(key))
}

/** Every flag for one context, untyped; prerequisites are evaluated once. */
@JvmOverloads
public fun evaluateAllFlags(l: LoadedFlags, ctx: Any?, now: Long = System.currentTimeMillis()): Map<String, FlagResult> {
    val e = FEnv(l, ctx, now, null)
    return l.keys.associateWithTo(LinkedHashMap()) { memo(e, it, 0) }
}

private fun memo(e: FEnv, key: String, depth: Int): FlagResult =
    e.memo[key] ?: step(e, key, depth).also { e.memo[key] = it }

private fun error(key: String, value: Any?, code: String, fv: Long? = null, flagId: String? = null): FlagResult =
    FlagResult(key, value, reason = "ERROR", errorCode = code, flagVersion = fv, flagId = flagId)

private fun step(e: FEnv, key: String, depth: Int): FlagResult {
    val d = e.l.def(key) ?: return error(key, e.dflt, "FLAG_NOT_FOUND")
    if (d.variants == null) return error(key, e.dflt, "NEEDS_REMOTE", d.fv)
    val u = unitOf(d.bucketBy, e.ctx)
    val r = if (d.enabled) prereqs(e, d, u, depth) else hit(d, d.off, "DISABLED", u)
    return if (d.archived) r.copy(reason = "STATIC") else r
}

private fun prereqs(e: FEnv, d: Def, u: String?, depth: Int): FlagResult {
    for ((k, allowed) in d.prereq) {
        val ok = depth < MAX_PREREQ_DEPTH && memo(e, k, depth + 1).variant.let { it != null && it in allowed }
        if (!ok) return hit(d, d.off, "DEFAULT", u, "PREREQUISITE_FAILED")
    }
    if (u != null) {
        for ((v, id) in d.targets) if (e.l.loaded.sets[id]?.contains(u) == true) return hit(d, v, "TARGETING_MATCH", u, "TARGET")
    }
    var missed = false
    for (r in d.rules) {
        if (!r.ok) continue
        val c = evalCondition(r.cond, e.ctx, e.l.loaded, e.now, u)
        if (c !is ConditionResult.Ok || !c.value) continue
        when (val p = pick(d, r, u)) {
            MISSING -> missed = true
            null -> {}
            else -> return hit(d, p, if (r.serve != null) "TARGETING_MATCH" else "SPLIT", u, null, r.id)
        }
    }
    val dflt = d.dflt!!
    val p = pick(d, dflt, u)
    if (p === MISSING) return hit(d, d.off, "DEFAULT", u, "MISSING_UNIT")
    if (p != null && dflt.serve == null) return hit(d, p, "SPLIT", u, null, "\$default")
    return hit(d, p ?: d.off, "DEFAULT", u, if (missed) "MISSING_UNIT" else null)
}

// a sentinel distinct from every variant key
private val MISSING = String(charArrayOf('\u0000'))

private fun pick(d: Def, r: Rule, u: String?): String? {
    if (!r.serve.isNullOrEmpty()) return r.serve
    if (u == null) return MISSING
    if (bucket(r.salt ?: d.salt, "r", u) >= r.rollout) return null
    // cumulative ranges in list order: variant i owns [Σw<i, Σw≤i)
    val b = bucket(d.salt, "v", u)
    var acc = 0.0
    for ((v, w) in r.split) {
        acc += w
        if (b < acc) return v
    }
    return null
}

private fun hit(d: Def, variant: String?, reason: String, u: String?, reasonDetail: String? = null, ruleId: String? = null): FlagResult =
    FlagResult(
        key = d.key,
        value = variant?.let { d.variants!![it] },
        variant = variant,
        reason = reason,
        reasonDetail = reasonDetail,
        ruleId = ruleId,
        flagVersion = d.fv,
        flagId = d.id,
        experimentId = d.exp?.takeIf { ruleId != null && it.second == ruleId }?.first,
        unit = u,
        track = d.track,
    )

// bucketing unit (§4.1–4.2): strings, or safe integers in base 10; empty = missing
private fun unitOf(by: String, ctx: Any?): String? = when {
    by == "anonymous" -> unitStr(get(ctx, listOf("user", "anonymousId")))
    by == "usr" -> unitStr(get(ctx, listOf("user", "id")))
    by.startsWith("attr:") -> unitStr(get(ctx, by.substring(5).split('.')))
    else -> unitStr(get(ctx, listOf("user", "appId"))) ?: unitStr(get(ctx, listOf("user", "anonymousId")))
}

private fun unitStr(v: Any?): String? = when (v) {
    is String -> v.takeIf { it.isNotEmpty() }
    is Number -> safeInt(v)?.toString()
    else -> null
}

private const val MAX_SAFE = 9007199254740991L

/** The value as a Long when it is an integer in ±(2^53 − 1), else null. */
private fun safeInt(v: Any?): Long? {
    if (v is Long || v is Int || v is Short || v is Byte) return (v as Number).toLong().takeIf { it in -MAX_SAFE..MAX_SAFE }
    val d = (v as? Number)?.toDouble() ?: return null
    return if (d.isFinite() && d == Math.rint(d) && Math.abs(d) <= MAX_SAFE) d.toLong() else null
}

private fun get(v: Any?, path: List<String>): Any? {
    var cur = v
    for (k in path) {
        if (cur !is Map<*, *> || !cur.containsKey(k)) return null
        cur = cur[k]
    }
    return cur
}

/**
 * The typed accessor check (R-14) on a result, for local and remote results alike: an `ERROR` result or no [type]
 * passes through; `integer` needs a safe integer (returned as a Long), `enum` needs [members] to hold both the
 * value and [default]. A mismatch gives [default] with reason `ERROR` and errorCode `TYPE_MISMATCH`.
 */
public fun checkType(r: FlagResult, type: FlagType?, default: Any?, members: List<String>?): FlagResult {
    if (r.reason == "ERROR" || type == null || type == FlagType.JSON) return r
    val v = r.value
    when (type) {
        FlagType.INTEGER -> safeInt(v)?.let { return r.copy(value = it) }
        FlagType.ENUM -> if (v is String && members != null && v in members && default in members) return r
        FlagType.BOOLEAN -> if (v is Boolean) return r
        FlagType.STRING -> if (v is String) return r
        else -> if (v is Number) return r
    }
    return error(r.key, default, "TYPE_MISMATCH", r.flagVersion, r.flagId)
}
