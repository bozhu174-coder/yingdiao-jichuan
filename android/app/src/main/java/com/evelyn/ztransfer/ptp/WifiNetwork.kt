package com.evelyn.ztransfer.ptp

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import com.evelyn.ztransfer.LogStore
import java.io.File
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Binds PTP/IP traffic to the camera Wi-Fi hotspot.
 *
 * Root cause of "joined camera hotspot but cannot connect" on
 * Android/HarmonyOS: the hotspot has no internet, so the system keeps
 * mobile data as the default network and a plain Socket() to
 * 192.168.1.1 / 192.168.122.1 is routed via cellular (or dropped).
 * Fix: request a Wi-Fi network WITHOUT the INTERNET capability (the
 * default NetworkRequest requires it, which a camera hotspot can never
 * satisfy), then bindProcessToNetwork + Network.bindSocket per socket.
 * Every step is best-effort: any failure logs and falls back to the
 * previous unbound behaviour instead of blocking the connection.
 */
class WifiNetworkBinder(context: Context) {

    private val appContext = context.applicationContext
    @Volatile var network: Network? = null
        private set
    @Volatile var gatewayIp: String? = null
        private set
    @Volatile var dhcpIp: String? = null
        private set
    /** IPv4 addresses (with prefix) of the chosen Wi-Fi network. */
    @Volatile var localAddresses: List<CameraDiscovery.LocalAddress> = emptyList()
        private set
    @Volatile private var processBound = false

    /** Acquire + bind the Wi-Fi network. Call from a background thread. */
    fun acquire(targetHost: String) {
        release()
        val cm = try {
            appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        } catch (e: Throwable) {
            LogStore.append("[Wi-Fi] ConnectivityManager 不可用: ${e.message}，不绑定网络直接连接")
            null
        } ?: return

        // 1.4: log EVERY interface/network before choosing, so a log
        // dump shows the lease (e.g. A7M5: 192.168.0.4/16), routes
        // and whether traffic could escape via mobile data / VPN.
        logAllInterfaces(cm)
        val existingWifi = listWifiNetworks(cm)
        for ((net, gateway, dhcp) in existingWifi) {
            LogStore.append("[Wi-Fi] 现有 Wi-Fi 网络 $net 网关=${gateway ?: "?"} DHCP=${dhcp ?: "?"}")
        }
        if (existingWifi.isEmpty()) {
            LogStore.append(
                "[Wi-Fi] 未检测到 Wi-Fi 网络：请确认已在系统设置加入相机热点" +
                    "（提示无互联网时选保持连接），否则流量可能走移动数据"
            )
        }

        val requested = requestWifiNetwork(cm)
        val chosen = requested
            ?: existingWifi.firstOrNull { it.second == targetHost }?.first
            ?: existingWifi.firstOrNull { sameSubnet(it.second, targetHost) }?.first
            ?: existingWifi.firstOrNull()?.first
        if (chosen == null) {
            LogStore.append("[Wi-Fi] 无可用 Wi-Fi 网络，退回未绑定连接（可能走移动数据）")
            return
        }
        network = chosen
        val info = existingWifi.firstOrNull { it.first == chosen }
        gatewayIp = info?.second ?: gatewayOf(cm, chosen)
        dhcpIp = info?.third ?: dhcpOf(cm, chosen)
        localAddresses = localAddressesOf(cm, chosen)
        LogStore.append(
            "[Wi-Fi] 选用 Wi-Fi 网络 $chosen 网关=${gatewayIp ?: "?"} DHCP=${dhcpIp ?: "?"} " +
                "本机=${localAddresses.joinToString(", ") { "${it.ip}/${it.prefixLength}" }.ifEmpty { "(无 IPv4)" }}"
        )
        try {
            processBound = cm.bindProcessToNetwork(chosen)
            LogStore.append("[Wi-Fi] bindProcessToNetwork=${processBound}（PTP/IP 强制走相机热点，不走移动数据）")
        } catch (e: Throwable) {
            processBound = false
            LogStore.append("[Wi-Fi] bindProcessToNetwork 失败: ${e.message}，改用逐 socket 绑定")
        }
    }

    /** Bind one socket to the Wi-Fi network; no-op + log on failure. */
    fun bindSocket(socket: Socket) {
        val net = network ?: return
        try {
            net.bindSocket(socket)
        } catch (e: Throwable) {
            LogStore.append("[Wi-Fi] bindSocket 失败: ${e.message}（继续，进程绑定可能已生效）")
        }
    }

    fun release() {
        if (processBound) {
            try {
                val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE)
                    as? ConnectivityManager
                cm?.bindProcessToNetwork(null)
                LogStore.append("[Wi-Fi] 已解除进程网络绑定")
            } catch (e: Throwable) {
                LogStore.append("[Wi-Fi] 解除网络绑定失败: ${e.message}")
            }
        }
        processBound = false
        network = null
        gatewayIp = null
        dhcpIp = null
        localAddresses = emptyList()
    }

    /**
     * Neighbour (ARP) table hosts. The camera group owner usually
     * appears here after DHCP/any probe even when every TCP port
     * times out (filtered), which makes it a strong candidate.
     * Android 10+ may restrict /proc/net/arp for apps; both sources
     * are best-effort and failures are logged, never fatal.
     */
    fun arpHosts(): List<String> {
        val found = LinkedHashSet<String>()
        val localIps = localAddresses.map { it.ip }.toSet()
        fun consider(ip: String?, device: String?, complete: Boolean, source: String) {
            val text = ip?.trim().orEmpty()
            if (CameraDiscovery.parseIpv4(text) == null || text in localIps) return
            if (text.endsWith(".255") || text.startsWith("224.") || text.startsWith("239.")) return
            LogStore.append(
                "[ARP] $source: $text 设备=${device ?: "?"} ${if (complete) "完整" else "未完成/失效"}"
            )
            if (complete) found.add(text)
        }
        try {
            val lines = File("/proc/net/arp").readLines()
            if (lines.size <= 1) LogStore.append("[ARP] /proc/net/arp 无条目（系统可能限制应用读取）")
            for (line in lines.drop(1)) {
                val cols = line.trim().split(Regex("\\s+"))
                if (cols.size >= 6) {
                    val flags = cols[2].removePrefix("0x").toIntOrNull(16) ?: 0
                    consider(cols[0], cols[5], flags and 0x2 != 0, "/proc/net/arp")
                }
            }
        } catch (e: Throwable) {
            LogStore.append("[ARP] 读取 /proc/net/arp 失败: ${e.message}")
        }
        try {
            val process = ProcessBuilder("ip", "neigh", "show")
                .redirectErrorStream(true)
                .start()
            val finished = process.waitFor(800, TimeUnit.MILLISECONDS)
            if (!finished) {
                process.destroyForcibly()
                LogStore.append("[ARP] ip neigh 超时，已放弃")
            } else {
                val output = process.inputStream.bufferedReader().readText()
                var parsed = 0
                for (line in output.lines()) {
                    // "192.168.0.1 dev wlan0 lladdr aa:bb:.. REACHABLE"
                    val cols = line.trim().split(Regex("\\s+"))
                    if (cols.size >= 4 && cols[1] == "dev") {
                        parsed++
                        val state = cols.last()
                        consider(
                            cols[0], cols[2],
                            state !in setOf("FAILED", "INCOMPLETE", "NONE"),
                            "ip neigh($state)"
                        )
                    }
                }
                if (parsed == 0) {
                    LogStore.append(
                        "[ARP] ip neigh 无可用条目: ${output.trim().take(160).ifEmpty { "(空输出)" }}"
                    )
                }
            }
        } catch (e: Throwable) {
            LogStore.append("[ARP] ip neigh 不可用: ${e.message}")
        }
        LogStore.append("[ARP] 候选邻居: ${found.joinToString(", ").ifEmpty { "(无)" }}")
        return found.toList()
    }

    /** Log every Android network + every OS interface (1.4 diagnosis). */
    private fun logAllInterfaces(cm: ConnectivityManager) {
        try {
            @Suppress("DEPRECATION")
            val networks = cm.allNetworks
            LogStore.append("[接口] Android 网络共 ${networks.size} 个:")
            for (net in networks) {
                try {
                    val caps = cm.getNetworkCapabilities(net)
                    val transports = listOf(
                        NetworkCapabilities.TRANSPORT_WIFI to "WIFI",
                        NetworkCapabilities.TRANSPORT_CELLULAR to "CELLULAR",
                        NetworkCapabilities.TRANSPORT_ETHERNET to "ETHERNET",
                        NetworkCapabilities.TRANSPORT_VPN to "VPN",
                        NetworkCapabilities.TRANSPORT_WIFI_AWARE to "WIFI_AWARE",
                        NetworkCapabilities.TRANSPORT_BLUETOOTH to "BLUETOOTH"
                    ).filter { caps?.hasTransport(it.first) == true }
                        .joinToString("+") { it.second }
                        .ifEmpty { "?" }
                    val props = cm.getLinkProperties(net)
                    val addresses = props?.linkAddresses
                        ?.joinToString(", ") { "${it.address.hostAddress}/${it.prefixLength}" }
                        .orEmpty()
                    val routes = props?.routes
                        ?.joinToString(", ") { route ->
                            "${route.destination} via ${route.gateway?.hostAddress ?: "直连"}" +
                                if (route.isDefaultRoute) "(默认)" else ""
                        }
                        .orEmpty()
                    val dns = props?.dnsServers
                        ?.joinToString(", ") { it.hostAddress ?: "?" }
                        .orEmpty()
                    LogStore.append(
                        "[接口] 网络 $net 传输=$transports 接口=${props?.interfaceName ?: "?"} " +
                            "地址=${addresses.ifEmpty { "(无)" }} 路由=${routes.ifEmpty { "(无)" }} " +
                            "DNS=${dns.ifEmpty { "(无)" }} DHCP=${dhcpOf(cm, net) ?: "?"} " +
                            "互联网能力=${caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)} " +
                            "已验证=${caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)}"
                    )
                } catch (e: Throwable) {
                    LogStore.append("[接口] 网络 $net 读取失败: ${e.message}")
                }
            }
        } catch (e: Throwable) {
            LogStore.append("[接口] 枚举 Android 网络失败: ${e.message}")
        }
        try {
            val interfaces = NetworkInterface.getNetworkInterfaces()
            while (interfaces.hasMoreElements()) {
                val iface = interfaces.nextElement()
                try {
                    val addresses = iface.interfaceAddresses.joinToString(", ") { ia ->
                        "${ia.address.hostAddress}/${ia.networkPrefixLength}" +
                            (ia.broadcast?.let { " 广播=${it.hostAddress}" } ?: "")
                    }
                    LogStore.append(
                        "[接口] ${iface.name} (${iface.displayName}) up=${iface.isUp} " +
                            "loopback=${iface.isLoopback} virtual=${iface.isVirtual} " +
                            "multicast=${iface.supportsMulticast()} MTU=${iface.mtu} " +
                            "地址=${addresses.ifEmpty { "(无)" }}"
                    )
                } catch (e: Throwable) {
                    LogStore.append("[接口] ${iface.name} 读取失败: ${e.message}")
                }
            }
        } catch (e: Throwable) {
            LogStore.append("[接口] 枚举系统接口失败: ${e.message}")
        }
    }

    private fun localAddressesOf(
        cm: ConnectivityManager,
        net: Network
    ): List<CameraDiscovery.LocalAddress> {
        val out = LinkedHashSet<CameraDiscovery.LocalAddress>()
        try {
            cm.getLinkProperties(net)?.linkAddresses?.forEach { link ->
                val address = link.address
                if (address is Inet4Address) {
                    address.hostAddress?.let {
                        out.add(CameraDiscovery.LocalAddress(it, link.prefixLength))
                    }
                }
            }
        } catch (e: Throwable) {
            LogStore.append("[Wi-Fi] 读取本机地址失败: ${e.message}")
        }
        if (out.isEmpty()) {
            // Fallback: wlan*/p2p* interface addresses from the OS.
            try {
                val interfaces = NetworkInterface.getNetworkInterfaces()
                while (interfaces.hasMoreElements()) {
                    val iface = interfaces.nextElement()
                    if (!iface.isUp || iface.isLoopback) continue
                    if (!iface.name.startsWith("wlan") && !iface.name.startsWith("p2p")) continue
                    iface.interfaceAddresses.forEach { ia ->
                        val address = ia.address
                        if (address is Inet4Address) {
                            address.hostAddress?.let {
                                out.add(
                                    CameraDiscovery.LocalAddress(
                                        it, ia.networkPrefixLength.toInt()
                                    )
                                )
                            }
                        }
                    }
                }
            } catch (_: Throwable) {
            }
            if (out.isNotEmpty()) {
                LogStore.append(
                    "[Wi-Fi] 本机地址来自接口兜底: " +
                        out.joinToString(", ") { "${it.ip}/${it.prefixLength}" }
                )
            }
        }
        return out.toList()
    }

    /**
     * SSDP + mDNS discovery, bound to the camera Wi-Fi interface.
     *
     * 1.4: the socket is bound to the chosen Network AND to the local
     * Wi-Fi address (an unbound socket can leave via mobile data and
     * never reach the hotspot). M-SEARCH goes to the SSDP multicast
     * group and to every subnet broadcast (real prefix, /24, /16,
     * limited) because some group owners ignore multicast but answer
     * broadcast; ST covers ssdp:all, Sony ScalarWebAPI and UPnP
     * Basic. A minimal mDNS query (_ptp._tcp + service enumeration,
     * QU bit for unicast replies) rides the same socket. Returns
     * candidate IPs (response sources + SSDP LOCATION hosts).
     */
    fun discoverSsdp(timeoutMs: Long = 2_200): List<String> {
        val found = LinkedHashSet<String>()
        var lock: WifiManager.MulticastLock? = null
        var socket: DatagramSocket? = null
        try {
            try {
                val wifi = appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                lock = wifi?.createMulticastLock("ztransfer-ssdp")?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
                LogStore.append("[SSDP] 组播锁已获取")
            } catch (e: Throwable) {
                LogStore.append("[SSDP] 组播锁失败: ${e.message}（继续尝试）")
            }
            socket = DatagramSocket(null)
            try {
                network?.bindSocket(socket)
                LogStore.append("[SSDP] socket 已绑定 Wi-Fi 网络 $network")
            } catch (e: Throwable) {
                LogStore.append("[SSDP] bindSocket 失败: ${e.message}（继续）")
            }
            val localIp = localAddresses.firstOrNull()?.ip
            try {
                if (localIp != null) {
                    socket.bind(InetSocketAddress(InetAddress.getByName(localIp), 0))
                    LogStore.append("[SSDP] socket 已绑定本机 Wi-Fi 地址 $localIp:${socket.localPort}")
                } else {
                    socket.bind(InetSocketAddress(0))
                    LogStore.append("[SSDP] 无本机 Wi-Fi 地址，socket 绑定任意地址:${socket.localPort}")
                }
            } catch (e: Throwable) {
                LogStore.append("[SSDP] 绑定本机地址失败: ${e.message}（改任意地址）")
                try { socket.bind(InetSocketAddress(0)) } catch (_: Throwable) {}
            }
            socket.broadcast = true
            socket.soTimeout = 300

            val targets = LinkedHashSet<String>()
            targets.add("239.255.255.250")
            for (local in localAddresses) {
                targets.addAll(CameraDiscovery.broadcastAddresses(local))
            }
            if (localAddresses.isEmpty()) targets.add("255.255.255.255")
            val searchTargets = listOf(
                "ssdp:all",
                "urn:schemas-sony-com:service:ScalarWebAPI:1",
                "urn:schemas-upnp-org:device:Basic:1"
            )
            for (target in targets) {
                for (st in searchTargets) {
                    val query = (
                        "M-SEARCH * HTTP/1.1\r\n" +
                            "HOST: $target:1900\r\n" +
                            "MAN: \"ssdp:discover\"\r\n" +
                            "MX: 1\r\n" +
                            "ST: $st\r\n\r\n"
                        ).toByteArray(Charsets.US_ASCII)
                    try {
                        socket.send(
                            DatagramPacket(query, query.size, InetAddress.getByName(target), 1900)
                        )
                    } catch (e: Throwable) {
                        LogStore.append("[SSDP] 发送到 $target 失败: ${e.message}")
                    }
                }
                LogStore.append("[SSDP] M-SEARCH 已发送 → $target:1900（${searchTargets.size} 种 ST）")
            }
            // mDNS service enumeration + PTP service, unicast-reply (QU).
            for (name in listOf("_services._dns-sd._udp.local", "_ptp._tcp.local")) {
                try {
                    val query = mdnsQuery(name)
                    socket.send(
                        DatagramPacket(
                            query, query.size,
                            InetAddress.getByName("224.0.0.251"), 5353
                        )
                    )
                    LogStore.append("[mDNS] 查询已发送 → 224.0.0.251:5353 $name")
                } catch (e: Throwable) {
                    LogStore.append("[mDNS] 查询 $name 发送失败: ${e.message}")
                }
            }

            val deadline = System.currentTimeMillis() + timeoutMs
            val buffer = ByteArray(4096)
            while (System.currentTimeMillis() < deadline) {
                val packet = DatagramPacket(buffer, buffer.size)
                try {
                    socket.receive(packet)
                } catch (_: Throwable) {
                    continue // soTimeout tick; loop until deadline
                }
                val source = packet.address?.hostAddress
                val text = String(packet.data, 0, packet.length, Charsets.US_ASCII)
                if (text.contains("HTTP/1.") || text.contains("LOCATION", ignoreCase = true)) {
                    fun header(name: String): String? =
                        Regex("(?im)^$name:\\s*(.+)$").find(text)
                            ?.groupValues?.getOrNull(1)?.trim()
                    val location = header("LOCATION")
                    val locationHost = location?.let {
                        Regex("https?://([0-9.]+)").find(it)?.groupValues?.getOrNull(1)
                    }
                    if (source != null) found.add(source)
                    if (locationHost != null) found.add(locationHost)
                    LogStore.append(
                        "[SSDP] 响应来自 ${source ?: "?"} LOCATION=${location ?: "?"} " +
                            "SERVER=${header("SERVER") ?: "?"} ST=${header("ST") ?: "?"} " +
                            "USN=${header("USN") ?: "?"}"
                    )
                } else {
                    // mDNS (binary): source IP is the candidate; log the
                    // printable names so the camera can be recognised.
                    if (source != null && source != localIp) found.add(source)
                    val printable = text.filter { it.code in 32..126 || it == '\n' }
                        .replace(Regex("[^A-Za-z0-9._\\- ]+"), " ")
                        .replace(Regex("\\s+"), " ")
                        .trim()
                        .take(200)
                    LogStore.append(
                        "[mDNS] 响应来自 ${source ?: "?"}（${packet.length} 字节）: $printable"
                    )
                }
            }
        } catch (e: Throwable) {
            LogStore.append("[SSDP] 发现失败: ${e.message}（不影响其它候选 IP）")
        } finally {
            try { socket?.close() } catch (_: Throwable) {}
            try { if (lock?.isHeld == true) lock.release() } catch (_: Throwable) {}
        }
        if (found.isEmpty()) LogStore.append("[SSDP/mDNS] 无响应")
        else LogStore.append("[SSDP/mDNS] 发现候选: ${found.joinToString(", ")}")
        return found.toList()
    }

    /** Minimal DNS query packet (PTR, QU bit) for mDNS discovery. */
    private fun mdnsQuery(name: String): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        fun u16(value: Int) {
            out.write((value shr 8) and 0xFF)
            out.write(value and 0xFF)
        }
        u16(0)      // id (mDNS: 0)
        u16(0)      // flags: standard query
        u16(1)      // qdcount
        u16(0); u16(0); u16(0)
        for (label in name.split(".")) {
            val bytes = label.toByteArray(Charsets.US_ASCII)
            out.write(bytes.size)
            out.write(bytes)
        }
        out.write(0)
        u16(12)     // QTYPE PTR
        u16(0x8001) // QCLASS IN + unicast-response bit
        return out.toByteArray()
    }

    // ---- internals ----

    private fun requestWifiNetwork(cm: ConnectivityManager): Network? {
        val latch = CountDownLatch(1)
        var result: Network? = null
        val thread = HandlerThread("wifi-request").apply { start() }
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(net: Network) {
                if (result == null) result = net
                latch.countDown()
            }
            override fun onUnavailable() {
                latch.countDown()
            }
        }
        return try {
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                // Camera hotspot has no internet: the builder's default
                // INTERNET/VALIDATED requirements must go, or the request
                // can never be satisfied by the hotspot.
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)
                .build()
            cm.requestNetwork(request, callback, Handler(thread.looper))
            val ok = latch.await(2_500, TimeUnit.MILLISECONDS)
            if (!ok || result == null) {
                LogStore.append("[Wi-Fi] requestNetwork 未在 2.5 秒内返回 Wi-Fi 网络，改用现有网络列表")
            } else {
                LogStore.append("[Wi-Fi] requestNetwork 返回 $result")
            }
            result
        } catch (e: Throwable) {
            // Missing CHANGE_NETWORK_STATE / OEM restriction: fall back.
            LogStore.append("[Wi-Fi] requestNetwork 失败: ${e.message}，改用现有网络列表")
            null
        } finally {
            try { cm.unregisterNetworkCallback(callback) } catch (_: Throwable) {}
            try { thread.quitSafely() } catch (_: Throwable) {}
        }
    }

    /** (network, gateway, dhcp) for every current Wi-Fi network. */
    private fun listWifiNetworks(
        cm: ConnectivityManager
    ): List<Triple<Network, String?, String?>> {
        val out = mutableListOf<Triple<Network, String?, String?>>()
        try {
            @Suppress("DEPRECATION")
            for (net in cm.allNetworks) {
                try {
                    val caps = cm.getNetworkCapabilities(net) ?: continue
                    if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) continue
                    out.add(Triple(net, gatewayOf(cm, net), dhcpOf(cm, net)))
                } catch (_: Throwable) {}
            }
        } catch (e: Throwable) {
            LogStore.append("[Wi-Fi] 枚举网络失败: ${e.message}")
        }
        return out
    }

    private fun gatewayOf(cm: ConnectivityManager, net: Network): String? = try {
        val props = cm.getLinkProperties(net)
        props?.routes?.firstOrNull { it.isDefaultRoute }?.gateway?.hostAddress
            ?: props?.routes?.firstOrNull { it.gateway != null }?.gateway?.hostAddress
    } catch (_: Throwable) {
        null
    }

    private fun dhcpOf(cm: ConnectivityManager, net: Network): String? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            cm.getLinkProperties(net)?.dhcpServerAddress?.hostAddress
        } else null
    } catch (_: Throwable) {
        null
    }

    private fun sameSubnet(a: String?, b: String?): Boolean {
        if (a == null || b == null) return false
        val pa = a.split(".")
        val pb = b.split(".")
        return pa.size == 4 && pb.size == 4 && pa.take(3) == pb.take(3)
    }
}
