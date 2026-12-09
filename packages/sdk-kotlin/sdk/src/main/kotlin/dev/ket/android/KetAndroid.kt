@file:JvmName("KetAndroid")

package dev.ket.android

import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.SharedPreferences
import android.net.ConnectivityManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import dev.ket.Ket
import dev.ket.KetConfig
import dev.ket.KetPlatform
import dev.ket.KeyValueStore
import dev.ket.LIB_VERSION
import dev.ket.MemoryKeyValueStore
import dev.ket.MemoryQueueStore
import java.io.File
import java.util.Locale

private class PrefsStore(private val p: SharedPreferences) : KeyValueStore {
    override fun get(key: String): String? = p.getString(key, null)

    override fun set(key: String, value: String?) {
        val e = p.edit()
        if (value == null) e.remove(key) else e.putString(key, value)
        e.apply()
    }
}

/** App lifecycle: first started activity = foreground, last stopped = background (a rotation is neither). */
private class Lifecycle(private val ket: Ket, private val screens: Boolean) : Application.ActivityLifecycleCallbacks {
    private var started = 0
    private var rotating = false

    override fun onActivityCreated(a: Activity, saved: Bundle?) {
        if (saved == null) a.intent?.data?.let { ket.deepLinkOpened(it.toString()) }
    }

    override fun onActivityStarted(a: Activity) {
        if (started++ == 0) {
            if (rotating) rotating = false else ket.appForegrounded()
        }
    }

    override fun onActivityResumed(a: Activity) {
        if (screens) ket.screen(a.javaClass.simpleName)
    }

    override fun onActivityPaused(a: Activity) = Unit

    override fun onActivityStopped(a: Activity) {
        if (--started == 0) {
            if (a.isChangingConfigurations) rotating = true else ket.appBackgrounded()
        }
    }

    override fun onActivitySaveInstanceState(a: Activity, out: Bundle) = Unit

    override fun onActivityDestroyed(a: Activity) = Unit
}

private val instances = HashMap<String, Ket>()

// One store per database, kept across shutdown and init: a re-init must not open a second helper with its own cap counters.
private val stores = HashMap<String, SqliteQueueStore>()

@Suppress("DEPRECATION") // activeNetworkInfo is the API available on every supported level
private fun online(cm: ConnectivityManager?): Boolean = try {
    cm?.activeNetworkInfo?.isConnected ?: true
} catch (e: SecurityException) {
    true
}

/**
 * Creates (or returns) the client for [key] and `config.host`. Call it from `Application.onCreate`, so
 * the lifecycle callbacks see the first activity.
 */
public fun Ket.Companion.init(context: Context, key: String, config: KetConfig): Ket = synchronized(instances) {
    val app = context.applicationContext
    val name = "ket_" + storageId(key, config.host)
    instances[name]?.let { return it }

    @Suppress("DEPRECATION")
    val pkg = try {
        app.packageManager.getPackageInfo(app.packageName, 0)
    } catch (e: Exception) {
        null
    }
    val version = config.appVersion ?: pkg?.versionName
    @Suppress("DEPRECATION")
    val build = pkg?.let { if (Build.VERSION.SDK_INT >= 28) it.longVersionCode.toString() else it.versionCode.toString() }
    val dm = app.resources.displayMetrics
    val ctx = linkedMapOf<String, Any?>(
        "\$lib" to "android",
        "\$lib_version" to LIB_VERSION,
        "\$os" to "Android",
        "\$os_version" to Build.VERSION.RELEASE,
        "\$device_model" to Build.MODEL,
        "\$device_manufacturer" to Build.MANUFACTURER,
        "\$app_version" to version,
        "\$app_build" to build,
        "\$app_namespace" to app.packageName,
        "\$locale" to Locale.getDefault().toString(),
        "\$screen_width" to dm.widthPixels,
        "\$screen_height" to dm.heightPixels,
    )
    val cm = app.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    // cookieless: nothing on disk (02 §3.1)
    val disk = config.persistence && !config.cookieless
    var lifecycle: Lifecycle? = null
    var tracing: Application.ActivityLifecycleCallbacks? = null
    var anr: AnrWatchdog? = null
    val platform = KetPlatform(
        queue = if (disk) stores.getOrPut(name) { SqliteQueueStore(app, "$name.db") } else MemoryQueueStore(),
        prefs = if (disk) PrefsStore(app.getSharedPreferences(name, Context.MODE_PRIVATE)) else MemoryKeyValueStore(),
        context = ctx,
        device = mapOf("os" to "Android", "osVersion" to Build.VERSION.RELEASE),
        online = { online(cm) },
        logger = { Log.d("Ket", it) },
        crashDir = if (disk) File(app.filesDir, "$name-crashes") else null,
        // content-addressed public files (19 §7.7), shared by every instance: a UI shown once shows offline
        uiDir = if (disk) File(app.cacheDir, "ket-ui") else null,
        onShutdown = {
            synchronized(instances) { instances.remove(name) }
            lifecycle?.let { (app as? Application)?.unregisterActivityLifecycleCallbacks(it) }
            tracing?.let { (app as? Application)?.unregisterActivityLifecycleCallbacks(it) }
            anr?.shutdown()
        },
    )
    val ket = Ket(key, config, platform)
    lifecycle = Lifecycle(ket, config.captureScreens).also { (app as? Application)?.registerActivityLifecycleCallbacks(it) }
    // zero-config tracing (21 §6.3): on when the env's tracing settings say so
    if (config.tracing) tracing = (app as? Application)?.let { installTracing(it, ket) }
    if (config.captureCrashes) {
        anr = AnrWatchdog(ket, if (disk) app.getSharedPreferences(name, Context.MODE_PRIVATE) else null).also { it.start() }
        if (disk) reportExitInfo(app, ket, app.getSharedPreferences(name, Context.MODE_PRIVATE))
    }
    ket.appVersionSeen(version, build)
    instances[name] = ket
    ket
}
