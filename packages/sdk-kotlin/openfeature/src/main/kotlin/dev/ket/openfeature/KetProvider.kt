package dev.ket.openfeature

import dev.ket.flags.FlagResult
import dev.ket.flags.FlagType
import dev.ket.server.KetServer
import dev.openfeature.sdk.ErrorCode
import dev.openfeature.sdk.EvaluationContext
import dev.openfeature.sdk.FeatureProvider
import dev.openfeature.sdk.ImmutableMetadata
import dev.openfeature.sdk.ImmutableStructure
import dev.openfeature.sdk.Metadata
import dev.openfeature.sdk.ProviderEvaluation
import dev.openfeature.sdk.Value

// context roots Ket's KIR reads (05 §3.5); any other attribute is a user property
private val ROOTS = setOf("user", "group", "device", "app", "ctx", "env", "client")

/**
 * An OpenFeature provider over [KetServer.flags] (local evaluation, `server`-locality flags through Ket; 05 §19).
 * Exposures are logged as with the SDK's own getters.
 *
 * Context mapping: the targeting key is `user.appId`; `anonymousId` is `user.anonymousId`; the attributes `user`,
 * `group`, `device`, `app`, `ctx`, `env` and `client` are Ket's context roots as given; every other attribute is
 * `user.props.<name>`.
 */
public class KetProvider @JvmOverloads public constructor(
    private val ket: KetServer,
    /** How long [initialize] waits for the first rules payload. */
    private val initTimeoutMs: Long = 2000,
) : FeatureProvider {
    override fun getMetadata(): Metadata = Metadata { "ket" }

    override fun initialize(evaluationContext: EvaluationContext?) {
        // not ready in time: evaluations answer PROVIDER_NOT_READY until the rules arrive
        ket.flags.awaitReady(initTimeoutMs)
    }

    override fun getBooleanEvaluation(key: String, defaultValue: Boolean?, ctx: EvaluationContext?): ProviderEvaluation<Boolean> =
        eval(key, defaultValue, ctx, FlagType.BOOLEAN) { it as? Boolean }

    override fun getStringEvaluation(key: String, defaultValue: String?, ctx: EvaluationContext?): ProviderEvaluation<String> =
        eval(key, defaultValue, ctx, FlagType.STRING) { it as? String }

    override fun getIntegerEvaluation(key: String, defaultValue: Int?, ctx: EvaluationContext?): ProviderEvaluation<Int> =
        eval(key, defaultValue?.toLong(), ctx, FlagType.INTEGER) { (it as? Long)?.takeIf { v -> v in Int.MIN_VALUE..Int.MAX_VALUE }?.toInt() }

    override fun getLongEvaluation(key: String, defaultValue: Long?, ctx: EvaluationContext?): ProviderEvaluation<Long> =
        eval(key, defaultValue, ctx, FlagType.INTEGER) { it as? Long }

    override fun getDoubleEvaluation(key: String, defaultValue: Double?, ctx: EvaluationContext?): ProviderEvaluation<Double> =
        eval(key, defaultValue, ctx, FlagType.NUMBER) { (it as? Number)?.toDouble() }

    override fun getObjectEvaluation(key: String, defaultValue: Value?, ctx: EvaluationContext?): ProviderEvaluation<Value> {
        val r = ket.flags.evaluate(context(ctx), key, null, FlagType.JSON)
        return result(r, if (r.reason == "ERROR") defaultValue else toValue(r.value))
    }

    private fun <T> eval(key: String, default: Any?, ctx: EvaluationContext?, type: FlagType, cast: (Any?) -> T?): ProviderEvaluation<T> {
        val r = ket.flags.evaluate(context(ctx), key, default, type)
        val v = cast(r.value)
        @Suppress("UNCHECKED_CAST")
        if (r.reason != "ERROR" && v == null) {
            // a typed result that does not fit the OpenFeature type (an integer past Int)
            return ProviderEvaluation(cast(default), null, "ERROR", ErrorCode.TYPE_MISMATCH, "TYPE_MISMATCH", ImmutableMetadata.EMPTY)
        }
        return result(r, if (r.reason == "ERROR") cast(default) else v)
    }

    private fun <T> result(r: FlagResult, value: T?): ProviderEvaluation<T> {
        val meta = ImmutableMetadata.builder()
        r.ruleId?.let { meta.addString("ruleId", it) }
        r.reasonDetail?.let { meta.addString("reasonDetail", it) }
        r.flagId?.let { meta.addString("flagId", it) }
        r.flagVersion?.let { meta.addLong("flagVersion", it) }
        r.experimentId?.let { meta.addString("experimentId", it) }
        val code = when (r.errorCode) {
            null -> null
            "FLAG_NOT_FOUND" -> ErrorCode.FLAG_NOT_FOUND
            "TYPE_MISMATCH" -> ErrorCode.TYPE_MISMATCH
            "NOT_READY" -> ErrorCode.PROVIDER_NOT_READY
            else -> ErrorCode.GENERAL
        }
        // Ket's reasons (TARGETING_MATCH, SPLIT, DEFAULT, DISABLED, STATIC, ERROR) are OpenFeature's names
        return ProviderEvaluation(value, r.variant, r.reason, code, r.errorCode, meta.build())
    }

    internal companion object {
        fun context(ctx: EvaluationContext?): Map<String, Any?> {
            val attrs = ctx?.asObjectMap().orEmpty()
            val out = LinkedHashMap<String, Any?>()
            val props = LinkedHashMap<String, Any?>()
            for ((k, v) in attrs) {
                when {
                    k in ROOTS && v is Map<*, *> -> out[k] = v
                    k == "anonymousId" || k == "targetingKey" -> {}
                    else -> props[k] = v
                }
            }
            val user = LinkedHashMap<String, Any?>((out["user"] as? Map<*, *>)?.entries?.associate { (a, b) -> a.toString() to b }.orEmpty())
            ctx?.targetingKey?.takeIf { it.isNotEmpty() && "appId" !in user }?.let { user["appId"] = it }
            (attrs["anonymousId"] as? String)?.let { user.putIfAbsent("anonymousId", it) }
            if (props.isNotEmpty()) {
                val p = LinkedHashMap<String, Any?>((user["props"] as? Map<*, *>)?.entries?.associate { (a, b) -> a.toString() to b }.orEmpty())
                props.forEach { (k, v) -> p.putIfAbsent(k, v) }
                user["props"] = p
            }
            if (user.isNotEmpty()) out["user"] = user
            return out
        }

        fun toValue(v: Any?): Value = when (v) {
            null -> Value()
            is Boolean -> Value(v)
            is String -> Value(v)
            is Long -> Value(v)
            is Int -> Value(v)
            is Number -> Value(v.toDouble())
            is Map<*, *> -> Value(ImmutableStructure(v.entries.associate { (a, b) -> a.toString() to toValue(b) }))
            is List<*> -> Value(v.map { toValue(it) })
            else -> Value(v.toString())
        }
    }
}
