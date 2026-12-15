package com.evelyn.ztransfer.ptp

import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import com.evelyn.ztransfer.LogStore
import java.io.OutputStream
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * USB PTP transport via UsbManager bulk endpoints.
 *
 * Container format (USB Still Image class): 12-byte header
 * [u32 length incl. header][u16 type][u16 code][u32 transaction ID],
 * then parameters (command/response) or dataset bytes (data phase).
 * Types: 1=command, 2=data, 3=response, 4=event (interrupt endpoint, unused).
 *
 * A Get-type operation is: send command container → read data container(s)
 * → read response container. Some cameras omit the data phase on error and
 * reply with a response container directly; handled below.
 *
 * This is written to the spec but is UNTESTED on real hardware in this
 * build — every step logs verbosely so a failure is diagnosable from the
 * in-app log. It never reports success it did not observe.
 */
class UsbPtpClient(
    private val usbManager: UsbManager,
    private val device: UsbDevice
) : PtpTransport() {

    private companion object {
        const val CONTAINER_COMMAND = 1
        const val CONTAINER_DATA = 2
        const val CONTAINER_RESPONSE = 3
        // A whole video can arrive as one data container; allow up to ~4GB.
        const val MAX_CONTAINER = 0xFFFFFFFEL
        const val BULK_CHUNK = 64 * 1024
    }

    private val gate = ReentrantLock(true)
    private var connection: UsbDeviceConnection? = null
    private var usbInterface: UsbInterface? = null
    private var bulkIn: UsbEndpoint? = null
    private var bulkOut: UsbEndpoint? = null
    private var transactionId = 0L
    @Volatile private var intentionalClose = false
    @Volatile private var disconnectNotified = false
    private val closeStarted = AtomicBoolean(false)

    /**
     * Claim the still-image interface and find bulk endpoints. Caller must
     * hold USB permission. Every OEM/HarmonyOS quirk (getInterface,
     * openDevice, claimInterface throwing instead of returning false/null)
     * is converted to PtpException so the UI shows an error, never a crash.
     */
    fun open() {
        try {
            openInternal()
        } catch (e: PtpException) {
            cleanupAfterFailedOpen()
            throw e
        } catch (e: Throwable) {
            cleanupAfterFailedOpen()
            throw PtpException("USB 打开失败: ${e.javaClass.simpleName}: ${e.message}", e)
        }
    }

    private fun cleanupAfterFailedOpen() {
        try { connection?.close() } catch (_: Throwable) {}
        connection = null
        usbInterface = null
        bulkIn = null
        bulkOut = null
    }

    private fun openInternal() {
        LogStore.append(
            "[USB] 设备 ${device.deviceName} vendor=0x${device.vendorId.toString(16)} " +
                "product=0x${device.productId.toString(16)} 接口数=${device.interfaceCount}"
        )
        var chosen: UsbInterface? = null
        for (i in 0 until device.interfaceCount) {
            val iface = device.getInterface(i)
            LogStore.append(
                "[USB] 接口 $i class=${iface.interfaceClass} subclass=${iface.interfaceSubclass} " +
                    "protocol=${iface.interfaceProtocol} 端点数=${iface.endpointCount}"
            )
            // Still Image class 6, subclass 1, protocol 1 = PTP.
            if (iface.interfaceClass == UsbConstants.USB_CLASS_STILL_IMAGE && chosen == null) {
                chosen = iface
            }
        }
        val iface = chosen ?: run {
            // Fall back to interface 0 with bulk endpoints, but say so in the log.
            LogStore.append("[USB] 未找到 Still Image(6) 接口，尝试接口 0")
            if (device.interfaceCount == 0) throw PtpException("USB 设备没有可用接口")
            device.getInterface(0)
        }
        var inEp: UsbEndpoint? = null
        var outEp: UsbEndpoint? = null
        for (i in 0 until iface.endpointCount) {
            val ep = iface.getEndpoint(i)
            LogStore.append(
                "[USB] 端点 $i type=${ep.type} direction=${ep.direction} " +
                    "maxPacket=${ep.maxPacketSize} address=0x${ep.address.toString(16)}"
            )
            if (ep.type == UsbConstants.USB_ENDPOINT_XFER_BULK) {
                if (ep.direction == UsbConstants.USB_DIR_IN) inEp = ep else outEp = ep
            }
        }
        bulkIn = inEp ?: throw PtpException("USB 接口没有 bulk IN 端点")
        bulkOut = outEp ?: throw PtpException("USB 接口没有 bulk OUT 端点")

        val conn = try {
            usbManager.openDevice(device)
        } catch (e: Throwable) {
            throw PtpException("openDevice 异常: ${e.javaClass.simpleName}: ${e.message}", e)
        } ?: throw PtpException("UsbManager.openDevice 返回 null（权限未授予或设备被占用）")
        connection = conn
        val claimed = try {
            conn.claimInterface(iface, true)
        } catch (e: Throwable) {
            throw PtpException("claimInterface 异常: ${e.javaClass.simpleName}: ${e.message}", e)
        }
        if (!claimed) {
            throw PtpException("claimInterface 失败（接口被其他 App/系统占用？相机是否在 PTP 模式）")
        }
        usbInterface = iface
        cameraName = device.productName ?: ""
        LogStore.append("[USB] 接口已 claim，bulk IN/OUT 就绪")
    }

    override fun close() {
        intentionalClose = true
        if (!closeStarted.compareAndSet(false, true)) return
        if (gate.tryLock()) {
            try { closeInternal() } finally { gate.unlock() }
        } else {
            // An operation is in flight on another thread. Closing the
            // UsbDeviceConnection under a running bulkTransfer can crash
            // natively on some OEM/HarmonyOS stacks: wait for the gate
            // (transfer timeouts bound the wait) on a daemon thread.
            LogStore.append("[USB] 有传输进行中，延后关闭 USB 连接")
            Thread({
                gate.lock()
                try { closeInternal() } finally { gate.unlock() }
            }, "usb-close").apply { isDaemon = true }.start()
        }
    }

    private fun closeInternal() {
        try {
            val iface = usbInterface
            if (iface != null) connection?.releaseInterface(iface)
        } catch (_: Throwable) {}
        try { connection?.close() } catch (_: Throwable) {}
        connection = null
        usbInterface = null
        bulkIn = null
        bulkOut = null
        LogStore.append("[USB] 已关闭")
    }

    private fun notifyUnexpectedDisconnect(source: String) {
        if (intentionalClose || disconnectNotified) return
        disconnectNotified = true
        LogStore.append("[USB] $source")
        onDisconnect?.invoke(source)
    }

    // ---- bulk I/O ----

    private fun writeAll(bytes: ByteArray, timeoutMs: Int) {
        val conn = connection ?: throw PtpException("USB 未打开")
        val ep = bulkOut ?: throw PtpException("USB bulk OUT 未就绪")
        var offset = 0
        while (offset < bytes.size) {
            val chunk = minOf(bytes.size - offset, BULK_CHUNK)
            val sent = try {
                conn.bulkTransfer(ep, bytes, offset, chunk, timeoutMs)
            } catch (e: Throwable) {
                notifyUnexpectedDisconnect("USB bulk OUT 异常: ${e.message}")
                throw PtpException("USB bulk OUT 异常: ${e.javaClass.simpleName}: ${e.message}", e)
            }
            if (sent <= 0) {
                notifyUnexpectedDisconnect("USB bulk OUT 失败（线缆断开？）")
                throw PtpException("USB bulk OUT 失败 (offset=$offset/${bytes.size})")
            }
            offset += sent
        }
    }

    /** Read exactly [count] bytes into a new array, tolerating short bulk packets. */
    private fun readExact(count: Int, timeoutMs: Int): ByteArray {
        val result = ByteArray(count)
        var offset = 0
        while (offset < count) {
            offset += readInto(result, offset, count - offset, timeoutMs)
        }
        return result
    }

    private fun readInto(buffer: ByteArray, offset: Int, length: Int, timeoutMs: Int): Int {
        val conn = connection ?: throw PtpException("USB 未打开")
        val ep = bulkIn ?: throw PtpException("USB bulk IN 未就绪")
        if (length <= 0 || offset < 0 || offset + length > buffer.size) {
            throw PtpException("USB bulk IN 参数异常 offset=$offset length=$length buffer=${buffer.size}")
        }
        val read = try {
            conn.bulkTransfer(ep, buffer, offset, length, timeoutMs)
        } catch (e: Throwable) {
            notifyUnexpectedDisconnect("USB bulk IN 异常: ${e.message}")
            throw PtpException("USB bulk IN 异常: ${e.javaClass.simpleName}: ${e.message}", e)
        }
        if (read < 0) {
            notifyUnexpectedDisconnect("USB bulk IN 失败/超时（线缆断开或相机无响应）")
            throw PtpException("USB bulk IN 失败/超时")
        }
        if (read == 0) throw PtpException("USB bulk IN 返回 0 字节")
        return read
    }

    private class ContainerHeader(val length: Long, val type: Int, val code: Int, val tid: Long)

    private fun readContainerHeader(timeoutMs: Int): ContainerHeader {
        val header = readExact(12, timeoutMs)
        val r = ByteReader(header)
        val length = r.u32()
        val type = r.u16()
        val code = r.u16()
        val tid = r.u32()
        if (length < 12 || length > MAX_CONTAINER) {
            // length 0xFFFFFFFF = unknown-length data phase (rare); not
            // silently misread — surface it honestly in the log/message.
            throw PtpException("USB 容器长度异常: $length (type=$type code=0x${code.toString(16)})")
        }
        return ContainerHeader(length, type, code, tid)
    }

    private fun sendCommand(op: Int, tid: Long, params: LongArray, timeoutMs: Int) {
        val w = ByteWriter()
        w.u32((12 + params.size * 4).toLong())
        w.u16(CONTAINER_COMMAND)
        w.u16(op)
        w.u32(tid)
        for (p in params) w.u32(p)
        writeAll(w.toByteArray(), timeoutMs)
    }

    private fun checkResponse(header: ContainerHeader, op: Int) {
        // Response payload = parameters (spec: at most 5 u32); drain in
        // chunks so a bogus length cannot force a giant allocation.
        var remaining = header.length - 12
        if (remaining > 64 * 1024) {
            throw PtpException("USB 响应参数异常: $remaining 字节（流已错位，请重连）")
        }
        val drain = ByteArray(4096)
        while (remaining > 0) {
            remaining -= readInto(drain, 0, minOf(remaining, drain.size.toLong()).toInt(), 10_000)
        }
        if (header.code != 0x2001) {
            throw PtpException(
                "操作 0x${op.toString(16).uppercase()} 返回错误码 " +
                    "0x${header.code.toString(16).uppercase()}(${ptpResponseName(header.code)})",
                responseCode = header.code
            )
        }
    }

    // ---- operations ----

    override fun perform(op: Int, params: LongArray, timeoutMs: Int, quiet: Boolean): ByteArray {
        gate.withLock {
            transactionId++
            val tid = transactionId
            if (!quiet) {
                LogStore.append(
                    "[USB] → 操作 0x${op.toString(16).uppercase()} tid=$tid 参数=" +
                        params.joinToString(",") { "0x${it.toString(16).uppercase()}" }
                )
            }
            sendCommand(op, tid, params, timeoutMs)
            val data = java.io.ByteArrayOutputStream()
            val deadline = System.currentTimeMillis() + timeoutMs
            while (true) {
                val remainMs = (deadline - System.currentTimeMillis()).toInt()
                if (remainMs <= 0) throw PtpException("USB 操作 0x${op.toString(16)} 超时（${timeoutMs / 1000} 秒）")
                val header = readContainerHeader(remainMs)
                when (header.type) {
                    CONTAINER_DATA -> {
                        var remaining = header.length - 12
                        val buffer = ByteArray(BULK_CHUNK)
                        while (remaining > 0) {
                            val chunk = minOf(remaining, buffer.size.toLong()).toInt()
                            val read = readInto(buffer, 0, chunk, remainMs)
                            data.write(buffer, 0, read)
                            if (data.size() > 64 * 1024 * 1024) {
                                throw PtpException("USB 数据阶段超过 64MB 上限（操作 0x${op.toString(16)}）")
                            }
                            remaining -= read
                        }
                    }
                    CONTAINER_RESPONSE -> {
                        if (!quiet) {
                            LogStore.append(
                                "[USB] ← 响应码 0x${header.code.toString(16).uppercase()}" +
                                    "(${ptpResponseName(header.code)}) tid=${header.tid}, 数据 ${data.size()} 字节"
                            )
                        }
                        checkResponse(header, op)
                        return data.toByteArray()
                    }
                    else -> throw PtpException("USB 意外容器类型 ${header.type}（操作响应阶段）")
                }
            }
        }
    }

    override fun openSessionOperation(op: Int, params: LongArray, logLabel: String) {
        gate.withLock {
            LogStore.append("[USB] → $logLabel")
            sendCommand(op, 0, params, 15_000)
            val header = readContainerHeader(15_000)
            if (header.type != CONTAINER_RESPONSE) {
                throw PtpException("USB $logLabel 收到容器类型 ${header.type}，期望 response(3)")
            }
            LogStore.append(
                "[USB] ← $logLabel 响应码 0x${header.code.toString(16).uppercase()}(${ptpResponseName(header.code)})"
            )
            val payloadLength = header.length - 12
            if (payloadLength > 64 * 1024) throw PtpException("USB $logLabel 响应异常: $payloadLength 字节")
            if (payloadLength > 0) readExact(payloadLength.toInt(), 10_000)
            if (header.code != 0x2001 && header.code != 0x201E) {
                val opName = if (op == PtpOp.OPEN_SESSION) "OpenSession" else "SDIO_OpenSession"
                throw PtpException(
                    "$opName 返回错误码 0x${header.code.toString(16).uppercase()}(${ptpResponseName(header.code)})",
                    responseCode = header.code
                )
            }
            transactionId = 0
        }
    }

    override fun tryHeartbeat(): Boolean {
        if (!gate.tryLock()) return true
        try {
            deviceInfo(quiet = true, timeoutMs = 6_000)
            return true
        } catch (e: Throwable) {
            LogStore.append("[USB] 心跳失败: ${e.message}")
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
            transactionId++
            val tid = transactionId
            LogStore.append("[USB] → GetObject handle=0x${handle.toString(16).uppercase()} tid=$tid")
            sendCommand(PtpOp.GET_OBJECT, tid, longArrayOf(handle), 15_000)
            var written = 0L
            var drained = 0L
            var draining = false
            var total = -1L
            var lastReport = 0L
            // 1 MB read subchunks (bulkTransfer tolerates short packets;
            // readInto returns whatever one transfer delivered).
            val buffer = ByteArray(1024 * 1024)
            while (true) {
                val header = readContainerHeader(60_000)
                when (header.type) {
                    CONTAINER_DATA -> {
                        var remaining = header.length - 12
                        // Total unknown until response (may be several
                        // containers); progress uses item size upstream.
                        LogStore.append("[USB] 数据容器: $remaining 字节")
                        while (remaining > 0) {
                            if (!draining && isCancelled()) {
                                // Drain to the response container instead
                                // of abandoning the data phase mid-stream
                                // (same desync hazard as PTP/IP).
                                draining = true
                                LogStore.append(
                                    "[USB] 整文件下载取消: 已写 $written 字节，" +
                                        "排空剩余数据容器至响应（不落盘，协议保持同步）"
                                )
                            }
                            val chunk = minOf(remaining, buffer.size.toLong()).toInt()
                            val read = readInto(buffer, 0, chunk, 60_000)
                            if (draining) {
                                drained += read
                            } else {
                                out.write(buffer, 0, read)
                                written += read
                                val now = System.currentTimeMillis()
                                if (now - lastReport >= 200) {
                                    lastReport = now
                                    onProgress(written, total)
                                }
                            }
                            remaining -= read
                        }
                        if (!draining) onProgress(written, total)
                    }
                    CONTAINER_RESPONSE -> {
                        LogStore.append(
                            "[USB] ← GetObject 响应码 0x${header.code.toString(16).uppercase()}(${ptpResponseName(header.code)}), 已写入 $written 字节"
                        )
                        checkResponse(header, PtpOp.GET_OBJECT)
                        if (draining) {
                            LogStore.append(
                                "[USB] 排空完成: 丢弃 $drained 字节，通道已让出且协议同步"
                            )
                            throw PtpCancelledException(
                                "整文件下载已取消并排空（让给导入）"
                            )
                        }
                        out.flush()
                        return written
                    }
                    else -> throw PtpException("USB 意外容器类型 ${header.type}（GetObject 数据阶段）")
                }
            }
        }
    }
}
