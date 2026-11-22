package dev.ket.android

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import dev.ket.Ket

private const val ANR_MS = 5_000L

/**
 * The ANR watchdog (06 §2.1): a daemon thread posts a tick to the main looper every 5 s; when the tick has not
 * run 5 s later, the main thread's stack is reported once, until the looper runs again.
 */
internal class AnrWatchdog(private val ket: Ket, private val prefs: SharedPreferences?) : Thread("ket-anr") {
    private val main = Handler(Looper.getMainLooper())

    @Volatile private var ticked = true

    @Volatile private var stopped = false

    init {
        isDaemon = true
    }

    override fun run() {
        var reported = false
        while (!stopped) {
            ticked = false
            main.post { ticked = true }
            val start = SystemClock.uptimeMillis()
            try {
                sleep(ANR_MS)
            } catch (e: InterruptedException) {
                return
            }
            // overslept: the process was frozen (cached-apps freezer, SIGSTOP), so a missing tick says nothing
            if (SystemClock.uptimeMillis() - start > 2 * ANR_MS) continue
            if (!ticked) {
                if (!reported && !android.os.Debug.isDebuggerConnected()) {
                    reported = true
                    // reportExitInfo skips the system's record of this same ANR on the next start; commit: the
                    // process may be killed for it soon
                    prefs?.edit()?.putInt("anr_pid", Process.myPid())?.putLong("anr_ts", System.currentTimeMillis())?.commit()
                    ket.reportCrash(
                        "ApplicationNotResponding",
                        "the main thread was blocked for more than 5 s",
                        Looper.getMainLooper().thread.stackTrace,
                        "anr_watchdog",
                    )
                }
                // wait for this tick before posting the next one
                while (!ticked && !stopped) {
                    try {
                        sleep(500)
                    } catch (e: InterruptedException) {
                        return
                    }
                }
            } else {
                reported = false
            }
        }
    }

    fun shutdown() {
        stopped = true
        interrupt()
    }
}

/**
 * `ApplicationExitInfo` (API 30+, 06 §2.1): ANRs and native crashes of earlier runs, which no in-process handler
 * sees, reported once each (the newest timestamp seen is kept in [prefs]).
 */
internal fun reportExitInfo(app: Context, ket: Ket, prefs: SharedPreferences) {
    if (Build.VERSION.SDK_INT < 30) return
    val am = app.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return
    val infos = try {
        am.getHistoricalProcessExitReasons(app.packageName, 0, 10)
    } catch (e: Exception) {
        return
    }
    val seen = prefs.getLong("exit_ts", 0L)
    val anrPid = prefs.getInt("anr_pid", -1)
    val anrTs = prefs.getLong("anr_ts", Long.MAX_VALUE)
    var newest = seen
    for (i in infos) {
        newest = maxOf(newest, i.timestamp)
        // the first run only marks the history: exits from before the SDK are not reported
        if (seen == 0L || i.timestamp <= seen) continue
        val type = when (i.reason) {
            // the watchdog already reported this process's ANR
            ApplicationExitInfo.REASON_ANR -> if (i.pid == anrPid && i.timestamp >= anrTs) continue else "ApplicationNotResponding"
            ApplicationExitInfo.REASON_CRASH_NATIVE -> "NativeCrash"
            else -> continue
        }
        ket.reportCrash(type, i.description, emptyArray(), "ApplicationExitInfo", level = "fatal", timestamp = i.timestamp)
    }
    if (seen == 0L) newest = maxOf(newest, System.currentTimeMillis())
    if (newest != seen) prefs.edit().putLong("exit_ts", newest).apply()
}
