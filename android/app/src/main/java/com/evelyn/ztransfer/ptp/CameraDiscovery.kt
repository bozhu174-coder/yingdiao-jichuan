package com.evelyn.ztransfer.ptp

import com.evelyn.ztransfer.Brand
import com.evelyn.ztransfer.LogStore
import java.net.ConnectException
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Wireless camera discovery + diagnosis (Android 1.4, synced with the
 * iOS CameraDiscovery fix and extended for the A7M5 field case).
 *
 * Why not just dial the typed IP: the camera address is not always the
 * documented default, and "TCP timeout" alone cannot tell apart
 *   - wrong IP / not on the camera hotspot,
 *   - Sony smartphone mode (ScalarWebAPI on :8080, no PTP/IP),
 *   - Sony access authentication (PTP/IP only inside an SSH tunnel,
 *     :22 answers with an SSH banner, :15740 is filtered -> timeout).
 *
 * Field case (2026-12-13, ILCE-7M5, SSID DIRECT-…:ILCE-7M5): the phone
 * was leased 192.168.0.4/16 and 192.168.0.1 timed out on every port.
 * A /16 lease keeps BOTH 192.168.0.1 and the classic Sony Wi-Fi Direct
 * address 192.168.122.1 in-subnet, so both must always be probed, on
 * 15740 (PTP/IP) + 22 (SSH / access auth) + 8080 (smartphone mode).
 *
 * Probes are bare TCP connects, closed immediately; no PTP session is
 * opened. Everything is logged so the log page alone can locate the
 * failure. This object never logs credentials.
 */
object CameraDiscovery {

    const val PORT_PTP = 15740
    const val PORT_SSH = 22
    const val PORT_HTTP = 8080
    private val ALL_PORTS = listOf(PORT_PTP, PORT_SSH, PORT_HTTP)
    private const val PROBE_TIMEOUT_MS = 1_400
    private const val BANNER_TIMEOUT_MS = 700

    /** One local IPv4 address of the chosen Wi-Fi network. */
    data class LocalAddress(val ip: String, val prefixLength: Int)

    data class ProbeResult(
        val host: String,
        val port: Int,
        val open: Boolean,
        val banner: String?,
        val detail: String
    ) {
        val text: String
            get() = when {
                open && !banner.isNullOrEmpty() -> "通（banner: $banner）"
                open -> "通"
                else -> detail
            }
    }

    class Resolution(
        /** Every candidate host considered, priority order. */
        val candidates: List<String>,
        /** Hosts whose :15740 answered, priority order. */
        val ptpHosts: List<String>,
        /** Host that answered :22 with an SSH banner (Sony access auth). */
        val sshHost: String?,
        val sshBanner: String?,
        /** Host that answered :8080 but not :15740 (smartphone mode). */
        val smartphoneHost: String?,
        /** All probe results, for the error message / log summary. */
        val probes: List<ProbeResult>
    ) {
        fun probe(host: String, port: Int): ProbeResult? =
            probes.firstOrNull { it.host == host && it.port == port }
    }

    // ---- IPv4 helpers (pure; self-checked) ----

    fun parseIpv4(ip: String?): Long? {
        if (ip.isNullOrBlank()) return null
        val parts = ip.trim().split(".")
        if (parts.size != 4) return null
        var value = 0L
        for (part in parts) {
            if (part.isEmpty() || part.length > 3 || !part.all { it.isDigit() }) return null
            val octet = part.toInt()
            if (octet > 255) return null
            value = (value shl 8) or octet.toLong()
        }
        return value
    }

    fun formatIpv4(value: Long): String =
        "${(value shr 24) and 0xFF}.${(value shr 16) and 0xFF}." +
            "${(value shr 8) and 0xFF}.${value and 0xFF}"

    /**
     * Edge addresses of the subnet containing [ip]: network+1, +2 and
     * broadcast-1 for the real prefix, plus the /24 edges (.1/.2/.254)
     * and the /16 edges (a.b.0.1/.2, a.b.255.254). The /16 set matters
     * for Sony Wi-Fi Direct: lease 192.168.0.4/16 must still try
     * 192.168.0.1/.2/.254, and 192.168.122.1 is added as brand default.
     * Excludes the address itself, network and broadcast addresses.
     */
    fun subnetEdgeCandidates(ip: String, prefixLength: Int): List<String> {
        val value = parseIpv4(ip) ?: return emptyList()
        val out = LinkedHashSet<String>()
        fun add(candidate: Long) {
            if (candidate == value) return
            val text = formatIpv4(candidate)
            // Never probe a network/broadcast-looking edge of a /24.
            if (text.endsWith(".0") || text.endsWith(".255")) return
            out.add(text)
        }
        val prefix = prefixLength.coerceIn(8, 30)
        val mask = (0xFFFFFFFFL shl (32 - prefix)) and 0xFFFFFFFFL
        val network = value and mask
        val broadcast = network or (mask.inv() and 0xFFFFFFFFL)
        add(network + 1)
        add(network + 2)
        add(broadcast - 1)
        // /24 edges of the local /24 (hotspot gateway is usually .1,
        // some group owners sit on .2 or .254).
        val slash24 = value and 0xFFFFFF00L
        add(slash24 + 1)
        add(slash24 + 2)
        add(slash24 + 254)
        // /16 edges.
        val slash16 = value and 0xFFFF0000L
        add(slash16 + 1)          // a.b.0.1
        add(slash16 + 2)          // a.b.0.2
        add(slash16 + 254)        // a.b.0.254
        add(slash16 + 0xFFFE)     // a.b.255.254
        return out.toList()
    }

    /** Broadcast addresses for SSDP: real subnet, /24, /16, limited. */
    fun broadcastAddresses(local: LocalAddress): List<String> {
        val value = parseIpv4(local.ip) ?: return listOf("255.255.255.255")
        val prefix = local.prefixLength.coerceIn(8, 30)
        val mask = (0xFFFFFFFFL shl (32 - prefix)) and 0xFFFFFFFFL
        val out = LinkedHashSet<String>()
        out.add(formatIpv4((value and mask) or (mask.inv() and 0xFFFFFFFFL)))
        out.add(formatIpv4((value and 0xFFFFFF00L) or 0xFFL))       // a.b.c.255
        out.add(formatIpv4((value and 0xFFFF0000L) or 0xFFFFL))     // a.b.255.255
        out.add("255.255.255.255")
        return out.toList()
    }

    /**
     * Candidate hosts in priority order. The brand default is ALWAYS
     * present near the front (Sony 192.168.122.1 / Nikon 192.168.1.1),
     * even when the typed IP, gateway or lease point elsewhere — with
     * a /16 lease the default is in-subnet and may be the real camera
     * while the gateway address stays silent (A7M5 field case).
     */
    fun candidates(
        brand: Brand,
        preferred: String,
        gateway: String?,
        dhcp: String?,
        locals: List<LocalAddress>,
        arpHosts: List<String>,
        extraHosts: List<String> = emptyList()
    ): List<String> {
        val other = if (brand == Brand.SONY) Brand.NIKON else Brand.SONY
        val localIps = locals.map { it.ip }.toSet()
        val out = LinkedHashSet<String>()
        fun add(host: String?) {
            val text = host?.trim().orEmpty()
            if (text.isEmpty() || text in localIps) return
            if (parseIpv4(text) == null && !text.contains('.')) return
            out.add(text)
        }
        // Typed IP first, unless it is the OTHER brand's stale default.
        if (preferred != other.defaultIp) add(preferred)
        add(brand.defaultIp)                 // always probed, all ports
        add(gateway)
        add(dhcp)
        for (local in locals) {
            subnetEdgeCandidates(local.ip, local.prefixLength).forEach(::add)
        }
        gateway?.let { subnetEdgeCandidates(it, 24).forEach(::add) }
        arpHosts.forEach(::add)              // neighbours the OS already knows
        extraHosts.forEach(::add)            // SSDP / mDNS answers
        add(other.defaultIp)
        if (preferred == other.defaultIp) add(preferred)
        // Common hotspot / router gateways.
        add("192.168.0.1")
        add("192.168.43.1")                  // Android hotspot
        add("172.20.10.1")                   // iPhone personal hotspot
        add("10.0.0.1")
        return out.take(18)
    }

    /**
     * Hosts that get the full 15740/22/8080 treatment when no PTP/IP
     * answered: brand default, gateway, DHCP and the local subnet
     * edges (.1/.2/.254 incl. /16). For the A7M5 lease 192.168.0.4/16
     * this is exactly 192.168.122.1 + 192.168.0.1/.2/.254 (+ gateway).
     */
    fun allPortHosts(
        brand: Brand,
        preferred: String,
        gateway: String?,
        dhcp: String?,
        locals: List<LocalAddress>,
        arpHosts: List<String>
    ): List<String> {
        val localIps = locals.map { it.ip }.toSet()
        val out = LinkedHashSet<String>()
        fun add(host: String?) {
            val text = host?.trim().orEmpty()
            if (text.isNotEmpty() && text !in localIps) out.add(text)
        }
        add(brand.defaultIp)
        add(preferred)
        add(gateway)
        add(dhcp)
        for (local in locals) {
            subnetEdgeCandidates(local.ip, local.prefixLength).forEach(::add)
        }
        arpHosts.forEach(::add)
        return out.take(10)
    }

    // ---- probing ----

    private fun probeOnce(
        host: String,
        port: Int,
        bindSocket: (Socket) -> Unit
    ): ProbeResult {
        val socket = Socket()
        return try {
            bindSocket(socket)
            socket.connect(InetSocketAddress(host, port), PROBE_TIMEOUT_MS)
            var banner: String? = null
            if (port == PORT_SSH) {
                // SSH servers speak first: "SSH-2.0-…" is the evidence
                // that Sony access authentication is on.
                try {
                    socket.soTimeout = BANNER_TIMEOUT_MS
                    val buffer = ByteArray(128)
                    val read = socket.getInputStream().read(buffer)
                    if (read > 0) {
                        banner = String(buffer, 0, read, Charsets.US_ASCII)
                            .filter { it.code in 32..126 }
                            .trim()
                            .take(80)
                            .ifEmpty { null }
                    }
                } catch (_: Throwable) {
                    // Open but silent: still counts as open.
                }
            }
            ProbeResult(host, port, true, banner, "通")
        } catch (e: SocketTimeoutException) {
            ProbeResult(host, port, false, null, "超时（无响应，端口被过滤或主机不在此地址）")
        } catch (e: ConnectException) {
            ProbeResult(host, port, false, null, "被拒绝（主机在、端口未开）: ${e.message}")
        } catch (e: Throwable) {
            ProbeResult(host, port, false, null, "失败: ${e.javaClass.simpleName} ${e.message}")
        } finally {
            try { socket.close() } catch (_: Throwable) {}
        }
    }

    /** Probe many host:port pairs in parallel; log in request order. */
    private fun probeAll(
        targets: List<Pair<String, Int>>,
        bindSocket: (Socket) -> Unit,
        label: (String, Int) -> String
    ): List<ProbeResult> {
        if (targets.isEmpty()) return emptyList()
        val pool = Executors.newFixedThreadPool(minOf(12, targets.size)) { r ->
            Thread(r, "camera-discovery").apply { isDaemon = true }
        }
        try {
            val futures = targets.map { (host, port) ->
                pool.submit(Callable { probeOnce(host, port, bindSocket) })
            }
            val results = futures.map { future ->
                try {
                    future.get(PROBE_TIMEOUT_MS + BANNER_TIMEOUT_MS + 2_000L, TimeUnit.MILLISECONDS)
                } catch (e: Throwable) {
                    ProbeResult("?", 0, false, null, "探测异常: ${e.message}")
                }
            }
            for (result in results) {
                if (result.port != 0) {
                    LogStore.append(
                        "[发现] 探测 ${result.host}:${result.port}（${label(result.host, result.port)}）→ ${result.text}"
                    )
                }
            }
            return results.filter { it.port != 0 }
        } finally {
            pool.shutdownNow()
        }
    }

    private fun portLabel(brand: Brand, host: String, port: Int): String = when (port) {
        PORT_PTP -> "PTP/IP"
        PORT_SSH -> if (brand == Brand.SONY) "SSH/索尼访问认证" else "SSH"
        PORT_HTTP -> if (brand == Brand.SONY) "索尼智能手机 ScalarWebAPI" else "HTTP"
        else -> "TCP"
    }.let { if (host == brand.defaultIp) "$it，品牌默认地址" else it }

    /**
     * Full discovery. [ssdpHosts] and [arpHostsAfter] are invoked only
     * when the first pass finds no PTP/IP, so the happy path stays
     * fast; the brand default is nevertheless always probed on
     * 15740/22/8080 in the first pass.
     */
    fun discover(
        brand: Brand,
        preferred: String,
        gateway: String?,
        dhcp: String?,
        locals: List<LocalAddress>,
        arpHosts: List<String>,
        bindSocket: (Socket) -> Unit,
        ssdpHosts: () -> List<String>,
        arpHostsAfter: () -> List<String>
    ): Resolution {
        val hosts = candidates(brand, preferred, gateway, dhcp, locals, arpHosts)
        LogStore.append(
            "[发现] 本机地址=${locals.joinToString(", ") { "${it.ip}/${it.prefixLength}" }.ifEmpty { "(无)" }} " +
                "网关=${gateway ?: "(未知)"} DHCP=${dhcp ?: "(未知)"} ARP邻居=${arpHosts.joinToString(", ").ifEmpty { "(无)" }}"
        )
        LogStore.append("[发现] 候选地址（优先级序）: ${hosts.joinToString(", ")}")

        val probes = mutableListOf<ProbeResult>()
        // Phase 1: brand default on ALL ports (always) + every
        // candidate on 15740, in parallel.
        val phase1 = LinkedHashSet<Pair<String, Int>>()
        for (port in ALL_PORTS) phase1.add(brand.defaultIp to port)
        for (host in hosts) phase1.add(host to PORT_PTP)
        probes += probeAll(phase1.toList(), bindSocket) { h, p -> portLabel(brand, h, p) }

        var ptpHosts = hosts.filter { host ->
            probes.any { it.host == host && it.port == PORT_PTP && it.open }
        }
        val knownHosts = hosts.toMutableList()

        if (ptpHosts.isEmpty()) {
            // Phase 2: SSDP/mDNS (interface-bound, incl. broadcast),
            // then a fresh ARP read — phase-1 probes populate the
            // neighbour table even when every port times out.
            val discovered = try {
                ssdpHosts()
            } catch (e: Throwable) {
                LogStore.append("[发现] SSDP/mDNS 发现异常: ${e.message}（继续其它探测）")
                emptyList()
            }
            val arpAfter = try {
                arpHostsAfter()
            } catch (e: Throwable) {
                LogStore.append("[发现] ARP 复读异常: ${e.message}")
                emptyList()
            }
            val fresh = (discovered + arpAfter)
                .filter { it !in knownHosts && locals.none { local -> local.ip == it } }
                .distinct()
            if (fresh.isNotEmpty()) {
                LogStore.append("[发现] SSDP/mDNS/ARP 新增候选: ${fresh.joinToString(", ")}")
                knownHosts += fresh
            }

            // Phase 3: full 15740/22/8080 for the priority hosts
            // (brand default already done) + any fresh host.
            val diagHosts = (
                allPortHosts(brand, preferred, gateway, dhcp, locals, arpHosts + arpAfter) + fresh
                ).distinct().take(12)
            val phase3 = mutableListOf<Pair<String, Int>>()
            for (host in diagHosts) {
                for (port in ALL_PORTS) {
                    if (probes.none { it.host == host && it.port == port }) {
                        phase3.add(host to port)
                    }
                }
            }
            if (phase3.isNotEmpty()) {
                LogStore.append(
                    "[发现] 15740 全不通，对 ${diagHosts.joinToString(", ")} 补探 22/8080 确诊模式…"
                )
                probes += probeAll(phase3, bindSocket) { h, p -> portLabel(brand, h, p) }
            }
            ptpHosts = knownHosts.filter { host ->
                probes.any { it.host == host && it.port == PORT_PTP && it.open }
            }
        }

        val ssh = probes.firstOrNull {
            it.port == PORT_SSH && it.open &&
                (it.banner?.startsWith("SSH-") == true || brand == Brand.SONY)
        }
        val smartphone = probes.firstOrNull { probe ->
            probe.port == PORT_HTTP && probe.open &&
                probes.none { it.host == probe.host && it.port == PORT_PTP && it.open }
        }
        if (ptpHosts.isNotEmpty()) {
            LogStore.append("[发现] 选定相机地址 ${ptpHosts.first()}:15740，开始正式连接")
        } else {
            LogStore.append(
                "[发现] 未找到可直连的 15740：SSH=${ssh?.host ?: "无"} " +
                    "智能手机模式(8080)=${smartphone?.host ?: "无"}"
            )
        }
        return Resolution(
            candidates = knownHosts,
            ptpHosts = ptpHosts,
            sshHost = ssh?.host,
            sshBanner = ssh?.banner,
            smartphoneHost = smartphone?.host,
            probes = probes
        )
    }

    // ---- diagnosis text (shared by log + UI error) ----

    /**
     * Human guide for a failed discovery. [hasCredentials] only says
     * whether the Sony access-auth fields (user/password/fingerprint)
     * are filled — values are never included. 1.5 builds the SSH
     * tunnel itself (pure-Kotlin SshTunnel); if we are in the guide
     * with credentials filled, the tunnel attempt already failed and
     * its error is in the log above.
     */
    fun failureGuide(
        brand: Brand,
        resolution: Resolution,
        hasCredentials: Boolean
    ): String {
        val tried = resolution.candidates.joinToString(", ")
        if (brand == Brand.SONY && resolution.sshHost != null) {
            val banner = resolution.sshBanner?.let { "（$it）" } ?: ""
            val credentialNote = if (hasCredentials) {
                "访问身份验证信息（用户名/密码/指纹）已填写，SSH 隧道已尝试但失败，" +
                    "具体原因看日志页 [SSH] 行（指纹不一致/密码不对最常见）；" +
                    "也可先用 USB 有线。"
            } else {
                "请在相机 MENU→网络→网络选项→访问身份验证信息（部分机型叫「访问认证信息」）" +
                    "查看用户名/密码/指纹，填到连接页索尼区并保存后重连，" +
                    "App 会用 SSH 隧道连接（指纹核对通过前不发送密码）。"
            }
            return "已确诊：${resolution.sshHost}:22 开着索尼「访问认证」SSH$banner，" +
                "15740 只在 SSH 隧道内（localhost:15740）可达，直连超时是正常现象，不是 IP 填错。" +
                "A7M5 等新机型访问认证固定开启、无法关闭；较旧机型可关「访问认证」或开「不配对连接」后直连。" +
                credentialNote +
                "（已试候选: $tried）"
        }
        if (brand == Brand.SONY && resolution.smartphoneHost != null) {
            return "检测到 ${resolution.smartphoneHost}:8080 通、15740 不通：相机多半在" +
                "「智能手机连接/用智能手机控制」模式（ScalarWebAPI），不是遥控拍摄。" +
                "请改用 MENU→网络→连接/遥控拍摄→遥控拍摄功能→Wi-Fi Direct 信息加入热点，" +
                "并断开智能手机连接占用（连着手机时不能遥控）。（已试候选: $tried）"
        }
        val brandHint = if (brand == Brand.SONY) {
            "索尼请确认：遥控拍摄功能开启、用 Wi-Fi Direct 信息加入热点（智能手机连接是另一套协议）、" +
                "断开智能手机占用；A7M5 等新机型访问认证固定开启，直连 15740 不通属正常（见连接页索尼区说明），" +
                "有线不受影响。"
        } else {
            "尼康请确认相机停留在 Wi-Fi 连接界面未息屏，品牌与 IP 对应（尼康默认 192.168.1.1）。"
        }
        return "自动发现试过 $tried 的 15740 均不通（品牌默认 ${brand.defaultIp} 已探 15740/22/8080）。" +
            "请确认：1) 已在系统 Wi-Fi 加入相机热点且选保持连接；2) 相机未息屏；" +
            "3) 关掉手机 VPN 后重试。$brandHint" +
            "仍不行请把日志页全文发来定位（里面有全部接口/ARP/逐端口探测结果）。"
    }
}
