package dev.ket.android

import android.app.Activity
import android.app.Application
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.view.FrameMetrics
import android.view.Window
import dev.ket.Ket
import dev.ket.KetSpan
import dev.ket.KetTracing

/** Slow (> 16 ms) and frozen (> 700 ms) frames of one screen visit (21 §6.3). */
internal class FrameCounter {
    var total = 0
    var slow = 0
    var frozen = 0

    fun add(nanos: Long) {
        total++
        if (nanos > 700_000_000L) frozen++ else if (nanos > 16_000_000L) slow++
    }
}

/**
 * The automatic Android spans (21 §6.3): `app_start.cold` (process start to the first resumed activity) and
 * `app_start.warm` (an activity created while the process lives in the background), `screen_load` per activity and
 * fragment (created to resumed), and one `frames` span per screen visit with its slow and frozen frame counts
 * (API 24+). Each honours its `mobile` switch of the env's tracing settings.
 */
internal class TracingCallbacks(private val t: KetTracing, private val processStart: Long) : Application.ActivityLifecycleCallbacks {
    private var started = 0
    private var resumedOnce = false
    private var appStart: KetSpan? = null
    private val loads = HashMap<Activity, KetSpan>()
    private val frames = HashMap<Activity, Pair<Long, Any>>()
    private val fragments = HashMap<Activity, Any>()

    init {
        // a process started for a broadcast or a service is not an app start: the first activity must come soon after
        if (SystemClock.elapsedRealtime() - processStartElapsed() < 60_000) {
            appStart = t.startSpan("app_start.cold", mapOf("app_start.type" to "cold"), parent = null, startMs = processStart, part = "app_start")
        }
    }

    override fun onActivityCreated(a: Activity, saved: Bundle?) {
        if (appStart == null && started == 0 && resumedOnce) {
            appStart = t.startSpan("app_start.warm", mapOf("app_start.type" to "warm"), parent = null, part = "app_start")
        }
        loads[a] = t.startSpan("screen_load", mapOf("screen.name" to a.javaClass.simpleName, "screen.type" to "activity"), parent = appStart, part = "screens")
        fragmentCallbacks(a)
    }

    override fun onActivityStarted(a: Activity) {
        started++
    }

    override fun onActivityResumed(a: Activity) {
        loads.remove(a)?.end()
        appStart?.end()
        appStart = null
        resumedOnce = true
        if (Build.VERSION.SDK_INT >= 24 && t.part("frames")) frames[a] = t.now() to FramesListener.attach(a.window)
    }

    override fun onActivityPaused(a: Activity) {
        val (from, l) = frames.remove(a) ?: return
        if (Build.VERSION.SDK_INT >= 24) {
            val c = FramesListener.detach(a.window, l)
            if (c.total > 0) {
                t.startSpan(
                    "frames",
                    mapOf("screen.name" to a.javaClass.simpleName, "frames.total" to c.total, "frames.slow" to c.slow, "frames.frozen" to c.frozen),
                    parent = null,
                    startMs = from,
                    part = "frames",
                ).end()
            }
        }
    }

    override fun onActivityStopped(a: Activity) {
        started--
    }

    override fun onActivitySaveInstanceState(a: Activity, out: Bundle) = Unit

    override fun onActivityDestroyed(a: Activity) {
        loads.remove(a)
        frames.remove(a)
        fragments.remove(a)
    }

    // androidx.fragment is optional: registered only when the activity is a FragmentActivity on the classpath
    private fun fragmentCallbacks(a: Activity) {
        if (!hasFragments) return
        if (a is androidx.fragment.app.FragmentActivity) {
            val cb = FragmentLoads(t)
            a.supportFragmentManager.registerFragmentLifecycleCallbacks(cb, true)
            fragments[a] = cb
        }
    }

    private companion object {
        val hasFragments = try {
            Class.forName("androidx.fragment.app.FragmentActivity")
            true
        } catch (e: Throwable) {
            false
        }

        fun processStartElapsed(): Long =
            if (Build.VERSION.SDK_INT >= 24) Process.getStartElapsedRealtime() else SystemClock.elapsedRealtime()
    }
}

private class FragmentLoads(private val t: KetTracing) : androidx.fragment.app.FragmentManager.FragmentLifecycleCallbacks() {
    private val loads = HashMap<androidx.fragment.app.Fragment, KetSpan>()

    override fun onFragmentCreated(fm: androidx.fragment.app.FragmentManager, f: androidx.fragment.app.Fragment, saved: Bundle?) {
        loads[f] = t.startSpan("screen_load", mapOf("screen.name" to f.javaClass.simpleName, "screen.type" to "fragment"), parent = null, part = "screens")
    }

    override fun onFragmentResumed(fm: androidx.fragment.app.FragmentManager, f: androidx.fragment.app.Fragment) {
        loads.remove(f)?.end()
    }

    override fun onFragmentDestroyed(fm: androidx.fragment.app.FragmentManager, f: androidx.fragment.app.Fragment) {
        loads.remove(f)
    }
}

@android.annotation.TargetApi(24)
private object FramesListener {
    private val handler by lazy { Handler(Looper.getMainLooper()) }

    fun attach(w: Window): Any {
        val c = FrameCounter()
        val l = Window.OnFrameMetricsAvailableListener { _, m, _ -> c.add(m.getMetric(FrameMetrics.TOTAL_DURATION)) }
        try {
            w.addOnFrameMetricsAvailableListener(l, handler)
        } catch (e: Exception) {
            // no hardware rendering (tests, some devices): no frame data
        }
        return l to c
    }

    @Suppress("UNCHECKED_CAST")
    fun detach(w: Window, x: Any): FrameCounter {
        val (l, c) = x as Pair<Window.OnFrameMetricsAvailableListener, FrameCounter>
        try {
            w.removeOnFrameMetricsAvailableListener(l)
        } catch (e: Exception) {
            // never attached
        }
        return c
    }
}

/** Starts zero-config tracing for [ket] (called by `Ket.init` unless `KetConfig.tracing` is false). */
internal fun installTracing(app: Application, ket: Ket): Application.ActivityLifecycleCallbacks {
    val now = System.currentTimeMillis()
    val start = if (Build.VERSION.SDK_INT >= 24) now - (SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime()) else now
    val cb = TracingCallbacks(ket.tracing, start)
    app.registerActivityLifecycleCallbacks(cb)
    ket.tracing.start("sdk:android", "ket-android")
    return cb
}
