package dev.ket

import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

// Custom UIs on Android (19 §7.7): the env's UI descriptors (`POST /f/v1/evaluate` with `include: ["ui"]` and
// `ui_platform: "android"`, so only items whose `platforms` include android come back), a disk cache of their
// content-addressed files (`/u/v1/<pk>/<sha256>.<ext>`, each checked against its name and its SRI before use), and
// sessions: the messages between Ket's shell page in a WebView (`KetUiHost` in the Android module) and the app.
// Everything here is plain JVM, so the protocol is tested without a device.

private val FILE_NAME = Regex("^[0-9a-f]{64}\\.[a-z0-9]{1,8}$")
private const val EVAL_TIMEOUT = 10_000L

/** One custom UI (19 §7.1): the files of its module graph with SRI, its kind and settings. */
public class UiDescriptor internal constructor(
    /** The slot it is bound to (`consent_banner`, `survey:srv_…`, …). */
    public val slot: String,
    internal val raw: Map<String, Any?>,
) {
    public val id: String get() = raw["id"] as? String ?: ""
    public val kind: String get() = raw["kind"] as? String ?: slot.substringBefore(':')

    /** The `uiv_` version id. */
    public val version: String get() = raw["v"] as? String ?: ""
    public val js: String get() = raw["js"] as? String ?: ""
    public val css: String? get() = raw["css"] as? String

    /** `eager`, `idle`, `intent` or `show` (19 §7.2). */
    public val prefetch: String get() = raw["prefetch"] as? String ?: "show"
    public val modal: Boolean get() = raw["modal"] == true
    public val variant: String? get() = raw["variant"] as? String
    public val locale: String? get() = raw["locale"] as? String
    public val dir: String get() = raw["dir"] as? String ?: "ltr"

    /** Shown through a preview link: no `$ui_*` events. */
    public val preview: Boolean get() = raw["preview"] == true

    private fun pair(v: Any?): Pair<String, String?>? = (v as? List<*>)?.let { l -> (l.getOrNull(0) as? String)?.let { it to l.getOrNull(1) as? String } }

    /** The static module graph `[file, sri]` (runtime chunks, the item's chunks, the entry). */
    internal val pre: List<Pair<String, String?>> get() = (raw["pre"] as? List<*>).orEmpty().mapNotNull(::pair)
    internal val strings: Pair<String, String?>? get() = pair(raw["str"])
    internal val cssSri: String? get() = (raw["sri"] as? Map<*, *>)?.get("css") as? String

    /** Every file the UI needs before it can mount, with its SRI. */
    internal fun files(): List<Pair<String, String?>> =
        (pre + listOfNotNull(css?.let { it to cssSri }, strings)).distinctBy { it.first }

    internal fun valid(): Boolean = FILE_NAME.matches(js) && files().all { FILE_NAME.matches(it.first) }
}

/** An action a UI may call (19 §5): its JSON arguments in, a JSON-serializable result (or null) out. */
public fun interface UiAction {
    /** Called on a background thread; throwing rejects the UI's promise. */
    public fun invoke(args: List<Any?>): Any?
}

/** What a UI is shown with. [actions] add to (and replace) the defaults of its kind. */
public class UiShowOptions(
    public val props: Map<String, Any?> = emptyMap(),
    public val actions: Map<String, UiAction> = emptyMap(),
    /** The actions after which the UI closes; null = the kind's default. */
    public val closeOn: Set<String>? = null,
)

/** The device facts a UI receives in `env` (19 §5), read by the host from the system. */
public class UiEnv(
    public val dark: Boolean = false,
    /** The system font scale; the host also applies it as the WebView's text zoom. */
    public val fontScale: Float = 1f,
    public val reducedMotion: Boolean = false,
    /** `mobile` or `tablet`. */
    public val device: String = "mobile",
    public val locale: String = java.util.Locale.getDefault().toLanguageTag(),
)

/**
 * The env's custom UIs for this app (19 §7.7). Descriptors load at first use and after [refresh]; they are cached
 * with the identity like the flag values, and files are cached by hash, so a UI shown once shows offline too.
 */
public class KetUi internal constructor(private val k: Ket.Internals, private val dir: File?) {
    /** The URL every UI file and the shell page live under: `<host>/u/v1/<pk>/`. */
    public val base: String = "${k.host}/u/v1/${k.key}/"

    private val lock = Any()
    private var ds: Map<String, Map<String, Any?>> = emptyMap()
    private var look: Map<*, *>? = null
    private val ready = CountDownLatch(1)
    private val mem = HashMap<String, ByteArray>()

    init {
        if (k.mayStore()) {
            val c = jsonObject(k.prefs.get(k.uiKey))
            if (c != null && c["ctx"] == ctxKey()) set(c["ui"], c["look"])
        }
        refresh()
    }

    private fun ctxKey(): String = k.identity().let { (anon, uid) -> "$anon|${uid ?: ""}" }

    @Suppress("UNCHECKED_CAST")
    private fun set(ui: Any?, lk: Any?) {
        val m = (ui as? Map<String, Any?>).orEmpty().filterValues { it is Map<*, *> } as Map<String, Map<String, Any?>>
        synchronized(lock) {
            ds = m
            look = lk as? Map<*, *>
        }
    }

    /** Reloads the descriptors in the background (an identity change or a new deploy). */
    public fun refresh() {
        k.net.execute { load() }
    }

    private fun load() {
        try {
            val res = evaluate(listOf("ui"))
            set(res["ui"], res["ui_look"])
            save()
        } catch (e: Exception) {
            k.log("UI descriptors failed to load: $e")
        } finally {
            ready.countDown()
        }
    }

    // the descriptors are kept for offline starts once storing is allowed (a consent granted later saves at the next show)
    private fun save() {
        if (!k.mayStore()) return
        val (m, lk) = synchronized(lock) { ds to look }
        k.prefs.set(k.uiKey, toJson(mapOf("ctx" to ctxKey(), "ui" to m, "look" to lk)))
    }

    private fun evaluate(include: List<String>): Map<String, Any?> {
        val (anon, uid) = k.identity()
        val context = LinkedHashMap<String, Any?>()
        context["user"] = LinkedHashMap<String, Any?>().apply {
            put("anonymousId", anon)
            uid?.let { put("appId", it) }
        }
        context["locale"] = java.util.Locale.getDefault().toLanguageTag()
        k.appVersion?.let { context["app"] = mapOf("version" to it) }
        if (k.device.isNotEmpty()) context["device"] = k.device
        val headers = LinkedHashMap<String, String>()
        headers["authorization"] = "Bearer ${k.key}"
        headers["content-type"] = "application/json"
        k.token()?.let { headers["ket-user-token"] = it }
        val body = mapOf("context" to context, "keys" to emptyList<String>(), "exposures" to "none", "include" to include, "ui_platform" to "android")
        val res = k.http.request("POST", "${k.host}/f/v1/evaluate", headers, toJson(body).toByteArray(Charsets.UTF_8))
        if (res.status !in 200..299) throw IOException("evaluate ${res.status}")
        return jsonObject(String(res.body, Charsets.UTF_8)) ?: throw IOException("evaluate: not JSON")
    }

    /** Waits up to [timeoutMs] for the first descriptor load (cached ones count at once); false on timeout. */
    public fun awaitReady(timeoutMs: Long = EVAL_TIMEOUT): Boolean =
        synchronized(lock) { ds.isNotEmpty() } || ready.await(timeoutMs, TimeUnit.MILLISECONDS)

    /** The descriptor bound to [slot], else to its kind (`survey:srv_1` falls back to `survey`); null = built-in UI. */
    public fun descriptor(slot: String): UiDescriptor? = synchronized(lock) {
        (ds[slot]?.let { UiDescriptor(slot, it) } ?: ds[slot.substringBefore(':')]?.let { UiDescriptor(slot, it) })
    }

    /** A descriptor carried elsewhere, e.g. a served survey's `ui.template`, shown as [slot]. */
    @Suppress("UNCHECKED_CAST")
    public fun descriptorOf(slot: String, raw: Map<*, *>): UiDescriptor = UiDescriptor(slot, raw as Map<String, Any?>)

    /** The bound slots. */
    public fun slots(): Set<String> = synchronized(lock) { ds.keys.toSet() }

    /**
     * The survey this user may see now (06 §3.5) with its `ui` (template and kit descriptors), or null. Blocking:
     * serving a survey starts its cooldown on the server, so call it when the survey can show.
     */
    public fun checkSurvey(): Map<String, Any?>? {
        val res = evaluate(listOf("surveys", "ui"))
        @Suppress("UNCHECKED_CAST")
        return (res["surveys"] as? List<*>)?.firstOrNull() as? Map<String, Any?>
    }

    // ---- files ------------------------------------------------------------------------------

    private fun cached(name: String): ByteArray? = synchronized(mem) { mem[name] } ?: dir?.let { d ->
        val f = File(d, name)
        try {
            if (f.isFile) f.readBytes() else null
        } catch (e: IOException) {
            null
        }
    }

    /**
     * The bytes of UI file [name] (`<sha256>.<ext>`), from the cache or downloaded, after checking them against the
     * name's hash and [sri] when given; null when the name is invalid, the download fails or a check fails (a
     * tampered cache entry is deleted). Blocking.
     */
    public fun file(name: String, sri: String? = null): ByteArray? {
        if (!FILE_NAME.matches(name)) return null
        cached(name)?.let { b ->
            if (ok(name, b, sri)) return b
            dir?.let { File(it, name).delete() }
            synchronized(mem) { mem.remove(name) }
        }
        val b = try {
            val res = k.http.request("GET", base + name, emptyMap(), null)
            if (res.status != 200) throw IOException("HTTP ${res.status}")
            res.body
        } catch (e: Exception) {
            k.log("UI file $name failed: $e")
            return null
        }
        if (!ok(name, b, sri)) {
            k.log("UI file $name failed its integrity check")
            return null
        }
        store(name, b)
        return b
    }

    private fun store(name: String, b: ByteArray) {
        val d = dir
        if (d == null) {
            synchronized(mem) { mem[name] = b }
            return
        }
        try {
            d.mkdirs()
            val tmp = File(d, "$name.${Thread.currentThread().id}.tmp")
            tmp.writeBytes(b)
            if (!tmp.renameTo(File(d, name))) tmp.delete()
        } catch (e: IOException) {
            synchronized(mem) { mem[name] = b }
        }
    }

    /**
     * A WebView request for [url]: the file's bytes when it is a UI file under [base] (checked as in [file], with
     * the SRI of any bound descriptor naming it), else null. The host answers null with a 404.
     */
    public fun serve(url: String): ByteArray? {
        if (!url.startsWith(base)) return null
        val name = url.substring(base.length).substringBefore('?').substringBefore('#')
        return file(name, sriOf(name))
    }

    private fun sriOf(name: String): String? = synchronized(lock) {
        ds.entries.firstNotNullOfOrNull { (s, d) -> UiDescriptor(s, d).files().firstOrNull { it.first == name }?.second }
    }

    /** Downloads [slot]'s files in the background (its `prefetch` moment, 19 §7.2), so showing it is instant. */
    public fun prefetch(slot: String) {
        val d = descriptor(slot) ?: return
        k.net.execute { d.files().forEach { (f, s) -> file(f, s) } }
    }

    // ---- sessions ---------------------------------------------------------------------------

    /**
     * Prepares [d] to show: downloads and checks every file, then returns the session whose [UiSession.initMessage]
     * the shell page mounts; [post] sends a message to the page (on any thread). Null when a file is missing or fails
     * its check (`$ui_failed` is recorded; the caller shows the built-in UI). Blocking.
     */
    public fun open(d: UiDescriptor, options: UiShowOptions = UiShowOptions(), env: UiEnv = UiEnv(), post: (String) -> Unit): UiSession? {
        val start = k.clock.now()
        save()
        if (!d.valid()) return failed(d, "invalid descriptor")
        val bytes = HashMap<String, ByteArray>()
        for ((f, s) in d.files()) bytes[f] = file(f, s) ?: return failed(d, "file $f")
        val strings = d.strings?.let { (f, _) -> jsonObject(String(bytes.getValue(f), Charsets.UTF_8)) }.orEmpty()
        val css = d.css?.let { String(bytes.getValue(it), Charsets.UTF_8) }
        val s = UiSession(d, k, options, post, start)
        s.init = linkedMapOf(
            "t" to "ket-ui:init",
            "base" to base,
            "pre" to d.pre.map { listOf(it.first, it.second) },
            "js" to d.js,
            "css" to css,
            "look" to UiLook.ui(synchronized(lock) { look }),
            "strings" to strings,
            "env" to linkedMapOf(
                "locale" to (d.locale ?: env.locale),
                "dir" to d.dir,
                "scheme" to if (env.dark) "dark" else "light",
                "reducedMotion" to env.reducedMotion,
                "device" to env.device,
                "platform" to "android",
                "fontScale" to env.fontScale.toDouble(),
            ),
            "props" to s.props(),
            "actions" to s.actionNames(),
            "modal" to d.modal,
            "motion" to d.raw["motion"],
            "id" to d.id,
        )
        return s
    }

    /** [open] for the descriptor bound to [slot]; null when none is bound. */
    public fun open(slot: String, options: UiShowOptions = UiShowOptions(), env: UiEnv = UiEnv(), post: (String) -> Unit): UiSession? =
        descriptor(slot)?.let { open(it, options, env, post) }

    private fun failed(d: UiDescriptor, reason: String): UiSession? {
        if (!d.preview) k.emit("\$ui_failed", UiSession.eventProps(d) + ("\$ui_reason" to reason))
        return null
    }

    internal companion object {
        fun sha256Hex(b: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }

        /** The content hash in the name, and the SRI (`sha256-`, `sha384-` or `sha512-`) when given. */
        fun ok(name: String, b: ByteArray, sri: String?): Boolean {
            if (sha256Hex(b) != name.substringBefore('.')) return false
            if (sri == null) return true
            val alg = when (sri.substringBefore('-')) {
                "sha256" -> "SHA-256"
                "sha384" -> "SHA-384"
                "sha512" -> "SHA-512"
                else -> return false
            }
            val want = sri.substringAfter('-')
            return Base64.getEncoder().encodeToString(MessageDigest.getInstance(alg).digest(b)) == want
        }
    }
}

/**
 * One shown UI: the shell page's messages in, the app's actions and the `$ui_*` events out (the same protocol as the
 * web frame page, `server/priv/ui_kit/frame/frame.js`). Messages from the page are JSON objects with `t`:
 * `ket-ui:ready`, `ket-ui:mounted`, `ket-ui:failed`, `ket-ui:track`, `ket-ui:action` (`id`, `name`, `args`); the
 * session answers with `ket-ui:init`, `ket-ui:result`, `ket-ui:update` and `ket-ui:close`.
 */
public class UiSession internal constructor(
    public val descriptor: UiDescriptor,
    private val k: Ket.Internals,
    options: UiShowOptions,
    private val post: (String) -> Unit,
    private val start: Long,
) {
    internal var init: Map<String, Any?> = emptyMap()
    private val lock = Any()
    private var props: Map<String, Any?> = LinkedHashMap<String, Any?>().apply {
        (descriptor.raw["data"] as? Map<*, *>)?.forEach { (key, v) -> if (key is String) put(key, v) }
        putAll(defaultProps())
        putAll(options.props)
    }
    private val actions: Map<String, UiAction> = defaultActions() + options.actions
    private val closeOn: Set<String> = options.closeOn ?: defaultCloseOn()
    private val quiet = descriptor.preview

    /** Survey answers collected through `answer(id, value)`. */
    private val answers = LinkedHashMap<String, Any?>()
    private var step = 0
    private val trail = ArrayList<Int>()

    /** Set when the survey was sent, also by `next` after the last question: closes like `submit`. */
    @Volatile private var submitted = false

    @Volatile public var shown: Boolean = false
        private set

    @Volatile public var closed: Boolean = false
        private set

    /** Called once when the UI closes (an action in `closeOn`, [close], or a failure). */
    @Volatile public var onClose: ((failed: Boolean) -> Unit)? = null

    internal fun props(): Map<String, Any?> = synchronized(lock) { props }

    internal fun actionNames(): List<String> = actions.keys.toList()

    /** The `ket-ui:init` message: files, CSS, strings, look tokens, env, props and action names. */
    public fun initMessage(): String = toJson(init + ("props" to props()))

    private fun emit(name: String, extra: Map<String, Any?> = emptyMap()) {
        if (!quiet) k.emit(name, eventProps(descriptor) + extra)
    }

    /** A message from the shell page. Action handlers run on the calling thread: call it off the main thread. */
    public fun onMessage(json: String) {
        val m = jsonObject(json) ?: return
        when (m["t"]) {
            "ket-ui:ready" -> post(initMessage())
            "ket-ui:mounted" -> {
                if (closed || shown) return
                shown = true
                emit("\$ui_shown", mapOf("\$ui_load_ms" to k.clock.now() - start))
            }
            "ket-ui:failed" -> fail(m["reason"] as? String ?: "render")
            "ket-ui:track" -> (m["name"] as? String)?.let { n ->
                if (!quiet && !n.startsWith("$")) {
                    @Suppress("UNCHECKED_CAST")
                    k.ket.track(n, ((m["props"] as? Map<String, Any?>).orEmpty()) + ("\$ui_id" to descriptor.id))
                }
            }
            "ket-ui:action" -> action(m["id"], m["name"] as? String ?: return, (m["args"] as? List<*>).orEmpty())
        }
    }

    private fun action(id: Any?, name: String, args: List<Any?>) {
        val fn = actions[name]
        if (fn == null) {
            post(toJson(mapOf("t" to "ket-ui:result", "id" to id, "ok" to false, "error" to "unknown action $name")))
            return
        }
        emit(if (name == "dismiss" || name == "close") "\$ui_dismissed" else "\$ui_action", mapOf("\$ui_action" to name))
        var ok = true
        val reply = try {
            // Unit (a handler with no result) answers null; a value that is not JSON is an error
            toJson(mapOf("t" to "ket-ui:result", "id" to id, "ok" to true, "value" to fn.invoke(args).takeUnless { it is Unit }))
        } catch (e: Exception) {
            k.log("UI action $name failed: $e")
            ok = false
            toJson(mapOf("t" to "ket-ui:result", "id" to id, "ok" to false, "error" to (e.message ?: e.toString())))
        }
        post(reply)
        if (ok && (name in closeOn || (submitted && "submit" in closeOn))) close()
    }

    /** New props for the shown UI (merged over the descriptor's variant data). */
    public fun update(next: Map<String, Any?>) {
        val p = synchronized(lock) {
            props = props + next
            props
        }
        post(toJson(mapOf("t" to "ket-ui:update", "props" to p)))
    }

    /** Unmounts the UI. */
    public fun close() {
        if (!finish()) return
        post(toJson(mapOf("t" to "ket-ui:close")))
        onClose?.invoke(false)
    }

    /** The page failed or missed the deadline: `$ui_failed`, and the host shows the built-in UI. */
    public fun fail(reason: String) {
        if (!finish()) return
        emit("\$ui_failed", mapOf("\$ui_reason" to reason))
        onClose?.invoke(true)
    }

    private fun finish(): Boolean = synchronized(lock) {
        if (closed) return false
        closed = true
        true
    }

    // ---- the kinds' default props and actions (19 §5) ----------------------------------------

    private fun defaultProps(): Map<String, Any?> = when (descriptor.kind) {
        "consent_banner" -> {
            val st = k.ket.consent()
            mapOf(
                "purposes" to Purpose.entries.map {
                    mapOf(
                        "key" to it.key,
                        "label" to it.key,
                        "required" to false,
                        "granted" to when (st[it]) {
                            PurposeState.GRANTED -> true
                            PurposeState.DENIED -> false
                            else -> null
                        },
                    )
                },
                "links" to emptyMap<String, Any?>(),
            )
        }
        "survey" -> mapOf("step" to 0, "answers" to emptyMap<String, Any?>(), "error" to null)
        else -> emptyMap()
    }

    private fun defaultCloseOn(): Set<String> = when (descriptor.kind) {
        "consent_banner" -> setOf("grantAll", "denyAll", "save", "dismiss", "close")
        "survey", "feedback_widget", "crash_dialog" -> setOf("submit", "dismiss", "close")
        else -> setOf("dismiss", "close")
    }

    private fun defaultActions(): Map<String, UiAction> {
        val ket = k.ket
        val none = UiAction { null }
        return when (descriptor.kind) {
            "consent_banner" -> mapOf(
                "grantAll" to UiAction { ket.grantAll("banner") },
                "denyAll" to UiAction { ket.denyAll("banner") },
                "save" to UiAction { a ->
                    val on = when (val g = a.firstOrNull()) {
                        is List<*> -> g.filterIsInstance<String>().toSet()
                        is Map<*, *> -> g.filterValues { it == true }.keys.filterIsInstance<String>().toSet()
                        else -> emptySet()
                    }
                    ket.setConsent(Purpose.entries.associateWith { it.key in on }, "banner")
                },
                "openPreferences" to none,
                "dismiss" to none,
            )
            "survey" -> {
                fun questions(): List<Map<*, *>> =
                    ((props()["survey"] as? Map<*, *>)?.get("questions") as? List<*>).orEmpty().filterIsInstance<Map<*, *>>()
                // the same contract as the web's `showCustom` (19 §9.2): `next` checks `required`, follows the logic
                // rules and submits after the last question on the path; `back` walks the trail
                fun submit(given: Map<String, Any?>?): Map<String, Any?> {
                    val all = given ?: synchronized(lock) { SurveyLogic.pathAnswers(questions(), answers) }
                    val survey = props()["survey"] as? Map<*, *>
                    val sid = survey?.get("id") as? String ?: descriptor.slot.substringAfter(':', "")
                    // the answers ride in metadata; the message stays blank as on the web
                    val id = ket.postFeedback("", "survey", mapOf("survey_id" to sid, "answers" to all))
                    submitted = true
                    return mapOf("id" to id)
                }
                mapOf(
                    "answer" to UiAction { a ->
                        val id = a.getOrNull(0) as? String ?: throw IllegalArgumentException("answer(id, value)")
                        val v = a.getOrNull(1)
                        val all = synchronized(lock) {
                            if (v == null || v == "" || (v is List<*> && v.isEmpty())) answers.remove(id) else answers[id] = v
                            LinkedHashMap(answers)
                        }
                        update(mapOf("answers" to all, "error" to null))
                    },
                    "next" to UiAction {
                        val qs = questions()
                        val j = synchronized(lock) {
                            val q = qs.getOrNull(step)
                            if (q?.get("required") == true && answers[q["id"] as? String] == null) {
                                null
                            } else {
                                SurveyLogic.nextIndex(qs, step, answers).also { n ->
                                    if (n >= 0) {
                                        trail.add(step)
                                        step = n
                                    }
                                }
                            }
                        }
                        when {
                            j == null -> update(mapOf("error" to "required"))
                            j < 0 -> submit(null)
                            else -> update(mapOf("step" to j, "error" to null))
                        }
                    },
                    "back" to UiAction {
                        val j = synchronized(lock) { trail.removeLastOrNull()?.also { step = it } }
                        if (j != null) update(mapOf("step" to j, "error" to null))
                    },
                    "submit" to UiAction { a ->
                        @Suppress("UNCHECKED_CAST")
                        submit(a.firstOrNull() as? Map<String, Any?>)
                    },
                    "dismiss" to none,
                )
            }
            "feedback_widget", "crash_dialog" -> mapOf(
                "submit" to UiAction { a ->
                    val item = a.firstOrNull() as? Map<*, *> ?: throw IllegalArgumentException("submit(item)")
                    val crash = (props()["crashId"] as? String)?.let { mapOf("crash_id" to it) }
                    @Suppress("UNCHECKED_CAST")
                    val meta = item["metadata"] as? Map<String, Any?>
                    mapOf(
                        "id" to ket.postFeedback(
                            message = item["text"] as? String ?: "",
                            source = if (descriptor.kind == "crash_dialog") "crash_dialog" else "widget",
                            metadata = meta,
                            links = crash,
                            kind = item["kind"] as? String,
                            email = item["email"] as? String,
                            sentiment = item["sentiment"] as? String,
                        ),
                    )
                },
                "close" to none,
            )
            else -> mapOf("dismiss" to none, "close" to none)
        }
    }

    internal companion object {
        fun eventProps(d: UiDescriptor): Map<String, Any?> = mapOf(
            "\$ui_id" to d.id,
            "\$ui_version" to d.version,
            "\$ui_variant" to (d.variant ?: ""),
            "\$ui_slot" to d.slot,
            "\$ui_kind" to d.kind,
        )
    }
}

/** The survey logic walk, the same rules as `@ket/ui/survey` and the server's `Ket.Feedback.Surveys.path/2`. */
internal object SurveyLogic {
    private fun same(a: Any?, b: Any?): Boolean = if (a is Number && b is Number) a.toDouble() == b.toDouble() else a == b

    private fun picked(v: Any, x: Any?): Boolean = if (v is List<*>) v.any { same(it, x) } else same(v, x)

    /** Whether rule [r] holds for answer [v] (null: not answered). */
    fun holds(r: Map<*, *>, v: Any?): Boolean {
        val op = r["if"]
        val x = r["value"]
        if (op == "answered") return v != null
        if (op == "skipped") return v == null
        if (v == null) return false
        val c = if (v is Number && x is Number) v.toDouble().compareTo(x.toDouble()) else null
        return when (op) {
            "is" -> picked(v, x)
            "is_not" -> !picked(v, x)
            "eq" -> same(v, x)
            "neq" -> !same(v, x)
            "lt" -> c != null && c < 0
            "lte" -> c != null && c <= 0
            "gt" -> c != null && c > 0
            "gte" -> c != null && c >= 0
            else -> false
        }
    }

    /** The index of the question after [i] for these answers, or -1 when the survey ends there. */
    fun nextIndex(qs: List<Map<*, *>>, i: Int, answers: Map<String, Any?>): Int {
        val q = qs.getOrNull(i) ?: return -1
        val rule = (q["logic"] as? List<*>).orEmpty().filterIsInstance<Map<*, *>>().firstOrNull { holds(it, answers[q["id"] as? String]) }
            ?: return if (i + 1 < qs.size) i + 1 else -1
        val goto = rule["goto"]
        if (goto == "end") return -1
        return qs.indices.firstOrNull { it > i && qs[it]["id"] == goto } ?: -1
    }

    /** The answers that reach the server: those on the path, and an Other text only with Other picked. */
    fun pathAnswers(qs: List<Map<*, *>>, answers: Map<String, Any?>): Map<String, Any?> {
        val seen = HashSet<Any?>()
        var i = if (qs.isEmpty()) -1 else 0
        while (i >= 0) {
            seen.add(qs[i]["id"])
            i = nextIndex(qs, i, answers)
        }
        val out = LinkedHashMap<String, Any?>()
        for ((k, v) in answers) {
            if (!k.endsWith(".other")) {
                if (k in seen) out[k] = v
            } else {
                val base = k.removeSuffix(".other")
                val a = answers[base]
                if (base in seen && a != null && picked(a, "other")) out[k] = v
            }
        }
        return out
    }
}
