package com.evelyn.ztransfer

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.os.Handler
import android.os.Looper
import android.util.LruCache
import com.evelyn.ztransfer.ptp.PtpCancelledException
import com.evelyn.ztransfer.ptp.PtpIpClient
import com.evelyn.ztransfer.ptp.PtpParse
import com.evelyn.ztransfer.ptp.PtpTransport
import com.evelyn.ztransfer.ptp.UsbPtpClient
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

enum class Stage(val text: String) {
    IDLE("未连接"),
    CONNECTING_TCP("正在连接相机…"),
    HANDSHAKE("正在握手…"),
    OPENING_SESSION("正在打开会话…"),
    LISTING("正在读取文件列表…"),
    READY("已就绪"),
    TRANSFERRING("传输中…"),
    FAILED("失败"),
    DISCONNECTED("连接已断开")
}

/**
 * Owns the active transport (wireless PTP/IP or USB PTP), listing with
 * recursive DCIM traversal + date-range early stop, thumbnail queue,
 * batch import to MediaStore, 20s heartbeat and honest disconnect state.
 * UI reads the @Volatile fields after [listener] fires on the main thread.
 */
class CameraManager(private val appContext: Context) {

    @Volatile var listener: (() -> Unit)? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newCachedThreadPool { r ->
        Thread(r, "camera-io").apply { isDaemon = true }
    }
    // Thumbnails on ONE thread: the transport gate serialises them anyway,
    // and a cached pool would spawn a thread per queued thumbnail.
    private val thumbExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "camera-thumb").apply { isDaemon = true }
    }
    @Volatile private var pendingRelistRange: DateRange? = null
    private var heartbeatExecutor: ScheduledExecutorService? = null

    @Volatile var stage: Stage = Stage.IDLE
        private set
    @Volatile var stageDetail: String = ""
        private set
    @Volatile var cameraTitle: String = ""
        private set
    @Volatile var deviceInfoText: String = ""
        private set
    @Volatile var files: List<CameraFileItem> = emptyList()
        private set
    @Volatile var totalFound: Int = 0
        private set
    @Volatile var excludedByDate: Int = 0
        private set
    @Volatile var progressFraction: Float = 0f
        private set
    @Volatile var progressText: String = ""
        private set
    @Volatile var importSummaryText: String = ""
        private set
    @Volatile var disconnectedUnexpectedly: Boolean = false
        private set
    @Volatile var isUsb: Boolean = false
        private set
    @Volatile var lastBrand: Brand = Brand.NIKON
        private set
    @Volatile var lastHost: String = Brand.NIKON.defaultIp
        private set
    // Sony 访问身份验证信息 (presence only is ever logged).
    @Volatile private var lastAccessUsername: String = ""
    @Volatile private var lastAccessPassword: String = ""
    @Volatile private var lastAccessFingerprint: String = ""
    @Volatile var currentRange: DateRange = DateRange.LATEST
        private set

    // FTP 边拍边传 state (1.5). Default OFF every launch; never
    // auto-started on USB attach or camera connect.
    @Volatile private var lastFtpProgressAt = 0L
    @Volatile var ftpEnabled: Boolean = false
        private set
    @Volatile var ftpStatusText: String = "FTP 边拍边传未开启"
        private set
    private var ftpServer: FtpTetherServer? = null

    // 边拍边传 (tethered auto-import) state. Also default OFF.
    @Volatile var tetherEnabled: Boolean = false
        private set
    @Volatile var tetherStatusText: String = "边拍边传未开启"
        private set
    @Volatile var importedRecords: List<ImportedRecord> = ImportedStore.list(appContext)
        private set
    private val tetherBaselineKeys = mutableSetOf<String>()
    @Volatile private var tetherBaselinePending = false
    private var tetherExecutor: java.util.concurrent.ScheduledExecutorService? = null
    /** All files from the last full scan (before date-group filtering). */
    @Volatile private var discoveredAll: List<CameraFileItem> = emptyList()

    @Volatile private var transport: PtpTransport? = null
    @Volatile private var generation = 0
    /**
     * Download-priority epoch. Thumbnails and previews are LOW priority:
     * they capture this value when queued and abort (before starting, or
     * between fallback stages / download chunks) once it changes. Import,
     * download-to-send, delete and listing bump it via
     * [cancelLowPriorityWork], so a queued thumbnail backlog or a
     * whole-file preview can no longer steal the serial PTP channel
     * from — or interleave between the files of — a batch import.
     */
    @Volatile private var lowPriorityEpoch = 0

    private fun cancelLowPriorityWork(reason: String) {
        lowPriorityEpoch++
        val queued = synchronized(thumbPending) {
            val n = thumbPending.size
            thumbPending.clear()
            n
        }
        LogStore.append(
            "[优先级] $reason: 取消排队缩略图/预览（队列 $queued 个）；" +
                "在途整文件下载排空至响应包后让出通道，不脱节协议"
        )
    }
    @Volatile private var busy = false // connecting / listing / importing
    @Volatile private var importing = false

    val isConnected: Boolean get() = transport != null && stage != Stage.DISCONNECTED && stage != Stage.FAILED
    val isBusy: Boolean get() = busy

    // Thumbnail cache (~24 MB) + in-flight / failed bookkeeping.
    private val thumbCache = object : LruCache<String, Bitmap>(
        (Runtime.getRuntime().maxMemory() / 8).toInt()
            .coerceIn(12 * 1024 * 1024, 32 * 1024 * 1024)
    ) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.byteCount
    }
    private val thumbPending = mutableSetOf<String>()
    private val thumbFailed = mutableSetOf<String>()

    private fun notifyUi() {
        mainHandler.post { listener?.invoke() }
    }

    private fun setStage(newStage: Stage, detail: String = "") {
        stage = newStage
        stageDetail = detail
        notifyUi()
    }

    /**
     * Single global progress (1.5): every mode — connect/listing,
     * manual import, PTP tether, FTP tether, delete, download-to-send,
     * recipe export — reports through here to the one bar under the
     * app header. [fraction] 0..1, or -1 for indeterminate.
     */
    fun setProgress(fraction: Float, text: String) {
        progressFraction = fraction
        progressText = text
        notifyUi()
    }

    // ---- connect / disconnect ----

    @Volatile private var autoReconnectAttempts = 0
    @Volatile private var connectingAuto = false
    @Volatile private var lastPublishMs = 0L
    @Volatile private var suppressListingPublish = false

    fun connectWireless(
        brand: Brand, host: String, range: DateRange, isAutoReconnect: Boolean = false,
        accessUsername: String = lastAccessUsername,
        accessPassword: String = lastAccessPassword,
        accessFingerprint: String = lastAccessFingerprint
    ) {
        if (busy) {
            LogStore.append("[无线] 正在忙，忽略重复的连接请求")
            return
        }
        if (!isAutoReconnect) autoReconnectAttempts = 0
        connectingAuto = isAutoReconnect
        lastBrand = brand
        lastHost = host
        lastAccessUsername = accessUsername
        lastAccessPassword = accessPassword
        lastAccessFingerprint = accessFingerprint
        isUsb = false
        beginConnect(range)
        val gen = generation
        executor.execute {
            val client = PtpIpClient(appContext)
            client.onDisconnect = { reason -> handleUnexpectedDisconnect(client, reason) }
            try {
                setStage(Stage.CONNECTING_TCP, "$host:15740")
                val actualHost = client.connect(host, brand, accessUsername = accessUsername, accessPassword = accessPassword, accessFingerprint = accessFingerprint)
                if (actualHost != host) {
                    lastHost = actualHost
                    LogStore.append("[无线] 实际连接地址 $actualHost，下次重连优先使用")
                }
                if (gen != generation) { client.close(); return@execute }
                transport = client
                setStage(Stage.OPENING_SESSION)
                if (brand == Brand.SONY) {
                    // Sony (a7 IV): SDIO sequence incl. SDIO_OpenSession
                    // instead of standard OpenSession, else GetStorageIDs
                    // answers 0x2013 StoreNotAvailable. Nikon unchanged.
                    LogStore.append("[无线] 索尼品牌：执行 Sony SDIO 序列（含 SDIO_OpenSession）")
                    client.sonySdioSequence(includeSdioOpenSession = true, modelHint = client.cameraName)
                } else {
                    client.openSession()
                }
                finishConnect(client, brand, gen, range)
            } catch (e: Throwable) {
                failConnect(client, gen, "连接失败: ${e.message}。请确认已在系统 Wi-Fi 里加入相机热点、相机停留在 Wi-Fi 连接界面，再重试。")
            }
        }
    }

    fun connectUsb(brand: Brand, usbManager: UsbManager, device: UsbDevice, range: DateRange) {
        if (busy) {
            LogStore.append("[USB] 正在忙，忽略重复的连接请求")
            return
        }
        lastBrand = brand
        isUsb = true
        beginConnect(range)
        val gen = generation
        executor.execute {
            val client = UsbPtpClient(usbManager, device)
            client.onDisconnect = { reason -> handleUnexpectedDisconnect(client, reason) }
            try {
                setStage(Stage.CONNECTING_TCP, "USB ${device.deviceName}")
                client.open()
                if (gen != generation) { client.close(); return@execute }
                transport = client
                setStage(Stage.OPENING_SESSION)
                client.openSession()
                if (brand == Brand.SONY) {
                    // Wired Sony: same SDIO sequence minus SDIO_OpenSession
                    // (standard USB session is already open above).
                    LogStore.append("[USB] 索尼品牌：标准 OpenSession 后执行 Sony SDIO 序列（跳过 SDIO_OpenSession）")
                    client.sonySdioSequence(includeSdioOpenSession = false, modelHint = client.cameraName)
                }
                finishConnect(client, brand, gen, range)
            } catch (e: Throwable) {
                failConnect(client, gen, "USB 连接失败: ${e.message}。请确认相机开机、USB 连接模式为 PTP/相机控制，换一根数据线再试。")
            }
        }
    }

    private fun beginConnect(range: DateRange) {
        generation++
        lowPriorityEpoch++
        stopHeartbeat()
        currentRange = range
        disconnectedUnexpectedly = false
        try { transport?.close() } catch (_: Throwable) {}
        transport = null
        synchronized(thumbPending) { thumbPending.clear() }
        synchronized(thumbFailed) { thumbFailed.clear() }
        thumbCache.evictAll()
        busy = true
        importing = false
        files = emptyList()
        totalFound = 0
        excludedByDate = 0
        progressFraction = -1f
        progressText = "正在连接相机…"
        importSummaryText = ""
        cameraTitle = ""
        deviceInfoText = ""
        setStage(Stage.CONNECTING_TCP)
    }

    private fun finishConnect(client: PtpTransport, brand: Brand, gen: Int, range: DateRange) {
        val info = client.deviceInfo()
        if (gen != generation) return
        cameraTitle = displayModelName(brand, info.manufacturer, info.model)
            .ifEmpty { client.cameraName }
        deviceInfoText = listOf(
            info.manufacturer, info.model,
            if (info.deviceVersion.isEmpty()) "" else "固件 ${info.deviceVersion}"
        ).filter { it.isNotEmpty() }.joinToString(" · ")
        LogStore.append("[连接] 已连接 ${cameraTitle.ifEmpty { info.model }}，开始读取存储卡…")
        // Report connected before listing finishes (iOS v2 lesson).
        setStage(Stage.LISTING)
        val outcome = listAllFiles(client, gen, range)
        if (gen != generation) return
        busy = false
        if (outcome.items.isEmpty() && outcome.hardFailure) {
            val message = "已连接相机，但读取文件列表失败: ${outcome.errorMessage}。请确认相机里有存储卡且停留在连接界面，再重试。"
            files = emptyList()
            totalFound = 0
            setStage(Stage.FAILED, message)
            LogStore.append("[连接] 列文件失败: ${outcome.errorMessage}")
            return
        }
        discoveredAll = outcome.items
        files = filterByDateGroup(outcome.items, range).take(600)
        totalFound = files.size
        excludedByDate = outcome.items.size - files.size
        if (tetherEnabled && tetherBaselinePending) {
            // Baseline: everything already on the card is NOT auto-imported;
            // only shots taken after this point are.
            synchronized(tetherBaselineKeys) {
                tetherBaselineKeys.clear()
                tetherBaselineKeys.addAll(outcome.items.map { it.dedupeKey })
            }
            tetherBaselinePending = false
            tetherStatusText = "边拍边传进行中:新拍照片自动导入(已忽略卡内原有 ${outcome.items.size} 个文件)"
            LogStore.append("[边拍边传] 基线已定:${outcome.items.size} 个已有文件不传")
        }
        progressFraction = 1f
        progressText = "已就绪 · 显示 ${files.size} 个文件"
        setStage(Stage.READY)
        startHeartbeat(client)
        pendingRelistRange?.let { pending ->
            pendingRelistRange = null
            if (pending != range) relist(pending)
        }
        LogStore.append(
            "[连接] 文件列表就绪: 显示 ${files.size} 个（卡内共 ${outcome.items.size} 个，" +
                "分组外 ${excludedByDate} 个，已扫描 ${outcome.scannedHandles} 个对象）"
        )
        outcome.items.firstOrNull()?.let {
            LogStore.append("[连接] 最新文件: ${it.name} ${it.sizeText} ${it.dateText}")
        }
    }

    private fun failConnect(client: PtpTransport, gen: Int, message: String) {
        if (gen != generation) return
        try { client.close() } catch (_: Throwable) {}
        if (transport === client) transport = null
        busy = false
        disconnectedUnexpectedly = true
        setStage(Stage.FAILED, message)
        LogStore.append("[连接] $message")
        // One more automatic try if this was already an auto-reconnect
        // (transient hotspot hiccup); manual failures stay manual.
        if (!isUsb && connectingAuto && autoReconnectAttempts < 2) {
            scheduleAutoReconnect(gen)
        }
        connectingAuto = false
    }

    private fun scheduleAutoReconnect(genAtSchedule: Int) {
        val attempt = autoReconnectAttempts + 1
        LogStore.append("[连接] 将在 6 秒后自动重连（第 $attempt/2 次），点断开可取消")
        mainHandler.postDelayed({
            if (genAtSchedule != generation) return@postDelayed
            if (stage != Stage.DISCONNECTED && stage != Stage.FAILED) return@postDelayed
            if (isUsb || busy) return@postDelayed
            autoReconnectAttempts = attempt
            connectWireless(lastBrand, lastHost, currentRange, isAutoReconnect = true)
        }, 6_000)
    }

    fun disconnect() {
        autoReconnectAttempts = 0
        connectingAuto = false
        generation++
        lowPriorityEpoch++
        stopHeartbeat()
        if (tetherEnabled) setTetherEnabled(false)
        disconnectedUnexpectedly = false
        try { transport?.close() } catch (_: Throwable) {}
        transport = null
        busy = false
        importing = false
        files = emptyList()
        totalFound = 0
        excludedByDate = 0
        progressFraction = 0f
        progressText = ""
        cameraTitle = ""
        deviceInfoText = ""
        setStage(Stage.IDLE)
    }

    fun reconnect(range: DateRange) {
        if (isUsb) {
            LogStore.append("[USB] USB 重连需要重新检测设备，请在连接页点「连接 USB 相机」")
            setStage(Stage.DISCONNECTED, "请重新插拔 USB 线后点「连接 USB 相机」")
            return
        }
        connectWireless(lastBrand, lastHost, range)
    }

    /** Re-run listing on the live connection after a date-range change. */
    fun relist(range: DateRange) {
        val client = transport ?: return
        if (busy) {
            // Remember it: applied as soon as listing/import finishes,
            // instead of silently keeping the old range.
            pendingRelistRange = range
            currentRange = range
            LogStore.append("[连接] 正在忙，日期范围「${range.label}」将在当前任务结束后生效")
            return
        }
        pendingRelistRange = null
        currentRange = range
        generation++
        cancelLowPriorityWork("重新读取文件列表")
        val gen = generation
        synchronized(thumbFailed) { thumbFailed.clear() }
        synchronized(thumbPending) { thumbPending.clear() }
        busy = true
        files = emptyList()
        totalFound = 0
        excludedByDate = 0
        progressFraction = -1f
        progressText = "正在读取文件列表（${range.label}）…"
        setStage(Stage.LISTING, range.label)
        executor.execute {
            val outcome = listAllFiles(client, gen, range)
            if (gen != generation) return@execute
            busy = false
            discoveredAll = outcome.items
            files = filterByDateGroup(outcome.items, range).take(600)
            totalFound = files.size
            excludedByDate = outcome.items.size - files.size
            if (outcome.items.isEmpty() && outcome.hardFailure) {
                progressFraction = 0f
                progressText = ""
                setStage(Stage.FAILED, "读取文件列表失败: ${outcome.errorMessage}")
            } else {
                progressFraction = 1f
                progressText = "已就绪 · 显示 ${files.size} 个文件"
                setStage(Stage.READY)
                startHeartbeat(client)
            }
            pendingRelistRange?.let { pending ->
                pendingRelistRange = null
                if (pending != range) relist(pending)
            }
            LogStore.append("[连接] 重新列文件(${range.label}): 显示 ${files.size} 个，卡内共 ${outcome.items.size} 个")
        }
    }

    // ---- heartbeat / unexpected disconnect ----

    private fun startHeartbeat(client: PtpTransport) {
        stopHeartbeat()
        val scheduler = Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "camera-heartbeat").apply { isDaemon = true }
        }
        heartbeatExecutor = scheduler
        scheduler.scheduleWithFixedDelay({
            try {
                if (transport !== client) return@scheduleWithFixedDelay
                if (stage != Stage.READY || busy || importing) return@scheduleWithFixedDelay
                if (!client.tryHeartbeat()) {
                    handleUnexpectedDisconnect(client, "心跳失败")
                }
            } catch (e: Throwable) {
                LogStore.append("[心跳] 异常: ${e.message}")
            }
        }, 20, 20, TimeUnit.SECONDS)
    }

    private fun stopHeartbeat() {
        heartbeatExecutor?.shutdownNow()
        heartbeatExecutor = null
    }

    private fun handleUnexpectedDisconnect(client: PtpTransport, reason: String) {
        mainHandler.post {
            if (transport !== client) return@post
            if (stage == Stage.IDLE || stage == Stage.FAILED || stage == Stage.DISCONNECTED) return@post
            val wasTransferring = stage == Stage.TRANSFERRING || importing
            generation++
            stopHeartbeat()
            disconnectedUnexpectedly = true
            busy = false
            importing = false
            synchronized(thumbPending) { thumbPending.clear() }
            try { client.close() } catch (_: Throwable) {}
            transport = null
            val message = if (isUsb) {
                "USB 连接已断开（$reason）。请检查线缆、唤醒相机后重新连接。"
            } else {
                "连接已断开: 相机 Wi-Fi 可能已关闭（息屏休眠）。请唤醒相机、重新开启 Wi-Fi 后点「重新连接」。"
            }
            if (tetherEnabled) {
                tetherStatusText = "边拍边传已开启,连接已断开:重新连接相机后继续自动导入新拍照片"
            }
            setStage(Stage.DISCONNECTED, message)
            LogStore.append("[连接] 连接已断开($reason)，等待重新连接")
            if (!isUsb && !wasTransferring && autoReconnectAttempts < 2) scheduleAutoReconnect(generation)
        }
    }

    // ---- listing: BFS DCIM traversal + date-range early stop ----

    private class ListingOutcome {
        var items: List<CameraFileItem> = emptyList()
        var totalFiles = 0
        var excludedByDate = 0
        var scannedHandles = 0
        var errorMessage: String? = null
        var hardFailure = false
    }

    private data class Job(
        val storageId: Long, val parent: Long, val formatCode: Int,
        val depth: Int, val path: String
    )

    /**
     * BFS/DFS folder traversal (Nikon root returns only DCIM; Sony similar).
     * Handles inside a folder are processed newest-first (cameras return
     * them oldest→newest), so with a date cutoff we can stop scanning a
     * folder after [OLDER_STREAK_STOP] consecutive too-old files instead of
     * reading ObjectInfo for the whole card. Files with no capture date are
     * always included (cannot prove they are old) and do not reset the streak.
     * Fallbacks (parent=0, then per-format queries) run only if traversal
     * found nothing, mirroring iOS.
     */
    private fun listAllFiles(client: PtpTransport, gen: Int, range: DateRange): ListingOutcome {
        val maxDepth = 6
        val maxFolders = 64
        val maxScanned = 5000
        val maxDisplayed = 600
        val olderStreakStop = 30
        val groupLimit = range.groupLimit
        val discoveredDays = sortedSetOf<Long>(reverseOrder())

        val outcome = ListingOutcome()
        val items = mutableListOf<CameraFileItem>()
        val seenHandles = mutableSetOf<Long>()
        val visitedFolders = mutableSetOf<Long>()
        var folderCount = 0
        var consecutiveErrors = 0
        var abortedByErrors = false
        var anyStorageRead = false
        var seenFiles = 0
        var lastError: String? = null

        val storageIds: List<Long>
        try {
            storageIds = client.storageIds()
            LogStore.append(
                "[列文件] 存储卡: " + storageIds.joinToString(", ") { "0x${it.toString(16).uppercase()}" }
            )
        } catch (e: Exception) {
            outcome.errorMessage = e.message
            outcome.hardFailure = true
            LogStore.append("[列文件] 读取存储卡列表失败: ${e.message}")
            return outcome
        }
        if (storageIds.isEmpty()) {
            outcome.errorMessage = "相机没有返回存储卡"
            outcome.hardFailure = true
            return outcome
        }

        val queue = ArrayDeque<Job>()
        for (id in storageIds) queue.addLast(Job(id, 0xFFFFFFFFL, 0, 0, "根目录"))

        var phase = 0
        outer@ while (true) {
            while (queue.isNotEmpty()) {
                if (gen != generation) break@outer
                if (outcome.scannedHandles >= maxScanned) {
                    LogStore.append("[列文件] 已扫描 $maxScanned 个对象，达到上限，停止遍历")
                    queue.clear()
                    break
                }
                val job = queue.removeFirst()
                val handles: List<Long>
                try {
                    handles = client.objectHandles(job.storageId, job.parent, job.formatCode)
                    anyStorageRead = true
                    consecutiveErrors = 0
                } catch (e: Exception) {
                    lastError = e.message
                    LogStore.append("[列文件] 文件夹 ${job.path} 读取失败，跳过: ${e.message}")
                    continue
                }
                LogStore.append("[列文件] 文件夹 ${job.path}: ${handles.size} 个对象")
                val formatTally = mutableMapOf<Int, Int>()
                var folderFiles = 0
                var olderStreak = 0
                val discoveredFolders = mutableListOf<Job>()
                // Newest first: cameras list handles oldest→newest.
                for (handle in handles.asReversed()) {
                    if (gen != generation) break@outer
                    if (outcome.scannedHandles >= maxScanned) break
                    if (!seenHandles.add(handle)) continue
                    outcome.scannedHandles++
                    try {
                        val info = client.objectInfo(handle)
                        consecutiveErrors = 0
                        formatTally[info.formatCode] = (formatTally[info.formatCode] ?: 0) + 1
                        if (info.isFolder) {
                            val name = info.fileName.ifEmpty { "0x${handle.toString(16).uppercase()}" }
                            when {
                                visitedFolders.contains(handle) -> Unit
                                job.depth >= maxDepth ->
                                    LogStore.append("[列文件] 文件夹 ${job.path}/$name 超过最大深度，不再深入")
                                folderCount >= maxFolders ->
                                    LogStore.append("[列文件] 文件夹数量达到上限 $maxFolders，不再深入 $name")
                                else -> {
                                    visitedFolders.add(handle)
                                    folderCount++
                                    discoveredFolders.add(
                                        Job(job.storageId, handle, 0, job.depth + 1, job.path + "/" + name)
                                    )
                                }
                            }
                        } else {
                            val item = PtpParse.makeItem(info)
                            if (item != null) seenFiles++
                            if (item == null) {
                                LogStore.append("[列文件] 跳过非文件对象: ${info.fileName} (格式 0x${info.formatCode.toString(16)}, 大小 ${info.compressedSize})")
                            } else {
                                items.add(item)
                                outcome.totalFiles++
                                folderFiles++
                                // Day-group early stop: once we know the
                                // newest [groupLimit] shooting days, a long
                                // streak of older-day files means the rest
                                // of this folder is older still.
                                val day = dayKeyMillis(item.captureMillis)
                                if (day != null) {
                                    discoveredDays.add(day)
                                    val keptDays = if (groupLimit == null) null
                                        else discoveredDays.take(groupLimit).toSet()
                                    if (keptDays != null && groupLimit != null && discoveredDays.size > groupLimit &&
                                        day !in keptDays
                                    ) {
                                        olderStreak++
                                        if (olderStreak >= olderStreakStop) {
                                            LogStore.append(
                                                "[列文件] 文件夹 ${job.path} 连续 $olderStreak 个文件不在「${range.label}」拍摄日组内，提前停止扫描本文件夹"
                                            )
                                            break
                                        }
                                    } else {
                                        olderStreak = 0
                                    }
                                }
                            }
                        }
                    } catch (e: Exception) {
                        consecutiveErrors++
                        lastError = e.message
                        LogStore.append("[列文件] GetObjectInfo(handle=0x${handle.toString(16)}) 失败: ${e.message}，跳过")
                        if (consecutiveErrors >= 5) {
                            abortedByErrors = true
                            LogStore.append("[列文件] 连续 5 个对象详情读取失败，停止列文件，保留已找到的 ${outcome.totalFiles} 个")
                            break
                        }
                    }
                    // Throttle: sorting+filtering+UI notify every 8 handles
                    // is O(n^2) on a 5000-file card. ~2.5x/second is plenty.
                    if (outcome.scannedHandles % 8 == 0 &&
                        System.currentTimeMillis() - lastPublishMs > 400
                    ) {
                        lastPublishMs = System.currentTimeMillis()
                        publishListing(gen, items, outcome, maxDisplayed)
                    }
                }
                // Handles are iterated newest-first, so discoveredFolders is
                // newest-first; push front in reverse to scan newest first.
                for (folderJob in discoveredFolders.reversed()) queue.addFirst(folderJob)
                if (formatTally.isNotEmpty()) {
                    val tally = formatTally.entries.sortedBy { it.key }
                        .joinToString(", ") { "0x${it.key.toString(16).uppercase()}×${it.value}" }
                    LogStore.append("[列文件] 文件夹 ${job.path} 格式码: $tally；本层入选文件 $folderFiles 个")
                }
                publishListing(gen, items, outcome, maxDisplayed)
                if (abortedByErrors) {
                    queue.clear()
                    break
                }
            }
            // Saw files but all outside the date range = normal result;
            // do NOT fall through to the parent=0/format full rescans.
            if (outcome.totalFiles > 0 || seenFiles > 0 || abortedByErrors || gen != generation) break
            if (outcome.scannedHandles >= maxScanned) break
            phase++
            when (phase) {
                1 -> {
                    LogStore.append("[列文件] 递归遍历未找到文件，兜底尝试 parent=0 查询…")
                    for (id in storageIds) queue.addLast(Job(id, 0, 0, 0, "根目录(parent=0)"))
                }
                2 -> {
                    val formats = listOf(0x3801, 0xB101, 0x380D, 0x3808, 0xB103, 0x380B)
                    LogStore.append("[列文件] 仍未找到文件，兜底按格式码查询…")
                    for (id in storageIds) for (format in formats) {
                        queue.addLast(Job(id, 0xFFFFFFFFL, format, 0, "格式 0x${format.toString(16).uppercase()}"))
                    }
                }
                else -> break@outer
            }
        }

        // Keep everything discovered (scan cap bounds it); callers apply
        // the 最近/其次/全部 group filter + display cap.
        outcome.items = sortedNewestFirst(items)
        outcome.errorMessage = lastError
        outcome.hardFailure = !anyStorageRead || (abortedByErrors && outcome.totalFiles == 0)
        return outcome
    }

    private fun publishListing(
        gen: Int, items: List<CameraFileItem>, outcome: ListingOutcome, maxDisplayed: Int
    ) {
        if (gen != generation) return
        if (suppressListingPublish) {
            // Tether poll (latest day only): progress text only, never
            // replace the full discovered list with the partial scan.
            stageDetail = "边拍边传轮询中… 已扫描 ${outcome.scannedHandles} 个对象"
            progressFraction = -1f
            progressText = stageDetail
            notifyUi()
            return
        }
        val sorted = sortedNewestFirst(items)
        discoveredAll = sorted
        files = filterByDateGroup(sorted, currentRange).take(maxDisplayed)
        totalFound = files.size
        excludedByDate = sorted.size - files.size
        stageDetail = "已扫描 ${outcome.scannedHandles} 个对象，找到 ${outcome.totalFiles} 个"
        progressFraction = -1f
        progressText = "读取文件列表… $stageDetail"
        notifyUi()
    }

    private fun sortedNewestFirst(items: List<CameraFileItem>): List<CameraFileItem> =
        items.sortedWith { a, b ->
            val da = a.captureMillis
            val db = b.captureMillis
            when {
                da != null && db != null && da != db -> db.compareTo(da)
                da != null && db == null -> -1
                da == null && db != null -> 1
                else -> b.handle.compareTo(a.handle)
            }
        }

    // ---- thumbnails / preview ----

    fun cachedThumb(item: CameraFileItem): Bitmap? = thumbCache.get(item.id)

    private fun markThumbFailed(id: String) {
        synchronized(thumbFailed) {
            if (thumbFailed.size > 1000) thumbFailed.clear()
            thumbFailed.add(id)
        }
    }

    fun thumbFailed(item: CameraFileItem): Boolean =
        synchronized(thumbFailed) { thumbFailed.contains(item.id) }

    /** Lazy thumbnail: deduped, cached, serialised by the transport gate. */
    fun loadThumb(item: CameraFileItem, onLoaded: (CameraFileItem) -> Unit) {
        if (thumbCache.get(item.id) != null) return
        synchronized(thumbFailed) { if (thumbFailed.contains(item.id)) return }
        synchronized(thumbPending) {
            if (item.id in thumbPending) return
            if (thumbPending.size >= 80) return // queue bound; re-requested on rebind
            thumbPending.add(item.id)
        }
        val client = transport
        if (client == null || importing || busy) {
            // Defer while listing/importing: thumbnails share the serial
            // transport gate and would slow the listing (Nikon wired
            // fast listing depends on this). Re-requested on rebind
            // after READY (UI forces a grid refresh on that transition).
            synchronized(thumbPending) { thumbPending.remove(item.id) }
            return
        }
        val gen = generation
        val epoch = lowPriorityEpoch
        thumbExecutor.execute {
            var cancelled = false
            try {
                // Re-check at RUN time, not just enqueue time: a backlog
                // queued before an import must not touch the channel
                // after the import starts (it used to interleave between
                // imported files, Sony fallback reads included).
                if (gen != generation || epoch != lowPriorityEpoch || importing || busy) {
                    cancelled = true
                    return@execute
                }
                val bytes = client.thumb(item.handle) {
                    gen != generation || epoch != lowPriorityEpoch || importing || busy
                }
                if (gen != generation) return@execute // stale connection
                val bitmap = decodeSampled(bytes, 600)?.let { rotateByExif(bytes, it) }
                if (bitmap != null) {
                    thumbCache.put(item.id, bitmap)
                } else {
                    markThumbFailed(item.id)
                    LogStore.append("[缩略图] 无法解码: ${item.name}")
                }
            } catch (e: PtpCancelledException) {
                // Yielded to an import: not a failure, do not mark failed
                // (the grid re-requests it after the import finishes).
                cancelled = true
                LogStore.append("[缩略图] 已让给导入，稍后重试: ${item.name}")
            } catch (e: Throwable) {
                if (gen == generation) {
                    markThumbFailed(item.id)
                    LogStore.append("[缩略图] 失败 ${item.name}: ${e.message}")
                }
            } finally {
                // Only clear our own pending mark: after a cancel the
                // same item may already be re-queued under a newer epoch.
                if (epoch == lowPriorityEpoch) {
                    synchronized(thumbPending) { thumbPending.remove(item.id) }
                }
                if (!cancelled) mainHandler.post { onLoaded(item) }
            }
        }
    }

    /**
     * Larger preview. JPEG/PNG: download original to cache and downsample.
     * RAW/video: camera thumbnail only (Android cannot decode NEF/ARW natively).
     */
    fun loadPreview(item: CameraFileItem, onResult: (Bitmap?, String) -> Unit) {
        val client = transport
        if (client == null) {
            onResult(cachedThumb(item), "未连接相机，仅显示缩略图")
            return
        }
        if (importing || busy) {
            onResult(cachedThumb(item), "正在传输，预览稍后再试")
            return
        }
        val gen = generation
        val epoch = lowPriorityEpoch
        val isCancelled = {
            gen != generation || epoch != lowPriorityEpoch || importing
        }
        executor.execute {
            var bitmap: Bitmap? = null
            var note = ""
            try {
                if (isCancelled()) throw PtpCancelledException("预览开始前已取消")
                if (item.extension in setOf("jpg", "jpeg", "png")) {
                    val temp = File.createTempFile("preview_", ".${item.extension}", appContext.cacheDir)
                    try {
                        // Whole-file preview, but cancellable: Nikon stops
                        // between 4-8 MB chunks, Sony drains to the
                        // response packet — either way an import starting
                        // now gets the channel without protocol desync.
                        java.io.BufferedOutputStream(
                            temp.outputStream(), 1024 * 1024
                        ).use { out ->
                            client.download(item.handle, out, { _, _ -> }, isCancelled)
                        }
                        bitmap = decodeSampledFile(temp, 1800)?.let { bmp ->
                            rotateByExifFile(temp, bmp)
                        }
                    } finally {
                        temp.delete()
                    }
                    if (bitmap == null) note = "原图无法解码，显示缩略图"
                } else {
                    val bytes = client.thumb(item.handle, isCancelled)
                    bitmap = decodeSampled(bytes, 1200)?.let { rotateByExif(bytes, it) }
                    note = if (item.isRaw) "RAW 文件显示相机内嵌预览" else "显示相机缩略图"
                }
            } catch (e: PtpCancelledException) {
                note = "预览已让给导入，显示缩略图"
                LogStore.append("[预览] 已让给导入: ${item.name}")
            } catch (e: Exception) {
                note = "预览下载失败: ${e.message}"
                LogStore.append("[预览] 失败 ${item.name}: ${e.message}")
            }
            val result = bitmap ?: cachedThumb(item)
            mainHandler.post { onResult(result, note) }
        }
    }

    /** Apply EXIF orientation (BitmapFactory ignores it; portrait shots
     *  would otherwise show sideways). */
    private fun rotateByExif(bytes: ByteArray, bitmap: Bitmap): Bitmap {
        return try {
            val orientation = ExifInterface(bytes.inputStream()).getAttributeInt(
                ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL
            )
            val matrix = Matrix()
            when (orientation) {
                ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
                ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
                ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
                ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
                ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
                ExifInterface.ORIENTATION_TRANSPOSE -> { matrix.postRotate(90f); matrix.postScale(-1f, 1f) }
                ExifInterface.ORIENTATION_TRANSVERSE -> { matrix.postRotate(270f); matrix.postScale(-1f, 1f) }
                else -> return bitmap
            }
            Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
        } catch (_: Exception) {
            bitmap
        }
    }

    private fun rotateByExifFile(file: File, bitmap: Bitmap): Bitmap {
        return try {
            val orientation = ExifInterface(file.absolutePath).getAttributeInt(
                ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL
            )
            if (orientation == ExifInterface.ORIENTATION_NORMAL ||
                orientation == ExifInterface.ORIENTATION_UNDEFINED
            ) return bitmap
            rotateByExifOrientation(orientation, bitmap)
        } catch (_: Throwable) {
            bitmap
        }
    }

    private fun rotateByExifOrientation(orientation: Int, bitmap: Bitmap): Bitmap {
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> { matrix.postRotate(90f); matrix.postScale(-1f, 1f) }
            ExifInterface.ORIENTATION_TRANSVERSE -> { matrix.postRotate(270f); matrix.postScale(-1f, 1f) }
            else -> return bitmap
        }
        return Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
    }

    private fun decodeSampled(bytes: ByteArray, maxPixel: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0) return null
        val options = BitmapFactory.Options().apply {
            inSampleSize = sampleSize(bounds.outWidth, bounds.outHeight, maxPixel)
        }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
    }

    private fun decodeSampledFile(file: File, maxPixel: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, bounds)
        if (bounds.outWidth <= 0) return null
        val options = BitmapFactory.Options().apply {
            inSampleSize = sampleSize(bounds.outWidth, bounds.outHeight, maxPixel)
        }
        return BitmapFactory.decodeFile(file.absolutePath, options)
    }

    private fun sampleSize(width: Int, height: Int, maxPixel: Int): Int {
        var sample = 1
        var w = width
        var h = height
        while (w / 2 >= maxPixel || h / 2 >= maxPixel) {
            w /= 2; h /= 2; sample *= 2
        }
        return sample
    }

    // ---- batch import ----

    fun importItems(items: List<CameraFileItem>, force: Boolean = false) {
        val client = transport
        if (items.isEmpty()) {
            importSummaryText = "没有选择文件"
            notifyUi()
            return
        }
        if (client == null) {
            importSummaryText = "未连接相机，无法导入"
            notifyUi()
            return
        }
        if (busy) {
            importSummaryText = "正在忙（连接/扫描/传输中），请稍候再导入"
            notifyUi()
            LogStore.append("[导入] 正在忙，导入请求被忽略")
            return
        }
        generation++
        val gen = generation
        busy = true
        importing = true
        // Download priority: queued thumbnails/previews abort, an
        // in-flight preview drains/stops between chunks, then the
        // import owns the serial channel for the whole batch.
        cancelLowPriorityWork("导入开始")
        progressFraction = 0f
        progressText = "准备导入 ${items.size} 个文件…"
        importSummaryText = ""
        setStage(Stage.TRANSFERRING)

        executor.execute {
            var imported = 0
            var skipped = 0
            var failed = 0
            val totalBytes = items.sumOf { maxOf(it.sizeBytes, 0) }
            var completedBytes = 0L
            var downloadedBytes = 0L
            val start = System.currentTimeMillis()

            var lastPublishAt = 0L
            fun publish(index: Int, name: String, currentDone: Long) {
                // Progress UI at most every 200 ms: notifyUi re-renders
                // the whole screen and must not pace the download loop.
                val nowMs = System.currentTimeMillis()
                if (nowMs - lastPublishAt < 200) return
                lastPublishAt = nowMs
                progressFraction = if (totalBytes > 0) {
                    ((completedBytes + currentDone).toFloat() / totalBytes).coerceIn(0f, 1f)
                } else {
                    index.toFloat() / maxOf(items.size, 1)
                }
                val elapsed = (System.currentTimeMillis() - start) / 1000.0
                val speed = if (elapsed > 0.2) (downloadedBytes + currentDone) / 1_000_000.0 / elapsed else 0.0
                progressText = String.format(
                    java.util.Locale.US, "导入 %d/%d · %s · %.1f MB/s", index + 1, items.size, name, speed
                )
                notifyUi()
            }

            for ((index, item) in items.withIndex()) {
                if (gen != generation) return@execute
                if (!force && ImportLedger.isImported(appContext, item)) {
                    skipped++
                    completedBytes += maxOf(item.sizeBytes, 0)
                    LogStore.append("[导入] 跳过已导入: ${item.name}")
                    publish(index, item.name, 0)
                    continue
                }
                var pending: MediaStoreSaver.PendingSave? = null
                try {
                    LogStore.append("[导入] ${index + 1}/${items.size}: ${item.name} (${item.sizeText})")
                    pending = MediaStoreSaver.open(appContext, item.name, item.captureMillis)
                    val written = java.io.BufferedOutputStream(pending.stream, 1024 * 1024).use { stream ->
                        client.download(item.handle, stream, { done, _ ->
                            publish(index, item.name, done)
                        })
                    }
                    downloadedBytes += written
                    if (item.sizeBytes > 0 && written < item.sizeBytes) {
                        throw IllegalStateException(
                            "落盘 $written 字节，小于相机报告的 ${item.sizeBytes} 字节，文件不完整"
                        )
                    }
                    if (item.sizeBytes > 0 && written != item.sizeBytes) {
                        LogStore.append("[导入] 注意: ${item.name} 落盘 $written 与相机报告 ${item.sizeBytes} 不一致（可能是大文件大小回绕），继续")
                    }
                    pending.finish(appContext)
                    ImportLedger.markImported(appContext, item)
                    pending.uri?.let { uri ->
                        importedRecords = ImportedStore.add(
                            appContext,
                            ImportedRecord(item.name, uri.toString(), System.currentTimeMillis())
                        )
                    }
                    imported++
                    LogStore.append("[导入] 已保存到 ${pending.displayPath}")
                } catch (e: Throwable) {
                    failed++
                    try { pending?.discard(appContext) } catch (_: Throwable) {}
                    LogStore.append("[导入] 失败 ${item.name}: ${e.message}")
                    if (transport !== client || disconnectedUnexpectedly) {
                        // Connection is gone: don't burn a 60s timeout per
                        // remaining file. Remaining count as failed.
                        val remaining = items.size - index - 1
                        if (remaining > 0) {
                            failed += remaining
                            LogStore.append("[导入] 连接已断开，剩余 $remaining 个未导入，重连后重新选择导入")
                        }
                        completedBytes += maxOf(item.sizeBytes, 0)
                        break
                    }
                    LogStore.append("[导入] 继续下一个")
                }
                completedBytes += maxOf(item.sizeBytes, 0)
                publish(index, item.name, 0)
            }

            if (gen != generation) return@execute
            busy = false
            importing = false
            importSummaryText = "导入完成: 成功 $imported 个，跳过 $skipped 个，失败 $failed 个"
            progressFraction = 1f
            progressText = importSummaryText
            setStage(Stage.READY)
            LogStore.append("[导入] $importSummaryText")
            pendingRelistRange?.let { pending ->
                pendingRelistRange = null
                relist(pending)
            }
        }
    }

    // ---- delete in camera (explicit user confirmation required by UI) ----

    fun deleteItems(items: List<CameraFileItem>, onDone: (Int, Int) -> Unit) {
        val client = transport
        if (client == null || items.isEmpty()) { onDone(0, items.size); return }
        if (busy) {
            importSummaryText = "正在忙（连接/扫描/传输中），请稍候再删除"
            notifyUi()
            onDone(0, items.size)
            return
        }
        busy = true
        cancelLowPriorityWork("删除相机照片开始")
        setStage(Stage.TRANSFERRING, "正在删除相机中的照片…")
        val gen = generation
        executor.execute {
            var deleted = 0
            var failed = 0
            val deletedHandles = mutableSetOf<Long>()
            for ((index, item) in items.withIndex()) {
                progressFraction = index.toFloat() / maxOf(items.size, 1)
                progressText = "删除相机照片 ${index + 1}/${items.size} · ${item.name}"
                notifyUi()
                try {
                    client.deleteObject(item.handle)
                    deleted++
                    deletedHandles.add(item.handle)
                    synchronized(tetherBaselineKeys) { tetherBaselineKeys.remove(item.dedupeKey) }
                    LogStore.append("[删除] 已删除相机文件: ${item.name}")
                } catch (e: Exception) {
                    failed++
                    LogStore.append("[删除] 失败 ${item.name}: ${e.message}")
                }
            }
            if (gen == generation) {
                discoveredAll = discoveredAll.filter { it.handle !in deletedHandles }
                files = files.filter { it.handle !in deletedHandles }
                totalFound = files.size
                busy = false
                importSummaryText = "删除完成: 成功 $deleted 个，失败 $failed 个"
                progressFraction = 1f
                progressText = importSummaryText
                setStage(Stage.READY)
            } else {
                busy = false
            }
            mainHandler.post { onDone(deleted, failed) }
        }
    }

    // ---- download originals to cache (for 像素蛋糕 / Lightroom / share) ----

    fun downloadToCache(items: List<CameraFileItem>, onDone: (List<File>, String) -> Unit) {
        val client = transport
        if (client == null) { onDone(emptyList(), "未连接相机"); return }
        if (busy) { onDone(emptyList(), "正在忙，请稍候再试"); return }
        busy = true
        cancelLowPriorityWork("下载原图发送开始")
        progressFraction = -1f
        progressText = "正在下载原图以便发送…"
        notifyUi()
        executor.execute {
            val dir = File(appContext.cacheDir, "shared").apply { mkdirs() }
            val outFiles = mutableListOf<File>()
            var error = ""
            for ((index, item) in items.withIndex()) {
                try {
                    val target = File(dir, item.name.replace("/", "_"))
                    var lastProgressAt = 0L
                    val written = java.io.BufferedOutputStream(
                        target.outputStream(), 1024 * 1024
                    ).use { out ->
                        client.download(item.handle, out, { done, total ->
                            val nowMs = System.currentTimeMillis()
                            if (nowMs - lastProgressAt < 200) return@download
                            lastProgressAt = nowMs
                            progressFraction = if (total > 0) {
                                ((index + done.toFloat() / total) / items.size)
                                    .coerceIn(0f, 1f)
                            } else -1f
                            progressText = "下载原图 ${index + 1}/${items.size} · ${item.name}"
                            notifyUi()
                        })
                    }
                    if (item.sizeBytes > 0 && written < item.sizeBytes) {
                        target.delete()
                        throw IllegalStateException("${item.name} 下载不完整")
                    }
                    outFiles.add(target)
                    LogStore.append("[发送] 已下载原图到缓存: ${item.name} ($written 字节)")
                } catch (e: Exception) {
                    error = e.message ?: "下载失败"
                    LogStore.append("[发送] 下载失败 ${item.name}: $error")
                }
            }
            busy = false
            progressFraction = if (outFiles.isEmpty()) 0f else 1f
            progressText = if (outFiles.isEmpty()) "" else "原图已下载 ${outFiles.size} 个"
            notifyUi()
            mainHandler.post { onDone(outFiles, error) }
        }
    }

    // ---- 边拍边传 ----

    fun setTetherEnabled(enabled: Boolean) {
        if (enabled == tetherEnabled) return
        tetherEnabled = enabled
        if (enabled) {
            if (isConnected && discoveredAll.isNotEmpty()) {
                synchronized(tetherBaselineKeys) {
                    tetherBaselineKeys.clear()
                    tetherBaselineKeys.addAll(discoveredAll.map { it.dedupeKey })
                }
                tetherBaselinePending = false
                tetherStatusText =
                    "边拍边传进行中:新拍照片自动导入(已忽略卡内原有 ${discoveredAll.size} 个文件)"
            } else {
                tetherBaselinePending = true
                tetherStatusText = "边拍边传已开启:连接相机后拍一张,自动传到本机"
            }
            LogStore.append("[边拍边传] 开启")
            startTetherPolling()
        } else {
            tetherBaselinePending = false
            tetherStatusText = "边拍边传未开启"
            LogStore.append("[边拍边传] 关闭")
            tetherExecutor?.shutdownNow()
            tetherExecutor = null
        }
        notifyUi()
    }

    private fun startTetherPolling() {
        tetherExecutor?.shutdownNow()
        val scheduler = Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "camera-tether").apply { isDaemon = true }
        }
        tetherExecutor = scheduler
        scheduler.scheduleWithFixedDelay({
            try { tetherPollOnce() } catch (e: Throwable) {
                LogStore.append("[边拍边传] 轮询异常: ${e.message}")
            }
        }, 6, 8, TimeUnit.SECONDS)
    }

    private fun tetherPollOnce() {
        if (!tetherEnabled || tetherBaselinePending) return
        val client = transport ?: return
        if (busy || importing || stage != Stage.READY) return
        busy = true
        val gen = generation
        try {
            // Poll only the latest shooting day: new shots are by
            // definition the newest, and a full-card rescan every 8s on
            // a 5000-file card saturates the link. Merge into the full
            // list instead of replacing it.
            suppressListingPublish = true
            val outcome = try {
                listAllFiles(client, gen, DateRange.LATEST)
            } finally {
                suppressListingPublish = false
            }
            if (gen != generation || !tetherEnabled) return
            val known = discoveredAll.map { it.handle }.toSet()
            val merged = sortedNewestFirst(
                discoveredAll + outcome.items.filter { it.handle !in known }
            )
            discoveredAll = merged
            files = filterByDateGroup(merged, currentRange).take(600)
            totalFound = files.size
            excludedByDate = outcome.items.size - files.size
            val newItems = synchronized(tetherBaselineKeys) {
                val fresh = outcome.items.filter {
                    it.dedupeKey !in tetherBaselineKeys &&
                        !ImportLedger.isImported(appContext, it)
                }
                // Mark immediately so a failed import is not retried forever;
                // the file stays visible in the photo grid for manual import.
                tetherBaselineKeys.addAll(fresh.map { it.dedupeKey })
                fresh
            }
            busy = false
            notifyUi()
            if (newItems.isNotEmpty()) {
                tetherStatusText = "边拍边传:发现 ${newItems.size} 张新照片,自动导入中…"
                LogStore.append("[边拍边传] 发现新照片:${newItems.joinToString("、") { it.name }}")
                notifyUi()
                importItems(newItems)
            }
        } finally {
            if (busy && stage == Stage.READY) busy = false
        }
    }

    // ---- FTP 边拍边传 (camera pushes JPG/ARW/MP4 to in-app server) ----

    fun setFtpEnabled(enabled: Boolean) {
        if (enabled == ftpEnabled) return
        if (enabled) {
            val server = FtpTetherServer(
                tempDir = appContext.cacheDir,
                onFileReceived = { name, tempFile, size ->
                    handleFtpFile(name, tempFile, size)
                },
                onProgress = { name, received, total ->
                    val nowMs = System.currentTimeMillis()
                    if (nowMs - lastFtpProgressAt < 200 &&
                        (total <= 0 || received < total)
                    ) return@FtpTetherServer
                    lastFtpProgressAt = nowMs
                    progressFraction = if (total > 0) {
                        (received.toFloat() / total).coerceIn(0f, 1f)
                    } else -1f
                    progressText = "FTP 接收 $name · " +
                        "${received / 1048576.0} MB".let {
                            String.format(java.util.Locale.US, "%.1f MB", received / 1048576.0)
                        } + if (total > 0) {
                            String.format(
                                java.util.Locale.US, " / %.1f MB", total / 1048576.0
                            )
                        } else ""
                    ftpStatusText = progressText
                    notifyUi()
                },
                onStatus = { status ->
                    ftpStatusText = status
                    if (!busy) {
                        progressFraction = if (ftpEnabled) -1f else 0f
                        progressText = if (ftpEnabled) status else ""
                    }
                    notifyUi()
                }
            )
            ftpServer = server
            ftpEnabled = server.start()
            if (!ftpEnabled) ftpServer = null
            LogStore.append("[FTP] 边拍边传${if (ftpEnabled) "开启" else "启动失败"}")
        } else {
            ftpEnabled = false
            ftpServer?.stop()
            ftpServer = null
            ftpStatusText = "FTP 边拍边传未开启"
            if (!busy) {
                progressFraction = 0f
                progressText = ""
            }
            LogStore.append("[FTP] 边拍边传关闭")
        }
        notifyUi()
    }

    /** FTP file fully received: dedupe (shared ledger), save to
     *  gallery, record in imported list. Runs on the FTP session
     *  thread; owns [tempFile] deletion. */
    private fun handleFtpFile(name: String, tempFile: File, sizeBytes: Long) {
        try {
            val captureMillis = exifCaptureMillis(tempFile)
            if (ImportLedger.isImported(appContext, name, sizeBytes, captureMillis)) {
                LogStore.append("[FTP] 跳过已导入(去重台账): $name")
                ftpStatusText = "FTP 已接收 $name（之前已导入，跳过重复保存）"
                progressFraction = 1f
                progressText = ftpStatusText
                notifyUi()
                return
            }
            var pending: MediaStoreSaver.PendingSave? = null
            try {
                pending = MediaStoreSaver.open(appContext, name, captureMillis)
                tempFile.inputStream().buffered(256 * 1024).use { input ->
                    java.io.BufferedOutputStream(pending.stream, 256 * 1024).use { out ->
                        input.copyTo(out, 256 * 1024)
                    }
                }
                pending.finish(appContext)
                ImportLedger.markImported(appContext, name, sizeBytes, captureMillis)
                pending.uri?.let { uri ->
                    importedRecords = ImportedStore.add(
                        appContext,
                        ImportedRecord(name, uri.toString(), System.currentTimeMillis())
                    )
                }
                ftpStatusText = "FTP 已导入 $name 到相册 Pictures/影调即传"
                progressFraction = 1f
                progressText = ftpStatusText
                LogStore.append("[FTP] 已保存到 ${pending.displayPath}")
            } catch (e: Throwable) {
                try { pending?.discard(appContext) } catch (_: Throwable) {}
                ftpStatusText = "FTP 保存 $name 失败: ${e.message}"
                progressText = ftpStatusText
                LogStore.append("[FTP] 保存失败 $name: ${e.message}")
            }
            notifyUi()
        } finally {
            tempFile.delete()
        }
    }

    /** EXIF DateTimeOriginal of an FTP-received file, so its dedupe
     *  key (name|size|time) matches a later manual PTP import. */
    private fun exifCaptureMillis(file: File): Long? {
        return try {
            val exif = ExifInterface(file.absolutePath)
            val raw = exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL)
                ?: exif.getAttribute(ExifInterface.TAG_DATETIME)
                ?: return null
            java.text.SimpleDateFormat("yyyy:MM:dd HH:mm:ss", java.util.Locale.US)
                .parse(raw.trim())?.time
        } catch (_: Throwable) {
            null
        }
    }

    /** Activity teardown: camera disconnect + FTP server stop. */
    fun shutdown() {
        if (ftpEnabled) setFtpEnabled(false)
        disconnect()
    }

    companion object {
        fun displayModelName(brand: Brand, manufacturer: String, rawModel: String): String {
            val raw = rawModel.trim()
            if (raw.isEmpty()) return ""
            val known = mapOf(
                "Z 6_2" to "Nikon Z6 II",
                "Z 7_2" to "Nikon Z7 II",
                "Z 6_3" to "Nikon Z6 III",
                "Z 5_2" to "Nikon Z5 II",
                "Z 50_2" to "Nikon Z50 II"
            )
            known[raw]?.let { return it }
            SonyModels.displayName(raw)?.let { return it }
            val cleaned = raw.replace('_', ' ').trim()
            val maker = manufacturer.trim()
            return when {
                cleaned.startsWith("Nikon", true) || cleaned.startsWith("Sony", true) -> cleaned
                maker.isNotEmpty() -> "$maker $cleaned"
                brand == Brand.NIKON -> "Nikon $cleaned"
                else -> "Sony $cleaned"
            }
        }
    }
}
