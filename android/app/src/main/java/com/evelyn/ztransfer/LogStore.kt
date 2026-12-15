package com.evelyn.ztransfer

import android.os.Handler
import android.os.Looper
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** Thread-safe diagnostic log; listeners are always called on the main thread. */
object LogStore {
    private val lines = ArrayDeque<String>()
    private const val MAX_LINES = 2000
    private val mainHandler = Handler(Looper.getMainLooper())
    private val timeFormat = SimpleDateFormat("HH:mm:ss", Locale.US)

    @Volatile
    var listener: (() -> Unit)? = null

    fun append(message: String) {
        val stamp = synchronized(timeFormat) { timeFormat.format(Date()) }
        synchronized(lines) {
            lines.addLast("[$stamp] $message")
            while (lines.size > MAX_LINES) lines.removeFirst()
        }
        mainHandler.post { listener?.invoke() }
    }

    fun text(): String = synchronized(lines) { lines.joinToString("\n") }

    fun clear() {
        synchronized(lines) { lines.clear() }
        mainHandler.post { listener?.invoke() }
    }
}
