package com.evelyn.ztransfer

import android.content.Context
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Persists the last uncaught exception to internal storage so the next
 * launch can show it on the 日志 page (HarmonyOS USB crash had no log).
 * Always delegates to the previous handler afterwards: the process still
 * dies exactly as the system intends, we only keep the evidence.
 */
object CrashLog {
    private const val FILE_NAME = "last-crash.txt"
    private const val MAX_CHARS = 12_000
    @Volatile private var installed = false

    fun install(context: Context) {
        if (installed) return
        installed = true
        val appContext = context.applicationContext
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                val sw = StringWriter()
                error.printStackTrace(PrintWriter(sw))
                val stamp = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US).format(Date())
                val text = "崩溃时间 $stamp\n线程 ${thread.name}\n" +
                    "${error.javaClass.name}: ${error.message}\n$sw"
                File(appContext.filesDir, FILE_NAME)
                    .writeText(text.take(MAX_CHARS), Charsets.UTF_8)
            } catch (_: Throwable) {
                // Never mask the original crash.
            }
            if (previous != null) {
                previous.uncaughtException(thread, error)
            } else {
                android.os.Process.killProcess(android.os.Process.myPid())
            }
        }
    }

    /** Previous crash text, or null. Shown on the log page at startup. */
    fun previous(context: Context): String? = try {
        val file = File(context.applicationContext.filesDir, FILE_NAME)
        if (file.exists() && file.length() > 0) {
            file.readText(Charsets.UTF_8).take(MAX_CHARS)
        } else null
    } catch (_: Throwable) {
        null
    }

    fun clear(context: Context) {
        try {
            File(context.applicationContext.filesDir, FILE_NAME).delete()
        } catch (_: Throwable) {}
    }
}
