package com.evelyn.ztransfer.ptp

import com.evelyn.ztransfer.LogStore
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream
import java.math.BigInteger
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.security.spec.RSAPublicKeySpec
import java.util.Base64
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Minimal pure-Kotlin SSH-2 client for Sony access-authentication
 * bodies (A7M5 class): PTP/IP 15740 is only reachable inside an SSH
 * tunnel (`ssh -L 15740:localhost:15740 user@camera`). No external
 * dependencies (offline build has no SSH library; JCA provides
 * ECDH/AES-CTR/HMAC).
 *
 * Implemented subset (RFC 4252/4253/4254):
 *  - kex: ecdh-sha2-nistp256 (preferred) / nistp384 / nistp521
 *  - host key: rsa-sha2-256/512, ecdsa-sha2-nistp256/384/521, ssh-rsa
 *  - cipher: aes128-ctr (preferred) / aes192-ctr / aes256-ctr
 *  - MAC: hmac-sha2-256 (preferred) / -256-etm / -512 / -512-etm
 *  - auth: password, keyboard-interactive fallback
 *  - channels: direct-tcpip with window flow control (PTP/IP needs
 *    two: command + event)
 *  - strict-kex (kex-strict-*-v00@openssh.com): sequence reset
 *    after NEWKEYS, no extraneous messages during initial kex
 *
 * Security contract:
 *  - The host-key SHA256 fingerprint is compared against the value
 *    the user copied from the camera BEFORE any password is sent;
 *    blank fingerprint = refuse to connect (no blind trust).
 *  - Host-key signature over the exchange hash is verified (a
 *    fingerprint match alone does not stop a MITM replaying the
 *    same public-key blob with its own ECDH).
 *  - Password and full fingerprint are never logged.
 * Not implemented: public-key auth, shell/exec, rekey (a server
 * rekey request closes the tunnel with an explicit error instead
 * of silently desynchronising the stream).
 */
class SshTunnel(
    private val host: String,
    private val port: Int = 22,
    private val username: String,
    private var password: String,
    private val expectedFingerprint: String,
    private val bindSocket: (Socket) -> Unit = {}
) {
    @Volatile var onDisconnect: ((String) -> Unit)? = null
    @Volatile private var closed = false
    @Volatile private var intentionalClose = false

    private var socket: Socket? = null
    private var rawIn: InputStream? = null
    private var rawOut: OutputStream? = null

    private val sendLock = Any()
    private var sendSeq = 0L
    private var recvSeq = 0L
    private var strictKex = false

    private var sendCipher: Cipher? = null
    private var recvCipher: Cipher? = null
    private var sendMacKey: ByteArray? = null
    private var recvMacKey: ByteArray? = null
    private var sendMacAlg = "hmac-sha2-256"
    private var recvMacAlg = "hmac-sha2-256"
    private var sendEtm = false
    private var recvEtm = false

    private val channels = ConcurrentHashMap<Int, SshChannel>()
    private val nextChannelId = AtomicInteger(0)
    @Volatile private var readerStarted = false

    companion object {
        const val CLIENT_BANNER = "SSH-2.0-ZTransfer_1.5"
        // 8 MB channel window (adjust sent at half consumed) and 256 KB
        // max channel packet: the old 2 MB / 32 KB pair made the camera
        // pause for window adjusts and split data into small SSH packets
        // during whole-file GetObject streaming.
        private const val CHANNEL_WINDOW = 8 * 1024 * 1024
        private const val CHANNEL_MAX_PACKET = 256 * 1024
        private const val MAX_PACKET_LENGTH = 1024 * 1024

        /** Normalise a user-entered fingerprint: strip whitespace,
         *  SHA256: prefix, base64 padding; base64url == base64. */
        fun normalizeFingerprint(raw: String): String {
            var text = raw.filter { !it.isWhitespace() }
                .trim('"', '\'', '`', '<', '>', '[', ']', '(', ')', '{', '}')
            if (text.lowercase().startsWith("sha256:")) {
                text = text.substring("sha256:".length)
            }
            text = text.replace('-', '+').replace('_', '/').trimEnd('=')
            return text
        }

        /** True when [entered] (base64 or 64-hex, optional colons)
         *  matches the SHA256 [digest] of the host-key blob. */
        fun fingerprintMatches(entered: String, digest: ByteArray): Boolean {
            val norm = normalizeFingerprint(entered)
            if (norm.isEmpty()) return false
            val b64 = Base64.getEncoder().withoutPadding().encodeToString(digest)
            if (norm == b64) return true
            val hexEntered = norm.replace(":", "").lowercase()
            if (hexEntered.length == 64 && hexEntered.all { it in "0123456789abcdef" }) {
                val hexActual = digest.joinToString("") { "%02x".format(it) }
                return hexEntered == hexActual
            }
            return false
        }

        fun fingerprintBase64(digest: ByteArray): String =
            Base64.getEncoder().withoutPadding().encodeToString(digest)

        /** Log-safe form: first/last 4 chars only. */
        fun fingerprintForLog(value: String): String {
            val text = normalizeFingerprint(value)
            return if (text.length > 10) {
                "${text.take(4)}…${text.takeLast(4)}(${text.length} 位)"
            } else "(过短,${text.length} 位)"
        }
    }

    // ---------- SSH wire helpers (big-endian, RFC 4251) ----------

    private class Writer {
        private val out = ByteArrayOutputStream()
        fun byte(v: Int) { out.write(v and 0xFF) }
        fun boolean(v: Boolean) { byte(if (v) 1 else 0) }
        fun uint32(v: Long) {
            out.write(((v ushr 24) and 0xFF).toInt())
            out.write(((v ushr 16) and 0xFF).toInt())
            out.write(((v ushr 8) and 0xFF).toInt())
            out.write((v and 0xFF).toInt())
        }
        fun bytes(b: ByteArray) { out.write(b) }
        fun string(b: ByteArray) { uint32(b.size.toLong()); out.write(b) }
        fun string(s: String) { string(s.toByteArray(Charsets.UTF_8)) }
        fun nameList(list: List<String>) { string(list.joinToString(",")) }
        fun mpint(b: ByteArray) {
            var v = b
            while (v.size > 1 && v[0].toInt() == 0 && (v[1].toInt() and 0x80) == 0) {
                v = v.copyOfRange(1, v.size)
            }
            if (v.isEmpty() || (v.size == 1 && v[0].toInt() == 0)) {
                uint32(0); return
            }
            if ((v[0].toInt() and 0x80) != 0) v = byteArrayOf(0) + v
            string(v)
        }
        fun toByteArray(): ByteArray = out.toByteArray()
    }

    private class Reader(private val data: ByteArray) {
        private var pos = 0
        val remaining: Int get() = data.size - pos
        fun byte(): Int {
            if (pos >= data.size) throw PtpException("SSH 数据截断")
            return data[pos++].toInt() and 0xFF
        }
        fun boolean(): Boolean = byte() != 0
        fun uint32(): Long {
            if (remaining < 4) throw PtpException("SSH 数据截断(uint32)")
            var v = 0L
            repeat(4) { v = (v shl 8) or byte().toLong() }
            return v
        }
        fun bytes(n: Int): ByteArray {
            if (n < 0 || remaining < n) throw PtpException("SSH 数据截断(bytes)")
            val r = data.copyOfRange(pos, pos + n); pos += n; return r
        }
        fun stringBytes(): ByteArray {
            val len = uint32()
            if (len > 16 * 1024 * 1024) throw PtpException("SSH 字符串过长: $len")
            return bytes(len.toInt())
        }
        fun string(): String = String(stringBytes(), Charsets.UTF_8)
        fun nameList(): List<String> =
            string().split(",").filter { it.isNotEmpty() }
    }

    // ---------- packet layer ----------

    private fun macLength(alg: String): Int = when {
        alg.contains("sha2-512") -> 64
        alg.contains("sha2-256") -> 32
        else -> 0
    }

    private fun computeMac(alg: String, key: ByteArray, seq: Long, data: ByteArray): ByteArray {
        val jca = if (alg.contains("sha2-512")) "HmacSHA512" else "HmacSHA256"
        val mac = Mac.getInstance(jca)
        mac.init(SecretKeySpec(key, jca))
        val seqBytes = ByteArray(4)
        for (i in 0..3) seqBytes[i] = ((seq ushr (24 - 8 * i)) and 0xFF).toByte()
        mac.update(seqBytes)
        return mac.doFinal(data)
    }

    private fun sendPacket(payload: ByteArray) {
        synchronized(sendLock) {
            val out = rawOut ?: throw PtpException("SSH 连接已关闭")
            val blockSize = if (sendCipher != null) 16 else 8
            var padding = blockSize - ((4 + 1 + payload.size) % blockSize)
            if (padding < 4) padding += blockSize
            val packetLength = 1 + payload.size + padding
            val plain = ByteArrayOutputStream()
            val w = Writer(); w.uint32(packetLength.toLong())
            plain.write(w.toByteArray())
            plain.write(padding)
            plain.write(payload)
            val pad = ByteArray(padding)
            SecureRandom().nextBytes(pad)
            plain.write(pad)
            val plainBytes = plain.toByteArray()
            val seq = sendSeq
            val wire: ByteArray
            val mac: ByteArray?
            when {
                sendCipher == null -> { wire = plainBytes; mac = null }
                sendEtm -> {
                    val lengthPart = plainBytes.copyOfRange(0, 4)
                    val encrypted = sendCipher!!.update(
                        plainBytes, 4, plainBytes.size - 4
                    ) ?: ByteArray(0)
                    wire = lengthPart + encrypted
                    mac = computeMac(sendMacAlg, sendMacKey!!, seq, wire)
                }
                else -> {
                    mac = computeMac(sendMacAlg, sendMacKey!!, seq, plainBytes)
                    wire = sendCipher!!.update(plainBytes) ?: ByteArray(0)
                }
            }
            try {
                out.write(wire)
                if (mac != null) out.write(mac)
                out.flush()
            } catch (e: Exception) {
                throw PtpException("SSH 发送失败: ${e.message}", e)
            }
            sendSeq = (sendSeq + 1) and 0xFFFFFFFFL
        }
    }

    private fun readFully(input: InputStream, buf: ByteArray, off: Int, len: Int) {
        var read = 0
        while (read < len) {
            val n = try {
                input.read(buf, off + read, len - read)
            } catch (e: SocketTimeoutException) {
                throw PtpException("SSH 超时: 等待相机数据", e)
            }
            if (n < 0) throw EOFException("SSH 连接已关闭")
            read += n
        }
    }

    /** Read one packet payload. Handles plain / encrypt-and-mac /
     *  encrypt-then-mac framing. */
    private fun readPacket(): ByteArray {
        val input = rawIn ?: throw PtpException("SSH 连接已关闭")
        val seq = recvSeq
        val cipher = recvCipher
        val firstBlockSize = if (cipher != null && !recvEtm) 16 else 4
        val first = ByteArray(firstBlockSize)
        readFully(input, first, 0, firstBlockSize)
        val firstPlain = if (cipher != null && !recvEtm) {
            cipher.update(first) ?: ByteArray(0)
        } else first
        val packetLength = Reader(firstPlain).uint32()
        if (packetLength < 5 || packetLength > MAX_PACKET_LENGTH) {
            throw PtpException("SSH 包长度异常: $packetLength")
        }
        val totalPlain = 4 + packetLength.toInt() // length field + rest
        val restLength = totalPlain - firstBlockSize
        val restWire = ByteArray(restLength)
        readFully(input, restWire, 0, restLength)
        val macLen = if (cipher != null) macLength(recvMacAlg) else 0
        val macWire = ByteArray(macLen)
        if (macLen > 0) readFully(input, macWire, 0, macLen)

        val plain: ByteArray
        if (cipher == null) {
            plain = firstPlain + restWire
        } else if (recvEtm) {
            val expected = computeMac(recvMacAlg, recvMacKey!!, seq, first + restWire)
            if (!MessageDigest.isEqual(expected, macWire)) {
                throw PtpException("SSH MAC 校验失败(encrypt-then-mac)")
            }
            plain = first + (cipher.update(restWire) ?: ByteArray(0))
        } else {
            plain = firstPlain + (cipher.update(restWire) ?: ByteArray(0))
            val expected = computeMac(recvMacAlg, recvMacKey!!, seq, plain)
            if (!MessageDigest.isEqual(expected, macWire)) {
                throw PtpException("SSH MAC 校验失败")
            }
        }
        recvSeq = (recvSeq + 1) and 0xFFFFFFFFL
        val paddingLength = plain[4].toInt() and 0xFF
        val payloadLength = packetLength.toInt() - 1 - paddingLength
        if (payloadLength < 1) throw PtpException("SSH 包填充异常")
        return plain.copyOfRange(5, 5 + payloadLength)
    }

    /** Read packets until one of [types] arrives; ignore/debug/banner
     *  are skipped unless strict-kex forbids extraneous messages. */
    private fun expectPacket(types: Set<Int>, stage: String, strictPhase: Boolean = false): ByteArray {
        while (true) {
            val payload = readPacket()
            val type = payload[0].toInt() and 0xFF
            if (type in types) return payload
            when (type) {
                1 -> { // disconnect
                    val r = Reader(payload); r.byte(); val reason = r.uint32()
                    val desc = try { r.string() } catch (_: Exception) { "" }
                    throw PtpException("SSH 服务器断开($stage, 原因码 $reason): $desc")
                }
                2, 3, 4, 53 -> { // ignore / unimplemented / debug / auth banner
                    if (strictPhase && strictKex) {
                        throw PtpException("SSH strict-kex 期间收到多余消息类型 $type，已中止")
                    }
                    LogStore.append("[SSH] 忽略消息类型 $type($stage)")
                }
                7 -> LogStore.append("[SSH] 收到 ext-info($stage)，忽略")
                else -> throw PtpException("SSH 意外消息类型 $type(等待 $stage)")
            }
        }
    }

    // ---------- connect: banner → kex → fingerprint → auth ----------

    fun connect(timeoutMs: Int = 20_000) {
        if (username.isBlank() || password.isEmpty()) {
            throw PtpException("索尼访问身份验证信息未填完整：请填用户名和密码（相机 MENU→网络→网络选项→访问身份验证信息）")
        }
        if (normalizeFingerprint(expectedFingerprint).isEmpty()) {
            throw PtpException("未填写相机主机指纹：请在相机「访问身份验证信息」查看指纹并填入连接页（不做无核对的盲连，密码不会发送）")
        }
        val deadline = System.currentTimeMillis() + timeoutMs
        fun remaining(stage: String): Int {
            val left = deadline - System.currentTimeMillis()
            if (left <= 0) throw PtpException("SSH 超时($stage)")
            return left.toInt()
        }
        LogStore.append("[SSH] 连接 $host:$port…")
        val sock = Socket()
        sock.tcpNoDelay = true
        // Set before connect so the TCP window scale negotiates from a
        // 1 MB receive buffer, not the small platform default.
        try {
            sock.receiveBufferSize = 1024 * 1024
            sock.sendBufferSize = 256 * 1024
        } catch (_: Throwable) {}
        bindSocket(sock)
        try {
            sock.connect(InetSocketAddress(host, port), minOf(5_000, remaining("TCP 连接")))
        } catch (e: Exception) {
            try { sock.close() } catch (_: Throwable) {}
            throw PtpException("SSH TCP 连接失败 $host:$port: ${e.message}", e)
        }
        socket = sock
        rawIn = sock.getInputStream()
        rawOut = sock.getOutputStream()
        sock.soTimeout = remaining("banner")

        // Banner exchange. Server may send pre-banner lines (RFC 4253 §4.2).
        rawOut!!.write("$CLIENT_BANNER\r\n".toByteArray(Charsets.US_ASCII))
        rawOut!!.flush()
        val serverBanner = readServerBanner()
        LogStore.append("[SSH] 服务器 banner: ${serverBanner.take(120)}")

        // KEXINIT
        val clientKexInit = buildKexInit()
        sendPacket(clientKexInit)
        sock.soTimeout = remaining("KEXINIT")
        val serverKexInit = expectPacket(setOf(20), "KEXINIT")
        val negotiated = negotiate(serverKexInit)
        strictKex = negotiated.strictKex
        LogStore.append(
            "[SSH] 算法协商: kex=${negotiated.kex} 主机密钥=${negotiated.hostKey} " +
                "加密=${negotiated.encC2S}/${negotiated.encS2C} " +
                "MAC=${negotiated.macC2S}/${negotiated.macS2C}" +
                if (strictKex) " strict-kex" else ""
        )

        // ECDH
        val curve = when (negotiated.kex) {
            "ecdh-sha2-nistp256" -> Triple("secp256r1", 32, "SHA-256")
            "ecdh-sha2-nistp384" -> Triple("secp384r1", 48, "SHA-384")
            "ecdh-sha2-nistp521" -> Triple("secp521r1", 66, "SHA-512")
            else -> throw PtpException("SSH 不支持的密钥交换: ${negotiated.kex}")
        }
        val keyPairGen = java.security.KeyPairGenerator.getInstance("EC")
        keyPairGen.initialize(ECGenParameterSpec(curve.first))
        val keyPair = keyPairGen.generateKeyPair()
        val ecPublic = keyPair.public as ECPublicKey
        val qClient = encodeEcPoint(ecPublic.w, curve.second)
        val initWriter = Writer()
        initWriter.byte(30) // SSH_MSG_KEX_ECDH_INIT
        initWriter.string(qClient)
        sock.soTimeout = remaining("ECDH")
        sendPacket(initWriter.toByteArray())
        val reply = expectPacket(setOf(31), "KEX_ECDH_REPLY", strictPhase = true)
        val rr = Reader(reply); rr.byte()
        val hostKeyBlob = rr.stringBytes()
        val qServer = rr.stringBytes()
        val signatureBlob = rr.stringBytes()

        // Fingerprint check BEFORE password (and before trusting K).
        val digest = MessageDigest.getInstance("SHA-256").digest(hostKeyBlob)
        val actualFingerprint = fingerprintBase64(digest)
        if (!fingerprintMatches(expectedFingerprint, digest)) {
            closeInternal()
            throw PtpException(
                "相机主机指纹与填写的不一致，已中止连接（未发送密码）。" +
                    "相机实际指纹 SHA256:$actualFingerprint，" +
                    "填写的是 ${fingerprintForLog(expectedFingerprint)}。" +
                    "请对照相机「访问身份验证信息」屏幕逐字核对（注意大小写）"
            )
        }
        LogStore.append("[SSH] 主机指纹核对通过(${fingerprintForLog(actualFingerprint)})")

        // Shared secret K + exchange hash H
        val serverPoint = decodeEcPoint(qServer, curve.second)
        val params = ecPublic.params
        val serverPublic = KeyFactory.getInstance("EC").generatePublic(
            ECPublicKeySpec(serverPoint, params)
        )
        val agreement = KeyAgreement.getInstance("ECDH")
        agreement.init(keyPair.private)
        agreement.doPhase(serverPublic, true)
        val sharedSecret = agreement.generateSecret()

        val hashWriter = Writer()
        hashWriter.string(CLIENT_BANNER)
        hashWriter.string(serverBanner)
        hashWriter.string(clientKexInit)
        hashWriter.string(serverKexInit)
        hashWriter.string(hostKeyBlob)
        hashWriter.string(qClient)
        hashWriter.string(qServer)
        hashWriter.mpint(sharedSecret)
        val exchangeHash = MessageDigest.getInstance(curve.third)
            .digest(hashWriter.toByteArray())

        // Host-key signature over H must verify.
        verifyHostKeySignature(negotiated.hostKey, hostKeyBlob, signatureBlob, exchangeHash)
        LogStore.append("[SSH] 主机密钥签名验证通过")

        // NEWKEYS + key derivation
        val sessionId = exchangeHash
        fun derive(letter: Char, length: Int): ByteArray {
            val md = MessageDigest.getInstance(curve.third)
            val w = Writer(); w.mpint(sharedSecret); w.bytes(exchangeHash)
            var material = md.digest(
                w.toByteArray() + byteArrayOf(letter.code.toByte()) + sessionId
            )
            while (material.size < length) {
                val w2 = Writer(); w2.mpint(sharedSecret); w2.bytes(exchangeHash)
                material += md.digest(w2.toByteArray() + material)
            }
            return material.copyOf(length)
        }
        fun cipherFor(alg: String, iv: ByteArray, key: ByteArray): Cipher {
            val c = Cipher.getInstance("AES/CTR/NoPadding")
            c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
            return c
        }
        fun keyLength(alg: String): Int = when {
            alg.contains("aes256") -> 32
            alg.contains("aes192") -> 24
            else -> 16
        }
        val ivC2S = derive('A', 16); val ivS2C = derive('B', 16)
        val keyC2S = derive('C', keyLength(negotiated.encC2S))
        val keyS2C = derive('D', keyLength(negotiated.encS2C))
        val macKeyC2S = derive('E', macLength(negotiated.macC2S))
        val macKeyS2C = derive('F', macLength(negotiated.macS2C))

        sock.soTimeout = remaining("NEWKEYS")
        sendPacket(byteArrayOf(21)) // SSH_MSG_NEWKEYS (plaintext)
        // Activate send side only after NEWKEYS is on the wire.
        sendCipher = cipherFor(negotiated.encC2S, ivC2S, keyC2S)
        sendMacKey = macKeyC2S
        sendMacAlg = negotiated.macC2S
        sendEtm = negotiated.macC2S.endsWith("-etm@openssh.com")
        if (strictKex) sendSeq = 0
        expectPacket(setOf(21), "NEWKEYS", strictPhase = true)
        recvCipher = cipherFor(negotiated.encS2C, ivS2C, keyS2C)
        recvMacKey = macKeyS2C
        recvMacAlg = negotiated.macS2C
        recvEtm = negotiated.macS2C.endsWith("-etm@openssh.com")
        if (strictKex) recvSeq = 0
        LogStore.append("[SSH] NEWKEYS 完成，加密通道建立")

        authenticate(remaining("认证"))
        password = "" // drop our copy once authenticated
        sock.soTimeout = 0
        startReader()
        LogStore.append("[SSH] 认证通过，隧道就绪")
    }

    private fun readServerBanner(): String {
        val input = rawIn!!
        val line = StringBuilder()
        var lines = 0
        while (true) {
            val b = try { input.read() } catch (e: SocketTimeoutException) {
                throw PtpException("SSH 超时: 等待服务器 banner", e)
            }
            if (b < 0) throw PtpException("SSH 连接被关闭（等待 banner）")
            if (b == '\n'.code) {
                val text = line.toString().trimEnd('\r')
                line.setLength(0)
                if (text.startsWith("SSH-")) return text
                if (++lines > 50) throw PtpException("SSH banner 异常: 前置行过多")
                LogStore.append("[SSH] 服务器前置行: ${text.take(120)}")
            } else {
                line.append(b.toChar())
                if (line.length > 512) throw PtpException("SSH banner 过长")
            }
        }
    }

    private fun buildKexInit(): ByteArray {
        val w = Writer()
        w.byte(20)
        val cookie = ByteArray(16); SecureRandom().nextBytes(cookie)
        w.bytes(cookie)
        w.nameList(listOf(
            "ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521",
            "kex-strict-c-v00@openssh.com"
        ))
        w.nameList(listOf(
            "rsa-sha2-256", "rsa-sha2-512",
            "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
            "ssh-rsa"
        ))
        w.nameList(listOf("aes128-ctr", "aes256-ctr", "aes192-ctr"))
        w.nameList(listOf("aes128-ctr", "aes256-ctr", "aes192-ctr"))
        w.nameList(listOf(
            "hmac-sha2-256", "hmac-sha2-256-etm@openssh.com",
            "hmac-sha2-512", "hmac-sha2-512-etm@openssh.com"
        ))
        w.nameList(listOf(
            "hmac-sha2-256", "hmac-sha2-256-etm@openssh.com",
            "hmac-sha2-512", "hmac-sha2-512-etm@openssh.com"
        ))
        w.nameList(listOf("none"))
        w.nameList(listOf("none"))
        w.nameList(emptyList())
        w.nameList(emptyList())
        w.boolean(false) // first_kex_packet_follows
        w.uint32(0)
        return w.toByteArray()
    }

    private class Negotiated(
        val kex: String, val hostKey: String,
        val encC2S: String, val encS2C: String,
        val macC2S: String, val macS2C: String,
        val strictKex: Boolean
    )

    private fun negotiate(serverKexInit: ByteArray): Negotiated {
        val r = Reader(serverKexInit)
        r.byte(); r.bytes(16)
        val serverKex = r.nameList()
        val serverHostKey = r.nameList()
        val serverEncC2S = r.nameList()
        val serverEncS2C = r.nameList()
        val serverMacC2S = r.nameList()
        val serverMacS2C = r.nameList()
        fun pick(client: List<String>, server: List<String>, what: String): String =
            client.firstOrNull { it in server }
                ?: throw PtpException(
                    "SSH 算法不兼容($what): 相机提供 ${server.joinToString(",")}"
                )
        return Negotiated(
            kex = pick(
                listOf("ecdh-sha2-nistp256", "ecdh-sha2-nistp384", "ecdh-sha2-nistp521"),
                serverKex, "密钥交换"
            ),
            hostKey = pick(
                listOf(
                    "rsa-sha2-256", "rsa-sha2-512", "ecdsa-sha2-nistp256",
                    "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"
                ),
                serverHostKey, "主机密钥"
            ),
            encC2S = pick(listOf("aes128-ctr", "aes256-ctr", "aes192-ctr"), serverEncC2S, "加密"),
            encS2C = pick(listOf("aes128-ctr", "aes256-ctr", "aes192-ctr"), serverEncS2C, "加密"),
            macC2S = pick(
                listOf(
                    "hmac-sha2-256", "hmac-sha2-256-etm@openssh.com",
                    "hmac-sha2-512", "hmac-sha2-512-etm@openssh.com"
                ), serverMacC2S, "MAC"
            ),
            macS2C = pick(
                listOf(
                    "hmac-sha2-256", "hmac-sha2-256-etm@openssh.com",
                    "hmac-sha2-512", "hmac-sha2-512-etm@openssh.com"
                ), serverMacS2C, "MAC"
            ),
            strictKex = "kex-strict-s-v00@openssh.com" in serverKex
        )
    }

    private fun encodeEcPoint(point: ECPoint, fieldSize: Int): ByteArray {
        fun fixed(v: BigInteger): ByteArray {
            var b = v.toByteArray()
            if (b.size > fieldSize) b = b.copyOfRange(b.size - fieldSize, b.size)
            return ByteArray(fieldSize - b.size) + b
        }
        return byteArrayOf(4) + fixed(point.affineX) + fixed(point.affineY)
    }

    private fun decodeEcPoint(encoded: ByteArray, fieldSize: Int): ECPoint {
        if (encoded.size != 1 + 2 * fieldSize || encoded[0].toInt() != 4) {
            throw PtpException("SSH 服务器 ECDH 公钥格式异常(${encoded.size} 字节)")
        }
        val x = BigInteger(1, encoded.copyOfRange(1, 1 + fieldSize))
        val y = BigInteger(1, encoded.copyOfRange(1 + fieldSize, encoded.size))
        return ECPoint(x, y)
    }

    private fun verifyHostKeySignature(
        hostKeyAlg: String, hostKeyBlob: ByteArray,
        signatureBlob: ByteArray, exchangeHash: ByteArray
    ) {
        val keyReader = Reader(hostKeyBlob)
        val blobAlg = keyReader.string()
        val sigReader = Reader(signatureBlob)
        val sigAlg = sigReader.string()
        val sigBytes = sigReader.stringBytes()
        val ok = try {
            when {
                hostKeyAlg.startsWith("rsa-") || hostKeyAlg == "ssh-rsa" -> {
                    // blob: string "ssh-rsa", mpint e, mpint n
                    val e = BigInteger(1, stripMpint(keyReader.stringBytes()))
                    val n = BigInteger(1, stripMpint(keyReader.stringBytes()))
                    val pub = KeyFactory.getInstance("RSA")
                        .generatePublic(RSAPublicKeySpec(n, e))
                    val jca = when (sigAlg) {
                        "rsa-sha2-256" -> "SHA256withRSA"
                        "rsa-sha2-512" -> "SHA512withRSA"
                        else -> "SHA1withRSA"
                    }
                    val sig = Signature.getInstance(jca)
                    sig.initVerify(pub); sig.update(exchangeHash)
                    sig.verify(sigBytes)
                }
                hostKeyAlg.startsWith("ecdsa-") -> {
                    // blob: string alg, string curve, string Q
                    val curveName = keyReader.string()
                    val q = keyReader.stringBytes()
                    val (jcaCurve, fieldSize, jcaSig) = when (curveName) {
                        "nistp256" -> Triple("secp256r1", 32, "SHA256withECDSA")
                        "nistp384" -> Triple("secp384r1", 48, "SHA384withECDSA")
                        "nistp521" -> Triple("secp521r1", 66, "SHA512withECDSA")
                        else -> throw PtpException("SSH 不支持的主机密钥曲线: $curveName")
                    }
                    val params = ecParams(jcaCurve)
                    val pub = KeyFactory.getInstance("EC").generatePublic(
                        ECPublicKeySpec(decodeEcPoint(q, fieldSize), params)
                    )
                    // sigBytes: string mpint r, string mpint s → DER
                    val sr = Reader(sigBytes)
                    val rVal = stripMpint(sr.stringBytes())
                    val sVal = stripMpint(sr.stringBytes())
                    val der = derEcdsaSignature(rVal, sVal)
                    val sig = Signature.getInstance(jcaSig)
                    sig.initVerify(pub); sig.update(exchangeHash)
                    sig.verify(der)
                }
                else -> throw PtpException(
                    "SSH 不支持的主机密钥算法: $hostKeyAlg（blob=$blobAlg）"
                )
            }
        } catch (e: PtpException) {
            throw e
        } catch (e: Exception) {
            throw PtpException("SSH 主机密钥签名验证异常: ${e.message}（未发送密码）", e)
        }
        if (!ok) {
            throw PtpException("SSH 主机密钥签名验证失败，已中止连接（未发送密码）")
        }
    }

    private fun stripMpint(b: ByteArray): ByteArray {
        var v = b
        while (v.size > 1 && v[0].toInt() == 0) v = v.copyOfRange(1, v.size)
        return v
    }

    private fun derEcdsaSignature(r: ByteArray, s: ByteArray): ByteArray {
        fun integer(v: ByteArray): ByteArray {
            var body = stripMpint(v)
            if ((body[0].toInt() and 0x80) != 0) body = byteArrayOf(0) + body
            return byteArrayOf(2, body.size.toByte()) + body
        }
        val body = integer(r) + integer(s)
        // Length < 128 for p256/p384; p521 body can exceed 127.
        return if (body.size < 128) {
            byteArrayOf(0x30, body.size.toByte()) + body
        } else {
            byteArrayOf(0x30, 0x81.toByte(), body.size.toByte()) + body
        }
    }

    private fun ecParams(curve: String): ECParameterSpec {
        val gen = java.security.KeyPairGenerator.getInstance("EC")
        gen.initialize(ECGenParameterSpec(curve))
        return (gen.generateKeyPair().public as ECPublicKey).params
    }

    private fun authenticate(timeoutMs: Int) {
        socket?.soTimeout = timeoutMs.coerceAtLeast(5_000)
        val service = Writer()
        service.byte(5); service.string("ssh-userauth")
        sendPacket(service.toByteArray())
        expectPacket(setOf(6), "ssh-userauth 服务接受")

        // password first
        val w = Writer()
        w.byte(50); w.string(username); w.string("ssh-connection")
        w.string("password"); w.boolean(false); w.string(password)
        sendPacket(w.toByteArray())
        var reply = expectPacket(setOf(51, 52, 60), "password 认证")
        if ((reply[0].toInt() and 0xFF) == 52) {
            LogStore.append("[SSH] password 认证通过")
            return
        }
        if ((reply[0].toInt() and 0xFF) == 60) {
            throw PtpException("SSH 相机要求修改密码，本 App 不代改密码，请在相机上处理")
        }
        val failure = Reader(reply); failure.byte()
        val methods = try { failure.nameList() } catch (_: Exception) { emptyList() }
        LogStore.append(
            "[SSH] password 认证被拒，可用方法=${methods.joinToString(",")}" +
                "，尝试 keyboard-interactive…"
        )
        // keyboard-interactive fallback (RFC 4256)
        val ki = Writer()
        ki.byte(50); ki.string(username); ki.string("ssh-connection")
        ki.string("keyboard-interactive"); ki.string(""); ki.string("")
        sendPacket(ki.toByteArray())
        repeat(4) {
            reply = expectPacket(setOf(51, 52, 60), "keyboard-interactive 认证")
            when (reply[0].toInt() and 0xFF) {
                52 -> {
                    LogStore.append("[SSH] keyboard-interactive 认证通过")
                    return
                }
                51 -> throw PtpException(
                    "SSH 认证失败：用户名/密码不对。请对照相机「访问身份验证信息」核对" +
                        "（注意大小写与易混字符），改完保存再连"
                )
                60 -> {
                    val r = Reader(reply); r.byte()
                    r.string(); r.string(); r.string() // name/instruction/language
                    val prompts = r.uint32().toInt()
                    val answer = Writer()
                    answer.byte(61); answer.uint32(prompts.toLong())
                    repeat(prompts) {
                        val prompt = r.string()
                        r.boolean() // echo
                        val fill = if (prompts == 1 ||
                            prompt.lowercase().contains("password") ||
                            prompt.contains("密码")
                        ) password else ""
                        answer.string(fill)
                    }
                    sendPacket(answer.toByteArray())
                }
            }
        }
        throw PtpException("SSH 认证失败：keyboard-interactive 轮次过多")
    }

    // ---------- channels (direct-tcpip) ----------

    inner class SshChannel internal constructor(val localId: Int) {
        @Volatile var remoteId: Int = -1
        @Volatile var remoteWindow: Long = 0
        @Volatile var remoteMaxPacket: Int = 32768
        @Volatile var openConfirmed = false
        @Volatile var openFailure: String? = null
        @Volatile var eofReceived = false
        @Volatile var closeReceived = false
        @Volatile var closeSent = false
        private var localWindowConsumed = 0L
        private val queue = LinkedBlockingQueue<ByteArray>()
        @Volatile var readTimeoutMs: Int = 0

        val input: InputStream = object : InputStream() {
            private var current: ByteArray? = null
            private var pos = 0
            override fun read(): Int {
                val one = ByteArray(1)
                val n = read(one, 0, 1)
                return if (n < 0) -1 else one[0].toInt() and 0xFF
            }
            override fun read(buf: ByteArray, off: Int, len: Int): Int {
                if (len == 0) return 0
                while (current == null || pos >= current!!.size) {
                    if (eofReceived || closeReceived || closed) {
                        if (queue.isEmpty()) return -1
                    }
                    val chunk = try {
                        if (readTimeoutMs > 0) {
                            queue.poll(readTimeoutMs.toLong(), TimeUnit.MILLISECONDS)
                                ?: throw SocketTimeoutException("SSH 通道读取超时")
                        } else {
                            queue.poll(500, TimeUnit.MILLISECONDS)
                        }
                    } catch (e: InterruptedException) {
                        throw PtpException("SSH 通道读取被中断", e)
                    }
                    if (chunk == null) {
                        if (eofReceived || closeReceived || closed) return -1
                        continue
                    }
                    if (chunk.isEmpty()) return -1 // EOF marker
                    current = chunk; pos = 0
                }
                val n = minOf(len, current!!.size - pos)
                System.arraycopy(current!!, pos, buf, off, n)
                pos += n
                onConsumed(n)
                return n
            }
        }

        val output: OutputStream = object : OutputStream() {
            override fun write(b: Int) { write(byteArrayOf(b.toByte())) }
            override fun write(buf: ByteArray, off: Int, len: Int) {
                var sent = 0
                while (sent < len) {
                    if (closed || closeReceived) throw PtpException("SSH 通道已关闭")
                    val allowed = synchronized(this@SshChannel) {
                        minOf(
                            remoteWindow,
                            remoteMaxPacket.toLong(),
                            (len - sent).toLong()
                        )
                    }
                    if (allowed <= 0) {
                        Thread.sleep(5)
                        continue
                    }
                    val chunk = allowed.toInt()
                    val w = Writer()
                    w.byte(94); w.uint32(remoteId.toLong())
                    w.string(buf.copyOfRange(off + sent, off + sent + chunk))
                    sendPacket(w.toByteArray())
                    synchronized(this@SshChannel) { remoteWindow -= chunk }
                    sent += chunk
                }
            }
            override fun flush() {}
        }

        internal fun deliver(data: ByteArray) { queue.offer(data) }
        internal fun deliverEof() { queue.offer(ByteArray(0)) }

        private fun onConsumed(n: Int) {
            val adjust = synchronized(this) {
                localWindowConsumed += n
                if (localWindowConsumed >= CHANNEL_WINDOW / 2) {
                    val amount = localWindowConsumed
                    localWindowConsumed = 0
                    amount
                } else 0L
            }
            if (adjust > 0 && !closed && remoteId >= 0) {
                try {
                    val w = Writer()
                    w.byte(93); w.uint32(remoteId.toLong()); w.uint32(adjust)
                    sendPacket(w.toByteArray())
                } catch (_: Throwable) {}
            }
        }

        fun setReadTimeout(ms: Int) { readTimeoutMs = ms }

        fun close() {
            if (remoteId >= 0 && !closeSent && !closed) {
                closeSent = true
                try {
                    val w = Writer()
                    w.byte(97); w.uint32(remoteId.toLong())
                    sendPacket(w.toByteArray())
                } catch (_: Throwable) {}
            }
            eofReceived = true
            deliverEof()
            channels.remove(localId)
        }
    }

    /** Open a direct-tcpip channel to [targetHost]:[targetPort] on the
     *  camera side (PTP/IP: localhost:15740). Blocking, ≤15 s. */
    fun openChannel(targetHost: String = "localhost", targetPort: Int = 15740): SshChannel {
        if (closed) throw PtpException("SSH 隧道已关闭")
        val localId = nextChannelId.getAndIncrement()
        val channel = SshChannel(localId)
        channels[localId] = channel
        val w = Writer()
        w.byte(90); w.string("direct-tcpip")
        w.uint32(localId.toLong())
        w.uint32(CHANNEL_WINDOW.toLong())
        w.uint32(CHANNEL_MAX_PACKET.toLong())
        w.string(targetHost); w.uint32(targetPort.toLong())
        w.string("127.0.0.1"); w.uint32(0)
        sendPacket(w.toByteArray())
        val deadline = System.currentTimeMillis() + 15_000
        while (!channel.openConfirmed) {
            channel.openFailure?.let {
                channels.remove(localId)
                throw PtpException("SSH 通道打开被拒($targetHost:$targetPort): $it")
            }
            if (closed) throw PtpException("SSH 隧道已关闭（打开通道时）")
            if (System.currentTimeMillis() > deadline) {
                channels.remove(localId)
                throw PtpException("SSH 通道打开超时($targetHost:$targetPort)")
            }
            Thread.sleep(10)
        }
        LogStore.append(
            "[SSH] direct-tcpip 通道已打开 → $targetHost:$targetPort " +
                "(local=$localId remote=${channel.remoteId})"
        )
        return channel
    }

    private fun startReader() {
        if (readerStarted) return
        readerStarted = true
        Thread({
            try {
                while (!closed) {
                    val payload = readPacket()
                    dispatch(payload)
                }
            } catch (e: Throwable) {
                if (!intentionalClose && !closed) {
                    LogStore.append("[SSH] 隧道读取结束: ${e.message}")
                    closeInternal()
                    onDisconnect?.invoke("SSH 隧道中断: ${e.message}")
                }
            }
        }, "ssh-reader").apply { isDaemon = true }.start()
    }

    private fun dispatch(payload: ByteArray) {
        val type = payload[0].toInt() and 0xFF
        val r = Reader(payload); r.byte()
        when (type) {
            91 -> { // channel open confirmation
                val localId = r.uint32().toInt()
                val channel = channels[localId] ?: return
                channel.remoteId = r.uint32().toInt()
                synchronized(channel) { channel.remoteWindow = r.uint32() }
                channel.remoteMaxPacket = r.uint32().toInt().coerceAtLeast(1024)
                channel.openConfirmed = true
            }
            92 -> { // channel open failure
                val localId = r.uint32().toInt()
                val reason = r.uint32()
                val desc = try { r.string() } catch (_: Exception) { "" }
                channels[localId]?.openFailure = "原因码 $reason $desc"
            }
            93 -> { // window adjust
                val channel = channels[r.uint32().toInt()] ?: return
                val add = r.uint32()
                synchronized(channel) { channel.remoteWindow += add }
            }
            94 -> { // data
                val channel = channels[r.uint32().toInt()] ?: return
                channel.deliver(r.stringBytes())
            }
            95 -> { // extended data (stderr): log length only
                val localId = r.uint32().toInt()
                r.uint32()
                val data = r.stringBytes()
                LogStore.append("[SSH] 通道 $localId 扩展数据 ${data.size} 字节（忽略）")
            }
            96 -> { // EOF
                val channel = channels[r.uint32().toInt()] ?: return
                channel.eofReceived = true
                channel.deliverEof()
            }
            97 -> { // close
                val channel = channels[r.uint32().toInt()] ?: return
                channel.closeReceived = true
                channel.deliverEof()
                if (!channel.closeSent && channel.remoteId >= 0) {
                    channel.closeSent = true
                    try {
                        val w = Writer()
                        w.byte(97); w.uint32(channel.remoteId.toLong())
                        sendPacket(w.toByteArray())
                    } catch (_: Throwable) {}
                }
            }
            98 -> { // channel request: refuse politely if reply wanted
                val channel = channels[r.uint32().toInt()]
                val requestType = try { r.string() } catch (_: Exception) { "?" }
                val wantReply = try { r.boolean() } catch (_: Exception) { false }
                LogStore.append("[SSH] 通道请求 $requestType（拒绝）")
                if (wantReply && channel != null && channel.remoteId >= 0) {
                    val w = Writer()
                    w.byte(100); w.uint32(channel.remoteId.toLong())
                    try { sendPacket(w.toByteArray()) } catch (_: Throwable) {}
                }
            }
            80 -> { // global request
                val requestType = try { r.string() } catch (_: Exception) { "?" }
                val wantReply = try { r.boolean() } catch (_: Exception) { false }
                LogStore.append("[SSH] 全局请求 $requestType（拒绝）")
                if (wantReply) {
                    try { sendPacket(byteArrayOf(82)) } catch (_: Throwable) {}
                }
            }
            20 -> { // rekey: unsupported, close honestly
                LogStore.append("[SSH] 相机要求 rekey，本版不支持，断开隧道")
                closeInternal()
                onDisconnect?.invoke("SSH 相机要求 rekey，本版不支持，请重连")
            }
            1 -> {
                val reason = try { r.uint32() } catch (_: Exception) { 0L }
                LogStore.append("[SSH] 服务器断开连接（原因码 $reason）")
                closeInternal()
                onDisconnect?.invoke("SSH 服务器断开（原因码 $reason）")
            }
            2, 3, 4, 7, 53 -> Unit // ignore/debug/ext-info/banner
            else -> LogStore.append("[SSH] 忽略未知消息类型 $type")
        }
    }

    fun close() {
        intentionalClose = true
        closeInternal()
    }

    private fun closeInternal() {
        if (closed) return
        closed = true
        for (channel in channels.values) {
            channel.eofReceived = true
            channel.deliverEof()
        }
        channels.clear()
        try { socket?.close() } catch (_: Throwable) {}
        socket = null
    }
}
