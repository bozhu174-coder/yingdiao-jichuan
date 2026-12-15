package com.evelyn.ztransfer

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.ActivityNotFoundException
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.view.WindowManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Typeface
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.media.ExifInterface
import android.media.MediaPlayer
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.MotionEvent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.text.InputType
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.SeekBar
import android.widget.TextView
import android.widget.Switch
import android.widget.Toast
import androidx.core.content.FileProvider
import androidx.recyclerview.widget.GridLayoutManager
import androidx.recyclerview.widget.RecyclerView
import com.evelyn.ztransfer.ptp.SshTunnel
import com.evelyn.ztransfer.recipes.Recipe
import com.evelyn.ztransfer.recipes.RecipeEngine
import com.evelyn.ztransfer.recipes.RecipeLibrary
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Single-activity Views UI (no Compose: fewer build-plugin risks, and this
 * project is written without an Android SDK available to compile-check).
 * Tabs: 连接 / 照片 / 云创 / 边拍边传 / 日志 / 关于. Blue-white theme from iOS.
 * Responsive: adaptive grid columns, landscape + large-screen two-pane
 * (云创 preview/controls beside the style grid on tablets).
 */
class MainActivity : Activity() {

    private lateinit var manager: CameraManager
    private val prefs by lazy { getSharedPreferences("ztransfer", Context.MODE_PRIVATE) }
    private val mainHandler = Handler(Looper.getMainLooper())
    private val workExecutor = Executors.newCachedThreadPool { r ->
        Thread(r, "ui-work").apply { isDaemon = true }
    }

    private var brand: Brand = Brand.NIKON
    private var dateRange: DateRange = DateRange.LATEST
    private var currentTab = 0
    private val pages = mutableListOf<View>()
    private val tabButtons = mutableListOf<Button>()

    // Connect page
    private lateinit var brandNikonButton: Button
    private lateinit var brandSonyButton: Button
    private lateinit var ipEdit: EditText
    private lateinit var sonyAuthSection: LinearLayout
    private lateinit var sonyUserEdit: EditText
    private lateinit var sonyPasswordEdit: EditText
    private lateinit var sonyFingerprintEdit: EditText
    private lateinit var stageText: TextView
    private lateinit var stageDetailText: TextView
    private lateinit var cameraTitleText: TextView
    private lateinit var deviceInfoText: TextView
    // Single global progress bar (1.5): lives under the header, in
    // normal layout flow (never overlays content), all modes report
    // through CameraManager.progressFraction/progressText.
    private lateinit var progressContainer: LinearLayout
    private lateinit var progressBar: ProgressBar
    private lateinit var progressText: TextView
    private lateinit var importSummaryText: TextView
    private lateinit var reconnectButton: Button

    // Photos page
    private val dateChips = mutableMapOf<DateRange, Button>()
    private lateinit var photosColumn: LinearLayout
    private lateinit var photosChipScroll: HorizontalScrollView
    private lateinit var photosActionBar: LinearLayout
    private lateinit var photosSelectRow: LinearLayout
    private lateinit var photosImportRow: LinearLayout
    private lateinit var selectAllButton: Button
    private lateinit var clearSelectionButton: Button
    private lateinit var photoStatusText: TextView
    private lateinit var importButton: Button
    private lateinit var importAllButton: Button
    private lateinit var slideToggleButton: Button
    private var slideSelectMode = false
    // Slide-select drag state: range anchor..current is applied on top of
    // the selection snapshot taken at finger-down, so dragging back
    // un-applies and edge auto-scroll simply extends the current end.
    private var slideDragActive = false
    private var slideDragAnchor = -1
    private var slideDragTargetSelected = true
    private var slideDragBase: Set<Long> = emptySet()
    private var slideDragPointerId = MotionEvent.INVALID_POINTER_ID
    private var slideHandledDownTime = -1L
    private var slideLastX = 0f
    private var slideLastY = 0f
    private var slideDownX = 0f
    private var slideDownY = 0f
    private var slideDownEventTime = 0L
    private var slideDragMoved = false
    private var slideAutoScrollRunning = false
    private val slideAutoScrollRunnable = Runnable { slideAutoScrollStep() }
    private lateinit var photoAdapter: PhotoAdapter
    private val selectedHandles = mutableSetOf<Long>()

    // Recipes page
    private lateinit var recipePreview: ImageView
    private lateinit var recipeNameText: TextView
    private lateinit var recipeStatusText: TextView
    private lateinit var strengthSeek: SeekBar
    private lateinit var strengthLabel: TextView
    private lateinit var grainSeek: SeekBar
    private lateinit var grainLabel: TextView
    private lateinit var recipeAdapter: RecipeAdapter
    private lateinit var recipeChipScroll: HorizontalScrollView
    private lateinit var recipeActionRow: LinearLayout
    private lateinit var recipePickButton: Button
    private lateinit var recipeSampleButton: Button
    private lateinit var recipeExportButton: Button
    private val recipeSliderRows = mutableListOf<LinearLayout>()
    private val groupChips = mutableMapOf<String, Button>()
    private var currentGroup: String = RecipeLibrary.groups.first()
    private var currentRecipe: Recipe = RecipeLibrary.all.first()
    private var previewSource: Bitmap? = null // downscaled, for sticky preview
    private var pickedImageFile: File? = null // full-res copy of gallery pick; null = sample
    private var previewRenderToken = 0
    private val recipeThumbCache = mutableMapOf<String, Bitmap>()
    private var sampleThumbSource: Bitmap? = null

    // Responsive grids / panes (span counts adapt to width & rotation)
    private var photoGrid: RecyclerView? = null
    private var recipeGrid: RecyclerView? = null
    private var recipeContainer: LinearLayout? = null
    private var recipeLeftPane: LinearLayout? = null

    // Tether page
    private lateinit var tetherSwitch: Switch
    private lateinit var tetherStatusTextView: TextView
    private lateinit var ftpSwitch: Switch
    private lateinit var ftpStatusTextView: TextView
    private var syncingFtpSwitch = false
    private lateinit var tetherCountText: TextView
    private lateinit var importedAdapter: ImportedAdapter
    private var importedGrid: RecyclerView? = null
    private var syncingTetherSwitch = false

    // Log page
    private lateinit var logText: TextView
    private lateinit var logScroll: ScrollView

    private var pendingUsbDevice: UsbDevice? = null
    private var lastAutoUsbKey: String = ""
    private var lastAutoUsbMs: Long = 0
    private var lastStageForGrid: Stage? = null
    private var splashPlayer: MediaPlayer? = null
    private var usbReceiverRegistered = false
    @Volatile private var exportingRecipe = false
    private val connectDateChips = mutableMapOf<DateRange, Button>()
    private val renderExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "recipe-render").apply { isDaemon = true }
    }
    private val thumbExecutor = Executors.newFixedThreadPool(2) { r ->
        Thread(r, "recipe-thumb").apply { isDaemon = true }
    }
    private val usbPermissionReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            // Never crash in a receiver (HarmonyOS USB crash): log + toast.
            try {
                if (intent.action != ACTION_USB_PERMISSION) return
                val device: UsbDevice? = usbDeviceFrom(intent)
                val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                LogStore.append("[USB] 权限结果: granted=$granted device=${device?.deviceName}")
                val target = device ?: pendingUsbDevice
                pendingUsbDevice = null
                if (!granted || target == null) {
                    toast("未授予 USB 权限，无法连接相机。请重新点「连接 USB 相机」并在弹窗选允许")
                    return
                }
                // Receiver is exported for HarmonyOS/system delivery compat;
                // verify real permission so a spoofed broadcast cannot connect.
                val usbManager = getSystemService(Context.USB_SERVICE) as? UsbManager
                if (usbManager == null || !usbManager.hasPermission(target)) {
                    LogStore.append("[USB] 权限广播与系统状态不一致，忽略")
                    toast("USB 权限未生效，请重新点「连接 USB 相机」")
                    return
                }
                connectUsb(target)
            } catch (e: Throwable) {
                LogStore.append("[USB] 权限广播处理异常: ${e.javaClass.simpleName}: ${e.message}")
                toast("USB 权限处理失败，看日志页后重试")
            }
        }
    }

    private val usbDetachReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            try {
                if (intent.action == UsbManager.ACTION_USB_DEVICE_ATTACHED) {
                    handleUsbAttachIntent(intent)
                    return
                }
                if (intent.action != UsbManager.ACTION_USB_DEVICE_DETACHED) return
                val device = usbDeviceFrom(intent)
                LogStore.append("[USB] 设备已拔出: ${device?.deviceName ?: "?"}")
                if (pendingUsbDevice?.deviceName == device?.deviceName) pendingUsbDevice = null
                if (::manager.isInitialized && manager.isUsb && manager.isConnected) {
                    toast("USB 相机已断开")
                    manager.disconnect()
                }
            } catch (e: Throwable) {
                LogStore.append("[USB] 拔出广播处理异常: ${e.message}")
            }
        }
    }

    private fun usbDeviceFrom(intent: Intent): UsbDevice? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
        }
    } catch (e: Throwable) {
        LogStore.append("[USB] 读取广播设备失败: ${e.message}")
        null
    }

    private fun registerUsbReceivers() {
        if (usbReceiverRegistered) return
        try {
            val filter = IntentFilter().apply {
                addAction(ACTION_USB_PERMISSION)
                addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
                addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
            }
            // EXPORTED: the USB permission result is delivered by the system
            // via our PendingIntent; NOT_EXPORTED blocked it on some
            // HarmonyOS builds. Spoofing is guarded by hasPermission check.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(usbPermissionReceiver, filter, Context.RECEIVER_EXPORTED)
            } else {
                registerReceiver(usbPermissionReceiver, filter)
            }
            // Detach is a system broadcast; same receiver object pattern.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(usbDetachReceiver, filter, Context.RECEIVER_EXPORTED)
            } else {
                registerReceiver(usbDetachReceiver, filter)
            }
            usbReceiverRegistered = true
            LogStore.append("[USB] 权限/拔出广播已注册")
        } catch (e: Throwable) {
            LogStore.append("[USB] 注册广播失败: ${e.javaClass.simpleName}: ${e.message}")
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        CrashLog.install(applicationContext)
        super.onCreate(savedInstanceState)
        manager = CameraManager(applicationContext)
        brand = if (prefs.getString("brand", "NIKON") == "SONY") Brand.SONY else Brand.NIKON
        dateRange = DateRange.values().firstOrNull {
            it.name == prefs.getString("dateRange", DateRange.LATEST.name)
        } ?: DateRange.LATEST
        currentRecipe = RecipeLibrary.all.firstOrNull {
            it.id == prefs.getString("recipeId", "")
        } ?: RecipeLibrary.all.first()
        currentGroup = currentRecipe.group

        setContentView(buildRoot())
        manager.listener = { refreshFromManager() }
        LogStore.listener = { refreshLog() }
        LogStore.append("[App] 影调即传 Android 1.5 启动，品牌=${brand.displayName}，IP=${savedIp(brand)}，日期范围=${dateRange.label}")
        CrashLog.previous(applicationContext)?.let { crash ->
            LogStore.append("[上次崩溃] 以下为上次崩溃记录（清空日志可清除）：\n$crash")
            toast("检测到上次崩溃，详情在日志页，请把日志发给 Evelyn")
        }
        registerUsbReceivers()
        loadSamplePreview()
        refreshFromManager()
        refreshLog()
        requestOptionalPermissions()
        handleUsbAttachIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleUsbAttachIntent(intent)
    }

    override fun onDestroy() {
        stopSlideAutoScroll()
        slideDragActive = false
        if (usbReceiverRegistered) {
            try { unregisterReceiver(usbPermissionReceiver) } catch (_: Throwable) {}
            try { unregisterReceiver(usbDetachReceiver) } catch (_: Throwable) {}
            usbReceiverRegistered = false
        }
        releaseSplash()
        if (::manager.isInitialized) {
            manager.listener = null
            manager.shutdown() // camera disconnect + FTP server stop
        }
        LogStore.listener = null
        super.onDestroy()
    }

    /**
     * USB attach (manifest intent or foreground broadcast): Nikon /
     * Sony cameras auto-connect (1.5) — permission dialog still
     * shown by the system when needed. Tether (PTP + FTP) stays OFF:
     * plugging in never starts auto-import by itself.
     */
    private fun handleUsbAttachIntent(intent: Intent?) {
        try {
            if (intent?.action != UsbManager.ACTION_USB_DEVICE_ATTACHED) return
            val device = usbDeviceFrom(intent) ?: return
            LogStore.append(
                "[USB] 检测到 USB 设备插入: ${device.deviceName} " +
                    "vendor=0x${device.vendorId.toString(16)} ${device.productName ?: ""}"
            )
            val isCamera = device.vendorId == Brand.NIKON.usbVendorId ||
                device.vendorId == Brand.SONY.usbVendorId ||
                hasStillImageInterface(device)
            if (!isCamera) {
                LogStore.append("[USB] 非相机设备，不自动连接")
                return
            }
            val key = "${device.deviceName}:${device.vendorId}:${device.productId}"
            val now = System.currentTimeMillis()
            if (key == lastAutoUsbKey && now - lastAutoUsbMs < 5_000) return
            lastAutoUsbKey = key
            lastAutoUsbMs = now
            if (!::manager.isInitialized || manager.isBusy ||
                (manager.isConnected && manager.isUsb)
            ) {
                LogStore.append("[USB] 已连接/正在忙，不重复自动连接")
                return
            }
            toast("检测到 USB 相机，自动连接中…")
            LogStore.append("[USB] 自动连接 USB 相机（边拍边传保持关闭，需手动开启）")
            requestUsbPermissionOrConnect(device)
        } catch (e: Throwable) {
            LogStore.append("[USB] 插入意图处理异常: ${e.message}")
        }
    }

    /** Connect now if USB permission is held, else ask the system. */
    private fun requestUsbPermissionOrConnect(device: UsbDevice) {
        val usbManager = getSystemService(Context.USB_SERVICE) as? UsbManager
        if (usbManager == null) {
            toast("此设备不支持 USB 主机模式，请用无线连接")
            return
        }
        val hasPermission = try {
            usbManager.hasPermission(device)
        } catch (e: Throwable) {
            LogStore.append("[USB] hasPermission 异常: ${e.message}")
            false
        }
        if (hasPermission) {
            connectUsb(device)
            return
        }
        pendingUsbDevice = device
        registerUsbReceivers()
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val permissionIntent = PendingIntent.getBroadcast(
            this, 0,
            Intent(ACTION_USB_PERMISSION).setPackage(packageName),
            flags
        )
        LogStore.append("[USB] 请求 USB 权限: ${device.deviceName}（请在系统弹窗选允许）")
        toast("请在系统弹窗中允许 USB 访问")
        usbManager.requestPermission(device, permissionIntent)
    }

    private fun requestOptionalPermissions() {
        val needed = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.NEARBY_WIFI_DEVICES) != PackageManager.PERMISSION_GRANTED
        ) {
            needed.add(Manifest.permission.NEARBY_WIFI_DEVICES)
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
            checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED
        ) {
            needed.add(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        }
        if (needed.isNotEmpty()) {
            try {
                requestPermissions(needed.toTypedArray(), 2001)
            } catch (e: Throwable) {
                LogStore.append("[权限] 请求权限失败: ${e.message}（不影响连接相机）")
            }
        }
    }

    // ---------- layout construction ----------

    private fun buildRoot(): View {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Theme.background)
        }
        val narrow = resources.configuration.screenWidthDp < 600
        // Header
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(16), if (narrow) dp(10) else dp(14), dp(16), dp(6))
        }
        header.addView(TextView(this).apply {
            text = "影调即传"
            textSize = if (narrow) 20f else 22f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Theme.ink)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        header.addView(TextView(this).apply {
            text = "Nikon / Sony"
            textSize = 12f
            setTextColor(Theme.textSecondary)
        })
        root.addView(header)

        // Single global progress bar (all modes). In layout flow
        // under the header — it pushes content down instead of
        // covering it, and hides completely when idle.
        progressContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(2), dp(16), dp(6))
            visibility = View.GONE
        }
        progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 1000
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }
        progressText = bodyText("", 12f)
        progressText.maxLines = 2
        progressContainer.addView(progressBar)
        progressContainer.addView(progressText)
        root.addView(progressContainer)

        val content = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f
            )
        }
        pages.add(buildConnectPage())
        pages.add(buildPhotosPage())
        pages.add(buildRecipesPage())
        pages.add(buildTetherPage())
        pages.add(buildLogPage())
        pages.add(buildAboutPage())
        for (page in pages) content.addView(page)
        root.addView(content)

        // Bottom navigation
        val nav = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setBackgroundColor(Theme.card)
            setPadding(dp(8), dp(6), dp(8), dp(10))
        }
        val labels = listOf("连接", "照片", "云创", "边拍边传", "日志", "关于")
        for ((index, label) in labels.withIndex()) {
            val button = Button(this).apply {
                text = label
                textSize = when {
                    resources.configuration.screenWidthDp < 400 -> 12f
                    narrow -> 13f
                    else -> 14f
                }
                minHeight = dp(48)
                minWidth = 0
                setSingleLine(true)
                maxLines = 1
                includeFontPadding = false
                setPadding(0, dp(6), 0, dp(6))
                contentDescription = label
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    .apply { setMargins(dp(3), 0, dp(3), 0) }
                setOnClickListener { switchTab(index) }
            }
            tabButtons.add(button)
            nav.addView(button)
        }
        root.addView(nav)
        switchTab(0)
        // Splash animation overlay (assets/raw/splash_animation.mp4,
        // ~3s, no audio): plays in full, no skip, then main UI.
        val frame = FrameLayout(this)
        frame.addView(root)
        buildSplashOverlay()?.let { frame.addView(it) }
        return frame
    }

    /**
     * Startup animation: bundled video trimmed/compressed to ~3s
     * without audio. Plays to completion (taps are consumed, no
     * skip), aspect preserved (fit, letterboxed on black), and any
     * failure removes the overlay immediately (fallback to main UI).
     * A 6s safety timer guarantees the app can never get stuck here.
     */
    private fun buildSplashOverlay(): View? {
        return try {
            val overlay = FrameLayout(this).apply {
                // Seamless blue-white backdrop matching the splash video
                // gradient edges (no black bars / vertical strip).
                setBackgroundColor(Color.rgb(0xF2, 0xF7, 0xFD))
                isClickable = true
                isFocusable = true
                setOnTouchListener { _, _ -> true } // no skip
                layoutParams = FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT
                )
            }
            val surface = SurfaceView(this).apply {
                layoutParams = FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    Gravity.CENTER
                )
            }
            overlay.addView(surface)
            var finished = false
            fun finish() {
                if (finished) return
                finished = true
                releaseSplash()
                (overlay.parent as? ViewGroup)?.removeView(overlay)
                LogStore.append("[App] 启动动画结束，进入主界面")
            }
            val player = MediaPlayer()
            splashPlayer = player
            val landscape = resources.displayMetrics.widthPixels >
                resources.displayMetrics.heightPixels
            val afd = try {
                assets.openFd(
                    if (landscape) "raw/splash_animation_landscape.mp4"
                    else "raw/splash_animation.mp4"
                )
            } catch (_: Throwable) {
                assets.openFd("raw/splash_animation.mp4")
            }
            player.setDataSource(afd.fileDescriptor, afd.startOffset, afd.length)
            afd.close()
            player.setVolume(0f, 0f)
            player.setOnVideoSizeChangedListener { _, width, height ->
                if (width > 0 && height > 0) {
                    val screenW = resources.displayMetrics.widthPixels
                    val screenH = resources.displayMetrics.heightPixels
                    val scale = minOf(
                        screenW.toFloat() / width, screenH.toFloat() / height
                    )
                    surface.layoutParams = FrameLayout.LayoutParams(
                        (width * scale).toInt(), (height * scale).toInt(),
                        Gravity.CENTER
                    )
                }
            }
            player.setOnPreparedListener { it.start() }
            player.setOnCompletionListener { finish() }
            player.setOnErrorListener { _, what, extra ->
                LogStore.append("[App] 启动动画播放失败($what/$extra)，直接进入主界面")
                finish()
                true
            }
            surface.holder.addCallback(object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) {
                    try {
                        player.setSurface(holder.surface)
                        player.prepareAsync()
                    } catch (e: Throwable) {
                        LogStore.append("[App] 启动动画准备失败: ${e.message}，直接进入主界面")
                        finish()
                    }
                }
                override fun surfaceChanged(
                    holder: SurfaceHolder, format: Int, width: Int, height: Int
                ) {}
                override fun surfaceDestroyed(holder: SurfaceHolder) {}
            })
            mainHandler.postDelayed({ finish() }, 3_300)
            overlay
        } catch (e: Throwable) {
            LogStore.append("[App] 启动动画不可用: ${e.message}，直接进入主界面")
            null
        }
    }

    private fun releaseSplash() {
        try { splashPlayer?.release() } catch (_: Throwable) {}
        splashPlayer = null
    }

    private fun switchTab(index: Int) {
        currentTab = index
        pages.forEachIndexed { i, page -> page.visibility = if (i == index) View.VISIBLE else View.GONE }
        tabButtons.forEachIndexed { i, button ->
            styleChip(button, i == index)
        }
        if (index == 4) refreshLog()
    }

    private fun styleChip(button: Button, selected: Boolean) {
        button.background = roundedBackground(
            if (selected) Theme.accent else Theme.accentSoft, 18f, this
        )
        button.setTextColor(if (selected) Color.WHITE else Theme.accent)
    }

    /** Phone = smallest width < 600dp (tablets are >= 600dp either way round). */
    private fun isPhone(): Boolean {
        val config = resources.configuration
        val smallest = if (config.smallestScreenWidthDp > 0) {
            config.smallestScreenWidthDp
        } else {
            minOf(config.screenWidthDp, config.screenHeightDp)
        }
        return smallest in 1..599
    }

    private fun isPhonePortrait(): Boolean {
        val config = resources.configuration
        val portrait = config.orientation == Configuration.ORIENTATION_PORTRAIT ||
            (config.orientation == Configuration.ORIENTATION_UNDEFINED &&
                config.screenWidthDp < config.screenHeightDp)
        return isPhone() && portrait
    }

    /**
     * Filter chip with a fixed height and a guaranteed minimum width,
     * single-line: the label can never wrap into vertical text, however
     * narrow the phone or large the system font. Chips live in a
     * horizontal scroll row, so overflow scrolls sideways instead of
     * squeezing.
     */
    private fun chipButton(label: String, minWidthDp: Int, onClick: () -> Unit): Button =
        Button(this).apply {
            text = label
            textSize = 13f
            minHeight = dp(40)
            minWidth = dp(minWidthDp)
            setSingleLine(true)
            maxLines = 1
            ellipsize = null
            gravity = Gravity.CENTER
            includeFontPadding = false
            setPadding(dp(16), 0, dp(16), 0)
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, dp(44)
            ).apply { setMargins(dp(3), dp(4), dp(3), dp(4)) }
            setOnClickListener { onClick() }
        }

    /** Fixed-height (52dp) horizontal chip strip; content scrolls, never squeezes. */
    private fun chipScrollView(row: LinearLayout): HorizontalScrollView =
        HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            isFillViewport = false
            overScrollMode = View.OVER_SCROLL_IF_CONTENT_SCROLLS
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(52)
            )
            row.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
            addView(row)
        }

    private fun primaryButton(label: String, onClick: () -> Unit): Button =
        Button(this).apply {
            text = label
            textSize = 15f
            minHeight = dp(48)
            minWidth = 0
            setSingleLine(true)
            maxLines = 1
            includeFontPadding = false
            setTextColor(Color.WHITE)
            background = roundedBackground(Theme.accent, 14f, this@MainActivity)
            setPadding(dp(14), dp(10), dp(14), dp(10))
            setOnClickListener { onClick() }
        }

    private fun secondaryButton(label: String, onClick: () -> Unit): Button =
        Button(this).apply {
            text = label
            textSize = 14f
            minHeight = dp(48)
            minWidth = 0
            setSingleLine(true)
            maxLines = 1
            includeFontPadding = false
            setTextColor(Theme.accent)
            background = roundedBackground(Theme.accentSoft, 14f, this@MainActivity)
            setPadding(dp(12), dp(9), dp(12), dp(9))
            setOnClickListener { onClick() }
        }

    private fun sectionTitle(label: String): TextView = TextView(this).apply {
        text = label
        textSize = 15f
        typeface = Typeface.DEFAULT_BOLD
        setTextColor(Theme.ink)
        setPadding(0, dp(14), 0, dp(6))
    }

    private fun bodyText(label: String, size: Float = 13f): TextView = TextView(this).apply {
        text = label
        textSize = size
        setTextColor(Theme.textSecondary)
        setLineSpacing(0f, 1.25f)
    }

    private fun card(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = roundedBackground(Theme.card, 16f, this@MainActivity)
        setPadding(dp(16), dp(12), dp(16), dp(14))
        layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { setMargins(0, dp(6), 0, dp(6)) }
    }

    private fun buildConnectPage(): View {
        val scroll = ScrollView(this)
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            val pad = if (resources.configuration.screenWidthDp < 600) dp(12) else dp(16)
            setPadding(pad, dp(4), pad, dp(24))
            if (isLargeScreen()) {
                layoutParams = FrameLayout.LayoutParams(dp(760), ViewGroup.LayoutParams.WRAP_CONTENT)
                    .apply { gravity = Gravity.CENTER_HORIZONTAL }
            }
        }
        scroll.addView(column)

        column.addView(sectionTitle("相机品牌"))
        val brandRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        brandNikonButton = Button(this).apply {
            text = "尼康 Nikon"
            minHeight = dp(48)
            minWidth = 0
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                .apply { setMargins(0, 0, dp(6), 0) }
            setOnClickListener { selectBrand(Brand.NIKON) }
        }
        brandSonyButton = Button(this).apply {
            text = "索尼 Sony"
            minHeight = dp(48)
            minWidth = 0
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                .apply { setMargins(dp(6), 0, 0, 0) }
            setOnClickListener { selectBrand(Brand.SONY) }
        }
        brandRow.addView(brandNikonButton)
        brandRow.addView(brandSonyButton)
        column.addView(brandRow)

        column.addView(sectionTitle("照片日期范围"))
        column.addView(bodyText("按拍摄日分组：最近 = 最新拍摄日，其次 = 最近三个拍摄日，全部 = 不限。默认「最近」，连接更快；已连接时切换会自动重扫。"))
        val connectChipRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        for (range in DateRange.values()) {
            val chip = chipButton(range.label, 72) { selectDateRange(range) }
            connectDateChips[range] = chip
            connectChipRow.addView(chip)
        }
        column.addView(chipScrollView(connectChipRow))

        column.addView(sectionTitle("无线连接（PTP/IP）"))
        column.addView(bodyText("先在相机上开启 Wi-Fi，再到手机系统设置里加入相机热点（提示无互联网时选保持连接），然后回来点连接。尼康默认 192.168.1.1，索尼默认 192.168.122.1，端口 15740。"))
        val ipRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(8), 0, dp(8))
        }
        ipRow.addView(TextView(this).apply {
            text = "相机 IP"
            textSize = 14f
            setTextColor(Theme.ink)
            setPadding(0, 0, dp(10), 0)
        })
        ipEdit = EditText(this).apply {
            setText(savedIp(brand))
            minHeight = dp(48)
            contentDescription = "相机 IP 地址"
            textSize = 15f
            setTextColor(Theme.ink)
            background = roundedBackground(Theme.card, 10f, this@MainActivity)
            setPadding(dp(12), dp(9), dp(12), dp(9))
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        ipRow.addView(ipEdit)
        column.addView(ipRow)
        // Sony access authentication (访问身份验证信息): A7M5-class
        // bodies keep it fixed on; PTP/IP then lives inside an SSH
        // tunnel and direct 15740 times out. 1.5 builds the tunnel
        // (pure-Kotlin SSH): fingerprint verified before password.
        sonyAuthSection = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = if (brand == Brand.SONY) View.VISIBLE else View.GONE
        }
        sonyAuthSection.addView(sectionTitle("索尼访问身份验证信息（A7M5 等新机型）"))
        sonyAuthSection.addView(bodyText("A7M5 等新机型「访问认证」固定开启、无法关闭：无线 PTP/IP（15740）只在 SSH 隧道内，直连超时属正常，不是 IP 填错。在相机 MENU→网络→网络选项→访问身份验证信息（部分机型叫「访问认证信息」）查看用户名/密码/指纹，填到下面并保存（只存本机，不写日志）。1.5 已内置 SSH 隧道：先核对主机指纹、验签名，通过后才发送密码，再把命令/事件双通道转发到相机 localhost:15740。较旧机型也可关「访问认证」或开「不配对连接」后直连。指纹注意大小写逐字抄；本版无离线 OCR 库，拍照识别未实现，可用下方「粘贴文本自动填写」或手动输入。"))
        fun authField(label: String, hint: String, password: Boolean): EditText {
            val narrow = resources.configuration.screenWidthDp < 420
            val row = LinearLayout(this).apply {
                orientation = if (narrow) LinearLayout.VERTICAL else LinearLayout.HORIZONTAL
                gravity = if (narrow) Gravity.START else Gravity.CENTER_VERTICAL
                setPadding(0, dp(6), 0, 0)
            }
            row.addView(TextView(this).apply {
                text = label
                textSize = 14f
                setTextColor(Theme.ink)
                setPadding(0, 0, dp(10), 0)
            })
            val edit = EditText(this).apply {
                this.hint = hint
                minHeight = dp(48)
                contentDescription = label
                textSize = 15f
                setTextColor(Theme.ink)
                background = roundedBackground(Theme.card, 10f, this@MainActivity)
                setPadding(dp(12), dp(9), dp(12), dp(9))
                inputType = if (password) {
                    InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
                } else {
                    InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
                }
                layoutParams = if (narrow) {
                    LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT
                    )
                } else {
                    LinearLayout.LayoutParams(
                        0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f
                    )
                }
            }
            row.addView(edit)
            sonyAuthSection.addView(row)
            return edit
        }
        sonyUserEdit = authField("用户名", "相机显示的用户名", password = false).apply {
            setText(prefs.getString("sonyAccessUser", "") ?: "")
        }
        sonyPasswordEdit = authField("密码", "相机显示的密码（8–16 位）", password = true).apply {
            setText(prefs.getString("sonyAccessPassword", "") ?: "")
        }
        sonyFingerprintEdit = authField(
            "指纹", "SHA256 指纹（相机显示，逐字抄注意大小写）", password = false
        ).apply {
            setText(prefs.getString("sonyAccessFingerprint", "") ?: "")
        }
        val pasteAuthButton = secondaryButton("粘贴文本自动填写（无照片 OCR）") {
            pasteSonyAuthFromClipboard()
        }
        pasteAuthButton.layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { setMargins(0, dp(8), 0, 0) }
        sonyAuthSection.addView(pasteAuthButton)
        val saveAuthButton = secondaryButton("保存访问身份验证信息") {
            saveSonyAuth()
            toast("已保存到本机（不会写进日志）")
        }
        saveAuthButton.layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { setMargins(0, dp(8), 0, 0) }
        sonyAuthSection.addView(saveAuthButton)
        column.addView(sonyAuthSection)
        column.addView(primaryButton("无线连接相机") {
            val ip = ipEdit.text.toString().trim().ifEmpty { brand.defaultIp }
            if (!isValidHost(ip)) {
                toast("IP 地址格式不对：$ip（例如 192.168.1.1）")
                return@primaryButton
            }
            prefs.edit()
                .putString("brand", brand.name)
                .putString("ip_${brand.name}", ip)
                .apply()
            saveSonyAuth()
            val (accessUser, accessPassword, accessFingerprint) = sonyAuth()
            manager.connectWireless(
                brand, ip, dateRange,
                accessUsername = accessUser, accessPassword = accessPassword,
                accessFingerprint = accessFingerprint
            )
            switchTab(1)
        })
        val row2 = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, dp(8), 0, 0)
        }
        reconnectButton = secondaryButton("重新连接") {
            if (manager.isUsb) {
                manager.reconnect(dateRange)
            } else {
                // Use the brand/IP currently shown, not a stale last-used pair.
                val ip = ipEdit.text.toString().trim().ifEmpty { brand.defaultIp }
                if (!isValidHost(ip)) toast("IP 地址格式不对：$ip")
                else {
                    saveSonyAuth()
                    val (accessUser, accessPassword, accessFingerprint) = sonyAuth()
                    manager.connectWireless(
                        brand, ip, dateRange,
                        accessUsername = accessUser, accessPassword = accessPassword,
                        accessFingerprint = accessFingerprint
                    )
                }
            }
        }
        reconnectButton.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            .apply { setMargins(0, 0, dp(6), 0) }
        val disconnectButton = secondaryButton("断开") { manager.disconnect() }
        disconnectButton.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            .apply { setMargins(dp(6), 0, 0, 0) }
        row2.addView(reconnectButton)
        row2.addView(disconnectButton)
        column.addView(row2)

        column.addView(sectionTitle("USB 有线连接（PTP）"))
        column.addView(bodyText("用数据线连接相机与手机（可能需要 OTG 转接），相机开机并设为 PTP/相机控制模式。批量导入优先用有线。无线与有线不要同时连。"))
        val usbButton = primaryButton("连接 USB 相机") { startUsbConnect() }
        usbButton.layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { setMargins(0, dp(8), 0, 0) }
        column.addView(usbButton)

        column.addView(sectionTitle("连接状态"))
        val statusCard = card()
        cameraTitleText = TextView(this).apply {
            textSize = 18f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Theme.ink)
        }
        deviceInfoText = bodyText("")
        stageText = TextView(this).apply {
            textSize = 15f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Theme.accent)
            setPadding(0, dp(6), 0, 0)
        }
        stageDetailText = bodyText("")
        importSummaryText = bodyText("")
        statusCard.addView(cameraTitleText)
        statusCard.addView(deviceInfoText)
        statusCard.addView(stageText)
        statusCard.addView(stageDetailText)
        statusCard.addView(importSummaryText)
        column.addView(statusCard)

        column.addView(bodyText("阶段：连接 → 握手 → 打开会话 → 读取文件列表 → 已就绪。照片保存在系统相册 Pictures/影调即传。删除相机照片需在照片页长按并二次确认，绝不会自动删除。相机息屏会关 Wi-Fi：尼康可把自定义设定 c3 待机定时器设为「无限」（费电，传完改回）。"))
        val aboutButton = secondaryButton("关于 · 由 bo&Evelyn 制作") { switchTab(5) }
        aboutButton.layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { setMargins(0, dp(14), 0, 0) }
        column.addView(aboutButton)
        return scroll
    }

    private fun buildPhotosPage(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(4), dp(12), dp(8))
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
        }
        photosColumn = column
        // Date filter chips: fixed-height horizontal scroll strip.
        // Each chip keeps its full label width (min 72dp, single line),
        // so 最近/其次/全部 can never collapse into vertical text.
        val chipRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        for (range in DateRange.values()) {
            val chip = chipButton(range.label, 72) { selectDateRange(range) }
            dateChips[range] = chip
            chipRow.addView(chip)
        }
        photosChipScroll = chipScrollView(chipRow)
        column.addView(photosChipScroll)

        photoStatusText = bodyText("未连接相机")
        photoStatusText.maxLines = 2
        photoStatusText.ellipsize = android.text.TextUtils.TruncateAt.END
        photoStatusText.setPadding(dp(4), dp(6), dp(4), dp(4))
        column.addView(photoStatusText)

        // Photo toolbar: 选择 / 全选 / 清空 + 全部导入 / 导入所选.
        // Every button is a full 52dp-tall weighted hit area with
        // spacing between neighbours (applyPhotosLayout assigns the
        // exact params): phone portrait = two 52dp rows in a bottom
        // bar below the grid, tablet / landscape = one 52dp row above
        // the grid. No button is ever squeezed into a narrow column.
        photosSelectRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
        }
        slideToggleButton = secondaryButton("选择") {
            setSlideSelectMode(!slideSelectMode)
        }
        selectAllButton = secondaryButton("全选") {
            selectedHandles.clear()
            selectedHandles.addAll(manager.files.map { it.handle })
            photoAdapter.notifyDataSetChanged()
            refreshFromManager()
        }
        clearSelectionButton = secondaryButton("清空") {
            selectedHandles.clear()
            photoAdapter.notifyDataSetChanged()
            refreshFromManager()
        }
        photosSelectRow.addView(slideToggleButton)
        photosSelectRow.addView(selectAllButton)
        photosSelectRow.addView(clearSelectionButton)
        photosImportRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
        }
        importAllButton = secondaryButton("全部导入") {
            importWithLedgerCheck(manager.files, "没有可导入的照片，先连接相机")
        }
        importButton = primaryButton("导入所选") {
            val items = manager.files.filter { selectedHandles.contains(it.handle) }
            importWithLedgerCheck(items, "先勾选要导入的照片")
        }
        photosImportRow.addView(importAllButton)
        photosImportRow.addView(importButton)
        for (button in listOf(
            slideToggleButton, selectAllButton, clearSelectionButton,
            importAllButton, importButton
        )) {
            // Full hit area: at least 52dp tall, label centred, no
            // vertical padding eating into the touch target.
            button.minHeight = dp(52)
            button.minimumHeight = dp(52)
            button.gravity = Gravity.CENTER
            button.setPadding(dp(8), 0, dp(8), 0)
        }
        styleSlideToggle()
        photosActionBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
        }
        photosActionBar.addView(photosSelectRow)
        photosActionBar.addView(photosImportRow)
        column.addView(photosActionBar)

        photoAdapter = PhotoAdapter(
            manager = manager,
            selected = selectedHandles,
            onToggleSelect = { item ->
                if (!selectedHandles.remove(item.handle)) selectedHandles.add(item.handle)
                photoAdapter.refreshItem(item)
                refreshFromManager()
            },
            onPreview = { item -> showPreview(item) },
            onLongPress = { item -> showPhotoMenu(item) }
        )
        val grid = RecyclerView(this).apply {
            layoutManager = GridLayoutManager(this@MainActivity, gridColumns(118))
            adapter = photoAdapter
            // Fully scrollable between the chips and the import bar;
            // bottom padding lets the last row clear the bar.
            setPadding(0, dp(4), 0, dp(12))
            clipToPadding = false
            overScrollMode = View.OVER_SCROLL_IF_CONTENT_SCROLLS
            isVerticalScrollBarEnabled = true
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f
            ).apply { setMargins(0, dp(8), 0, 0) }
        }
        grid.addOnItemTouchListener(slideSelectTouchListener)
        photoGrid = grid
        column.addView(grid)
        column.addView(bodyText("点「选择」后按住滑动连选，滑到上/下边缘自动滚动 · 单击勾选 · 双击放大 · 长按菜单").apply {
            maxLines = 2
            setPadding(dp(4), dp(4), dp(4), 0)
        })
        applyPhotosLayout()
        return column
    }

    /**
     * Photo toolbar layout. Phone portrait: two 52dp rows in a bottom
     * bar below the grid (选择|全选|清空, then 全部导入|导入所选).
     * Tablet / landscape: one 52dp row above the grid with all five
     * buttons weighted across the full width. Either way every button
     * is exactly 52dp tall, fills its weighted slot (full hit area),
     * and neighbours are separated by 8dp of spacing. Re-applied on
     * rotation.
     */
    private fun applyPhotosLayout() {
        if (!::photosColumn.isInitialized || !::photosActionBar.isInitialized) return
        val column = photosColumn
        val bar = photosActionBar
        fun toolbarParams(weight: Float, leftDp: Int, rightDp: Int) =
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, weight)
                .apply { setMargins(dp(leftDp), 0, dp(rightDp), 0) }
        // 选择 / 全选 / 清空 share their row equally; 全部导入 /
        // 导入所选(n) get a little more room for the longer labels.
        slideToggleButton.layoutParams = toolbarParams(1f, 0, 4)
        selectAllButton.layoutParams = toolbarParams(1f, 4, 4)
        clearSelectionButton.layoutParams = toolbarParams(1f, 4, 0)
        importAllButton.layoutParams = toolbarParams(1f, 0, 4)
        importButton.layoutParams = toolbarParams(1.25f, 4, 0)
        for (button in listOf(
            slideToggleButton, selectAllButton, clearSelectionButton,
            importAllButton
        )) button.textSize = 15f
        importButton.textSize = 16f
        if (isPhonePortrait()) {
            bar.orientation = LinearLayout.VERTICAL
            bar.setPadding(0, dp(6), 0, dp(2))
            bar.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { setMargins(0, dp(4), 0, 0) }
            photosSelectRow.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(52)
            )
            photosImportRow.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(52)
            ).apply { setMargins(0, dp(8), 0, 0) }
            // Bottom bar: last child, below grid + hint.
            column.removeView(bar)
            column.addView(bar)
        } else {
            bar.orientation = LinearLayout.HORIZONTAL
            bar.setPadding(0, dp(2), 0, dp(2))
            bar.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(56)
            )
            // Select trio vs import pair, split by an 8dp gap.
            photosSelectRow.layoutParams = LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.MATCH_PARENT, 3f
            ).apply { setMargins(0, 0, dp(4), 0) }
            photosImportRow.layoutParams = LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.MATCH_PARENT, 2.6f
            ).apply { setMargins(dp(4), 0, 0, 0) }
            // Original position: after chips + status, above the grid.
            column.removeView(bar)
            column.addView(bar, 2)
        }
    }

    /** Shared 导入所选 / 全部导入 path, incl. the already-imported dialog. */
    private fun importWithLedgerCheck(items: List<CameraFileItem>, emptyMessage: String) {
        if (items.isEmpty()) {
            toast(emptyMessage)
            return
        }
        val already = items.count { ImportLedger.isImported(this, it) }
        if (already == 0) {
            manager.importItems(items)
        } else {
            AlertDialog.Builder(this)
                .setTitle("有 $already 张已导入过")
                .setMessage("这 ${items.size} 张里有 $already 张之前已导入。跳过已导入的，还是全部重新导入？")
                .setPositiveButton("全部重新导入") { _, _ ->
                    manager.importItems(items, force = true)
                }
                .setNegativeButton("跳过已导入") { _, _ -> manager.importItems(items) }
                .setNeutralButton("取消", null)
                .show()
        }
    }

    // ---- Slide-select (选择 mode) with edge auto-scroll ----

    private fun setSlideSelectMode(on: Boolean) {
        slideSelectMode = on
        if (!on) {
            stopSlideAutoScroll()
            slideDragActive = false
            slideDragAnchor = -1
        }
        styleSlideToggle()
        if (on) toast("滑动选择已开：按住照片滑动连选，滑到上/下边缘会自动滚动")
        refreshFromManager()
    }

    private fun styleSlideToggle() {
        if (!::slideToggleButton.isInitialized) return
        slideToggleButton.text = if (slideSelectMode) "选择中" else "选择"
        slideToggleButton.background = roundedBackground(
            if (slideSelectMode) Theme.accent else Theme.accentSoft, 14f, this
        )
        slideToggleButton.setTextColor(if (slideSelectMode) Color.WHITE else Theme.accent)
        slideToggleButton.contentDescription =
            if (slideSelectMode) "滑动选择已开，点按关闭" else "开启滑动选择"
    }

    /**
     * In 选择 mode the grid must not steal the drag for scrolling
     * (that was the "cannot reach photos below" bug): we intercept
     * the whole gesture, select the anchor..finger range as it moves,
     * and auto-scroll when the finger sits near the top/bottom edge
     * so the range keeps extending under a stationary finger.
     * Outside 选择 mode this listener never intercepts, so normal
     * scroll / tap / double-tap / long-press are untouched.
     */
    private val slideSelectTouchListener = object : RecyclerView.OnItemTouchListener {
        override fun onInterceptTouchEvent(rv: RecyclerView, e: MotionEvent): Boolean {
            if (!slideSelectMode) return false
            return handleSlideTouch(rv, e)
        }

        override fun onTouchEvent(rv: RecyclerView, e: MotionEvent) {
            if (slideSelectMode) handleSlideTouch(rv, e)
        }

        override fun onRequestDisallowInterceptTouchEvent(disallowIntercept: Boolean) {}
    }

    private fun handleSlideTouch(rv: RecyclerView, e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                // Intercepting DOWN can re-deliver it via onTouchEvent;
                // never start the same gesture twice (it would flip
                // the select/deselect target).
                if (e.downTime == slideHandledDownTime) return slideDragActive
                slideHandledDownTime = e.downTime
                slideDragPointerId = e.getPointerId(0)
                slideLastX = e.x
                slideLastY = e.y
                slideDownX = e.x
                slideDownY = e.y
                slideDownEventTime = e.eventTime
                slideDragMoved = false
                val pos = slidePositionUnder(rv, e.x, e.y)
                if (pos == RecyclerView.NO_POSITION) {
                    // Finger down on empty grid area: leave scrolling
                    // to the RecyclerView as usual.
                    slideDragActive = false
                    slideDragAnchor = -1
                    return false
                }
                slideDragActive = true
                slideDragAnchor = pos
                slideDragBase = selectedHandles.toSet()
                slideDragTargetSelected =
                    photoAdapter.items[pos].handle !in slideDragBase
                rv.parent?.requestDisallowInterceptTouchEvent(true)
                applySlideRange(pos)
                ensureSlideAutoScroll()
                return true
            }
            MotionEvent.ACTION_MOVE -> {
                if (!slideDragActive) return false
                val index = e.findPointerIndex(slideDragPointerId)
                if (index >= 0) {
                    slideLastX = e.getX(index)
                    slideLastY = e.getY(index)
                }
                if (kotlin.math.abs(slideLastX - slideDownX) > dp(10) ||
                    kotlin.math.abs(slideLastY - slideDownY) > dp(10)
                ) slideDragMoved = true
                val pos = slidePositionUnder(rv, slideLastX, slideLastY)
                if (pos != RecyclerView.NO_POSITION) applySlideRange(pos)
                ensureSlideAutoScroll()
                return true
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                val wasActive = slideDragActive
                stopSlideAutoScroll()
                slideDragActive = false
                slideDragAnchor = -1
                slideDragPointerId = MotionEvent.INVALID_POINTER_ID
                if (wasActive) refreshFromManager()
                return wasActive
            }
            else -> return slideDragActive
        }
    }

    /** Adapter position under the finger, clamped inside the grid. */
    private fun slidePositionUnder(rv: RecyclerView, x: Float, y: Float): Int {
        if (rv.width <= 0 || rv.height <= 0) return RecyclerView.NO_POSITION
        val clampedX = x.coerceIn(1f, (rv.width - 1).toFloat())
        val clampedY = y.coerceIn(dp(2).toFloat(), (rv.height - dp(2)).toFloat())
        val child = rv.findChildViewUnder(clampedX, clampedY)
            ?: return RecyclerView.NO_POSITION
        val pos = rv.getChildAdapterPosition(child)
        return if (pos in photoAdapter.items.indices) pos else RecyclerView.NO_POSITION
    }

    /**
     * Selection = snapshot at finger-down with anchor..current forced
     * to the drag target state. Dragging back shrinks the range;
     * auto-scroll moving new rows under the finger extends it.
     * Only rows whose state actually changed are rebound.
     */
    private fun applySlideRange(currentPos: Int) {
        if (slideDragAnchor < 0 || photoAdapter.items.isEmpty()) return
        val lo = minOf(slideDragAnchor, currentPos)
        val hi = maxOf(slideDragAnchor, currentPos)
        val next = slideDragBase.toMutableSet()
        for (i in lo..hi) {
            val handle = photoAdapter.items[i].handle
            if (slideDragTargetSelected) next.add(handle) else next.remove(handle)
        }
        if (next == selectedHandles) return
        val changed = photoAdapter.items.indices.filter { i ->
            val handle = photoAdapter.items[i].handle
            (handle in next) != (handle in selectedHandles)
        }
        selectedHandles.clear()
        selectedHandles.addAll(next)
        // Rebind changed rows near the viewport (incl. RecyclerView's
        // small view cache just off-screen); far-off rows bind with
        // the correct state when scrolled into view, so a fast
        // auto-scroll does not queue hundreds of rebinds.
        val layoutManager = photoGrid?.layoutManager as? GridLayoutManager
        val first = layoutManager?.findFirstVisibleItemPosition() ?: 0
        val last = layoutManager?.findLastVisibleItemPosition()
            ?: photoAdapter.items.lastIndex
        val buffer = (layoutManager?.spanCount ?: 3) * 3
        for (i in changed) {
            if (i in (first - buffer)..(last + buffer)) {
                photoAdapter.notifyItemChanged(i)
            }
        }
        // Lightweight UI update only: refreshFromManager() per move /
        // auto-scroll frame would rebuild handle sets for big cards.
        if (::importButton.isInitialized) {
            importButton.text = "导入所选 (${selectedHandles.size})"
            importButton.isEnabled = !manager.isBusy && selectedHandles.isNotEmpty()
            importButton.alpha = if (importButton.isEnabled) 1f else 0.5f
        }
        if (::photoStatusText.isInitialized) {
            photoStatusText.text =
                "滑动选择中：已选 ${selectedHandles.size} 张（共 ${photoAdapter.items.size} 张），" +
                    "滑到上/下边缘自动滚动，松手结束。"
        }
    }

    /**
     * Edge auto-scroll velocity in px/frame: 0 outside the 72dp edge
     * zones, ramping up the closer the finger is to (or beyond) the
     * edge, so a stationary finger at the bottom keeps revealing and
     * selecting rows below.
     */
    private fun slideEdgeVelocityPx(rv: RecyclerView): Int {
        if (rv.height <= 0) return 0
        val edge = dp(72).toFloat()
        val penetration = when {
            slideLastY < edge -> (edge - slideLastY) / edge
            slideLastY > rv.height - edge -> (slideLastY - (rv.height - edge)) / edge
            else -> return 0
        }.coerceIn(0f, 1f)
        val speedDp = 3f + 12f * penetration
        val speedPx = (speedDp * resources.displayMetrics.density).toInt().coerceAtLeast(1)
        return if (slideLastY < edge) -speedPx else speedPx
    }

    private fun ensureSlideAutoScroll() {
        if (slideAutoScrollRunning || !slideDragActive) return
        val grid = photoGrid ?: return
        if (slideEdgeVelocityPx(grid) == 0) return
        slideAutoScrollRunning = true
        mainHandler.postDelayed(slideAutoScrollRunnable, 16)
    }

    private fun stopSlideAutoScroll() {
        slideAutoScrollRunning = false
        mainHandler.removeCallbacks(slideAutoScrollRunnable)
    }

    private fun slideAutoScrollStep() {
        val grid = photoGrid
        if (grid == null || !slideSelectMode || !slideDragActive) {
            slideAutoScrollRunning = false
            return
        }
        // A plain tap on an edge row must not scroll/select extras:
        // auto-scroll starts once the finger has actually dragged,
        // or after a deliberate ~280ms hold at the edge.
        if (!slideDragMoved &&
            android.os.SystemClock.uptimeMillis() - slideDownEventTime < 280
        ) {
            mainHandler.postDelayed(slideAutoScrollRunnable, 50)
            return
        }
        val dy = slideEdgeVelocityPx(grid)
        if (dy == 0 || !grid.canScrollVertically(if (dy > 0) 1 else -1)) {
            // Finger left the edge zone, or the list end is reached:
            // stop until the next MOVE re-arms it.
            slideAutoScrollRunning = false
            return
        }
        grid.scrollBy(0, dy)
        // Selection continues under the (possibly stationary) finger
        // as new rows scroll into place beneath it.
        val pos = slidePositionUnder(grid, slideLastX, slideLastY)
        if (pos != RecyclerView.NO_POSITION) applySlideRange(pos)
        mainHandler.postDelayed(slideAutoScrollRunnable, 16)
    }

    /** Adaptive column count: ~[minCellDp] per cell, clamped for phone→tablet. */
    private fun gridColumns(minCellDp: Int): Int {
        val widthDp = resources.configuration.screenWidthDp
        return (widthDp / minCellDp).coerceIn(2, 8)
    }

    private fun isLargeScreen(): Boolean =
        resources.configuration.screenWidthDp >= 720

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        // Activity handles rotation itself (configChanges in manifest):
        // just re-flow grids and the 云创 two-pane arrangement.
        (photoGrid?.layoutManager as? GridLayoutManager)?.spanCount = gridColumns(118)
        (recipeGrid?.layoutManager as? GridLayoutManager)?.spanCount = gridColumns(108)
        (importedGrid?.layoutManager as? GridLayoutManager)?.spanCount = gridColumns(118)
        applyPhotosLayout()
        applyRecipePaneLayout()
    }

    private fun applyRecipePaneLayout() {
        val container = recipeContainer ?: return
        val left = recipeLeftPane ?: return
        val grid = recipeGrid ?: return
        val phonePortrait = isPhonePortrait()
        if (::recipePreview.isInitialized) {
            val heightDp = resources.configuration.screenHeightDp
            val previewDp = when {
                isLargeScreen() && !isPhone() -> {
                    // Tablet (either orientation): unchanged.
                    (heightDp * 0.42).toInt().coerceIn(240, 420)
                }
                phonePortrait -> {
                    // Phone portrait: preview ~20% of screen height.
                    // With the compact controls below this always
                    // leaves the style grid a proper, fully scrollable
                    // area (>= ~2 rows on a 640dp-tall phone, more on
                    // taller ones) instead of a squeezed strip. The
                    // preview sits in normal layout flow above the
                    // controls/grid -- it never overlays either.
                    (heightDp * 0.20).toInt().coerceIn(116, 168)
                }
                else -> {
                    // Phone landscape / small window: two-pane beside
                    // the grid, preview capped to the short height.
                    (heightDp * 0.38).toInt().coerceIn(120, 200)
                }
            }
            recipePreview.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(previewDp)
            )
        }
        // Compact controls on phone portrait only; every value is
        // restored to the original on tablet / landscape.
        if (::recipeNameText.isInitialized) {
            recipeNameText.textSize = if (phonePortrait) 15f else 16f
            recipeNameText.setPadding(dp(4), if (phonePortrait) dp(5) else dp(8), dp(4), 0)
        }
        if (::recipeStatusText.isInitialized) {
            recipeStatusText.textSize = if (phonePortrait) 12f else 13f
            recipeStatusText.maxLines = 2
        }
        for (row in recipeSliderRows) {
            row.minimumHeight = if (phonePortrait) dp(40) else dp(48)
        }
        if (::strengthLabel.isInitialized) {
            strengthLabel.layoutParams = LinearLayout.LayoutParams(
                dp(if (phonePortrait) 64 else 76),
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }
        if (::grainLabel.isInitialized) {
            grainLabel.layoutParams = LinearLayout.LayoutParams(
                dp(if (phonePortrait) 64 else 76),
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }
        if (::recipeActionRow.isInitialized) {
            recipeActionRow.setPadding(
                0, if (phonePortrait) dp(3) else dp(6),
                0, if (phonePortrait) dp(3) else dp(6)
            )
            val buttonHeight = if (phonePortrait) dp(44)
                else ViewGroup.LayoutParams.WRAP_CONTENT
            recipePickButton.textSize = if (phonePortrait) 13f else 14f
            recipePickButton.setPadding(
                if (phonePortrait) dp(6) else dp(12), dp(9),
                if (phonePortrait) dp(6) else dp(12), dp(9)
            )
            recipePickButton.layoutParams = LinearLayout.LayoutParams(
                0, buttonHeight, if (phonePortrait) 1.3f else 1f
            ).apply { setMargins(0, 0, dp(6), 0) }
            recipeSampleButton.textSize = if (phonePortrait) 13f else 14f
            recipeSampleButton.setPadding(
                if (phonePortrait) dp(6) else dp(12), dp(9),
                if (phonePortrait) dp(6) else dp(12), dp(9)
            )
            recipeSampleButton.layoutParams = if (phonePortrait) {
                LinearLayout.LayoutParams(0, buttonHeight, 0.7f)
                    .apply { setMargins(0, 0, dp(6), 0) }
            } else {
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT
                ).apply { setMargins(0, 0, dp(6), 0) }
            }
            recipeExportButton.textSize = if (phonePortrait) 13f else 15f
            recipeExportButton.setPadding(
                if (phonePortrait) dp(6) else dp(14), dp(10),
                if (phonePortrait) dp(6) else dp(14), dp(10)
            )
            recipeExportButton.layoutParams = LinearLayout.LayoutParams(
                0, buttonHeight, 1f
            )
        }
        if (::recipeChipScroll.isInitialized) {
            recipeChipScroll.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                dp(if (phonePortrait) 48 else 52)
            )
            for (chip in groupChips.values) {
                val params = chip.layoutParams as? LinearLayout.LayoutParams
                    ?: continue
                params.height = dp(if (phonePortrait) 40 else 44)
                chip.layoutParams = params
            }
        }
        if (isLargeScreen()) {
            // Tablet / landscape: preview+controls left, style grid right.
            container.orientation = LinearLayout.HORIZONTAL
            left.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
            grid.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1.15f)
                .apply { setMargins(dp(10), 0, 0, 0) }
        } else {
            // Phone portrait: preview + controls stacked in flow,
            // style grid takes ALL remaining height (weight 1) and
            // scrolls internally -- every style stays reachable and
            // tappable, nothing is covered by the preview.
            container.orientation = LinearLayout.VERTICAL
            left.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
            )
            grid.layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f
            ).apply { setMargins(0, dp(4), 0, 0) }
        }
    }

    private fun buildRecipesPage(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(4), dp(12), dp(8))
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
        }
        // Left pane: sticky preview + controls. On large screens it sits
        // beside the style grid (two-pane); on phones it stacks above it.
        val leftPane = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        // Sticky preview: fixed above the scrolling preset grid.
        recipePreview = ImageView(this).apply {
            // FIT_CENTER: aspect always preserved, never squeezed.
            // Height is set responsively in applyRecipePaneLayout():
            // a fixed 240dp + stacked controls left the style grid a
            // ~20dp strip on phones.
            scaleType = ImageView.ScaleType.FIT_CENTER
            contentDescription = "云创预览"
            setBackgroundColor(Theme.accentSoft)
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(200)
            )
        }
        leftPane.addView(recipePreview)
        recipeNameText = TextView(this).apply {
            textSize = 16f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Theme.ink)
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            includeFontPadding = false
            setPadding(dp(4), dp(8), dp(4), 0)
        }
        leftPane.addView(recipeNameText)
        recipeStatusText = bodyText("99 款内置风格，点一下套用，拖强度与颗粒，导出到相册。非官方 NP3/LUT 文件，原图不动。")
        recipeStatusText.maxLines = 2
        recipeStatusText.ellipsize = android.text.TextUtils.TruncateAt.END
        recipeStatusText.setPadding(dp(4), dp(2), dp(4), dp(2))
        leftPane.addView(recipeStatusText)

        // Label + slider on one 48dp row each (compact on phones,
        // comfortable tap target for the thumb).
        strengthLabel = bodyText("强度 100%")
        strengthSeek = SeekBar(this).apply {
            max = 100
            progress = 100
            contentDescription = "风格强度"
            setOnSeekBarChangeListener(simpleSeekListener {
                strengthLabel.text = "强度 $it%"
                schedulePreviewRender()
            })
        }
        val strengthRow = sliderRow(strengthLabel, strengthSeek)
        recipeSliderRows.add(strengthRow)
        leftPane.addView(strengthRow)
        grainLabel = bodyText("颗粒 0")
        grainSeek = SeekBar(this).apply {
            max = 60
            progress = 0 // standing spec: grain defaults to 0, user-adjustable
            contentDescription = "颗粒"
            setOnSeekBarChangeListener(simpleSeekListener {
                grainLabel.text = "颗粒 $it"
                schedulePreviewRender()
            })
        }
        val grainRow = sliderRow(grainLabel, grainSeek)
        recipeSliderRows.add(grainRow)
        leftPane.addView(grainRow)

        val actionRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, dp(6), 0, dp(6))
        }
        recipeActionRow = actionRow
        val pickButton = secondaryButton("从相册选照片") { pickPhoto() }
        recipePickButton = pickButton
        val sampleButton = secondaryButton("示例图") {
            pickedImageFile?.delete()
            pickedImageFile = null
            loadSamplePreview()
            recipeStatusText.text = "已切回示例图（彩虹湖畔）"
        }
        recipeSampleButton = sampleButton
        val exportButton = primaryButton("导出 JPEG") { exportRecipe() }
        recipeExportButton = exportButton
        pickButton.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            .apply { setMargins(0, 0, dp(6), 0) }
        sampleButton.layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { setMargins(0, 0, dp(6), 0) }
        exportButton.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        actionRow.addView(pickButton)
        actionRow.addView(sampleButton)
        actionRow.addView(exportButton)
        leftPane.addView(actionRow)

        val chipRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        for (group in RecipeLibrary.groups) {
            val chip = chipButton(group, 64) { selectRecipeGroup(group) }
            groupChips[group] = chip
            chipRow.addView(chip)
        }
        recipeChipScroll = chipScrollView(chipRow)
        leftPane.addView(recipeChipScroll)

        recipeAdapter = RecipeAdapter(
            thumbProvider = { recipe, callback -> recipeThumb(recipe, callback) },
            onSelect = { recipe -> selectRecipe(recipe) }
        )
        val grid = RecyclerView(this).apply {
            layoutManager = GridLayoutManager(this@MainActivity, gridColumns(108))
            adapter = recipeAdapter
            // The LUT/style grid is its own scroll region below the
            // preview+controls: bottom padding lets the last row
            // scroll fully clear, every cell stays selectable.
            setPadding(0, dp(2), 0, dp(14))
            clipToPadding = false
            overScrollMode = View.OVER_SCROLL_IF_CONTENT_SCROLLS
            isVerticalScrollBarEnabled = true
            isNestedScrollingEnabled = true
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f
            ).apply { setMargins(0, dp(4), 0, 0) }
        }
        recipeContainer = column
        recipeLeftPane = leftPane
        recipeGrid = grid
        column.addView(leftPane)
        column.addView(grid)
        applyRecipePaneLayout()
        selectRecipeGroup(currentGroup)
        updateRecipeLabels()
        return column
    }

    private fun sliderRow(label: TextView, seek: SeekBar): LinearLayout =
        LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(48)
            label.layoutParams = LinearLayout.LayoutParams(dp(76), ViewGroup.LayoutParams.WRAP_CONTENT)
            seek.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            addView(label)
            addView(seek)
        }

    private fun simpleSeekListener(onChange: (Int) -> Unit): SeekBar.OnSeekBarChangeListener =
        object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(seekBar: SeekBar, progress: Int, fromUser: Boolean) {
                if (fromUser) onChange(progress)
            }
            override fun onStartTrackingTouch(seekBar: SeekBar) {}
            override fun onStopTrackingTouch(seekBar: SeekBar) { onChange(seekBar.progress) }
        }

    private fun buildAboutPage(): View {
        val scroll = ScrollView(this)
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(20), dp(18), dp(20), dp(28))
            if (isLargeScreen()) {
                layoutParams = FrameLayout.LayoutParams(dp(640), ViewGroup.LayoutParams.WRAP_CONTENT)
                    .apply { gravity = Gravity.CENTER_HORIZONTAL }
            }
        }
        scroll.addView(column)
        // Black s&n mark matching the app icon.
        column.addView(TextView(this).apply {
            text = "s&n"
            textSize = 54f
            typeface = Typeface.SERIF
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            background = roundedBackground(Color.parseColor("#050506"), 26f, this@MainActivity)
            layoutParams = LinearLayout.LayoutParams(dp(150), dp(150))
                .apply { gravity = Gravity.CENTER_HORIZONTAL }
        })
        column.addView(TextView(this).apply {
            text = "影调即传"
            textSize = 26f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Theme.ink)
            gravity = Gravity.CENTER
            setPadding(0, dp(16), 0, dp(2))
        })
        column.addView(bodyText("Z Transfer · Nikon / Sony 相机传图（Android 版）").apply {
            gravity = Gravity.CENTER
        })
        val versionName = try {
            packageManager.getPackageInfo(packageName, 0).versionName ?: "1.4"
        } catch (_: Throwable) { "1.4" }
        column.addView(TextView(this).apply {
            text = "版本 $versionName"
            textSize = 13f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Theme.accent)
            gravity = Gravity.CENTER
            background = roundedBackground(Theme.accentSoft, 14f, this@MainActivity)
            setPadding(dp(14), dp(5), dp(14), dp(5))
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { gravity = Gravity.CENTER_HORIZONTAL; setMargins(0, dp(10), 0, dp(4)) }
        })
        val credit = card()
        credit.addView(TextView(this).apply {
            text = "由 bo&Evelyn 制作"
            textSize = 20f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Theme.ink)
            gravity = Gravity.CENTER
        })
        credit.addView(TextView(this).apply {
            text = "bo&Evelyn"
            textSize = 16f
            typeface = Typeface.SERIF
            setTextColor(Theme.textSecondary)
            gravity = Gravity.CENTER
            setPadding(0, dp(4), 0, dp(4))
        })
        credit.addView(bodyText("为 bo 的尼康 Z6 II 与日常拍摄而做：传图要快、要稳，风格要一键到位。").apply {
            gravity = Gravity.CENTER
        })
        column.addView(credit)
        val details = card()
        details.addView(sectionTitle("软件详情"))
        details.addView(bodyText(
            "· 无线传输：相机 Wi-Fi 热点 + PTP/IP，递归列文件、日期范围扫描与早停、心跳探活，断线诚实提示。\n" +
            "· USB 有线：PTP bulk 传输，批量导入优先。\n" +
            "· 云创：99 款内置风格（尼康云创 / 富士 / 柯达 / 松下 / 经典），点选套用、强度与颗粒独立调节（颗粒默认 0）、原始尺寸导出 JPEG。\n" +
            "· 照片：最近 / 其次 / 全部按拍摄日分组，单击勾选、双击放大、长按发像素蛋糕 / Lightroom 或删除相机照片（二次确认）。\n" +
            "· 边拍边传：开启后新拍照片自动导入相册，已导入列表可长按转发。\n" +
            "· 导入相册：批量导入 Pictures/影调即传，已导入可选择跳过或重新导入。"
        ))
        column.addView(details)
        val notes = card()
        notes.addView(sectionTitle("说明"))
        notes.addView(bodyText(
            "· 云创等风格为参数化复刻，近似各品牌色彩方向，非尼康 / 富士 / 柯达 / 松下官方 LUT / NP3 文件，无需下载或管理任何文件。\n" +
            "· 索尼与 USB 有线按 PTP 规范实现；连不上时请看日志页并把日志发给 Evelyn。\n" +
            "· 删除相机照片不可恢复，请确认已导入再删。"
        ))
        column.addView(notes)
        column.addView(bodyText("1.5分享正式版\n© bo&Evelyn").apply {
            gravity = Gravity.CENTER
            setPadding(0, dp(10), 0, 0)
        })
        return scroll
    }


    // ---------- 边拍边传 page ----------

    private fun buildTetherPage(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(4), dp(12), dp(8))
        }
        val headerCard = card()
        val switchRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        switchRow.addView(TextView(this).apply {
            text = "边拍边传"
            textSize = 17f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Theme.ink)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        tetherSwitch = Switch(this).apply {
            setOnCheckedChangeListener { _, checked ->
                if (!syncingTetherSwitch) manager.setTetherEnabled(checked)
            }
        }
        switchRow.addView(tetherSwitch)
        headerCard.addView(switchRow)
        tetherStatusTextView = bodyText("边拍边传未开启")
        tetherStatusTextView.setPadding(0, dp(6), 0, 0)
        headerCard.addView(tetherStatusTextView)
        headerCard.addView(bodyText(
            "先在连接页连上相机（USB 有线最稳），再打开开关：卡里原有照片不会传，" +
            "之后每拍一张自动导入系统相册 Pictures/影调即传，并出现在下方列表。屏幕保持常亮，传完记得关。"
        ).apply { setPadding(0, dp(4), 0, 0) })
        column.addView(headerCard)

        tetherCountText = bodyText("0 张已导入 · 长按发像素蛋糕 / Lightroom")
        tetherCountText.setPadding(dp(4), dp(8), dp(4), dp(4))
        column.addView(tetherCountText)

        importedAdapter = ImportedAdapter(
            onClick = { record -> showImportedPreview(record) },
            onLongPress = { record -> showImportedMenu(record) }
        )
        val grid = RecyclerView(this).apply {
            layoutManager = GridLayoutManager(this@MainActivity, gridColumns(118))
            adapter = importedAdapter
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f
            )
        }
        importedGrid = grid
        column.addView(grid)
        return column
    }

    private fun showImportedPreview(record: ImportedRecord) {
        val imageView = ImageView(this).apply {
            scaleType = ImageView.ScaleType.FIT_CENTER
            setBackgroundColor(Theme.accentSoft)
            layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(360))
            try { setImageURI(Uri.parse(record.uriString)) } catch (_: Exception) {}
        }
        AlertDialog.Builder(this)
            .setTitle(record.name)
            .setView(imageView)
            .setPositiveButton("发送…") { _, _ -> showImportedMenu(record) }
            .setNegativeButton("关闭", null)
            .show()
    }

    private fun showImportedMenu(record: ImportedRecord) {
        val uri = Uri.parse(record.uriString)
        val options = arrayOf("导入到像素蛋糕", "导入到 Lightroom", "分享到其他应用")
        AlertDialog.Builder(this)
            .setTitle(record.name)
            .setItems(options) { _, which ->
                when (which) {
                    0 -> sendUrisToApp(PIXCAKE_PACKAGE, "像素蛋糕", listOf(uri), record.name)
                    1 -> sendUrisToApp(LIGHTROOM_PACKAGE, "Lightroom", listOf(uri), record.name)
                    else -> shareUrisChooser(listOf(uri), record.name)
                }
            }
            .show()
    }

    // ---------- photo long-press menu: 像素蛋糕 / Lightroom / share / delete ----------

    private fun showPhotoMenu(item: CameraFileItem) {
        // Long-press on a selected photo acts on the whole selection.
        val targets = if (selectedHandles.contains(item.handle) && selectedHandles.size > 1) {
            manager.files.filter { selectedHandles.contains(it.handle) }
        } else {
            listOf(item)
        }
        val title = if (targets.size > 1) "已选 ${targets.size} 张" else item.name
        val options = arrayOf(
            "导入到像素蛋糕 (${targets.size} 张)",
            "导入到 Lightroom (${targets.size} 张)",
            "分享到其他应用",
            "导入到相册",
            "删除相机中的照片 (${targets.size} 张)",
            "放大预览"
        )
        AlertDialog.Builder(this)
            .setTitle(title)
            .setItems(options) { _, which ->
                when (which) {
                    0 -> downloadAndSend(targets, PIXCAKE_PACKAGE, "像素蛋糕")
                    1 -> downloadAndSend(targets, LIGHTROOM_PACKAGE, "Lightroom")
                    2 -> downloadAndSend(targets, null, "其他应用")
                    3 -> manager.importItems(targets)
                    4 -> confirmDeleteInCamera(targets)
                    5 -> showPreview(item)
                }
            }
            .show()
    }

    private fun confirmDeleteInCamera(targets: List<CameraFileItem>) {
        val names = targets.take(5).joinToString("\n") { "· ${it.name}" } +
            if (targets.size > 5) "\n· …等共 ${targets.size} 张" else ""
        AlertDialog.Builder(this)
            .setTitle("删除相机中的 ${targets.size} 张照片？")
            .setMessage("将直接从相机存储卡删除以下文件，不可恢复：\n$names\n\n请确认已导入到相册再删。")
            .setPositiveButton("确认删除") { _, _ ->
                manager.deleteItems(targets) { deleted, failed ->
                    selectedHandles.removeAll(targets.map { it.handle }.toSet())
                    photoAdapter.notifyDataSetChanged()
                    refreshFromManager()
                    toast("已删除 $deleted 张" + if (failed > 0) "，失败 $failed 张（看日志）" else "")
                }
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun downloadAndSend(
        targets: List<CameraFileItem>, targetPackage: String?, appLabel: String
    ) {
        toast("正在下载 ${targets.size} 张原图…")
        manager.downloadToCache(targets) { files, error ->
            if (files.isEmpty()) {
                toast("下载失败${if (error.isNotEmpty()) ": $error" else ""}，看日志页")
                return@downloadToCache
            }
            val uris = files.map { file ->
                FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            }
            if (targetPackage == null) {
                shareUrisChooser(uris, targets.first().name)
            } else {
                sendUrisToApp(targetPackage, appLabel, uris, targets.first().name)
            }
        }
    }

    /**
     * Direct package-targeted send (ACTION_SEND / SEND_MULTIPLE + setPackage).
     * PixCake = com.xiangtian.pixcake, Lightroom = com.adobe.lrmobile
     * (verified against public package listings). Falls back to the system
     * chooser when the target app is not installed / has no handler.
     */
    private fun sendUrisToApp(
        targetPackage: String, appLabel: String, uris: List<Uri>, firstName: String
    ) {
        val intent = buildSendIntent(uris, firstName).apply { setPackage(targetPackage) }
        try {
            startActivity(intent)
            LogStore.append("[发送] 已直达 $appLabel ($targetPackage)，${uris.size} 张")
        } catch (e: ActivityNotFoundException) {
            LogStore.append("[发送] $appLabel 未安装或无接收入口，改用系统分享: ${e.message}")
            toast("未检测到$appLabel，改用系统分享选择")
            shareUrisChooser(uris, firstName)
        } catch (e: Exception) {
            LogStore.append("[发送] 直达 $appLabel 失败: ${e.message}，改用系统分享")
            toast("发送到$appLabel 失败，改用系统分享")
            shareUrisChooser(uris, firstName)
        }
    }

    private fun shareUrisChooser(uris: List<Uri>, firstName: String) {
        try {
            startActivity(Intent.createChooser(buildSendIntent(uris, firstName), "发送照片"))
        } catch (e: Exception) {
            toast("没有可接收的应用: ${e.message}")
        }
    }

    private fun buildSendIntent(uris: List<Uri>, firstName: String): Intent {
        val mime = MediaStoreSaver.mimeTypeFor(firstName)
        val type = if (mime.startsWith("image/") || mime.startsWith("video/")) mime else "*/*"
        val intent = if (uris.size == 1) {
            Intent(Intent.ACTION_SEND).apply {
                putExtra(Intent.EXTRA_STREAM, uris.first())
            }
        } else {
            Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
            }
        }
        intent.type = type
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        val clip = ClipData.newUri(contentResolver, "影调即传照片", uris.first())
        for (uri in uris.drop(1)) clip.addItem(ClipData.Item(uri))
        intent.clipData = clip
        return intent
    }

    private fun buildLogPage(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(4), dp(12), dp(8))
        }
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        val copyButton = secondaryButton("复制日志") {
            val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            clipboard.setPrimaryClip(ClipData.newPlainText("影调即传日志", LogStore.text()))
            toast("日志已复制")
        }
        val shareButton = secondaryButton("分享日志") {
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_SUBJECT, "影调即传诊断日志")
                putExtra(Intent.EXTRA_TEXT, LogStore.text())
            }
            startActivity(Intent.createChooser(intent, "分享日志"))
        }
        val clearButton = secondaryButton("清空") { LogStore.clear(); CrashLog.clear(applicationContext) }
        for (button in listOf(copyButton, shareButton, clearButton)) {
            button.layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                .apply { setMargins(dp(3), 0, dp(3), 0) }
            row.addView(button)
        }
        column.addView(row)
        logScroll = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f
            ).apply { setMargins(0, dp(8), 0, 0) }
            background = roundedBackground(Theme.card, 12f, this@MainActivity)
        }
        logText = TextView(this).apply {
            textSize = 11f
            typeface = Typeface.MONOSPACE
            setTextColor(Theme.ink)
            setPadding(dp(12), dp(10), dp(12), dp(10))
            setTextIsSelectable(true)
        }
        logScroll.addView(logText)
        column.addView(logScroll)
        return column
    }

    // ---------- state / refresh ----------

    /**
     * Saved IP for a brand, sanitised: blank or the OTHER brand's default
     * (stale sync from an older version / switching) falls back to this
     * brand's default, so Sony always shows 192.168.122.1 and Nikon
     * 192.168.1.1 unless the user typed a genuinely custom address.
     */
    /** Sony 访问身份验证信息 from the fields (or prefs before build).
     *  Returns (username, password, fingerprint); values never logged. */
    private fun sonyAuth(): Triple<String, String, String> {
        val user = if (::sonyUserEdit.isInitialized) {
            sonyUserEdit.text.toString().trim()
        } else {
            prefs.getString("sonyAccessUser", "")?.trim().orEmpty()
        }
        val password = if (::sonyPasswordEdit.isInitialized) {
            sonyPasswordEdit.text.toString()
        } else {
            prefs.getString("sonyAccessPassword", "").orEmpty()
        }
        val fingerprint = if (::sonyFingerprintEdit.isInitialized) {
            sonyFingerprintEdit.text.toString().trim()
        } else {
            prefs.getString("sonyAccessFingerprint", "")?.trim().orEmpty()
        }
        return Triple(user, password, fingerprint)
    }

    /** Persist Sony credentials on-device only; never logged. */
    private fun saveSonyAuth() {
        if (!::sonyUserEdit.isInitialized) return
        val (user, password, fingerprint) = sonyAuth()
        prefs.edit()
            .putString("sonyAccessUser", user)
            .putString("sonyAccessPassword", password)
            .putString("sonyAccessFingerprint", fingerprint)
            .apply()
        LogStore.append(
            "[App] 索尼访问身份验证信息已保存到本机（" +
                "用户名/密码=${if (user.isNotEmpty() && password.isNotEmpty()) "已填" else "未填完整"}，" +
                "指纹=${if (SshTunnel.normalizeFingerprint(fingerprint).isNotEmpty()) "已填" else "未填"}，值不记日志）"
        )
    }

    /**
     * Paste-to-fill for Sony credentials: parses clipboard text
     * (e.g. copied from a note/photo-OCR app) for labelled
     * username/password/fingerprint or a bare SHA256 fingerprint.
     * Photo OCR itself is NOT implemented in 1.5 (no offline OCR
     * library in the build); manual entry + this paste path are.
     * Parsed values are never logged.
     */
    private fun pasteSonyAuthFromClipboard() {
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val text = clipboard?.primaryClip?.takeIf { it.itemCount > 0 }
            ?.getItemAt(0)?.coerceToText(this)?.toString().orEmpty()
        if (text.isBlank()) {
            toast("剪贴板是空的。先复制含用户名/密码/指纹的文本，或手动填写（本版无照片 OCR）")
            return
        }
        val filled = mutableListOf<String>()
        val fingerprintMatch = Regex(
            "SHA256[:：]\\s*([A-Za-z0-9+/=_-]{40,})", RegexOption.IGNORE_CASE
        ).find(text) ?: Regex("(?<![A-Za-z0-9+/])([A-Za-z0-9+/]{43}=?)(?![A-Za-z0-9+/=])")
            .find(text)
        fingerprintMatch?.groupValues?.getOrNull(1)?.let {
            sonyFingerprintEdit.setText(it.trim())
            filled.add("指纹")
        }
        fun labelled(labels: List<String>): String? {
            for (label in labels) {
                val match = Regex(
                    label + "\\s*[:：=]\\s*(\\S+)", RegexOption.IGNORE_CASE
                ).find(text)
                if (match != null) return match.groupValues[1].trim()
            }
            return null
        }
        labelled(listOf("用户名", "username", "user", "账号"))?.let {
            sonyUserEdit.setText(it); filled.add("用户名")
        }
        labelled(listOf("密码", "password", "pass"))?.let {
            sonyPasswordEdit.setText(it); filled.add("密码")
        }
        if (filled.isEmpty()) {
            toast("没识别出用户名/密码/指纹。请确认文本含「用户名:… 密码:… 指纹 SHA256:…」，或手动填写")
        } else {
            saveSonyAuth()
            toast("已自动填写：${filled.joinToString("、")}（请对照相机屏幕核对后保存/连接）")
            LogStore.append("[App] 粘贴文本自动填写索尼凭据字段: ${filled.joinToString("、")}（值不记日志）")
        }
    }

    private fun savedIp(forBrand: Brand): String {
        val stored = prefs.getString("ip_${forBrand.name}", null)?.trim().orEmpty()
        val other = if (forBrand == Brand.SONY) Brand.NIKON else Brand.SONY
        return if (stored.isEmpty() || stored == other.defaultIp) {
            forBrand.defaultIp
        } else stored
    }

    private fun selectBrand(newBrand: Brand) {
        if (newBrand == brand && ::ipEdit.isInitialized) {
            // Re-tapping the current brand re-syncs the IP field.
            ipEdit.setText(savedIp(newBrand))
            refreshFromManager()
            return
        }
        // Persist a genuinely custom IP typed for the previous brand;
        // never persist blank / the other brand's default over it.
        val typed = if (::ipEdit.isInitialized) ipEdit.text.toString().trim() else ""
        val editor = prefs.edit().putString("brand", newBrand.name)
        if (typed.isNotEmpty() && typed != newBrand.defaultIp) {
            editor.putString("ip_${brand.name}", typed)
        }
        editor.apply()
        brand = newBrand
        if (::ipEdit.isInitialized) {
            ipEdit.setText(savedIp(newBrand))
            ipEdit.setSelection(ipEdit.text.length)
        }
        refreshFromManager()
        LogStore.append("[App] 品牌切换为 ${newBrand.displayName}，IP 同步为 ${savedIp(newBrand)}")
    }

    private fun selectDateRange(range: DateRange) {
        dateRange = range
        prefs.edit().putString("dateRange", range.name).apply()
        refreshFromManager()
        if (manager.isConnected || manager.isBusy) {
            selectedHandles.clear()
            manager.relist(range) // queued by manager if currently busy
        } else {
            LogStore.append("[App] 日期范围设为 ${range.label}（下次连接/列文件时生效）")
        }
    }

    private fun isValidHost(host: String): Boolean {
        if (host.isEmpty() || host.length > 253) return false
        if (host.all { it.isDigit() || it == '.' }) {
            val parts = host.split(".")
            return parts.size == 4 && parts.all {
                it.isNotEmpty() && it.length <= 3 && (it.toIntOrNull() ?: 256) <= 255
            }
        }
        return host.all { it.isLetterOrDigit() || it == '.' || it == '-' }
    }

    private fun refreshFromManager() {
        if (!::stageText.isInitialized) return
        styleChip(brandNikonButton, brand == Brand.NIKON)
        styleChip(brandSonyButton, brand == Brand.SONY)
        if (::sonyAuthSection.isInitialized) {
            sonyAuthSection.visibility =
                if (brand == Brand.SONY) View.VISIBLE else View.GONE
        }
        for ((range, chip) in dateChips) styleChip(chip, range == dateRange)
        for ((range, chip) in connectDateChips) styleChip(chip, range == dateRange)

        cameraTitleText.text = manager.cameraTitle.ifEmpty { "未连接相机" }
        deviceInfoText.text = manager.deviceInfoText
        stageText.text = manager.stage.text
        stageText.setTextColor(
            when (manager.stage) {
                Stage.READY -> Theme.success
                Stage.FAILED, Stage.DISCONNECTED -> Theme.danger
                else -> Theme.accent
            }
        )
        stageDetailText.text = manager.stageDetail
        progressBar.progress = (manager.progressFraction * 1000).toInt()
        progressText.text = manager.progressText
        importSummaryText.text = manager.importSummaryText
        reconnectButton.visibility =
            if (manager.disconnectedUnexpectedly || manager.stage == Stage.FAILED ||
                manager.stage == Stage.DISCONNECTED
            ) View.VISIBLE else View.GONE

        val files = manager.files
        selectedHandles.retainAll(files.map { it.handle }.toSet())
        if (photoAdapter.items !== files) {
            photoAdapter.items = files
            photoAdapter.notifyDataSetChanged()
        }
        // Thumbnails cancelled to give an import/download priority are
        // only re-requested on rebind: force one when the transfer ends.
        if (lastStageForGrid != manager.stage) {
            if (manager.stage == Stage.READY &&
                (lastStageForGrid == Stage.TRANSFERRING ||
                    lastStageForGrid == Stage.LISTING)
            ) {
                photoAdapter.notifyDataSetChanged()
            }
            lastStageForGrid = manager.stage
        }
        photoStatusText.text = when {
            manager.stage == Stage.LISTING ->
                "正在读取… ${manager.stageDetail}（${dateRange.label}）"
            files.isEmpty() && manager.isConnected ->
                "「${dateRange.label}」组内没有照片（分组外 ${manager.excludedByDate} 个）。试试「其次」或「全部」。"
            files.isEmpty() -> "未连接相机。先到连接页连接，照片会逐张列出。"
            else ->
                if (slideSelectMode) {
                    "滑动选择已开：共 ${manager.totalFound} 张（${dateRange.label}），已选 ${selectedHandles.size} 张。按住滑动连选，滑到上/下边缘自动滚动。"
                } else {
                    "共 ${manager.totalFound} 张（${dateRange.label}，分组外 ${manager.excludedByDate} 张），已选 ${selectedHandles.size} 张。单击勾选，双击放大，长按菜单。"
                }
        }
        if (::tetherSwitch.isInitialized) {
            syncingTetherSwitch = true
            tetherSwitch.isChecked = manager.tetherEnabled
            syncingTetherSwitch = false
            tetherStatusTextView.text = manager.tetherStatusText
            tetherCountText.text =
                "${manager.importedRecords.size} 张已导入 · 长按发像素蛋糕 / Lightroom"
            if (importedAdapter.items !== manager.importedRecords) {
                importedAdapter.items = manager.importedRecords
                importedAdapter.notifyDataSetChanged()
            }
            if (manager.tetherEnabled) {
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
        }
        importButton.text = "导入所选 (${selectedHandles.size})"
        importButton.isEnabled = !manager.isBusy && selectedHandles.isNotEmpty()
        importButton.alpha = if (importButton.isEnabled) 1f else 0.5f
        if (::importAllButton.isInitialized) {
            importAllButton.isEnabled = !manager.isBusy && files.isNotEmpty()
            importAllButton.alpha = if (importAllButton.isEnabled) 1f else 0.5f
        }
        styleSlideToggle()
    }

    private fun refreshLog() {
        if (!::logText.isInitialized || currentTab != 4) return
        logText.text = LogStore.text()
        logScroll.post { logScroll.fullScroll(View.FOCUS_DOWN) }
    }

    private fun toast(message: String) {
        Toast.makeText(this, message, Toast.LENGTH_LONG).show()
    }

    private fun showPreview(item: CameraFileItem) {
        val imageView = ImageView(this).apply {
            scaleType = ImageView.ScaleType.FIT_CENTER
            setBackgroundColor(Theme.accentSoft)
            layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(360))
            manager.cachedThumb(item)?.let { setImageBitmap(it) }
        }
        val dialog = AlertDialog.Builder(this)
            .setTitle(item.name)
            .setMessage("${item.dateText} · ${item.sizeText} · ${item.badge}\n正在加载预览…")
            .setView(imageView)
            .setPositiveButton("勾选/取消") { _, _ ->
                if (!selectedHandles.remove(item.handle)) selectedHandles.add(item.handle)
                photoAdapter.refreshItem(item)
                refreshFromManager()
            }
            .setNegativeButton("关闭", null)
            .show()
        manager.loadPreview(item) { bitmap, note ->
            if (!dialog.isShowing) return@loadPreview
            if (bitmap != null) imageView.setImageBitmap(bitmap)
            dialog.setMessage("${item.dateText} · ${item.sizeText} · ${item.badge}" +
                if (note.isNotEmpty()) "\n$note" else "")
        }
    }

    // ---------- USB ----------

    private fun startUsbConnect() {
        // Whole flow guarded: on HarmonyOS any of these calls throwing on
        // the main thread used to crash the app outright.
        try {
            startUsbConnectInternal()
        } catch (e: Throwable) {
            LogStore.append("[USB] 启动连接异常: ${e.javaClass.simpleName}: ${e.message}")
            toast("USB 连接失败: ${e.message}。看日志页，换线/重启相机后再试")
        }
    }

    private fun startUsbConnectInternal() {
        val usbManager = getSystemService(Context.USB_SERVICE) as? UsbManager
        if (usbManager == null) {
            toast("此设备不支持 USB 主机模式，请用无线连接")
            LogStore.append("[USB] UsbManager 不可用")
            return
        }
        val devices = try {
            usbManager.deviceList?.values?.toList().orEmpty()
        } catch (e: Throwable) {
            LogStore.append("[USB] 读取设备列表失败: ${e.message}")
            emptyList()
        }
        LogStore.append("[USB] 已连接 USB 设备 ${devices.size} 个")
        for (device in devices) {
            LogStore.append(
                "[USB] 设备 ${device.deviceName} vendor=0x${device.vendorId.toString(16)} " +
                    "product=0x${device.productId.toString(16)} ${device.productName ?: ""}"
            )
        }
        val candidates = devices.filter { device ->
            device.vendorId == Brand.NIKON.usbVendorId ||
                device.vendorId == Brand.SONY.usbVendorId ||
                hasStillImageInterface(device)
        }
        val device = candidates.firstOrNull { it.vendorId == brand.usbVendorId }
            ?: candidates.firstOrNull()
        if (device == null) {
            toast("没有检测到 USB 相机。检查：数据线支持传输（非仅充电）、OTG 转接、相机开机且 USB 模式为 PTP/相机控制")
            LogStore.append("[USB] 未找到相机设备（品牌=${brand.displayName}，共 ${devices.size} 个 USB 设备）")
            return
        }
        val hasPermission = try {
            usbManager.hasPermission(device)
        } catch (e: Throwable) {
            LogStore.append("[USB] hasPermission 异常: ${e.message}")
            false
        }
        if (hasPermission) {
            connectUsb(device)
            return
        }
        pendingUsbDevice = device
        registerUsbReceivers()
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        // Explicit package: a mutable PendingIntent with an implicit intent
        // throws SecurityException on Android 14+ (and HarmonyOS forks).
        val permissionIntent = PendingIntent.getBroadcast(
            this, 0,
            Intent(ACTION_USB_PERMISSION).setPackage(packageName),
            flags
        )
        LogStore.append("[USB] 请求 USB 权限: ${device.deviceName}（请在系统弹窗选允许）")
        toast("请在系统弹窗中允许 USB 访问")
        usbManager.requestPermission(device, permissionIntent)
    }

    private fun hasStillImageInterface(device: UsbDevice): Boolean = try {
        (0 until device.interfaceCount).any {
            device.getInterface(it).interfaceClass == 6 // still image
        }
    } catch (e: Throwable) {
        LogStore.append("[USB] 读取接口失败 ${device.deviceName}: ${e.message}")
        false
    }

    private fun connectUsb(device: UsbDevice) {
        try {
            val usbManager = getSystemService(Context.USB_SERVICE) as? UsbManager
            if (usbManager == null) {
                toast("此设备不支持 USB 主机模式，请用无线连接")
                return
            }
            // Match brand (and the IP field) to the actual device.
            val deviceBrand = when (device.vendorId) {
                Brand.NIKON.usbVendorId -> Brand.NIKON
                Brand.SONY.usbVendorId -> Brand.SONY
                else -> brand
            }
            if (deviceBrand != brand) selectBrand(deviceBrand)
            manager.connectUsb(deviceBrand, usbManager, device, dateRange)
            switchTab(1)
        } catch (e: Throwable) {
            LogStore.append("[USB] 连接启动异常: ${e.javaClass.simpleName}: ${e.message}")
            toast("USB 连接失败: ${e.message}。看日志页后重试")
        }
    }

    // ---------- recipes ----------

    private fun selectRecipeGroup(group: String) {
        currentGroup = group
        for ((name, chip) in groupChips) styleChip(chip, name == group)
        recipeAdapter.items = RecipeLibrary.inGroup(group)
        recipeAdapter.selectedId = currentRecipe.id
        recipeAdapter.notifyDataSetChanged()
    }

    private fun selectRecipe(recipe: Recipe) {
        currentRecipe = recipe
        prefs.edit().putString("recipeId", recipe.id).apply()
        recipeAdapter.selectedId = recipe.id
        recipeAdapter.notifyDataSetChanged()
        // Grain stays where the user put it (default 0); selecting a style
        // must not silently add grain.
        updateRecipeLabels()
        schedulePreviewRender(immediate = true)
    }

    private fun updateRecipeLabels() {
        recipeNameText.text = "${currentRecipe.name} · ${currentRecipe.group}/${currentRecipe.category}"
        recipeStatusText.text = currentRecipe.subtitle +
            "。强度与颗粒可调，导出 JPEG 到 Pictures/影调即传，原图不动。"
    }

    private fun loadSamplePreview() {
        workExecutor.execute {
            try {
                val bitmap = assets.open("sample_photo.jpg").use { stream ->
                    val bytes = stream.readBytes()
                    decodeSampled(bytes, 1200)
                }
                mainHandler.post {
                    previewSource = bitmap
                    schedulePreviewRender(immediate = true)
                }
            } catch (e: Exception) {
                LogStore.append("[云创] 示例图加载失败: ${e.message}")
            }
        }
    }

    private fun schedulePreviewRender(immediate: Boolean = false) {
        val token = ++previewRenderToken
        val render = Runnable {
            if (token != previewRenderToken) return@Runnable // superseded while debouncing
            val source = previewSource ?: return@Runnable
            val recipe = currentRecipe
            val strength = strengthSeek.progress / 100.0
            val grain = grainSeek.progress.toDouble()
            renderExecutor.execute {
                if (token != previewRenderToken) return@execute // superseded while queued
                try {
                    val rendered = RecipeEngine.apply(source, recipe, strength, grain)
                    mainHandler.post {
                        if (token == previewRenderToken) {
                            recipePreview.setImageBitmap(rendered)
                        }
                    }
                } catch (e: Exception) {
                    LogStore.append("[云创] 预览渲染失败: ${e.message}")
                }
            }
        }
        if (immediate) render.run() else mainHandler.postDelayed(render, 120)
    }

    private fun recipeThumb(recipe: Recipe, callback: (Bitmap?) -> Unit) {
        synchronized(recipeThumbCache) {
            recipeThumbCache[recipe.id]?.let { callback(it); return }
        }
        thumbExecutor.execute {
            try {
                val base = sampleThumbBase()
                val grain = (recipe.grain * 0.35).coerceIn(0.0, 14.0)
                val thumb = RecipeEngine.apply(base, recipe, 1.0, grain)
                synchronized(recipeThumbCache) {
                    recipeThumbCache[recipe.id] = thumb
                    while (recipeThumbCache.size > 48) {
                        recipeThumbCache.remove(recipeThumbCache.keys.first())
                    }
                }
                mainHandler.post { callback(thumb) }
            } catch (e: Exception) {
                mainHandler.post { callback(null) }
            }
        }
    }

    @Synchronized
    private fun sampleThumbBase(): Bitmap {
        sampleThumbSource?.let { return it }
        val bitmap = assets.open("sample_photo.jpg").use { stream ->
            decodeSampled(stream.readBytes(), 360)
        } ?: throw IllegalStateException("示例图缺失")
        sampleThumbSource = bitmap
        return bitmap
    }

    private fun pickPhoto() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
        }
        try {
            startActivityForResult(intent, REQUEST_PICK_PHOTO)
        } catch (e: Exception) {
            toast("无法打开相册选择器: ${e.message}")
        }
    }

    @Deprecated("startActivityForResult keeps this dependency-free")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_PICK_PHOTO || resultCode != RESULT_OK) return
        val uri: Uri = data?.data ?: return
        recipeStatusText.text = "正在载入所选照片…"
        workExecutor.execute {
            try {
                // Copy full-res bytes to cache so export does not depend on
                // the temporary URI grant surviving.
                val copy = File(cacheDir, "picked_${System.currentTimeMillis()}.img")
                contentResolver.openInputStream(uri)?.use { input ->
                    copy.outputStream().use { output -> input.copyTo(output) }
                } ?: throw IllegalStateException("无法读取所选照片")
                val preview = decodeFileSampled(copy, 1200)
                    ?: throw IllegalStateException("所选照片无法解码")
                mainHandler.post {
                    pickedImageFile?.delete()
                    pickedImageFile = copy
                    previewSource = preview
                    recipeStatusText.text = "已载入所选照片，套用「${currentRecipe.name}」后导出。"
                    schedulePreviewRender(immediate = true)
                }
            } catch (e: Exception) {
                LogStore.append("[云创] 选图失败: ${e.message}")
                mainHandler.post { toast("选图失败: ${e.message}") }
            }
        }
    }

    private fun exportRecipe() {
        if (exportingRecipe) {
            toast("正在导出，请稍候")
            return
        }
        exportingRecipe = true
        val recipe = currentRecipe
        val strength = strengthSeek.progress / 100.0
        val grain = grainSeek.progress.toDouble()
        recipeStatusText.text = "正在导出「${recipe.name}」全分辨率 JPEG…"
        workExecutor.execute {
            var pending: MediaStoreSaver.PendingSave? = null
            try {
                val full = decodeFullResForExport()
                val rendered = RecipeEngine.apply(full, recipe, strength, grain)
                val stamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
                val fileName = "ZTransfer_${recipe.id}_$stamp.jpg"
                // Encode to a temp file first so source EXIF can be copied
                // in (orientation normalised to 1; pixels already upright).
                val tempOut = File.createTempFile("export_", ".jpg", cacheDir)
                try {
                    tempOut.outputStream().use { stream ->
                        if (!rendered.compress(Bitmap.CompressFormat.JPEG, 97, stream)) {
                            throw IllegalStateException("JPEG 编码失败")
                        }
                    }
                    copyExifTo(tempOut, rendered.width, rendered.height)
                    pending = MediaStoreSaver.open(this, fileName)
                    pending.stream.use { stream ->
                        tempOut.inputStream().use { it.copyTo(stream) }
                    }
                } finally {
                    tempOut.delete()
                }
                pending.finish(this)
                val message = "已导出到 ${pending.displayPath}（${rendered.width}×${rendered.height}，JPEG 质量 97，风格「${recipe.name}」强度 ${(strength * 100).toInt()}% 颗粒 ${grain.toInt()}）"
                LogStore.append("[云创] $message")
                mainHandler.post {
                    recipeStatusText.text = message
                    toast("导出完成")
                }
            } catch (e: OutOfMemoryError) {
                pending?.discard(this)
                LogStore.append("[云创] 导出内存不足")
                mainHandler.post {
                    recipeStatusText.text = "导出失败: 内存不足（原图太大），换一张或重启 App 再试"
                    toast("导出失败: 内存不足")
                }
            } catch (e: Exception) {
                pending?.discard(this)
                LogStore.append("[云创] 导出失败: ${e.message}")
                mainHandler.post {
                    recipeStatusText.text = "导出失败: ${e.message}"
                    toast("导出失败: ${e.message}")
                }
            } finally {
                exportingRecipe = false
            }
        }
    }

    /** Full-resolution decode (EXIF-rotated), preserving dimensions. */
    private fun decodeFullResForExport(): Bitmap {
        val picked = pickedImageFile
        if (picked == null || !picked.exists()) {
            val bytes = assets.open("sample_photo.jpg").use { it.readBytes() }
            val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
                ?: throw IllegalStateException("图片无法解码")
            return applyExifRotation(bytes, bitmap)
        }
        // Decode from file: never hold the whole original as a ByteArray
        // on top of the full-res bitmap (OOM on large picks).
        val bitmap = try {
            BitmapFactory.decodeFile(picked.absolutePath)
        } catch (e: OutOfMemoryError) {
            LogStore.append("[云创] 全分辨率解码内存不足，降采样一半重试")
            BitmapFactory.decodeFile(
                picked.absolutePath,
                BitmapFactory.Options().apply { inSampleSize = 2 }
            )
        } ?: throw IllegalStateException("图片无法解码")
        return applyExifRotationFile(picked, bitmap)
    }

    private fun decodeFileSampled(file: File, maxPixel: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, bounds)
        if (bounds.outWidth <= 0) return null
        var sample = 1
        var w = bounds.outWidth
        var h = bounds.outHeight
        while (w / 2 >= maxPixel || h / 2 >= maxPixel) {
            w /= 2; h /= 2; sample *= 2
        }
        val bitmap = BitmapFactory.decodeFile(
            file.absolutePath,
            BitmapFactory.Options().apply { inSampleSize = sample }
        ) ?: return null
        return applyExifRotationFile(file, bitmap)
    }

    private fun applyExifRotationFile(file: File, bitmap: Bitmap): Bitmap {
        return try {
            val orientation = ExifInterface(file.absolutePath).getAttributeInt(
                ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL
            )
            applyExifOrientation(orientation, bitmap)
        } catch (_: Throwable) {
            bitmap
        }
    }

    private fun applyExifOrientation(orientation: Int, bitmap: Bitmap): Bitmap {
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
        var sample = 1
        var w = bounds.outWidth
        var h = bounds.outHeight
        while (w / 2 >= maxPixel || h / 2 >= maxPixel) {
            w /= 2; h /= 2; sample *= 2
        }
        val options = BitmapFactory.Options().apply { inSampleSize = sample }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
    }

    /** Copy EXIF from the picked source (if any) into the exported JPEG. */
    private fun copyExifTo(target: File, width: Int, height: Int) {
        val source = pickedImageFile ?: return
        try {
            val src = ExifInterface(source.absolutePath)
            val dst = ExifInterface(target.absolutePath)
            val tags = listOf(
                ExifInterface.TAG_DATETIME, ExifInterface.TAG_DATETIME_ORIGINAL,
                ExifInterface.TAG_DATETIME_DIGITIZED, ExifInterface.TAG_MAKE,
                ExifInterface.TAG_MODEL, ExifInterface.TAG_ISO_SPEED_RATINGS,
                ExifInterface.TAG_EXPOSURE_TIME, ExifInterface.TAG_F_NUMBER,
                ExifInterface.TAG_FOCAL_LENGTH, ExifInterface.TAG_FLASH,
                ExifInterface.TAG_WHITE_BALANCE, ExifInterface.TAG_GPS_LATITUDE,
                ExifInterface.TAG_GPS_LATITUDE_REF, ExifInterface.TAG_GPS_LONGITUDE,
                ExifInterface.TAG_GPS_LONGITUDE_REF, ExifInterface.TAG_GPS_ALTITUDE,
                ExifInterface.TAG_GPS_ALTITUDE_REF, ExifInterface.TAG_SOFTWARE
            )
            for (tag in tags) {
                src.getAttribute(tag)?.let { dst.setAttribute(tag, it) }
            }
            dst.setAttribute(ExifInterface.TAG_ORIENTATION, "1")
            dst.setAttribute(ExifInterface.TAG_PIXEL_X_DIMENSION, width.toString())
            dst.setAttribute(ExifInterface.TAG_PIXEL_Y_DIMENSION, height.toString())
            dst.saveAttributes()
        } catch (e: Exception) {
            LogStore.append("[云创] EXIF 复制失败（不影响导出）: ${e.message}")
        }
    }

    private fun applyExifRotation(bytes: ByteArray, bitmap: Bitmap): Bitmap {
        return try {
            val exif = ExifInterface(bytes.inputStream())
            val orientation = exif.getAttributeInt(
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
        } catch (e: Exception) {
            bitmap
        }
    }

    companion object {
        private const val ACTION_USB_PERMISSION = "com.evelyn.ztransfer.USB_PERMISSION"
        private const val REQUEST_PICK_PHOTO = 1001
        private const val PIXCAKE_PACKAGE = "com.xiangtian.pixcake"
        private const val LIGHTROOM_PACKAGE = "com.adobe.lrmobile"
    }
}
