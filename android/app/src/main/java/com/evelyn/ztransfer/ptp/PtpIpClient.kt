package com.evelyn.ztransfer.ptp

import android.content.Context
import com.evelyn.ztransfer.Brand
import com.evelyn.ztransfer.LogStore
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.EOFException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * PTP/IP client (CIPA DC-005), ported from iOS PTPIPClient.swift.
 *
 * Packet: [u32 total length incl. 8-byte header][u32 type][payload], LE.
 * Two TCP connections on port 15740: command/data + event.
 * Handshake: InitCommandRequest(GUID+name+version) → InitCommandAck
 * (connection number + camera GUID + name) → on the event socket
 * InitEventRequest(connection number) → InitEventAck.
 *
 * Blocking I/O with socket timeouts; call from a background thread.
 * The serial [gate] ensures one operation in flight at a time.
 */
class PtpIpClient(context: Context) : PtpTransport() {

    private val wifi = WifiNetworkBinder(context)

    private companion object {
        const val PKT_INIT_COMMAND_REQUEST = 1
        const val PKT_INIT_COMMAND_ACK = 2
        const val PKT_INIT_EVENT_REQUEST = 3
        const val PKT_INIT_EVENT_ACK = 4
        const val PKT_INIT_FAIL = 5
        const val PKT_OPERATION_REQUEST = 6
        const val PKT_OPERATION_RESPONSE = 7
        const val PKT_EVENT = 8
        const val PKT_START_DATA = 9
        const val PKT_DATA = 10
        const val PKT_END_DATA = 12
        const val MAX_PACKET = 512 * 1024 * 1024
        const val MAX_SMALL_PACKET = 32 * 1024 * 1024
    }

    /** One PTP/IP stream: a plain TCP socket, or an SSH direct-tcpip
     *  channel when Sony access authentication forces the tunnel. */
    private interface Channel {
        val input: DataInputStream
        val output: OutputStream
        fun setReadTimeout(ms: Int)
        fun close()
    }

    private class SocketChannel(private val socket: Socket) : Channel {
        override val input = DataInputStream(
            BufferedInputStream(socket.getInputStream(), 512 * 1024)
        )
        override val output: OutputStream = socket.getOutputStream()
        override fun setReadTimeout(ms: Int) { socket.soTimeout = ms }
        override fun close() { try { socket.close() } catch (_: Throwable) {} }
    }

    private class SshChannelAdapter(
        private val channel: SshTunnel.SshChannel
    ) : Channel {
        override val input = DataInputStream(
            BufferedInputStream(channel.input, 512 * 1024)
        )
        override val output: OutputStream = channel.output
        override fun setReadTimeout(ms: Int) { channel.setReadTimeout(ms) }
        override fun close() { channel.close() }
    }

    // Nikon wireless downloads chunk via GetPartialObject (4 MB -> 8 MB);
    // Sony (sonySdioActive) stays whole-file GetObject. See PtpTransport.
    override val preferChunkedDownload: Boolean get() = true

    private val gate = ReentrantLock(true)
    @Volatile private var commandChannel: Channel? = null
    @Volatile private var eventChannel: Channel? = null
    @Volatile private var sshTunnel: SshTunnel? = null
    private val commandIn: DataInputStream? get() = commandChannel?.input
    private val commandOut: OutputStream? get() = commandChannel?.output
    private var transactionId = 0L
    @Volatile private var intentionalClose = false
    @Volatile private var disconnectNotified = false
    @Volatile private var connectionGen = 0

    // Fixed GUID: cameras may recognise a paired device by it; keep stable.
    private val clientGuid = "ZTRANSFER-ANDR01".toByteArray(Charsets.US_ASCII) // 16 bytes
    private val clientName = "Z Transfer Android"

    /**
     * Bind to the camera Wi-Fi network, run discovery (brand default
     * always probed on 15740/22/8080; gateway/subnet .1/.2/.254 incl.
     * /16; ARP + interface-bound SSDP/mDNS when nothing answers),
     * then formally connect to the first host whose 15740 answered.
     * Returns the address that actually connected.
     *
     * [accessUsername]/[accessPassword]/[accessFingerprint] are the
     * Sony 访问身份验证信息 fields: only their presence is logged
     * (never the values). When discovery diagnoses SSH access
     * authentication (22 open, 15740 filtered), PTP/IP runs over
     * two SSH direct-tcpip channels to localhost:15740 via the
     * pure-Kotlin [SshTunnel]; the fingerprint is verified before
     * the password is sent.
     */
    fun connect(
        host: String,
        brand: Brand,
        port: Int = 15740,
        accessUsername: String = "",
        accessPassword: String = "",
        accessFingerprint: String = ""
    ): String {
        intentionalClose = false
        disconnectNotified = false
        wifi.acquire(host)
        val hasCredentials = accessUsername.isNotBlank() && accessPassword.isNotBlank()
        val hasFingerprint = SshTunnel.normalizeFingerprint(accessFingerprint).isNotEmpty()
        if (brand == Brand.SONY) {
            LogStore.append(
                "[无线] 索尼访问身份验证信息: " +
                    if (hasCredentials && hasFingerprint) "用户名/密码/指纹均已填写（值不记日志）"
                    else "未填完整（用户名/密码=${if (hasCredentials) "已填" else "未填"}，" +
                        "指纹=${if (hasFingerprint) "已填" else "未填"}）"
            )
        }
        val resolution = CameraDiscovery.discover(
            brand = brand,
            preferred = host,
            gateway = wifi.gatewayIp,
            dhcp = wifi.dhcpIp,
            locals = wifi.localAddresses,
            arpHosts = wifi.arpHosts(),
            bindSocket = { socket -> wifi.bindSocket(socket) },
            ssdpHosts = { wifi.discoverSsdp() },
            arpHostsAfter = { wifi.arpHosts() }
        )

        // Formal attempts: hosts whose 15740 answered first. If none
        // answered, still try the most likely addresses once with the
        // longer formal timeout (probe false-negative insurance) —
        // except when SSH access auth is diagnosed on Sony, where
        // 15740 is filtered by design and retrying only wastes time.
        val formalHosts = LinkedHashSet<String>()
        formalHosts.addAll(resolution.ptpHosts)
        if (formalHosts.isEmpty() && !(brand == Brand.SONY && resolution.sshHost != null)) {
            formalHosts.add(host)
            formalHosts.add(brand.defaultIp)
            wifi.gatewayIp?.let { formalHosts.add(it) }
            LogStore.append(
                "[无线] 探测无 15740 应答，仍正式尝试 ${formalHosts.joinToString(", ")}（长超时兜底）"
            )
        }
        var lastError: Exception? = null
        for (candidate in formalHosts) {
            try {
                connectOnce(candidate, port)
                if (candidate != host) {
                    LogStore.append("[无线] 已通过候选地址 $candidate 连上相机（输入为 $host）")
                }
                return candidate
            } catch (e: Exception) {
                lastError = e
                LogStore.append("[无线] 候选 $candidate 正式连接失败: ${e.message}")
                closeChannelsOnly()
            }
        }
        // Sony access authentication: 15740 is filtered, SSH on 22 is
        // the way in. Tunnel PTP/IP (command + event channels) to
        // localhost:15740 on the camera.
        val sshHost = if (brand == Brand.SONY) resolution.sshHost else null
        if (sshHost != null) {
            if (!hasCredentials || !hasFingerprint) {
                wifi.release()
                val missing = listOfNotNull(
                    if (!hasCredentials) "用户名/密码" else null,
                    if (!hasFingerprint) "主机指纹" else null
                ).joinToString("、")
                throw PtpException(
                    "已确诊索尼访问认证（$sshHost:22 SSH 开着，15740 只在隧道内）。" +
                        "还差$missing：请在相机 MENU→网络→网络选项→访问身份验证信息查看，" +
                        "填到连接页索尼区并保存后重连（指纹核对通过前不会发送密码）"
                )
            }
            try {
                connectViaSsh(sshHost, port, accessUsername, accessPassword, accessFingerprint)
                LogStore.append("[无线] 已通过 SSH 隧道连上相机 $sshHost（PTP/IP 在隧道内）")
                return sshHost
            } catch (e: Exception) {
                lastError = e
                LogStore.append("[无线] SSH 隧道连接失败: ${e.message}")
                closeChannelsOnly()
            }
        }
        wifi.release()
        val guide = CameraDiscovery.failureGuide(brand, resolution, hasCredentials && hasFingerprint)
        LogStore.append("[无线] 连接失败确诊: $guide")
        throw PtpException(
            "无法连接相机: ${lastError?.message ?: "15740 无应答"}。$guide",
            lastError
        )
    }

    /** SSH tunnel + PTP/IP handshake over two direct-tcpip channels. */
    private fun connectViaSsh(
        host: String, port: Int,
        username: String, password: String, fingerprint: String
    ) {
        val tunnel = SshTunnel(
            host = host, port = 22, username = username,
            password = password, expectedFingerprint = fingerprint,
            bindSocket = { socket -> wifi.bindSocket(socket) }
        )
        tunnel.onDisconnect = { reason ->
            if (!intentionalClose) notifyUnexpectedDisconnect(reason)
        }
        sshTunnel = tunnel
        tunnel.connect()
        handshake(
            openCommand = { SshChannelAdapter(tunnel.openChannel("localhost", port)) },
            openEvent = { SshChannelAdapter(tunnel.openChannel("localhost", port)) },
            label = "SSH 隧道内 localhost:$port"
        )
    }

    private fun connectOnce(host: String, port: Int) {
        fun openSocket(what: String): Channel {
            LogStore.append("[无线] 连接$what $host:$port…")
            val socket = Socket()
            socket.tcpNoDelay = true
            // Buffer sizes must be set BEFORE connect: the receive buffer
            // is what the TCP window scale is negotiated from. Defaults
            // (often 64 KB) throttle a fast camera on a high-BDP hotspot
            // link; 1 MB receive / 256 KB send keeps the pipe full.
            try {
                socket.receiveBufferSize = 1024 * 1024
                socket.sendBufferSize = 256 * 1024
            } catch (_: Throwable) {}
            wifi.bindSocket(socket)
            try {
                socket.connect(InetSocketAddress(host, port), 3_500)
            } catch (e: Exception) {
                try { socket.close() } catch (_: Throwable) {}
                throw PtpException(
                    "TCP 连接失败($what): ${e.message}（请确认已加入相机 Wi-Fi 热点）", e
                )
            }
            socket.soTimeout = 6_000
            LogStore.append(
                "[无线] $what socket 缓冲: 接收 ${socket.receiveBufferSize} 字节，" +
                    "发送 ${socket.sendBufferSize} 字节"
            )
            return SocketChannel(socket)
        }
        handshake(
            openCommand = { openSocket("命令通道") },
            openEvent = { openSocket("事件通道") },
            label = "$host:$port"
        )
    }

    /** PTP/IP InitCommand/InitEvent handshake over any channel pair
     *  (plain TCP sockets, or SSH direct-tcpip channels). */
    private fun handshake(
        openCommand: () -> Channel, openEvent: () -> Channel, label: String
    ) {
        val cmd = openCommand()
        commandChannel = cmd
        cmd.setReadTimeout(6_000)
        LogStore.append("[无线] 命令通道已连接($label)，发送 InitCommandRequest…")

        val payload = ByteWriter()
        payload.bytes(clientGuid)
        for (unit in clientName) payload.u16(unit.code)
        payload.u16(0)
        payload.u32(0x00010000)
        sendPacket(cmd.output, PKT_INIT_COMMAND_REQUEST, payload.toByteArray())

        val ack = readPacket(cmd.input, "InitCommandAck")
        if (ack.first == PKT_INIT_FAIL) {
            val reason = try { ByteReader(ack.second).u32() } catch (_: Exception) { 0L }
            throw PtpException("相机拒绝初始化 (InitFail, 原因码 0x${reason.toString(16)})")
        }
        if (ack.first != PKT_INIT_COMMAND_ACK) {
            throw PtpException("意外的数据包类型 ${ack.first}（等待 InitCommandAck）")
        }
        val reader = ByteReader(ack.second)
        val connectionNumber = reader.u32()
        reader.skip(16) // camera GUID
        val name = StringBuilder()
        while (reader.remaining > 4) {
            val unit = reader.u16()
            if (unit == 0) break
            name.append(unit.toChar())
        }
        cameraName = name.toString()
        LogStore.append("[无线] InitCommandAck: 连接号=$connectionNumber, 相机名=${cameraName.ifEmpty { "(空)" }}")

        LogStore.append("[无线] 连接事件通道…")
        val evt = openEvent()
        eventChannel = evt
        evt.setReadTimeout(6_000)
        val eventPayload = ByteWriter()
        eventPayload.u32(connectionNumber)
        sendPacket(evt.output, PKT_INIT_EVENT_REQUEST, eventPayload.toByteArray())
        val eventAck = readPacket(evt.input, "InitEventAck")
        if (eventAck.first != PKT_INIT_EVENT_ACK) {
            throw PtpException("意外的数据包类型 ${eventAck.first}（等待 InitEventAck）")
        }
        LogStore.append("[无线] InitEventAck 收到，双通道握手完成")
        startEventListener(evt, connectionGen)
    }

    private fun closeChannelsOnly() {
        connectionGen++ // stale event listeners must not notify/release Wi-Fi
        try { commandChannel?.close() } catch (_: Throwable) {}
        try { eventChannel?.close() } catch (_: Throwable) {}
        commandChannel = null
        eventChannel = null
        try { sshTunnel?.close() } catch (_: Throwable) {}
        sshTunnel = null
    }

    override fun close() {
        intentionalClose = true
        closeChannelsOnly()
        wifi.release()
        LogStore.append("[无线] 已断开")
    }

    private fun notifyUnexpectedDisconnect(source: String) {
        if (intentionalClose || disconnectNotified) return
        disconnectNotified = true
        LogStore.append("[无线] $source（可能是相机息屏关闭了 Wi-Fi）")
        // Stream may be desynchronised (timeout mid-packet): close both
        // channels so no later operation reads stale bytes.
        intentionalClose = true
        closeChannelsOnly()
        wifi.release()
        onDisconnect?.invoke(source)
    }

    private fun startEventListener(channel: Channel, gen: Int) {
        Thread({
            try {
                channel.setReadTimeout(0) // events are rare; block indefinitely
                while (!intentionalClose && gen == connectionGen) {
                    val packet = readPacket(channel.input, "事件通道")
                    if (packet.first == PKT_EVENT && packet.second.size >= 2) {
                        val code = try { ByteReader(packet.second).u16() } catch (_: Exception) { 0 }
                        LogStore.append("[无线] 相机事件: 0x${code.toString(16).uppercase()}")
                    } else {
                        LogStore.append("[无线] 事件通道收到包类型 ${packet.first}")
                    }
                }
            } catch (e: Throwable) {
                if (!intentionalClose && gen == connectionGen) {
                    LogStore.append("[无线] 事件通道结束: ${e.message}")
                    notifyUnexpectedDisconnect("事件通道结束")
                }
            }
        }, "ptpip-events").apply { isDaemon = true }.start()
    }

    // ---- packet I/O ----

    private fun sendPacket(out: OutputStream, type: Int, payload: ByteArray) {
        val header = ByteWriter()
        header.u32((8 + payload.size).toLong())
        header.u32(type.toLong())
        out.write(header.toByteArray())
        out.write(payload)
        out.flush()
    }

    /** Returns (type, payload). Socket soTimeout must already be set by caller. */
    private fun readPacket(
        input: DataInputStream, context: String, maxPacket: Int = MAX_SMALL_PACKET
    ): Pair<Int, ByteArray> {
        val header = ByteArray(8)
        try {
            input.readFully(header)
        } catch (e: SocketTimeoutException) {
            throw PtpException("超时: 等待相机数据（$context）", e)
        } catch (e: EOFException) {
            throw PtpException("连接已关闭（$context）", e)
        }
        val hr = ByteReader(header)
        val length = hr.u32()
        val type = hr.u32().toInt()
        if (length < 8 || length > maxPacket) {
            throw PtpException("数据格式异常: 包长度 $length（$context）")
        }
        val payload = ByteArray((length - 8).toInt())
        try {
            input.readFully(payload)
        } catch (e: SocketTimeoutException) {
            throw PtpException("超时: 读取包体（$context）", e)
        } catch (e: EOFException) {
            throw PtpException("连接已关闭（$context 包体）", e)
        }
        return type to payload
    }

    // ---- operations ----

    override fun perform(op: Int, params: LongArray, timeoutMs: Int, quiet: Boolean): ByteArray {
        gate.withLock {
            return performLocked(op, params, timeoutMs, quiet)
        }
    }

    private fun performLocked(op: Int, params: LongArray, timeoutMs: Int, quiet: Boolean): ByteArray {
        val socket = commandChannel ?: throw PtpException("连接已关闭")
        val input = commandIn ?: throw PtpException("连接已关闭")
        val out = commandOut ?: throw PtpException("连接已关闭")
        transactionId++
        val tid = transactionId
        if (!quiet) {
            LogStore.append(
                "[无线] → 操作 0x${op.toString(16).uppercase()} tid=$tid 参数=" +
                    params.joinToString(",") { "0x${it.toString(16).uppercase()}" }
            )
        }
        val payload = ByteWriter()
        payload.u32(1) // DataPhaseInfo: no data, or data flows to phone
        payload.u16(op)
        payload.u32(tid)
        for (p in params) payload.u32(p)
        try {
            sendPacket(out, PKT_OPERATION_REQUEST, payload.toByteArray())
        } catch (e: Exception) {
            throw PtpException("发送操作失败: ${e.message}", e)
        }

        val deadline = System.currentTimeMillis() + timeoutMs
        // Presized: an 8 MB GetPartialObject chunk must not pay repeated
        // doubling copies while the camera is streaming.
        val dataPhase = java.io.ByteArrayOutputStream(256 * 1024)
        while (true) {
            val remaining = deadline - System.currentTimeMillis()
            if (remaining <= 0) {
                // Stream is now desynchronised; drop the connection honestly.
                notifyUnexpectedDisconnect("操作 0x${op.toString(16)} 超时")
                throw PtpException("超时: 操作 0x${op.toString(16).uppercase()} 超过 ${timeoutMs / 1000} 秒未完成")
            }
            socket.setReadTimeout(remaining.toInt().coerceAtLeast(1))
            val packet = try {
                readPacket(input, "操作 0x${op.toString(16)}")
            } catch (e: PtpException) {
                if (!intentionalClose) notifyUnexpectedDisconnect("命令通道中断")
                throw e
            }
            when (packet.first) {
                PKT_START_DATA -> {
                    val r = ByteReader(packet.second)
                    r.u32() // tid
                    val total = r.u64()
                    if (!quiet) LogStore.append("[无线] StartData: 数据阶段共 $total 字节")
                }
                PKT_DATA, PKT_END_DATA -> {
                    if (packet.second.size > 4) {
                        dataPhase.write(packet.second, 4, packet.second.size - 4)
                        if (dataPhase.size() > 64 * 1024 * 1024) {
                            throw PtpException("数据阶段超过 64MB 上限（操作 0x${op.toString(16)}）")
                        }
                    }
                }
                PKT_OPERATION_RESPONSE -> {
                    val r = ByteReader(packet.second)
                    val code = r.u16()
                    val respTid = r.u32()
                    if (!quiet) {
                        LogStore.append(
                            "[无线] ← 响应码 0x${code.toString(16).uppercase()}(${ptpResponseName(code)}) " +
                                "tid=$respTid, 数据 ${dataPhase.size()} 字节"
                        )
                    }
                    if (code != 0x2001) {
                        throw PtpException(
                            "操作 0x${op.toString(16).uppercase()} 返回错误码 " +
                                "0x${code.toString(16).uppercase()}(${ptpResponseName(code)})",
                            responseCode = code
                        )
                    }
                    return dataPhase.toByteArray()
                }
                PKT_INIT_FAIL -> {
                    val reason = try { ByteReader(packet.second).u32() } catch (_: Exception) { 0L }
                    throw PtpException("相机拒绝初始化 (InitFail, 原因码 0x${reason.toString(16)})")
                }
                else -> throw PtpException("意外的数据包类型 ${packet.first}（操作响应阶段）")
            }
        }
    }

    override fun openSessionOperation(op: Int, params: LongArray, logLabel: String) {
        gate.withLock {
            val socket = commandChannel ?: throw PtpException("连接已关闭")
            val input = commandIn ?: throw PtpException("连接已关闭")
            val out = commandOut ?: throw PtpException("连接已关闭")
            LogStore.append("[无线] → $logLabel")
            val payload = ByteWriter()
            payload.u32(1)
            payload.u16(op)
            payload.u32(0) // transaction ID 0 for session-open per spec
            for (p in params) payload.u32(p)
            sendPacket(out, PKT_OPERATION_REQUEST, payload.toByteArray())
            socket.setReadTimeout(15_000)
            val packet = readPacket(input, logLabel)
            if (packet.first != PKT_OPERATION_RESPONSE) {
                throw PtpException("意外的数据包类型 ${packet.first}（$logLabel）")
            }
            val code = ByteReader(packet.second).u16()
            LogStore.append("[无线] ← $logLabel 响应码 0x${code.toString(16).uppercase()}(${ptpResponseName(code)})")
            // 0x201E SessionAlreadyOpen is usable (reconnect case).
            if (code != 0x2001 && code != 0x201E) {
                val opName = if (op == PtpOp.OPEN_SESSION) "OpenSession" else "SDIO_OpenSession"
                throw PtpException(
                    "$opName 返回错误码 0x${code.toString(16).uppercase()}(${ptpResponseName(code)})",
                    responseCode = code
                )
            }
            transactionId = 0
        }
    }

    override fun tryHeartbeat(): Boolean {
        if (!gate.tryLock()) return true // busy with real work; not a disconnect
        try {
            deviceInfo(quiet = true, timeoutMs = 6_000)
            return true
        } catch (e: Exception) {
            LogStore.append("[无线] 心跳失败: ${e.message}")
            return false
        } finally {
            gate.unlock()
        }
    }

    override fun downloadWhole(
        handle: Long, out: OutputStream,
        onProgress: (Long, Long) -> Unit,
        isCancelled: () -> Boolean
    ): Long {
        gate.withLock {
            val socket = commandChannel ?: throw PtpException("连接已关闭")
            val input = commandIn ?: throw PtpException("连接已关闭")
            val cmdOut = commandOut ?: throw PtpException("连接已关闭")
            transactionId++
            val tid = transactionId
            LogStore.append("[无线] → GetObject handle=0x${handle.toString(16).uppercase()} tid=$tid")
            val payload = ByteWriter()
            payload.u32(1)
            payload.u16(PtpOp.GET_OBJECT)
            payload.u32(tid)
            payload.u32(handle)
            sendPacket(cmdOut, PKT_OPERATION_REQUEST, payload.toByteArray())

            var totalBytes = -1L
            var written = 0L
            var drained = 0L
            var draining = false
            var lastReport = 0L
            // 1 MB read subchunks: fewer readFully/write calls per file
            // than the old 256 KB, still small enough to notice a cancel
            // request promptly between subchunks.
            val buffer = ByteArray(1024 * 1024)
            val tidScratch = ByteArray(4)
            while (true) {
                socket.setReadTimeout(60_000) // per-packet: flowing data is not a stall
                val header = ByteArray(8)
                try {
                    input.readFully(header)
                } catch (e: Exception) {
                    notifyUnexpectedDisconnect("下载中断")
                    throw PtpException("下载中断: ${e.message}", e)
                }
                val hr = ByteReader(header)
                val length = hr.u32()
                val type = hr.u32().toInt()
                if (length < 8 || length > MAX_PACKET) {
                    throw PtpException("数据格式异常: 下载包长度 $length")
                }
                var payloadRemaining = (length - 8).toInt()
                when (type) {
                    PKT_START_DATA -> {
                        if (payloadRemaining > 1024) throw PtpException("StartData 包异常: $payloadRemaining 字节")
                        val body = ByteArray(payloadRemaining)
                        input.readFully(body)
                        val r = ByteReader(body)
                        r.u32()
                        val rawTotal = r.u64()
                        totalBytes = if (rawTotal < 0) -1 else rawTotal // 0xFFFF.. = unknown
                        LogStore.append("[无线] StartData: 文件共 $totalBytes 字节")
                    }
                    PKT_DATA, PKT_END_DATA -> {
                        if (payloadRemaining >= 4) {
                            input.readFully(tidScratch) // tid
                            payloadRemaining -= 4
                        }
                        while (payloadRemaining > 0) {
                            if (!draining && isCancelled()) {
                                // NEVER abandon the stream mid-data-phase:
                                // unread Data packets would be parsed as
                                // the next operation's response and desync
                                // the protocol. Drain to the response,
                                // discarding bytes, then report cancel.
                                draining = true
                                LogStore.append(
                                    "[无线] 整文件下载取消: 已写 $written 字节，" +
                                        "排空剩余数据阶段至响应包（不落盘，协议保持同步）"
                                )
                            }
                            val chunk = minOf(payloadRemaining, buffer.size)
                            input.readFully(buffer, 0, chunk)
                            if (draining) {
                                drained += chunk
                            } else {
                                out.write(buffer, 0, chunk)
                                written += chunk
                                val now = System.currentTimeMillis()
                                if (now - lastReport >= 200) {
                                    lastReport = now
                                    onProgress(written, totalBytes)
                                }
                            }
                            payloadRemaining -= chunk
                        }
                        if (type == PKT_END_DATA && !draining) {
                            onProgress(written, totalBytes)
                            LogStore.append("[无线] EndData: 已写入 $written 字节")
                        }
                    }
                    PKT_OPERATION_RESPONSE -> {
                        if (payloadRemaining > 4096) throw PtpException("响应包异常: $payloadRemaining 字节")
                        val body = ByteArray(payloadRemaining)
                        input.readFully(body)
                        val code = ByteReader(body).u16()
                        LogStore.append("[无线] ← GetObject 响应码 0x${code.toString(16).uppercase()}(${ptpResponseName(code)})")
                        if (draining) {
                            LogStore.append(
                                "[无线] 排空完成: 丢弃 $drained 字节，通道已让出且协议同步"
                            )
                            throw PtpCancelledException(
                                "整文件下载已取消并排空（让给导入）"
                            )
                        }
                        if (code != 0x2001) {
                            throw PtpException("GetObject 返回错误码 0x${code.toString(16).uppercase()}(${ptpResponseName(code)})")
                        }
                        if (totalBytes > 0 && written < totalBytes) {
                            throw PtpException("下载不完整: 收到 $written 字节，StartData 报告 $totalBytes 字节")
                        }
                        out.flush()
                        return written
                    }
                    PKT_INIT_FAIL -> {
                        if (payloadRemaining > 4096) throw PtpException("InitFail 包异常: $payloadRemaining 字节")
                        val body = ByteArray(payloadRemaining)
                        input.readFully(body)
                        val reason = try { ByteReader(body).u32() } catch (_: Exception) { 0L }
                        throw PtpException("相机拒绝初始化 (InitFail, 原因码 0x${reason.toString(16)})")
                    }
                    else -> throw PtpException("意外的数据包类型 $type（GetObject 数据阶段）")
                }
            }
        }
    }
}
