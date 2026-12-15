package com.evelyn.ztransfer

import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.Locale

/**
 * In-app FTP server for 边拍边传 (Sony/Nikon built-in FTP transfer):
 * camera and phone/tablet join the SAME router Wi-Fi (or phone
 * hotspot), camera MENU → 网络 → FTP传输 points at this device's IP,
 * port 2121, user ztransfer / password 1234, 自动FTP传输 on,
 * 遥控拍摄/智能手机连接 off. Each shot is pushed by the camera as
 * JPG/ARW/MP4 and handed to [onFileReceived] (gallery + imported
 * list + shared dedupe ledger live in CameraManager).
 *
 * Default OFF; only runs while the user enables it on the tether
 * page. Passive mode (PASV/EPSV, what cameras use) plus active
 * PORT/EPRT fallback. Plain FTP only: AUTH/PBSZ/PROT are refused,
 * so the camera's 安全协议 must be off. Files are received fully
 * to a temp file first (camera needs 226 to count it as sent),
 * then the callback decides save/skip-duplicate.
 */
class FtpTetherServer(
    private val tempDir: File,
    private val onFileReceived: (name: String, tempFile: File, sizeBytes: Long) -> Unit,
    private val onProgress: (name: String, receivedBytes: Long, totalBytes: Long) -> Unit,
    private val onStatus: (String) -> Unit
) {
    companion object {
        const val PORT = 2121
        const val USER = "ztransfer"
        const val PASSWORD = "1234"

        /** Local IPv4 addresses (Wi-Fi first) for the instructions UI. */
        fun localIpv4Addresses(): List<String> {
            val wifi = mutableListOf<String>()
            val other = mutableListOf<String>()
            try {
                val interfaces = NetworkInterface.getNetworkInterfaces()
                while (interfaces.hasMoreElements()) {
                    val iface = interfaces.nextElement()
                    if (!iface.isUp || iface.isLoopback) continue
                    val addresses = iface.inetAddresses
                    while (addresses.hasMoreElements()) {
                        val addr = addresses.nextElement()
                        if (addr is Inet4Address && !addr.isLoopbackAddress) {
                            val ip = addr.hostAddress ?: continue
                            if (iface.name.startsWith("wlan") ||
                                iface.name.startsWith("ap")
                            ) wifi.add(ip) else other.add(ip)
                        }
                    }
                }
            } catch (_: Throwable) {}
            return (wifi + other).distinct()
        }
    }

    @Volatile var isRunning: Boolean = false
        private set
    @Volatile private var serverSocket: ServerSocket? = null
    private val sessions = mutableSetOf<Socket>()

    fun start(): Boolean {
        if (isRunning) return true
        return try {
            val socket = ServerSocket()
            socket.reuseAddress = true
            socket.bind(InetSocketAddress(PORT))
            serverSocket = socket
            isRunning = true
            val ips = localIpv4Addresses()
            LogStore.append(
                "[FTP] 服务器已监听端口 $PORT，本机 IP: " +
                    if (ips.isEmpty()) "（未检测到，请确认已连 Wi-Fi）" else ips.joinToString(", ")
            )
            onStatus(
                "FTP 边拍边传已开启：相机填主机 ${ips.firstOrNull() ?: "本机IP"}、" +
                    "端口 $PORT、用户 $USER、密码 $PASSWORD，等待相机连接…"
            )
            Thread({
                while (isRunning) {
                    try {
                        val client = socket.accept()
                        synchronized(sessions) { sessions.add(client) }
                        Thread({ handleSession(client) }, "ftp-session")
                            .apply { isDaemon = true }.start()
                    } catch (e: Throwable) {
                        if (isRunning) {
                            LogStore.append("[FTP] accept 失败: ${e.message}")
                        }
                    }
                }
            }, "ftp-accept").apply { isDaemon = true }.start()
            true
        } catch (e: Throwable) {
            LogStore.append("[FTP] 启动失败: ${e.message}")
            onStatus("FTP 启动失败: ${e.message}。端口 $PORT 可能被占用，关开一次重试")
            isRunning = false
            false
        }
    }

    fun stop() {
        isRunning = false
        try { serverSocket?.close() } catch (_: Throwable) {}
        serverSocket = null
        synchronized(sessions) {
            for (socket in sessions) try { socket.close() } catch (_: Throwable) {}
            sessions.clear()
        }
        LogStore.append("[FTP] 服务器已停止")
        onStatus("FTP 边拍边传未开启")
    }

    private fun handleSession(client: Socket) {
        val remote = client.inetAddress?.hostAddress ?: "?"
        LogStore.append("[FTP] 相机控制连接: $remote")
        onStatus("FTP 相机已连接($remote)，等待拍摄传输…")
        var passiveListener: ServerSocket? = null
        var activeTarget: InetSocketAddress? = null
        var authenticated = false
        var pendingUser = ""
        var alloTotal = 0L
        var renameFrom: String? = null
        try {
            client.soTimeout = 0
            val reader = BufferedReader(
                InputStreamReader(client.getInputStream(), Charsets.UTF_8)
            )
            val writer = client.getOutputStream()
            fun reply(line: String) {
                writer.write("$line\r\n".toByteArray(Charsets.UTF_8))
                writer.flush()
            }
            reply("220 ZTransfer FTP ready")
            while (isRunning) {
                val line = reader.readLine() ?: break
                val command = line.substringBefore(' ').uppercase(Locale.US)
                val argument = line.substringAfter(' ', "").trim()
                // Never log PASS argument.
                if (command != "PASS") {
                    LogStore.append("[FTP] ← $command ${argument.take(80)}")
                } else {
                    LogStore.append("[FTP] ← PASS ****")
                }
                when (command) {
                    "USER" -> {
                        pendingUser = argument
                        reply("331 Password required")
                    }
                    "PASS" -> {
                        authenticated = pendingUser == USER && argument == PASSWORD
                        if (authenticated) {
                            LogStore.append("[FTP] 登录成功($remote)")
                            reply("230 Login successful")
                        } else {
                            LogStore.append("[FTP] 登录失败($remote)：用户名/密码应为 $USER/$PASSWORD")
                            reply("530 Login incorrect")
                        }
                    }
                    "QUIT" -> { reply("221 Bye"); break }
                    "SYST" -> reply("215 UNIX Type: L8")
                    "FEAT" -> {
                        reply("211-Features:")
                        reply(" UTF8")
                        reply("211 End")
                    }
                    "OPTS" -> reply("200 OK")
                    "TYPE", "MODE", "STRU", "NOOP" -> reply("200 OK")
                    "AUTH", "PBSZ", "PROT" ->
                        reply("502 Secure FTP not supported, disable 安全协议 on camera")
                    "PWD", "XPWD" -> reply("257 \"/\" is current directory")
                    "CWD", "XCWD", "CDUP", "XCUP", "MKD", "XMKD", "RMD", "XRMD" ->
                        reply("250 OK") // virtual dirs: accept, files flattened
                    "PASV" -> {
                        if (!authenticated) { reply("530 Not logged in"); continue }
                        try { passiveListener?.close() } catch (_: Throwable) {}
                        val listener = ServerSocket(0)
                        listener.soTimeout = 30_000
                        passiveListener = listener
                        activeTarget = null
                        val ip = localIpFor(client)
                        val parts = ip.split(".")
                        val p = listener.localPort
                        reply(
                            "227 Entering Passive Mode " +
                                "(${parts.joinToString(",")},${p / 256},${p % 256})"
                        )
                    }
                    "EPSV" -> {
                        if (!authenticated) { reply("530 Not logged in"); continue }
                        try { passiveListener?.close() } catch (_: Throwable) {}
                        val listener = ServerSocket(0)
                        listener.soTimeout = 30_000
                        passiveListener = listener
                        activeTarget = null
                        reply("229 Entering Extended Passive Mode (|||${listener.localPort}|)")
                    }
                    "PORT" -> {
                        if (!authenticated) { reply("530 Not logged in"); continue }
                        val nums = argument.split(",").mapNotNull { it.trim().toIntOrNull() }
                        if (nums.size == 6) {
                            activeTarget = InetSocketAddress(
                                nums.take(4).joinToString("."),
                                nums[4] * 256 + nums[5]
                            )
                            reply("200 PORT command successful")
                        } else reply("501 Invalid PORT argument")
                    }
                    "EPRT" -> {
                        if (!authenticated) { reply("530 Not logged in"); continue }
                        // |1|192.168.1.2|1234|
                        val fields = argument.split("|")
                        val port = fields.getOrNull(3)?.toIntOrNull()
                        val addr = fields.getOrNull(2)
                        if (addr != null && port != null) {
                            activeTarget = InetSocketAddress(addr, port)
                            reply("200 EPRT command successful")
                        } else reply("501 Invalid EPRT argument")
                    }
                    "ALLO" -> {
                        alloTotal = argument.substringBefore(' ')
                            .toLongOrNull() ?: 0L
                        reply("202 ALLO ok")
                    }
                    "REST" -> reply("350 Restart position accepted")
                    "ABOR" -> reply("226 Abort successful")
                    "SIZE" -> reply("550 File not found")
                    "MDTM" -> reply("550 File not found")
                    "MFMT" -> reply("213 Modify=; ${argument.substringAfter(' ')}")
                    "DELE" -> reply("250 Deleted") // virtual: nothing stored server-side
                    "RNFR" -> { renameFrom = argument; reply("350 Ready for RNTO") }
                    "RNTO" -> {
                        LogStore.append("[FTP] 重命名 ${renameFrom ?: "?"} → $argument（虚拟目录，忽略）")
                        renameFrom = null
                        reply("250 Rename successful")
                    }
                    "LIST", "NLST", "MLSD", "MLST" -> {
                        if (!authenticated) { reply("530 Not logged in"); continue }
                        val data = openDataConnection(passiveListener, activeTarget)
                        passiveListener = null; activeTarget = null
                        if (data == null) {
                            reply("425 Cannot open data connection")
                        } else {
                            reply("150 Opening data connection")
                            try { data.close() } catch (_: Throwable) {}
                            reply("226 Transfer complete")
                        }
                    }
                    "STOR", "APPE" -> {
                        if (!authenticated) { reply("530 Not logged in"); continue }
                        val rawName = argument.substringAfterLast('/')
                            .substringAfterLast('\\').trim()
                        val name = rawName.ifEmpty { "FTP_${System.currentTimeMillis()}.JPG" }
                        val data = openDataConnection(passiveListener, activeTarget)
                        passiveListener = null; activeTarget = null
                        if (data == null) {
                            reply("425 Cannot open data connection")
                            alloTotal = 0
                            continue
                        }
                        reply("150 Opening data connection for $name")
                        val tempFile = File.createTempFile("ftp_", ".tmp", tempDir)
                        var received = 0L
                        var lastReport = 0L
                        val startMs = System.currentTimeMillis()
                        try {
                            data.soTimeout = 60_000
                            tempFile.outputStream().buffered(256 * 1024).use { out ->
                                val buffer = ByteArray(256 * 1024)
                                val input = data.getInputStream()
                                while (true) {
                                    val n = input.read(buffer)
                                    if (n < 0) break
                                    out.write(buffer, 0, n)
                                    received += n
                                    val now = System.currentTimeMillis()
                                    if (now - lastReport > 200) {
                                        lastReport = now
                                        onProgress(name, received, alloTotal)
                                    }
                                }
                            }
                        } catch (e: Throwable) {
                            LogStore.append("[FTP] 接收 $name 中断($received 字节): ${e.message}")
                            tempFile.delete()
                            try { data.close() } catch (_: Throwable) {}
                            reply("426 Transfer aborted")
                            alloTotal = 0
                            continue
                        }
                        try { data.close() } catch (_: Throwable) {}
                        onProgress(name, received, maxOf(alloTotal, received))
                        val seconds = (System.currentTimeMillis() - startMs) / 1000.0
                        LogStore.append(
                            "[FTP] 接收完成 $name $received 字节" +
                                if (seconds > 0.1) "，${"%.1f".format(received / 1e6 / seconds)} MB/s" else ""
                        )
                        // Callback saves to gallery / skips duplicate;
                        // it owns tempFile deletion.
                        try {
                            onFileReceived(name, tempFile, received)
                        } catch (e: Throwable) {
                            LogStore.append("[FTP] 保存 $name 失败: ${e.message}")
                            tempFile.delete()
                        }
                        alloTotal = 0
                        reply("226 Transfer complete")
                    }
                    else -> reply("502 Command not implemented")
                }
            }
        } catch (e: Throwable) {
            if (isRunning) LogStore.append("[FTP] 会话结束($remote): ${e.message}")
        } finally {
            try { passiveListener?.close() } catch (_: Throwable) {}
            try { client.close() } catch (_: Throwable) {}
            synchronized(sessions) { sessions.remove(client) }
            if (isRunning) onStatus("FTP 边拍边传已开启，等待相机连接…")
        }
    }

    private fun openDataConnection(
        passiveListener: ServerSocket?, activeTarget: InetSocketAddress?
    ): Socket? {
        return try {
            when {
                passiveListener != null -> {
                    val data = passiveListener.accept()
                    try { passiveListener.close() } catch (_: Throwable) {}
                    data
                }
                activeTarget != null -> Socket().apply {
                    connect(activeTarget, 10_000)
                }
                else -> null
            }
        } catch (e: Throwable) {
            LogStore.append("[FTP] 数据连接打开失败: ${e.message}")
            try { passiveListener?.close() } catch (_: Throwable) {}
            null
        }
    }

    /** IP to advertise in PASV: the local address of the control
     *  connection (same subnet as camera), else first Wi-Fi IPv4. */
    private fun localIpFor(client: Socket): String {
        val local = client.localAddress?.hostAddress
        if (!local.isNullOrEmpty() && local != "0.0.0.0" && local.contains('.')) {
            return local
        }
        return localIpv4Addresses().firstOrNull() ?: "127.0.0.1"
    }
}
