package com.evelyn.ztransfer.ptp

import com.evelyn.ztransfer.CameraFileItem
import com.evelyn.ztransfer.LogStore
import com.evelyn.ztransfer.SonyModels
import java.io.OutputStream
import java.util.Calendar

/**
 * Shared PTP (ISO 15740) layer used by both transports:
 * PTP/IP over Wi-Fi ([PtpIpClient]) and USB bulk PTP ([UsbPtpClient]).
 * Ported from the iOS app's PTPIPClient.swift; operation codes, dataset
 * layouts and date parsing are identical.
 *
 * All transport calls are BLOCKING and must run on a background thread.
 * A serial command gate inside each transport guarantees only one PTP
 * operation is in flight at a time (thumbnails / listing / download /
 * heartbeat queue up instead of interleaving, which would corrupt the
 * request/response pairing).
 */
object PtpOp {
    const val GET_DEVICE_INFO = 0x1001
    const val OPEN_SESSION = 0x1002
    const val CLOSE_SESSION = 0x1003
    const val GET_STORAGE_IDS = 0x1004
    const val GET_STORAGE_INFO = 0x1005
    const val GET_NUM_OBJECTS = 0x1006
    const val GET_OBJECT_HANDLES = 0x1007
    const val GET_OBJECT_INFO = 0x1008
    const val GET_OBJECT = 0x1009
    const val GET_THUMB = 0x100A
    const val DELETE_OBJECT = 0x100B
    const val GET_PARTIAL_OBJECT = 0x101B

    // Sony SDIO vendor extensions. Newer bodies (e.g. a7 IV / ILCE-7M4)
    // answer GetStorageIDs with 0x2013 StoreNotAvailable until this
    // sequence has put the camera into contents-transfer mode.
    const val SDIO_CONNECT = 0x9201
    const val SDIO_GET_EXT_DEVICE_INFO = 0x9202
    const val SDIO_OPEN_SESSION = 0x9210
    const val SDIO_SET_CONTENTS_TRANSFER_MODE = 0x9212
}

/**
 * [responseCode] is set only when the camera itself returned a PTP
 * response code (the command/response stream is still in sync, so the
 * caller may log-and-continue). Transport failures (timeout, EOF, USB
 * bulk error) leave it null: the stream may be desynchronised and the
 * connection must not be reused.
 */

class PtpException(
    message: String,
    cause: Throwable? = null,
    val responseCode: Int? = null
) : Exception(message, cause)

/**
 * Low-priority work (thumbnail / preview) yielded the serial channel to
 * an import. This is NOT a transport failure: by the time it is thrown
 * the in-flight operation has either not started, stopped between
 * GetPartialObject chunks, or been drained to its OperationResponse,
 * so the command stream is still in sync and must NOT be disconnected.
 */
class PtpCancelledException(message: String) : Exception(message)

fun ptpResponseName(code: Int): String = when (code) {
    0x2001 -> "OK"
    0x2002 -> "GeneralError"
    0x2003 -> "SessionNotOpen"
    0x2004 -> "InvalidTransactionID"
    0x2005 -> "OperationNotSupported"
    0x2006 -> "ParameterNotSupported"
    0x2007 -> "IncompleteTransfer"
    0x2008 -> "InvalidStorageID"
    0x2009 -> "InvalidObjectHandle"
    0x200A -> "DevicePropNotSupported"
    0x200B -> "InvalidObjectFormatCode"
    0x200F -> "AccessDenied"
    0x2013 -> "StoreNotAvailable"
    0x2014 -> "SpecificationByFormatUnsupported"
    0x2015 -> "NoValidObjectInfo"
    0x2019 -> "DeviceBusy"
    0x201A -> "InvalidParentObject"
    0x201E -> "SessionAlreadyOpen"
    0x201F -> "TransactionCancelled"
    else -> "未知"
}

data class PtpDeviceInfo(
    val manufacturer: String = "",
    val model: String = "",
    val deviceVersion: String = "",
    val serialNumber: String = "",
    val operationsSupported: List<Int> = emptyList()
)

data class PtpObjectInfo(
    val handle: Long,
    val storageId: Long,
    val formatCode: Int,
    val compressedSize: Long,
    val fileName: String,
    val captureMillis: Long?,
    val parentObject: Long,
    val associationType: Int
) {
    /** Folder = Association format 0x3001, or association type set with zero size. */
    val isFolder: Boolean
        get() = formatCode == 0x3001 || (associationType != 0 && compressedSize == 0L)
}

/** Little-endian reader over a PTP dataset. Throws [PtpException] on truncation. */
class ByteReader(private val data: ByteArray) {
    private var offset = 0
    val remaining: Int get() = data.size - offset

    fun u8(): Int {
        if (remaining < 1) throw PtpException("数据格式异常: 读取 u8 越界")
        return data[offset++].toInt() and 0xFF
    }

    fun u16(): Int {
        if (remaining < 2) throw PtpException("数据格式异常: 读取 u16 越界")
        val v = (data[offset].toInt() and 0xFF) or ((data[offset + 1].toInt() and 0xFF) shl 8)
        offset += 2
        return v
    }

    /** Unsigned 32-bit, returned in a Long so handles/storage IDs never go negative. */
    fun u32(): Long {
        if (remaining < 4) throw PtpException("数据格式异常: 读取 u32 越界")
        var v = 0L
        for (i in 0 until 4) v = v or ((data[offset + i].toLong() and 0xFF) shl (8 * i))
        offset += 4
        return v
    }

    fun u64(): Long {
        val lo = u32()
        val hi = u32()
        return lo or (hi shl 32)
    }

    fun skip(n: Int) {
        if (remaining < n) throw PtpException("数据格式异常: 跳过 $n 字节越界")
        offset += n
    }

    /** PTP string: 1-byte char count (incl. NUL) + UTF-16LE. */
    fun ptpString(): String {
        val count = u8()
        if (count == 0) return ""
        val sb = StringBuilder()
        repeat(count) {
            val unit = u16()
            if (unit != 0) sb.append(unit.toChar())
        }
        return sb.toString()
    }

    fun u16Array(): List<Int> {
        val count = u32()
        if (count > 100_000) throw PtpException("数据格式异常: u16 数组长度 $count")
        return List(count.toInt()) { u16() }
    }

    fun u32Array(): List<Long> {
        val count = u32()
        if (count > 1_000_000) throw PtpException("数据格式异常: u32 数组长度 $count")
        return List(count.toInt()) { u32() }
    }
}

/** Little-endian writer for request payloads. */
class ByteWriter {
    private val out = java.io.ByteArrayOutputStream()
    fun u16(v: Int) { out.write(v and 0xFF); out.write((v shr 8) and 0xFF) }
    fun u32(v: Long) { for (i in 0 until 4) out.write(((v shr (8 * i)) and 0xFF).toInt()) }
    fun bytes(b: ByteArray) { out.write(b) }
    fun toByteArray(): ByteArray = out.toByteArray()
}

object PtpParse {
    fun deviceInfo(data: ByteArray): PtpDeviceInfo {
        val r = ByteReader(data)
        r.u16()          // StandardVersion
        r.u32()          // VendorExtensionID
        r.u16()          // VendorExtensionVersion
        r.ptpString()    // VendorExtensionDesc
        r.u16()          // FunctionalMode
        val ops = r.u16Array()
        r.u16Array()     // EventsSupported
        r.u16Array()     // DevicePropertiesSupported
        r.u16Array()     // CaptureFormats
        r.u16Array()     // ImageFormats
        // Trailing strings tolerant: some bodies truncate/omit them.
        fun optString(): String = try { r.ptpString() } catch (_: Exception) { "" }
        return PtpDeviceInfo(
            manufacturer = optString(),
            model = optString(),
            deviceVersion = optString(),
            serialNumber = optString(),
            operationsSupported = ops
        )
    }

    fun objectInfo(handle: Long, data: ByteArray): PtpObjectInfo {
        val r = ByteReader(data)
        val storageId = r.u32()
        val formatCode = r.u16()
        r.u16() // ProtectionStatus
        val compressedSize = r.u32()
        r.u16() // ThumbFormat
        r.u32() // ThumbCompressedSize
        r.u32() // ThumbPixWidth
        r.u32() // ThumbPixHeight
        r.u32() // ImagePixWidth
        r.u32() // ImagePixHeight
        r.u32() // ImageBitDepth
        val parentObject = r.u32()
        val associationType = r.u16()
        r.u32() // AssociationDesc
        r.u32() // SequenceNumber
        val fileName = r.ptpString()
        val capture = try { r.ptpString() } catch (_: Exception) { "" }
        var captureMillis = parsePtpDate(capture)
        if (captureMillis == null && r.remaining > 0) {
            // Fall back to ModificationDate like iOS.
            val modification = try { r.ptpString() } catch (_: Exception) { "" }
            captureMillis = parsePtpDate(modification)
        }
        return PtpObjectInfo(
            handle = handle,
            storageId = storageId,
            formatCode = formatCode,
            compressedSize = compressedSize,
            fileName = fileName,
            captureMillis = captureMillis,
            parentObject = parentObject,
            associationType = associationType
        )
    }

    /** PTP date: YYYYMMDDThhmmss(.s)(Z|±hhmm). Offset honoured, like iOS;
     *  no offset = local timezone. Invalid fields rejected (no lenient rollover). */
    fun parsePtpDate(s: String): Long? {
        val t = s.trim()
        if (t.length < 15 || t[8] != 'T') return null
        val head = t.substring(0, 15)
        if (!head.substring(0, 8).all { it.isDigit() } ||
            !head.substring(9).all { it.isDigit() }
        ) return null
        val year = head.substring(0, 4).toInt()
        val month = head.substring(4, 6).toInt()
        val day = head.substring(6, 8).toInt()
        val hour = head.substring(9, 11).toInt()
        val minute = head.substring(11, 13).toInt()
        val second = head.substring(13, 15).toInt()
        if (month !in 1..12 || day !in 1..31 || hour > 23 || minute > 59 || second > 60) return null
        val rest = t.substring(15)
        val zone = when {
            rest.startsWith("Z") || rest.startsWith("z") || rest.contains("Z") ->
                java.util.TimeZone.getTimeZone("GMT")
            else -> {
                val idx = rest.indexOfFirst { it == '+' || it == '-' }
                if (idx < 0) java.util.TimeZone.getDefault() else {
                    val digits = rest.substring(idx + 1).filter { it.isDigit() }
                    if (digits.length < 4) java.util.TimeZone.getDefault() else {
                        val sign = if (rest[idx] == '-') -1 else 1
                        val offsetMs = sign * (digits.substring(0, 2).toInt() * 3600 +
                            digits.substring(2, 4).toInt() * 60) * 1000
                        java.util.SimpleTimeZone(offsetMs, "PTP")
                    }
                }
            }
        }
        val cal = Calendar.getInstance(zone)
        cal.isLenient = false
        cal.set(year, month - 1, day, hour, minute, second.coerceAtMost(59))
        cal.set(Calendar.MILLISECOND, 0)
        return try { cal.timeInMillis } catch (_: Exception) { null }
    }

    private val mediaExtensions = setOf(
        "jpg", "jpeg", "nef", "nrw", "arw", "srf", "sr2", "hif", "mov", "mp4", "m4v",
        "heif", "heic", "tif", "tiff", "png", "dng", "avi", "mkv"
    )
    private val mediaFormats = setOf(
        0x3801, 0x3802, 0x3804, 0x3807, 0x3808, 0x380B, 0x380D, 0x380E, 0x380F,
        0xB101, 0xB102, 0xB103
    )

    /**
     * ObjectInfo → list item; folders / nameless objects return null.
     * Extension first, format code second; any non-empty unknown file is kept
     * so a photo is never silently filtered out (same policy as iOS).
     */
    fun makeItem(info: PtpObjectInfo): CameraFileItem? {
        if (info.isFolder) return null
        val name = info.fileName.trim()
        if (name.isEmpty()) return null
        val ext = name.substringAfterLast('.', "").lowercase()
        if (ext !in mediaExtensions && info.formatCode !in mediaFormats && info.compressedSize <= 0) {
            return null
        }
        return CameraFileItem(
            handle = info.handle,
            name = name,
            sizeBytes = info.compressedSize,
            captureMillis = info.captureMillis,
            formatCode = info.formatCode
        )
    }
}

/**
 * One PTP transport (Wi-Fi or USB). Implementations provide the wire-level
 * [perform] / [download]; the dataset-level operations are shared here.
 * All methods block; call from a background thread.
 */
abstract class PtpTransport {
    /** Camera friendly name from the handshake, if any. */
    @Volatile var cameraName: String = ""
        protected set

    /** Called once on unexpected disconnect (never for intentional [close]). */
    @Volatile var onDisconnect: ((String) -> Unit)? = null

    /** Run one Get-type / no-data operation, return the data phase bytes. */
    abstract fun perform(op: Int, params: LongArray, timeoutMs: Int, quiet: Boolean): ByteArray

    /**
     * Stream one whole object (GetObject) into [out]; returns bytes
     * written. Progress: (done, total|-1), throttled to >=200 ms by the
     * transport. If [isCancelled] turns true mid-data-phase the
     * transport DRAINS the remaining data phase to the
     * OperationResponse (discarding bytes) and then throws
     * [PtpCancelledException] — abandoning the stream mid-packet would
     * desynchronise every following operation.
     */
    abstract fun downloadWhole(
        handle: Long, out: OutputStream,
        onProgress: (Long, Long) -> Unit,
        isCancelled: () -> Boolean
    ): Long

    /**
     * Wireless transports prefer GetPartialObject chunking for Nikon:
     * each chunk is a complete operation, so a low-priority preview can
     * stop cleanly between chunks instead of draining a whole file, and
     * the request size (not the camera's small Data packets) paces the
     * transfer. Sony keeps whole-file GetObject (field logs: 17-19 MB/s
     * that way; chunking it only adds round trips), and USB keeps
     * whole-file too (bulk endpoint already streams).
     */
    open val preferChunkedDownload: Boolean get() = false

    /** Download one object, dispatching chunked vs whole per above. */
    fun download(
        handle: Long, out: OutputStream,
        onProgress: (Long, Long) -> Unit,
        isCancelled: () -> Boolean = { false }
    ): Long {
        if (isCancelled()) throw PtpCancelledException("下载开始前已取消（让给导入）")
        return if (preferChunkedDownload && !sonySdioActive) {
            downloadChunked(handle, out, onProgress, isCancelled)
        } else {
            downloadWhole(handle, out, onProgress, isCancelled)
        }
    }

    /**
     * Nikon wireless download via GetPartialObject: first chunk 4 MB,
     * doubling to an 8 MB ceiling after each full chunk (small start
     * keeps first-byte latency and cancel granularity low; 8 MB keeps
     * per-operation overhead negligible at Wi-Fi speeds). EOF is a
     * short/empty chunk — ObjectInfo size is only a progress hint,
     * never an EOF test (its u32 size wraps past 4 GB video). If the
     * body rejects GetPartialObject before any byte is written, fall
     * back to whole-file GetObject so no model loses downloads.
     */
    private fun downloadChunked(
        handle: Long, out: OutputStream,
        onProgress: (Long, Long) -> Unit,
        isCancelled: () -> Boolean
    ): Long {
        val totalHint = try {
            objectInfo(handle).compressedSize.takeIf { it > 0 } ?: -1L
        } catch (e: PtpException) {
            if (e.responseCode == null) throw e
            -1L // size hint only; the chunk loop is authoritative
        }
        var chunkSize = 4 * 1024 * 1024
        val maxChunk = 8 * 1024 * 1024
        var offset = 0L
        var chunks = 0
        var lastReport = 0L
        LogStore.append(
            "[无线] Nikon 分块下载 GetPartialObject handle=0x${handle.toString(16).uppercase()} " +
                "起始 4MB 自适应至 8MB，大小提示 $totalHint 字节"
        )
        while (true) {
            if (isCancelled()) {
                LogStore.append("[无线] 分块下载在块间取消（已写 $offset 字节，协议同步）")
                throw PtpCancelledException("分块下载已取消（让给导入）")
            }
            val requested = chunkSize
            val data = try {
                partialObject(handle, offset, requested, timeoutMs = 60_000)
            } catch (e: PtpException) {
                when {
                    offset == 0L && e.responseCode != null -> {
                        LogStore.append(
                            "[无线] GetPartialObject 被拒(${e.message})且未写字节，兜底整文件 GetObject"
                        )
                        return downloadWhole(handle, out, onProgress, isCancelled)
                    }
                    // Exact-multiple file size: probe at offset==size may
                    // be rejected instead of returning 0 bytes.
                    e.responseCode != null && totalHint > 0 && offset >= totalHint -> {
                        LogStore.append("[无线] 分块下载到达文件尾（offset=$offset，大小提示 $totalHint）")
                        out.flush()
                        onProgress(offset, totalHint)
                        return offset
                    }
                    else -> throw e
                }
            }
            if (data.isEmpty()) {
                if (offset == 0L) throw PtpException("分块下载返回空数据 (handle=0x${handle.toString(16)})")
                break
            }
            out.write(data)
            offset += data.size
            chunks++
            val now = System.currentTimeMillis()
            if (now - lastReport >= 200 || data.size < requested) {
                lastReport = now
                onProgress(offset, totalHint)
            }
            if (data.size < requested) break // short chunk = EOF
            if (chunkSize < maxChunk) {
                chunkSize = minOf(maxChunk, chunkSize * 2)
                LogStore.append("[无线] 分块大小自适应提升至 ${chunkSize / (1024 * 1024)}MB")
            }
        }
        out.flush()
        onProgress(offset, totalHint)
        LogStore.append("[无线] 分块下载完成: $offset 字节 / $chunks 块")
        return offset
    }

    /**
     * Session-opening operation with transaction ID 0 (standard
     * OpenSession, or Sony SDIO_OpenSession). [logLabel] is logged
     * verbatim before/after; 0x2001 OK and 0x201E SessionAlreadyOpen
     * both count as success, any other response code throws
     * [PtpException] with [PtpException.responseCode] set.
     */
    abstract fun openSessionOperation(op: Int, params: LongArray, logLabel: String)

    /** Standard PTP OpenSession(session=1) — the Nikon path, unchanged. */
    fun openSession() =
        openSessionOperation(PtpOp.OPEN_SESSION, longArrayOf(1), "OpenSession(session=1)")

    abstract fun close()

    /** Non-blocking liveness probe for the heartbeat: false if gate is busy. */
    abstract fun tryHeartbeat(): Boolean

    /**
     * True once the Sony SDIO sequence below has run on this connection;
     * enables the 0x2013 retry in [storageIds]. Never set for Nikon.
     */
    @Volatile var sonySdioActive: Boolean = false
        private set
    @Volatile private var sonySdioSuccesses = 0

    /**
     * Sony SDIO contents-transfer sequence (a7 IV wireless answered
     * GetStorageIDs with 0x2013 StoreNotAvailable without it):
     *
     * 1. SDIO_OpenSession 0x9210 (session=1, FunctionMode=2
     *    REMOTE_AND_CONTENT_TRANSFER; fallback FunctionMode=1, then
     *    standard OpenSession) — wireless only. Wired USB already opened
     *    the standard session, so callers pass
     *    [includeSdioOpenSession]=false there ("same minus open session").
     * 2. SDIO_Connect 0x9201 (phase, 0, 0) for phases 1 and 2.
     * 3. SDIO_GetExtDeviceInfo 0x9202 (0x012C, 1); on a camera error
     *    code, rerun Connect phases 1+2 and retry with (0x00C8, 1).
     * 4. SDIO_Connect phase 3.
     * 5. SDIO_SetContentsTransferMode 0x9212 (2, 1, 0).
     *
     * Then the caller proceeds to GetDeviceInfo / listing, whose
     * GetStorageIDs retries on 0x2013 (see [storageIds]).
     *
     * Every step is logged. A step the camera rejects with a response
     * code is logged and the sequence continues — older Sony bodies
     * without SDIO keep the pre-1.1 behaviour instead of failing the
     * whole connection, and the final GetStorageIDs result is the
     * honest verdict. Transport-level failures (timeout/EOF, stream
     * desynchronised) still throw immediately.
     */
    fun sonySdioSequence(includeSdioOpenSession: Boolean, modelHint: String = "") {
        sonySdioActive = true
        sonySdioSuccesses = 0
        val generation = SonyModels.generation(modelHint)
        val modelName = SonyModels.displayName(modelHint) ?: modelHint.ifEmpty { "未知型号" }
        LogStore.append(
            "[Sony SDIO] 型号识别: $modelName（提示=$modelHint，世代=$generation）"
        )
        LogStore.append(
            "[Sony SDIO] 开始序列（${if (includeSdioOpenSession) "无线，含 SDIO_OpenSession" else "有线 USB，跳过 SDIO_OpenSession"}）"
        )
        if (includeSdioOpenSession) openSonySdioSession(generation)
        sdioConnectPhase(1)
        sdioConnectPhase(2)
        // Per-generation ExtDeviceInfo version order: old/mid bodies
        // answer 0x00C8, new bodies (a7IV/V, a1, a9III, ZV-E1, FX…)
        // 0x012C. The other version is retried after Connect 1+2.
        val extVersions = if (generation == SonyModels.Generation.OLD ||
            generation == SonyModels.Generation.MID
        ) listOf(0x00C8, 0x012C) else listOf(0x012C, 0x00C8)
        if (!sdioGetExtDeviceInfo(extVersions[0])) {
            LogStore.append(
                "[Sony SDIO] GetExtDeviceInfo(0x${extVersions[0].toString(16).uppercase()}) 被拒，" +
                    "重跑 Connect 阶段 1、2 后改用 0x${extVersions[1].toString(16).uppercase()} 重试"
            )
            sdioConnectPhase(1)
            sdioConnectPhase(2)
            sdioGetExtDeviceInfo(extVersions[1])
        }
        sdioConnectPhase(3)
        setContentsTransferMode(longArrayOf(2, 1, 0), 20_000)
        LogStore.append(
            "[Sony SDIO] 序列完成，接下来读取存储卡" +
                "（GetStorageIDs 空/0x2013 时轮询约 30 秒并轮换传输模式参数）"
        )
    }

    private fun openSonySdioSession(generation: SonyModels.Generation) {
        // FunctionMode 2 = REMOTE_AND_CONTENT_TRANSFER, fallback 1.
        // Old bodies often only accept 1, so they try it first.
        val modes = if (generation == SonyModels.Generation.OLD) {
            intArrayOf(1, 2)
        } else intArrayOf(2, 1)
        for ((index, functionMode) in modes.withIndex()) {
            try {
                LogStore.append(
                    "[Sony SDIO] → SDIO_OpenSession(session=1, FunctionMode=$functionMode" +
                        "${if (functionMode == 2) " REMOTE_AND_CONTENT_TRANSFER" else ""})"
                )
                openSessionOperation(
                    PtpOp.SDIO_OPEN_SESSION,
                    longArrayOf(1, functionMode.toLong()),
                    "SDIO_OpenSession(session=1, FunctionMode=$functionMode)"
                )
                LogStore.append("[Sony SDIO] ← SDIO_OpenSession(FunctionMode=$functionMode) 成功")
                return
            } catch (e: PtpException) {
                if (e.responseCode == null) throw e
                LogStore.append(
                    "[Sony SDIO] SDIO_OpenSession(FunctionMode=$functionMode) 失败: ${e.message}" +
                        if (index == 0) "，改用 FunctionMode=${modes[1]} 重试"
                        else "，改用标准 OpenSession 兜底"
                )
            }
        }
        // Last resort for bodies without SDIO_OpenSession: standard
        // session, then the rest of the sequence is still attempted.
        // If this also fails there is no session at all — propagate.
        openSession()
        LogStore.append("[Sony SDIO] 标准 OpenSession 兜底成功，继续 SDIO 后续步骤")
    }

    private fun sdioConnectPhase(phase: Int): Boolean =
        sdioStep("SDIO_Connect(phase=$phase, 0, 0)") {
            perform(PtpOp.SDIO_CONNECT, longArrayOf(phase.toLong(), 0, 0), 20_000, false)
        }

    private fun sdioGetExtDeviceInfo(version: Int): Boolean {
        val label = "SDIO_GetExtDeviceInfo(0x${version.toString(16).uppercase()}, 1)"
        var dataSize = -1
        val ok = sdioStep(label) {
            dataSize = perform(
                PtpOp.SDIO_GET_EXT_DEVICE_INFO,
                longArrayOf(version.toLong(), 1), 20_000, false
            ).size
        }
        if (ok) LogStore.append("[Sony SDIO] $label 返回 $dataSize 字节扩展设备信息")
        return ok
    }

    /**
     * Run one SDIO step with before/after logging. Returns false when
     * the camera rejected it with a response code (stream still in
     * sync, sequence continues); transport failures rethrow.
     */
    private fun sdioStep(label: String, block: () -> Unit): Boolean {
        LogStore.append("[Sony SDIO] → $label")
        return try {
            block()
            sonySdioSuccesses++
            LogStore.append("[Sony SDIO] ← $label 成功")
            true
        } catch (e: PtpException) {
            if (e.responseCode == null) throw e
            LogStore.append("[Sony SDIO] ← $label 失败（相机响应码拒绝）: ${e.message}，继续后续步骤")
            false
        }
    }

    private fun setContentsTransferMode(params: LongArray, timeoutMs: Int): Boolean =
        sdioStep("SDIO_SetContentsTransferMode(${params.joinToString(", ")})") {
            perform(PtpOp.SDIO_SET_CONTENTS_TRANSFER_MODE, params, timeoutMs, false)
        }

    fun deviceInfo(quiet: Boolean = false, timeoutMs: Int = 20_000): PtpDeviceInfo =
        PtpParse.deviceInfo(perform(PtpOp.GET_DEVICE_INFO, longArrayOf(), timeoutMs, quiet))

    /**
     * GetStorageIDs. Nikon (and any non-SDIO connection): one attempt,
     * exactly as before. Sony after the SDIO sequence: A7M4 fw3.02
     * wireless can answer OK with an EMPTY list (or 0x2013
     * StoreNotAvailable) for a while after
     * SDIO_SetContentsTransferMode — the store becomes available
     * asynchronously. Poll for ~30s with backoff (1,1,2,2,3,3,5…s),
     * and if it stays empty, rotate SetContentsTransferMode parameter
     * variants (1,1,0) → Connect phase 3 + (2,0,0) → (1,0,0), logging
     * every attempt so a field log shows exactly what the body did.
     */
    fun storageIds(): List<Long> {
        if (!sonySdioActive) {
            return ByteReader(
                perform(PtpOp.GET_STORAGE_IDS, longArrayOf(), 20_000, false)
            ).u32Array()
        }
        // If every SDIO step was rejected (very old body without SDIO),
        // a long poll only delays the honest error: cap at ~8s. Bodies
        // that accepted SDIO (A7M4 fw3.02 empty-list case) get ~30s.
        val budgetMs = if (sonySdioSuccesses > 0) 30_000L else 8_000L
        if (sonySdioSuccesses == 0) {
            LogStore.append("[Sony SDIO] SDIO 步骤均被拒（老机型可能不支持），存储卡轮询缩短为约 8 秒")
        }
        val deadline = System.currentTimeMillis() + budgetMs
        val backoffMs = longArrayOf(1_000, 1_000, 2_000, 2_000, 3_000, 3_000, 5_000, 5_000)
        // (elapsed threshold ms, params, rerun Connect phase 3 first)
        val variants = listOf(
            Triple(6_000L, longArrayOf(1, 1, 0), false),
            Triple(14_000L, longArrayOf(2, 0, 0), true),
            Triple(22_000L, longArrayOf(1, 0, 0), false)
        )
        var variantIndex = 0
        val startMs = System.currentTimeMillis()
        var attempt = 0
        var lastProblem = "空列表"
        while (true) {
            attempt++
            val elapsed = System.currentTimeMillis() - startMs
            try {
                LogStore.append(
                    "[Sony SDIO] → GetStorageIDs 第 $attempt 次（已等 ${elapsed / 1000} 秒/上限约 ${budgetMs / 1000} 秒）"
                )
                val ids = ByteReader(
                    perform(PtpOp.GET_STORAGE_IDS, longArrayOf(), 20_000, false)
                ).u32Array()
                if (ids.isNotEmpty()) {
                    LogStore.append(
                        "[Sony SDIO] ← GetStorageIDs 成功（第 $attempt 次，" +
                            "等了 ${elapsed / 1000} 秒）: ${ids.size} 张存储卡 " +
                            ids.joinToString(", ") { "0x${it.toString(16).uppercase()}" }
                    )
                    return ids
                }
                lastProblem = "返回空列表（相机没有返回存储卡）"
                LogStore.append("[Sony SDIO] ← GetStorageIDs $lastProblem，继续轮询")
            } catch (e: PtpException) {
                if (e.responseCode != 0x2013) throw e
                lastProblem = "返回 0x2013(StoreNotAvailable)"
                LogStore.append("[Sony SDIO] ← GetStorageIDs $lastProblem，继续轮询")
            }
            val now = System.currentTimeMillis()
            if (now >= deadline) break
            // Rotate contents-transfer-mode parameters when due.
            while (variantIndex < variants.size &&
                now - startMs >= variants[variantIndex].first
            ) {
                val (_, params, reconnectPhase3) = variants[variantIndex]
                variantIndex++
                LogStore.append(
                    "[Sony SDIO] 存储卡仍不可用，轮换传输模式参数 " +
                        "(${params.joinToString(", ")})" +
                        if (reconnectPhase3) "（先重跑 SDIO_Connect 阶段 3）" else ""
                )
                if (reconnectPhase3) sdioConnectPhase(3)
                setContentsTransferMode(params, 8_000)
            }
            val sleepMs = minOf(
                backoffMs[minOf(attempt - 1, backoffMs.size - 1)],
                (deadline - System.currentTimeMillis()).coerceAtLeast(0)
            )
            if (sleepMs <= 0) break
            try {
                Thread.sleep(sleepMs)
            } catch (ie: InterruptedException) {
                Thread.currentThread().interrupt()
                throw PtpException("GetStorageIDs 轮询被中断", ie)
            }
        }
        throw PtpException(
            "索尼相机约 ${budgetMs / 1000} 秒内未返回存储卡（GetStorageIDs 共试 $attempt 次，" +
                "最后一次$lastProblem，已轮换 SetContentsTransferMode 参数）。" +
                "请确认：相机已插卡、停留在 Wi-Fi/传送连接界面未息屏，" +
                "菜单里传送/PC 远程功能已开启；断开后重新连接再试，" +
                "仍不行把日志页全文发给 Evelyn"
        )
    }

    /**
     * Handles in one folder. Nikon note (from iOS field testing): parent
     * 0xFFFFFFFF returns only the root level (usually just DCIM), so callers
     * must BFS down folder handles. parent 0 = direct children of root.
     */
    fun objectHandles(storageId: Long, parent: Long, formatCode: Int = 0): List<Long> =
        ByteReader(
            perform(
                PtpOp.GET_OBJECT_HANDLES,
                longArrayOf(storageId, formatCode.toLong(), parent),
                45_000, true
            )
        ).u32Array()

    fun objectInfo(handle: Long): PtpObjectInfo =
        PtpParse.objectInfo(
            handle,
            perform(PtpOp.GET_OBJECT_INFO, longArrayOf(handle), 15_000, true)
        )

    /**
     * Delete one object from the camera card (DeleteObject 0x100B,
     * params: handle + formatCode 0 = any). No data phase; both
     * transports return on the response packet. Callers MUST have
     * explicit user confirmation first — this is irreversible.
     */
    fun deleteObject(handle: Long) {
        perform(PtpOp.DELETE_OBJECT, longArrayOf(handle, 0L), 30_000, false)
    }

    /**
     * Thumbnail. Sony bodies (A7M4 field report: list + preview work,
     * GetThumb fails) fall back to extracting the embedded JPEG
     * preview via GetPartialObject: read the file head, parse
     * EXIF/TIFF IFDs for JPEGInterchangeFormat (0x0201/0x0202) or
     * strip preview (0x0111/0x0117), fetch that range if needed.
     * Works wired + wireless, all Sony models (gated on the SDIO
     * sequence having run). Result is cached by CameraManager.
     */
    fun thumb(handle: Long, isCancelled: () -> Boolean = { false }): ByteArray {
        if (isCancelled()) throw PtpCancelledException("缩略图开始前已取消（让给导入）")
        try {
            val data = perform(PtpOp.GET_THUMB, longArrayOf(handle), 15_000, true)
            if (data.isNotEmpty()) return data
            if (!sonySdioActive) {
                throw PtpException("GetThumb 返回空数据 (handle=0x${handle.toString(16)})")
            }
            LogStore.append("[缩略图] GetThumb 返回空，索尼改用内嵌预览提取 handle=0x${handle.toString(16)}")
        } catch (e: PtpException) {
            if (!sonySdioActive) throw e
            LogStore.append(
                "[缩略图] GetThumb 失败: ${e.message}，索尼改用 GetPartialObject 提取内嵌预览 " +
                    "handle=0x${handle.toString(16)}"
            )
        }
        // The fallback below costs a 1 MB head read plus a preview-range
        // read — never start it once an import wants the channel. The
        // GetThumb operation above already completed, so stopping here
        // keeps the stream in sync.
        if (isCancelled()) {
            LogStore.append("[缩略图] 索尼内嵌预览兜底开始前取消（让给导入，协议同步）")
            throw PtpCancelledException("缩略图兜底已取消（让给导入）")
        }
        return sonyEmbeddedPreview(handle, isCancelled)
    }

    private fun partialObject(
        handle: Long, offset: Long, maxBytes: Int, timeoutMs: Int = 25_000
    ): ByteArray =
        perform(
            PtpOp.GET_PARTIAL_OBJECT,
            longArrayOf(handle, offset, maxBytes.toLong()),
            timeoutMs, true
        )

    private fun sonyEmbeddedPreview(
        handle: Long, isCancelled: () -> Boolean = { false }
    ): ByteArray {
        val headSize = 1024 * 1024
        val head = partialObject(handle, 0, headSize)
        LogStore.append("[缩略图] GetPartialObject 头部 ${head.size} 字节")
        if (head.size < 16) throw PtpException("内嵌预览提取失败: 文件头部太小 (${head.size} 字节)")
        val candidate = EmbeddedPreview.find(head)
            ?: throw PtpException("内嵌预览提取失败: 头部未找到 EXIF/TIFF 预览索引")
        LogStore.append(
            "[缩略图] 内嵌预览索引: offset=${candidate.first} length=${candidate.second}"
        )
        val (offset, length) = candidate
        val jpeg: ByteArray = if (offset + length <= head.size) {
            head.copyOfRange(offset.toInt(), (offset + length).toInt())
        } else {
            if (isCancelled()) {
                LogStore.append("[缩略图] 内嵌预览范围读取前取消（让给导入，协议同步）")
                throw PtpCancelledException("缩略图预览范围读取已取消（让给导入）")
            }
            partialObject(handle, offset, length.toInt())
        }
        if (jpeg.size < 4 || jpeg[0] != 0xFF.toByte() || jpeg[1] != 0xD8.toByte()) {
            throw PtpException("内嵌预览提取失败: 预览数据不是 JPEG (${jpeg.size} 字节)")
        }
        LogStore.append("[缩略图] 内嵌预览提取成功: ${jpeg.size} 字节 JPEG")
        return jpeg
    }
}

/**
 * Finds an embedded JPEG preview (offset, length) in a JPEG EXIF APP1
 * segment or a TIFF/ARW header, from a possibly truncated head buffer.
 * Offsets are absolute file offsets. All reads are bounds-checked;
 * malformed data yields null, never a crash.
 */
internal object EmbeddedPreview {

    fun find(head: ByteArray): Pair<Long, Long>? {
        val candidates = mutableListOf<Pair<Long, Long>>()
        if (head.size >= 4 && head[0] == 0xFF.toByte() && head[1] == 0xD8.toByte()) {
            findJpegExif(head)?.let { tiffBase -> parseTiff(head, tiffBase, candidates) }
        } else if (isTiffHeader(head, 0)) {
            parseTiff(head, 0, candidates)
        }
        return candidates
            .filter { it.second in 2_048..4_194_304 && it.first > 0 }
            .maxByOrNull { it.second }
    }

    private fun isTiffHeader(b: ByteArray, base: Int): Boolean =
        b.size >= base + 4 &&
            ((b[base] == 'I'.code.toByte() && b[base + 1] == 'I'.code.toByte() &&
                b[base + 2] == 42.toByte() && b[base + 3] == 0.toByte()) ||
                (b[base] == 'M'.code.toByte() && b[base + 1] == 'M'.code.toByte() &&
                    b[base + 2] == 0.toByte() && b[base + 3] == 42.toByte()))

    /** Returns absolute offset of the TIFF header inside EXIF APP1. */
    private fun findJpegExif(b: ByteArray): Int? {
        var pos = 2
        while (pos + 4 <= b.size) {
            if (b[pos] != 0xFF.toByte()) return null
            val marker = b[pos + 1].toInt() and 0xFF
            if (marker == 0xDA || marker == 0xD9) return null // SOS / EOI
            val segLen = ((b[pos + 2].toInt() and 0xFF) shl 8) or (b[pos + 3].toInt() and 0xFF)
            if (segLen < 2) return null
            if (marker == 0xE1 && pos + 10 <= b.size &&
                b[pos + 4] == 'E'.code.toByte() && b[pos + 5] == 'x'.code.toByte() &&
                b[pos + 6] == 'i'.code.toByte() && b[pos + 7] == 'f'.code.toByte() &&
                b[pos + 8] == 0.toByte() && b[pos + 9] == 0.toByte()
            ) {
                val tiffBase = pos + 10
                return if (isTiffHeader(b, tiffBase)) tiffBase else null
            }
            pos += 2 + segLen
        }
        return null
    }

    private fun parseTiff(
        b: ByteArray, base: Int, out: MutableList<Pair<Long, Long>>
    ) {
        val little = b[base] == 'I'.code.toByte()
        fun u16(at: Int): Int? {
            if (at < 0 || at + 2 > b.size) return null
            val x = b[at].toInt() and 0xFF
            val y = b[at + 1].toInt() and 0xFF
            return if (little) x or (y shl 8) else (x shl 8) or y
        }
        fun u32(at: Int): Long? {
            if (at < 0 || at + 4 > b.size) return null
            var v = 0L
            if (little) {
                for (i in 3 downTo 0) v = (v shl 8) or (b[at + i].toLong() and 0xFF)
            } else {
                for (i in 0..3) v = (v shl 8) or (b[at + i].toLong() and 0xFF)
            }
            return v
        }
        // Value of a LONG/SHORT entry: inline if it fits, else via offset.
        fun entryValue(entryAt: Int, type: Int, count: Long): Long? {
            val typeSize = when (type) {
                3 -> 2; 4 -> 4; 9 -> 4; else -> return null
            }
            if (count < 1) return null
            return if (typeSize * count <= 4) {
                if (type == 3) u16(entryAt + 8)?.toLong() else u32(entryAt + 8)
            } else {
                val valueOffset = u32(entryAt + 8) ?: return null
                val at = base + valueOffset.toInt()
                if (type == 3) u16(at)?.toLong() else u32(at)
            }
        }

        val ifdQueue = ArrayDeque<Long>()
        u32(base + 4)?.let { ifdQueue.addLast(it) }
        var visited = 0
        while (ifdQueue.isNotEmpty() && visited < 8) {
            val ifdOffset = ifdQueue.removeFirst()
            visited++
            val ifdAt = base + ifdOffset.toInt()
            val count = u16(ifdAt) ?: continue
            if (count > 512) continue
            var jpegOffset: Long? = null
            var jpegLength: Long? = null
            var stripOffset: Long? = null
            var stripLength: Long? = null
            for (i in 0 until count) {
                val entryAt = ifdAt + 2 + i * 12
                val tag = u16(entryAt) ?: break
                val type = u16(entryAt + 2) ?: break
                val valueCount = u32(entryAt + 4) ?: break
                when (tag) {
                    0x0201 -> jpegOffset = entryValue(entryAt, type, valueCount)
                    0x0202 -> jpegLength = entryValue(entryAt, type, valueCount)
                    0x0111 -> stripOffset = entryValue(entryAt, type, valueCount)
                    0x0117 -> stripLength = entryValue(entryAt, type, valueCount)
                    0x014A -> { // SubIFDs: preview IFDs in ARW
                        val sub = entryValue(entryAt, type, valueCount)
                        if (sub != null && valueCount in 1..4) {
                            if (valueCount == 1L) {
                                ifdQueue.addLast(sub)
                            } else {
                                val arrayAt = base + (u32(entryAt + 8)?.toInt() ?: -1)
                                for (j in 0 until valueCount.toInt()) {
                                    u32(arrayAt + j * 4)?.let { ifdQueue.addLast(it) }
                                }
                            }
                        }
                    }
                }
            }
            if (jpegOffset != null && jpegLength != null) {
                out.add((base + jpegOffset) to jpegLength)
            }
            if (stripOffset != null && stripLength != null) {
                // Only accept strip data that is actually JPEG when the
                // bytes are already in the head buffer (RAW strips are not).
                val at = base + stripOffset
                if (at + 2 > b.size ||
                    (b[at.toInt()] == 0xFF.toByte() && b[at.toInt() + 1] == 0xD8.toByte())
                ) {
                    out.add(at to stripLength)
                }
            }
            val nextAt = ifdAt + 2 + count * 12
            u32(nextAt)?.let { if (it != 0L) ifdQueue.addLast(it) }
        }
    }
}
