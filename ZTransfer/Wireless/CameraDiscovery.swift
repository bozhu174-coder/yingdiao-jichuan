import Foundation
import Network
import Darwin
import Security

/// 相机无线自动发现(1.4):解决「IP 变了 / 模式不对 / 访问认证挡住」
/// 三类连不上,而不是只对一个写死 IP 等超时。
///
/// 背景(2026-12-13 A7M5 / ILCE-7M5 实测日志):
/// - iPad 已正确加入 DIRECT-XXXX:ILCE-7M5,本机 en0 = 192.168.0.4/16
///   (掩码 255.255.0.0),网关未知;192.168.122.1:15740 与
///   192.168.0.1 全部端口均超时。索尼官方帮助不公布 Wi-Fi Direct
///   的相机 IP:旧机型智能手机/PC远程直连多为 192.168.122.1,但
///   A7M5 给客户端发的是 192.168.0.0/16 地址,相机主机可能在该
///   /16 内的其它地址,也可能是访问认证把端口过滤掉(超时而非拒绝)。
/// - 1.3 的 bug:已试过的 192.168.122.1 被 excluding 排除在候选外,
///   确诊只探候选前两个(192.168.0.1/192.168.1.1)的 22/8080,
///   索尼默认地址的 SSH 从未被探过。1.4 品牌默认 IP 永远第一批,
///   且 15740/22/8080 三端口一起探,任何情况下不排除。
/// - A7M5 等新机型「访问认证」固定开启、菜单无关闭项。官方菜单:
///   网络 > 网络选项 > 访问身份验证信息(Access Authen. Info)
///   显示用户名/密码/MAC/指纹。认证开启时 PTP/IP 15740 只在
///   SSH 隧道内(localhost:15740)可达,第三方已验证
///   `ssh -L 15740:localhost:15740 user@相机IP` 可转发;直连
///   TCP 超时。探测 :22 的 SSH banner 是确诊证据。
/// - ARP 邻居表:iOS 无公开 API。sysctl NET_RT_FLAGS(_PRIV)+
///   RTF_LLINFO 尽力读取(无邻居缓存/topology entitlement 时可能
///   为空或 MAC 为占位 02:00:00:00:00:00,IP 仍可能有用);
///   失败只记日志。探测本身会触发 ARP,探完再读一次:TCP 被过滤
///   但 ARP 应答的主机也能被找出来,再对它补探三端口。
/// - SSDP/广播:组播需 entitlement,免费签名没有,Network down
///   立即跳过不等超时;同时向子网广播地址发 M-SEARCH,全部
///   绑定 Wi-Fi 接口(requiredInterface),0.8 秒封顶,非致命。
///
/// 本文件只做「找地址 + 诊断」,不发 PTP 命令;探测是裸 TCP
/// connect 后立即关闭,不占相机会话。
enum CameraDiscovery {

    struct InterfaceAddress {
        var name: String
        var family: String        // IPv4 / IPv6
        var address: String
        var netmask: String?
        var isUp: Bool
        var isRunning: Bool
        var isLoopback: Bool
        var logText: String {
            var flags: [String] = []
            if isUp { flags.append("up") }
            if isRunning { flags.append("running") }
            if isLoopback { flags.append("loopback") }
            let maskText = netmask.map { " 掩码=\($0)" } ?? ""
            return "\(name) \(family) \(address)\(maskText) [\(flags.joined(separator: ","))]"
        }
    }

    struct LocalInfo {
        var wifiIP: String?
        var netmask: String?
        var gateway: String?
        var interfaceName: String?
        /// 全部接口全部地址(IPv4+IPv6),日志逐行打印,不再只看 en0
        var interfaces: [InterfaceAddress] = []
        /// NWPathMonitor 的可用接口描述(name/type)
        var availableInterfaces: [String] = []
        /// Wi-Fi 的 NWInterface,探测/SSDP 绑定用
        var wifiInterface: NWInterface?
    }

    struct Resolution {
        /// 15740 探测通的候选(按优先级第一个),nil = 没找到可直连的
        var ptpHost: String?
        /// 探测到 SSH 的主机:索尼访问认证开启的证据
        var sshHost: String?
        var sshBanner: String?
        /// 8080 通的主机:多半是智能手机连接模式(ScalarWebAPI)
        var smartphoneHost: String?
        /// ARP 邻居 IP(TCP 全过滤时也能证明主机存在)
        var neighborHosts: [String] = []
        /// 全部试过的候选(日志/报错用)
        var candidates: [String] = []
    }

    /// 访问认证确诊后的统一指引(UI 与日志共用同一句话)
    static let sonyAuthGuide =
        "访问认证开启,需到相机菜单 网络 > 网络选项 > 访问身份验证信息 "
        + "查看用户名/密码/指纹,三项都填入连接页下方输入框保存;"
        + "指纹必须与相机显示的完全一致,否则 SSH 隧道会拒绝连接"

    // MARK: - 本机网络信息(全部接口 + 网关)

    /// 同步读接口表:全部接口的 IPv4/IPv6 地址与掩码都收集。
    /// Wi-Fi 地址优先 en0 的非链路本地 IPv4,其次任意 en* IPv4。
    static func interfaceInfo() -> LocalInfo {
        var info = LocalInfo()
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return info }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next
            guard let addr = entry.ifa_addr else { continue }
            let family = addr.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            let name = String(cString: entry.ifa_name)
            let flags = entry.ifa_flags
            let address: String?
            var mask: String?
            if family == UInt8(AF_INET) {
                address = ipv4String(addr)
                if let maskPointer = entry.ifa_netmask {
                    mask = ipv4String(maskPointer)
                }
            } else {
                address = ipv6String(addr)
                if let maskPointer = entry.ifa_netmask {
                    mask = ipv6String(maskPointer)
                }
            }
            guard let address else { continue }
            info.interfaces.append(InterfaceAddress(
                name: name,
                family: family == UInt8(AF_INET) ? "IPv4" : "IPv6",
                address: address,
                netmask: mask,
                isUp: flags & 0x1 != 0,        // IFF_UP
                isRunning: flags & 0x40 != 0,  // IFF_RUNNING
                isLoopback: flags & 0x8 != 0)) // IFF_LOOPBACK
        }
        let wifiCandidates = info.interfaces.filter {
            $0.family == "IPv4" && !$0.isLoopback && $0.name.hasPrefix("en")
        }
        let chosen = wifiCandidates.first(where: {
                $0.name == "en0" && !$0.address.hasPrefix("169.254.")
            })
            ?? wifiCandidates.first(where: { $0.name == "en0" })
            ?? wifiCandidates.first(where: { !$0.address.hasPrefix("169.254.") })
            ?? wifiCandidates.first
        if let chosen {
            info.wifiIP = chosen.address
            info.netmask = chosen.netmask
            info.interfaceName = chosen.name
        }
        return info
    }

    private static func ipv4String(_ sockaddrPointer: UnsafeMutablePointer<sockaddr>) -> String? {
        let inet = UnsafeRawPointer(sockaddrPointer)
            .assumingMemoryBound(to: sockaddr_in.self).pointee
        var address = inet.sin_addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }

    private static func ipv6String(_ sockaddrPointer: UnsafeMutablePointer<sockaddr>) -> String? {
        let inet6 = UnsafeRawPointer(sockaddrPointer)
            .assumingMemoryBound(to: sockaddr_in6.self).pointee
        var address = inet6.sin6_addr
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }

    /// NWPathMonitor 读默认网关 + 可用接口(相机热点时网关通常
    /// 就是相机;Direct 模式也可能根本不发网关,未知是正常结果)。
    /// 拿到网关立即返回;没有网关时首个路径快照后只等 0.15 秒,
    /// 总封顶约 0.5 秒,不拖慢连接(1.14 提速)。
    static func pathInfo(interfaceName: String?)
        async -> (gateway: String?, wifiInterface: NWInterface?, available: [String]) {
        await withCheckedContinuation { continuation in
            let box = ResumeBox<(gateway: String?, wifiInterface: NWInterface?, available: [String])>(continuation)
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "ztransfer.discovery.path")
            var graceScheduled = false
            monitor.pathUpdateHandler = { path in
                var gateway: String?
                for endpoint in path.gateways {
                    if case .hostPort(let host, _) = endpoint,
                       case .ipv4(let address) = host {
                        let bytes = [UInt8](address.rawValue)
                        if bytes.count == 4 {
                            gateway = bytes.map { String($0) }.joined(separator: ".")
                            break
                        }
                    }
                }
                let available = path.availableInterfaces.map {
                    "\($0.name)/\($0.type)"
                }
                let wifi = path.availableInterfaces.first(where: {
                        $0.type == .wifi && $0.name == interfaceName
                    })
                    ?? path.availableInterfaces.first(where: { $0.type == .wifi })
                if gateway != nil {
                    monitor.cancel()
                    box.resume((gateway: gateway, wifiInterface: wifi, available: available))
                    return
                }
                if !graceScheduled {
                    graceScheduled = true
                    let snapshot = (gateway: gateway, wifiInterface: wifi, available: available)
                    queue.asyncAfter(deadline: .now() + 0.15) {
                        monitor.cancel()
                        box.resume(snapshot)
                    }
                }
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.5) {
                monitor.cancel()
                box.resume((gateway: nil, wifiInterface: nil, available: []))
            }
        }
    }

    static func localInfo(log: @escaping (String) -> Void) async -> LocalInfo {
        // 1.27:getifaddrs 是同步系统调用,明确放后台执行,
        // 不依赖调用方隔离推断,绝不卡主线程点按。
        var info = await Task.detached(priority: .utility) {
            interfaceInfo()
        }.value
        let path = await pathInfo(interfaceName: info.interfaceName)
        info.gateway = path.gateway
        info.wifiInterface = path.wifiInterface
        info.availableInterfaces = path.available
        if info.interfaces.isEmpty {
            log("[发现] 接口表为空(getifaddrs 无 IPv4/IPv6 地址)")
        } else {
            for entry in info.interfaces {
                log("[发现] 接口 \(entry.logText)")
            }
        }
        if !info.availableInterfaces.isEmpty {
            log("[发现] NWPath 可用接口:\(info.availableInterfaces.joined(separator: ", "))")
        }
        log("[发现] 本机 Wi-Fi:IP=\(info.wifiIP ?? "(无)") 掩码=\(info.netmask ?? "(无)") 网关=\(info.gateway ?? "(未知)") 接口=\(info.interfaceName ?? "(无)")")
        if info.wifiIP == nil {
            log("[发现] 没读到 Wi-Fi IPv4:可能还没加入相机热点,或本地网络权限未允许(设置→隐私与安全性→本地网络→影调即传)")
        }
        return info
    }

    // MARK: - IPv4 子网推导(按真实掩码,不再假设 /24)

    static func parseIPv4(_ text: String?) -> UInt32? {
        guard let text else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  let octet = UInt32(part), octet <= 255 else { return nil }
            value = (value << 8) | octet
        }
        return value
    }

    static func formatIPv4(_ value: UInt32) -> String {
        "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }

    /// 按掩码判断同子网(/16 时 192.168.0.4 与 192.168.122.1
    /// 同网,旧版按 /24 判断会误判成不同网段)。
    static func sameSubnet(_ a: String?, _ b: String?, netmask: String?) -> Bool {
        guard let av = parseIPv4(a), let bv = parseIPv4(b) else { return false }
        let mask = parseIPv4(netmask) ?? 0xFFFF_FF00
        return (av & mask) == (bv & mask)
    }

    /// 兼容旧调用:/24 判断(新代码请用 sameSubnet 带掩码)
    static func sameSlash24(_ a: String?, _ b: String?) -> Bool {
        sameSubnet(a, b, netmask: "255.255.255.0")
    }

    /// 由本机 IP+掩码推导可能的相机/网关地址,优先级序:
    /// 同 /24 段 .1/.2/.254 → 子网 network+1 → broadcast-1 →
    /// a.b.0.1/a.b.0.254。例:192.168.0.4/16 →
    /// [192.168.0.1, 192.168.0.2, 192.168.0.254, 192.168.255.254]。
    static func subnetGatewayGuesses(localIP: String?, netmask: String?) -> [String] {
        guard let ip = parseIPv4(localIP) else { return [] }
        let mask = parseIPv4(netmask) ?? 0xFFFF_FF00
        let network = ip & mask
        let broadcast = network | ~mask
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        let c = (ip >> 8) & 0xFF
        var ordered: [String] = []
        func add(_ value: UInt32) {
            let text = formatIPv4(value)
            guard value != ip, value != network, value != broadcast,
                  !ordered.contains(text) else { return }
            ordered.append(text)
        }
        add((a << 24) | (b << 16) | (c << 8) | 1)
        add((a << 24) | (b << 16) | (c << 8) | 2)
        add((a << 24) | (b << 16) | (c << 8) | 254)
        if network &+ 1 < broadcast { add(network &+ 1) }
        if broadcast > network &+ 1 { add(broadcast &- 1) }
        add((a << 24) | (b << 16) | 1)
        add((a << 24) | (b << 16) | 254)
        return ordered
    }

    /// 兼容旧调用:取推导列表第一个
    static func subnetGatewayGuess(localIP: String?) -> String? {
        subnetGatewayGuesses(localIP: localIP, netmask: nil).first
    }

    /// SSDP/广播目的地:组播 + 子网广播 + 同 /24 段广播 + 全广播。
    /// 例:192.168.0.4/16 → 239.255.255.250, 192.168.255.255,
    /// 192.168.0.255, 255.255.255.255。
    static func broadcastAddresses(info: LocalInfo) -> [String] {
        var ordered: [String] = ["239.255.255.250"]
        func add(_ text: String) {
            if !ordered.contains(text) { ordered.append(text) }
        }
        if let ip = parseIPv4(info.wifiIP) {
            let mask = parseIPv4(info.netmask) ?? 0xFFFF_FF00
            add(formatIPv4((ip & mask) | ~mask))
            add(formatIPv4((ip & 0xFFFF_FF00) | 0xFF))
        }
        add("255.255.255.255")
        return ordered
    }

    // MARK: - ARP 邻居表(尽力而为,无权限时为空,不阻塞)

    struct Neighbor {
        var ip: String
        var mac: String?
    }

    /// sysctl 读 IPv4 邻居缓存。iOS 无公开 API:先试
    /// NET_RT_FLAGS_PRIV(10,需邻居缓存 entitlement 才给真实
    /// MAC),再试 NET_RT_FLAGS(2)。常量取 BSD 值:
    /// CTL_NET=4, PF_ROUTE=17, RTF_LLINFO=0x400。
    /// 任何失败只记一行日志返回空,绝不阻塞发现。
    static func arpNeighbors(phase: String, log: @escaping (String) -> Void) -> [Neighbor] {
        for (operation, name) in [(Int32(10), "NET_RT_FLAGS_PRIV"),
                                  (Int32(2), "NET_RT_FLAGS")] {
            var mib: [Int32] = [4, 17, 0, Int32(AF_INET), operation, 0x400]
            var needed = 0
            let sizing = sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0)
            guard sizing == 0, needed > 0 else {
                log("[发现] ARP(\(phase)) \(name) 不可用(sysctl=\(sizing) errno=\(errno) bytes=\(needed)),跳过")
                continue
            }
            var buffer = [UInt8](repeating: 0, count: needed)
            var size = needed
            let result = sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0)
            guard result == 0, size > 0 else {
                log("[发现] ARP(\(phase)) \(name) 读取失败(sysctl=\(result) errno=\(errno)),跳过")
                continue
            }
            let neighbors = parseARPBuffer(buffer, count: size)
            if neighbors.isEmpty {
                log("[发现] ARP(\(phase)) \(name) 返回 \(size) 字节但无邻居条目(可能无 entitlement 被系统过滤)")
                continue
            }
            for neighbor in neighbors {
                log("[发现] ARP(\(phase)) 邻居 \(neighbor.ip) MAC=\(neighbor.mac ?? "(未知)")")
            }
            return neighbors
        }
        return []
    }

    /// 解析 rt_msghdr 记录链(header 92 字节,rtm_addrs 在偏移 12;
    /// sockaddr 按 8 字节对齐步进)。全程边界检查,坏数据跳过。
    static func parseARPBuffer(_ buffer: [UInt8], count: Int) -> [Neighbor] {
        var neighbors: [Neighbor] = []
        var offset = 0
        let total = min(count, buffer.count)
        while offset + 92 <= total {
            let messageLength = Int(buffer[offset]) | (Int(buffer[offset + 1]) << 8)
            guard messageLength >= 92, offset + messageLength <= total else { break }
            let addrs = Int32(bitPattern:
                UInt32(buffer[offset + 12])
                | (UInt32(buffer[offset + 13]) << 8)
                | (UInt32(buffer[offset + 14]) << 16)
                | (UInt32(buffer[offset + 15]) << 24))
            var ip: String?
            var mac: String?
            var pos = offset + 92
            let end = offset + messageLength
            // RTA_DST=1, RTA_GATEWAY=2, 其余位只步进不解析
            for bit in [Int32(1), 2, 4, 8, 16, 32, 64, 128] where addrs & bit != 0 {
                guard pos + 1 < end else { break }
                let saLength = Int(buffer[pos])
                let family = buffer[pos + 1]
                if bit == 1, family == UInt8(AF_INET), saLength >= 8, pos + 8 <= end {
                    ip = "\(buffer[pos + 4]).\(buffer[pos + 5]).\(buffer[pos + 6]).\(buffer[pos + 7])"
                } else if bit == 2, family == 18, saLength >= 8, pos + 8 <= end {
                    // sockaddr_dl: nlen@5, alen@6, 数据@8, MAC 在名字之后
                    let nameLength = Int(buffer[pos + 5])
                    let addressLength = Int(buffer[pos + 6])
                    let macStart = pos + 8 + nameLength
                    if addressLength == 6, macStart + 6 <= end {
                        mac = (0..<6).map {
                            String(format: "%02x", buffer[macStart + $0])
                        }.joined(separator: ":")
                    }
                }
                let step = saLength == 0 ? 8 : ((saLength + 7) / 8) * 8
                pos += step
            }
            if let ip, ip != "0.0.0.0",
               !neighbors.contains(where: { $0.ip == ip }) {
                neighbors.append(Neighbor(ip: ip, mac: mac))
            }
            offset += messageLength
        }
        return neighbors
    }

    // MARK: - SSDP/广播发现(接口绑定,快速失败,非致命)

    struct SSDPResult {
        var host: String
        var location: String
        var server: String
        var usn: String
    }

    /// 向组播+广播目的地发 M-SEARCH,收集约 0.8 秒响应(1.14 提速)。
    /// 全部连接绑定 Wi-Fi 接口;某个目的地 waiting/failed
    /// (如组播 Network down)立即放弃该目的地,不等总超时;
    /// 全部失败立即返回。无应答不代表相机不在。
    static func ssdpSearch(destinations: [String], interface: NWInterface?,
                           log: @escaping (String) -> Void) async -> [SSDPResult] {
        let targets = [
            "urn:schemas-sony-com:service:ScalarWebAPI:1",
            "urn:schemas-upnp-org:device:Basic:1",
            "ssdp:all"
        ]
        return await withCheckedContinuation { continuation in
            let box = ResumeBox<[SSDPResult]>(continuation)
            let queue = DispatchQueue(label: "ztransfer.discovery.ssdp")
            let collector = SSDPCollector(totalDestinations: destinations.count)
            guard let port = NWEndpoint.Port(rawValue: 1900), !destinations.isEmpty else {
                box.resume([])
                return
            }
            for destination in destinations {
                let params = NWParameters.udp
                if let interface {
                    params.requiredInterface = interface
                } else {
                    params.requiredInterfaceType = .wifi
                }
                let connection = NWConnection(
                    host: NWEndpoint.Host(destination), port: port, using: params)
                collector.retain(connection)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        for target in targets {
                            let request = "M-SEARCH * HTTP/1.1\r\n"
                                + "HOST: \(destination):1900\r\n"
                                + "MAN: \"ssdp:discover\"\r\n"
                                + "MX: 1\r\n"
                                + "ST: \(target)\r\n\r\n"
                            connection.send(content: Data(request.utf8),
                                            completion: .contentProcessed { error in
                                if let error {
                                    log("[发现] SSDP 发送失败(\(destination) \(target)):\(error.localizedDescription),该目的地跳过")
                                }
                            })
                        }
                        collector.receiveLoop(connection: connection, queue: queue, log: log)
                    case .failed(let error):
                        log("[发现] SSDP \(destination) 失败:\(error.localizedDescription),立即跳过(非致命)")
                        connection.cancel()
                        if collector.markFailed(destination) {
                            box.resume(collector.results)
                        }
                    case .waiting(let error):
                        // Network down / 无组播权限:不等,立即放弃此目的地
                        log("[发现] SSDP \(destination) 不可用:\(error.localizedDescription),立即跳过(非致命)")
                        connection.cancel()
                        if collector.markFailed(destination) {
                            box.resume(collector.results)
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
            queue.asyncAfter(deadline: .now() + 0.8) {
                collector.cancelAll()
                box.resume(collector.results)
            }
        }
    }

    static func parseSSDP(_ text: String) -> SSDPResult? {
        var location = ""
        var server = ""
        var usn = ""
        for rawLine in text.components(separatedBy: "\r\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("location:") {
                location = String(line.dropFirst("location:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("server:") {
                server = String(line.dropFirst("server:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("usn:") {
                usn = String(line.dropFirst("usn:".count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        guard !location.isEmpty,
              let host = URLComponents(string: location)?.host,
              !host.isEmpty else { return nil }
        return SSDPResult(host: host, location: location, server: server, usn: usn)
    }

    // MARK: - TCP 端口探测(裸 connect,短超时,绑定 Wi-Fi)

    enum ProbeOutcome {
        case open(banner: String?)
        case refused(String)
        case timedOut
        case failed(String)

        var text: String {
            switch self {
            case .open(let banner):
                if let banner, !banner.isEmpty { return "通(banner: \(banner))" }
                return "通"
            case .refused(let detail): return "被拒绝(\(detail))"
            case .timedOut: return "超时(无响应,端口被过滤或主机不在此地址)"
            case .failed(let detail): return "失败(\(detail))"
            }
        }
        var isOpen: Bool {
            if case .open = self { return true }
            return false
        }
    }

    static func portLabel(_ port: UInt16) -> String {
        switch port {
        case 15740: return "PTP/IP"
        case 22: return "SSH/访问认证"
        case 8080: return "HTTP/智能手机 ScalarWebAPI"
        default: return "TCP"
        }
    }

    /// 探测单个 host:port。readBanner=true 时连通后读一小段
    /// (SSH 服务器会主动发 "SSH-2.0-..." banner,是确诊证据)。
    static func probe(host: String, port: UInt16, timeout: TimeInterval = 0.9,
                      readBanner: Bool = false,
                      interface: NWInterface? = nil) async -> ProbeOutcome {
        // 1.27:探测超时硬封顶 2 秒——发现只是诊断,任何调用方
        // 传大值都不能把连接拖成无界等待。
        let timeout = min(max(timeout, 0.1), 2.0)
        return await withCheckedContinuation { continuation in
            let box = ResumeBox<ProbeOutcome>(continuation)
            let queue = DispatchQueue(label: "ztransfer.discovery.probe")
            let params = NWParameters.tcp
            if let interface {
                params.requiredInterface = interface
            } else {
                params.requiredInterfaceType = .wifi
            }
            guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
                box.resume(.failed("端口无效"))
                return
            }
            let connection = NWConnection(
                host: NWEndpoint.Host(host), port: endpointPort, using: params)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if readBanner {
                        connection.receive(minimumIncompleteLength: 1,
                                           maximumLength: 256) { data, _, _, _ in
                            var banner: String?
                            if let data, !data.isEmpty {
                                let text = String(decoding: data, as: UTF8.self)
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                banner = String(text.prefix(80))
                            }
                            connection.cancel()
                            box.resume(.open(banner: banner))
                        }
                        queue.asyncAfter(deadline: .now() + 0.4) {
                            connection.cancel()
                            box.resume(.open(banner: nil))
                        }
                    } else {
                        connection.cancel()
                        box.resume(.open(banner: nil))
                    }
                case .failed(let error):
                    connection.cancel()
                    // ECONNREFUSED = 主机在、端口没开;与超时(被过滤)要分开报
                    let detail = error.localizedDescription
                    if detail.lowercased().contains("refused") {
                        box.resume(.refused(detail))
                    } else {
                        box.resume(.failed(detail))
                    }
                case .waiting:
                    // 路由不可达等:不立即判死,等总超时统一报「超时」
                    break
                case .cancelled:
                    box.resume(.failed("已取消"))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                connection.cancel()
                box.resume(.timedOut)
            }
        }
    }

    /// 一批 host × 端口并行探测,返回 host → port → 结果。
    /// 日志由调用方按优先级顺序统一打印,不按完成顺序。
    static func probeBatch(hosts: [String], ports: [UInt16],
                           timeout: TimeInterval = 0.9,
                           interface: NWInterface? = nil) async -> [String: [UInt16: ProbeOutcome]] {
        var outcomes: [String: [UInt16: ProbeOutcome]] = [:]
        guard !hosts.isEmpty, !ports.isEmpty else { return outcomes }
        // 1.27:并发封顶 12 条探测连接(滑动窗口):第一批
        // 7 主机×3 端口全并发会对相机热点瞬间打 21 个 SYN,
        // 既挤占正式连接也可能触发相机侧限流;封顶后总时长
        // 仍约 2 轮探测超时,有界。
        let jobs: [(String, UInt16)] = hosts.flatMap { host in
            ports.map { (host, $0) }
        }
        await withTaskGroup(of: (String, UInt16, ProbeOutcome).self) { group in
            var nextIndex = 0
            while nextIndex < min(12, jobs.count) {
                let (host, port) = jobs[nextIndex]
                nextIndex += 1
                group.addTask {
                    (host, port, await probe(host: host, port: port, timeout: timeout,
                                             readBanner: port == 22,
                                             interface: interface))
                }
            }
            for await (host, port, outcome) in group {
                outcomes[host, default: [:]][port] = outcome
                if nextIndex < jobs.count {
                    let (host, port) = jobs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        (host, port, await probe(host: host, port: port, timeout: timeout,
                                                 readBanner: port == 22,
                                                 interface: interface))
                    }
                }
            }
        }
        return outcomes
    }

    // MARK: - 候选组装 + 完整发现

    /// 候选优先级:品牌默认(永远第一,永不排除)> SSDP/ARP 实测
    /// > 用户填写 > 网关 > 子网推导(.1/.2/.254…) > 常见热点网关。
    /// excluding 只排除非默认/非填写的地址:1.3 把刚试过的索尼
    /// 默认地址排除掉、连 SSH 都没探,是本次修复的根源。
    static func candidates(brand: CameraBrand, preferred: String,
                           info: LocalInfo, extraHosts: [String],
                           excluding: [String]) -> [String] {
        var ordered: [String] = []
        func add(_ host: String?, force: Bool = false) {
            guard let host, !host.isEmpty,
                  !ordered.contains(host),
                  force || !excluding.contains(host),
                  host != info.wifiIP else { return }
            ordered.append(host)
        }
        add(brand.defaultHost, force: true)
        for host in extraHosts { add(host) }
        add(preferred, force: true)
        add(info.gateway)
        for guess in subnetGatewayGuesses(localIP: info.wifiIP, netmask: info.netmask) {
            add(guess)
        }
        // 品牌隔离:只加本品牌默认网段,绝不把另一品牌默认
        // IP 放进候选(网关/子网推导仍可找到实际相机)。
        if brand == .sony {
            add("192.168.122.1") // 索尼 Wi-Fi Direct / 智能手机直连
            add("192.168.0.1")
            add("192.168.0.2")
            add("192.168.0.254")
        } else {
            add("192.168.1.1")   // 尼康热点 / 常见路由器
        }
        add("10.0.0.1")
        add("172.20.10.1")   // iPhone 个人热点网关
        add("192.168.43.1")  // Android 热点网关
        return Array(ordered.prefix(10))
    }

    /// 完整发现(1.4):
    /// 1) 全部接口 + 网关 + ARP 初读;
    /// 2) 第一批全端口(15740/22/8080)并行:品牌默认 IP 第一,
    ///    同段 .1/.2/.254、填写值、网关、ARP 邻居随行;
    /// 3) SSDP 组播+广播(接口绑定,快速失败);
    /// 4) ARP 复读,新邻居补探全端口(TCP 被过滤也能定位主机);
    /// 5) 其余候选 15740 并行,前几个补探 22/8080 确诊。
    /// 任一批次 15740 通即选定。1.14:凭据三项齐全且 SSH 已
    /// 确诊时立即返回走隧道,不再 SSDP/剩余候选空等数秒;
    /// 凭据不全才继续找直连(旧机型关认证的可能)。
    static func discover(brand: CameraBrand, preferred: String,
                         excluding: [String],
                         log: @escaping (String) -> Void) async -> Resolution {
        let discoverStarted = Date()
        let info = await localInfo(log: log)
        log("[计时] 发现-本机网络信息 \(Int(Date().timeIntervalSince(discoverStarted) * 1000))ms")
        var resolution = Resolution()
        var probed: [String: [UInt16: ProbeOutcome]] = [:]
        var triedHosts: [String] = []

        func record(hosts: [String], outcomes: [String: [UInt16: ProbeOutcome]]) {
            for host in hosts {
                if !triedHosts.contains(host) { triedHosts.append(host) }
                for (port, outcome) in outcomes[host] ?? [:] {
                    probed[host, default: [:]][port] = outcome
                }
                if brand == .sony, resolution.sshHost == nil,
                   let ssh = outcomes[host]?[22], case .open(let banner) = ssh {
                    resolution.sshHost = host
                    resolution.sshBanner = banner
                }
                if brand == .sony, resolution.smartphoneHost == nil,
                   outcomes[host]?[8080]?.isOpen == true {
                    resolution.smartphoneHost = host
                }
            }
        }
        func logBatch(hosts: [String], ports: [UInt16],
                      outcomes: [String: [UInt16: ProbeOutcome]]) {
            for host in hosts {
                for port in ports {
                    if let outcome = outcomes[host]?[port] {
                        log("[发现] 探测 \(host):\(port)(\(portLabel(port)))→ \(outcome.text)")
                    }
                }
            }
        }
        func openPTP(in hosts: [String]) -> String? {
            hosts.first(where: { probed[$0]?[15740]?.isOpen == true })
        }
        func finish(_ resolution: Resolution, reason: String) -> Resolution {
            var result = resolution
            result.candidates = triedHosts
            log("[计时] 自动发现结束(\(reason))合计 \(Int(Date().timeIntervalSince(discoverStarted) * 1000))ms")
            return result
        }
        // 品牌隔离:尼康只探 PTP/IP,不探索尼 SSH/智能手机端口,
        // 也不产生索尼访问认证确诊文案。
        let diagPorts: [UInt16] = brand == .sony ? [15740, 22, 8080] : [15740]
        func sshReadyToReturn() -> Bool {
            guard brand == .sony, resolution.sshHost != nil else { return false }
            return SonyCredentialStore.hasCompleteCredentials()
        }

        let neighborsBefore = await Task.detached(priority: .utility) {
            arpNeighbors(phase: "初读", log: log)
        }.value
        resolution.neighborHosts = neighborsBefore.map { $0.ip }
            .filter { $0 != info.wifiIP }

        // 第一批:品牌默认永远第一,三端口一起探
        var firstBatch: [String] = []
        func addFirst(_ host: String?) {
            guard let host, !host.isEmpty, host != info.wifiIP,
                  !firstBatch.contains(host) else { return }
            firstBatch.append(host)
        }
        addFirst(brand.defaultHost)
        for guess in subnetGatewayGuesses(localIP: info.wifiIP,
                                          netmask: info.netmask).prefix(3) {
            addFirst(guess)
        }
        addFirst(preferred)
        addFirst(info.gateway)
        for neighbor in resolution.neighborHosts.prefix(3) { addFirst(neighbor) }
        firstBatch = Array(firstBatch.prefix(7))
        log("[发现] 第一批探测(端口 \(diagPorts.map(String.init).joined(separator: "/")),品牌默认 \(brand.defaultHost) 第一):\(firstBatch.joined(separator: ", "))")
        let firstBatchStarted = Date()
        let firstOutcomes = await probeBatch(
            hosts: firstBatch, ports: diagPorts, timeout: 0.9,
            interface: info.wifiInterface)
        log("[计时] 发现-第一批并行探测 \(Int(Date().timeIntervalSince(firstBatchStarted) * 1000))ms")
        logBatch(hosts: firstBatch, ports: diagPorts, outcomes: firstOutcomes)
        record(hosts: firstBatch, outcomes: firstOutcomes)
        if let sshHost = resolution.sshHost {
            log("[发现] 确诊:\(sshHost):22 SSH 开放,索尼访问认证开启。\(sonyAuthGuide)")
        }
        if let openHost = openPTP(in: firstBatch) {
            resolution.ptpHost = openHost
            log("[发现] 选定相机地址 \(openHost):15740,开始正式连接")
            return finish(resolution, reason: "直连 \(openHost)")
        }
        if sshReadyToReturn(), let sshHost = resolution.sshHost {
            log("[发现] 凭据齐全且 \(sshHost):22 已确诊,跳过 SSDP/剩余探测,直接走 SSH 隧道")
            return finish(resolution, reason: "SSH \(sshHost)")
        }

        // SSDP 组播+广播,接口绑定,快速失败
        let destinations = broadcastAddresses(info: info)
        log("[发现] 开始 SSDP/广播搜索(目的地:\(destinations.joined(separator: ", ")):1900,绑定 \(info.interfaceName ?? "Wi-Fi"))…")
        let ssdpStarted = Date()
        let ssdp = await ssdpSearch(destinations: destinations,
                                    interface: info.wifiInterface, log: log)
        log("[计时] 发现-SSDP \(Int(Date().timeIntervalSince(ssdpStarted) * 1000))ms")
        if ssdp.isEmpty {
            log("[发现] SSDP/广播无应答(PC远程模式本就未必应答,或无组播权限),继续 ARP/候选探测")
        } else {
            for result in ssdp {
                log("[发现] SSDP 应答:host=\(result.host) LOCATION=\(result.location) SERVER=\(result.server) USN=\(result.usn)")
            }
        }

        // ARP 复读:探测/广播已触发 ARP,新邻居即便 TCP 全过滤也现形
        let neighborsAfter = await Task.detached(priority: .utility) {
            arpNeighbors(phase: "复读", log: log)
        }.value
        for neighbor in neighborsAfter where neighbor.ip != info.wifiIP
            && !resolution.neighborHosts.contains(neighbor.ip) {
            resolution.neighborHosts.append(neighbor.ip)
        }
        let newNeighbors = resolution.neighborHosts.filter { probed[$0] == nil }
        if !newNeighbors.isEmpty {
            let batch = Array(newNeighbors.prefix(4))
            log("[发现] ARP 新邻居补探全端口:\(batch.joined(separator: ", "))")
            let outcomes = await probeBatch(
                hosts: batch, ports: diagPorts, timeout: 0.9,
                interface: info.wifiInterface)
            logBatch(hosts: batch, ports: diagPorts, outcomes: outcomes)
            record(hosts: batch, outcomes: outcomes)
            if let sshHost = resolution.sshHost {
                log("[发现] 确诊:\(sshHost):22 SSH 开放,索尼访问认证开启。\(sonyAuthGuide)")
            }
            if let openHost = openPTP(in: batch) {
                resolution.ptpHost = openHost
                log("[发现] 选定相机地址 \(openHost):15740,开始正式连接")
                return finish(resolution, reason: "直连 \(openHost)")
            }
            if sshReadyToReturn(), let sshHost = resolution.sshHost {
                log("[发现] 凭据齐全且 \(sshHost):22 已确诊,跳过剩余探测,直接走 SSH 隧道")
                return finish(resolution, reason: "SSH \(sshHost)")
            }
        }

        // 其余候选:15740 并行,前几个补探 22/8080
        let extraHosts = ssdp.map { $0.host } + resolution.neighborHosts
        let hosts = candidates(brand: brand, preferred: preferred, info: info,
                               extraHosts: extraHosts, excluding: excluding)
        let remaining = hosts.filter { probed[$0]?[15740] == nil }
        log("[发现] 候选地址(优先级序):\(hosts.joined(separator: ", "));待探 15740:\(remaining.isEmpty ? "(无,已全探)" : remaining.joined(separator: ", "))")
        if !remaining.isEmpty {
            let outcomes = await probeBatch(
                hosts: remaining, ports: [15740], timeout: 0.8,
                interface: info.wifiInterface)
            logBatch(hosts: remaining, ports: [15740], outcomes: outcomes)
            record(hosts: remaining, outcomes: outcomes)
            if let openHost = openPTP(in: remaining) {
                resolution.ptpHost = openHost
                log("[发现] 选定相机地址 \(openHost):15740,开始正式连接")
                return finish(resolution, reason: "直连 \(openHost)")
            }
        }
        let diagHosts = Array(remaining.prefix(4))
            .filter { probed[$0]?[22] == nil }
        if !diagHosts.isEmpty {
            let outcomes = await probeBatch(
                hosts: diagHosts, ports: Array(diagPorts.dropFirst()), timeout: 0.8,
                interface: info.wifiInterface)
            logBatch(hosts: diagHosts, ports: Array(diagPorts.dropFirst()), outcomes: outcomes)
            record(hosts: diagHosts, outcomes: outcomes)
            if let sshHost = resolution.sshHost {
                log("[发现] 确诊:\(sshHost):22 SSH 开放,索尼访问认证开启。\(sonyAuthGuide)")
            }
        }
        return finish(resolution, reason: "未找到直连")
    }
}

/// 上次成功连接路由缓存(1.14 提速):品牌/IP/直连或 SSH/
/// 机型,存 UserDefaults(无秘密,凭据仍只在钥匙串)。
/// 下次连接先按缓存走:索尼 SSH 缓存+凭据齐全直接建隧道,
/// 跳过注定超时的直连 15740 与整套自动发现;直连缓存直接
/// 连缓存 IP。快速路径失败自动回退原发现流程,并在下次
/// 成功时刷新缓存。尼康只缓存直连 IP,快速路径不变。
enum LastRouteCache {
    struct Route {
        var brand: CameraBrand
        var host: String
        var useSSH: Bool
        var model: String
    }

    // 品牌隔离:两品牌各一份路由缓存,互不覆盖/串用。
    private static func key(_ name: String, _ brand: CameraBrand) -> String {
        "lastRoute.\(brand.rawValue).\(name)"
    }

    static func load(brand: CameraBrand) -> Route? {
        let defaults = UserDefaults.standard
        guard let host = defaults.string(forKey: key("host", brand)),
              !host.isEmpty else { return nil }
        return Route(brand: brand, host: host,
                     useSSH: defaults.bool(forKey: key("useSSH", brand)),
                     model: defaults.string(forKey: key("model", brand)) ?? "")
    }

    static func save(brand: CameraBrand, host: String,
                     useSSH: Bool, model: String) {
        let defaults = UserDefaults.standard
        defaults.set(host, forKey: key("host", brand))
        defaults.set(useSSH, forKey: key("useSSH", brand))
        defaults.set(model, forKey: key("model", brand))
    }
}

/// 索尼访问认证需求(查 Sony Help Guide,2026-12):
/// - fixedOn:A7M5(ILCE-7M5)等新机 Access Authen. 无 Off
///   选项,无线必须用户名/密码/指纹走 SSH;FX6 等电影机同理。
/// - optional:A7M4/FX3/A7R V/A7CR 等有 On/Off,关掉直连
///   不用钥匙,开着则同样走 SSH。
/// - 其余/未知:不预判,以实测为准——15740 直连通=不用钥匙
///   (隐藏输入框),只有 :22 通=需要钥匙(才展开输入框)。
enum SonyAuthRequirement {
    case fixedOn, optional, unknown
    static func forModel(_ model: String) -> SonyAuthRequirement {
        let c = model.uppercased().filter { $0.isLetter || $0.isNumber }
        let fixed = ["ILCE7M5","ILCE7RM6","ILMEFX6","ILMEFX2"]
        if fixed.contains(where:{c.contains($0)}) { return .fixedOn }
        let optional = ["ILCE7M4","ILCE7M3","ILCE7RM5","ILCE7RM4","ILCE7SM3",
          "ILCE7C","ILCE1","ILCE9","ILMEFX3","ILMEFX30","ZVE1","ZVE10",
          "ILCE6700","ILCE6600","ILCE6400"]
        if optional.contains(where:{c.contains($0)}) { return .optional }
        return .unknown
    }
}

/// 索尼多机凭据档案:每台机器一份,钥匙串多条目。
/// account="profile."+指纹(指纹是公开主机标识,非秘密),
/// value=JSON{username,password,fingerprint,model,serial,
/// label,lastUsed}。连接时先用最近一台试 SSH,指纹核对
/// 阶段(发密码前)若实际指纹命中另一档案,自动换那台的
/// 钥匙重试——换机器不用删、不用重输。连上后把型号/序列号
/// 绑回档案。旧版单条目(account=用户名)自动迁移读。
enum SonyCredentialStore {
    struct Profile: Identifiable, Equatable {
        var id: String { SonyCredentialStore.normalizeFingerprint(fingerprint) }
        var username: String
        var password: String
        var fingerprint: String
        var model: String = ""
        var serial: String = ""
        var lastUsed: Double = 0
        var isComplete: Bool {
            !username.isEmpty && !password.isEmpty
                && SonyCredentialStore.isValidFingerprint(fingerprint)
        }
        var label: String {
            if !model.isEmpty {
                return serial.isEmpty ? model : "\(model) · …\(serial.suffix(4))"
            }
            return "索尼相机 · …\(id.suffix(4))"
        }
    }
    private static let service = "com.bo.ztransfer.sony-access-auth"

    static func normalizeFingerprint(_ raw: String) -> String {
        var text = String(raw.filter { !$0.isWhitespace })
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`<>[](){}"))
        if text.lowercased().hasPrefix("sha256:") {
            text = String(text.dropFirst("sha256:".count))
        }
        text = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while text.hasSuffix("=") { text.removeLast() }
        return text
    }
    static func isValidFingerprint(_ raw: String) -> Bool {
        let n = normalizeFingerprint(raw)
        guard n.count == 43 else { return false }
        return n.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/") }
    }

    static func loadAll() -> [Profile] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let list = items as? [[String: Any]] else { return [] }
        var profiles: [Profile] = []
        for attrs in list {
            guard let account = attrs[kSecAttrAccount as String] as? String,
                  let data = attrs[kSecValueData as String] as? Data else { continue }
            if let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let password = payload["password"] as? String {
                profiles.append(Profile(
                    username: payload["username"] as? String ?? account,
                    password: password,
                    fingerprint: payload["fingerprint"] as? String ?? "",
                    model: payload["model"] as? String ?? "",
                    serial: payload["serial"] as? String ?? "",
                    lastUsed: payload["lastUsed"] as? Double ?? 0))
            } else if let password = String(data: data, encoding: .utf8) {
                // 1.4 旧格式:account=用户名,value=密码明文
                profiles.append(Profile(username: account, password: password,
                                        fingerprint: ""))
            }
        }
        // 同指纹去重(迁移期新旧并存时留信息全的),最近用在前
        var byID: [String: Profile] = [:]
        for p in profiles {
            let key = p.id.isEmpty ? "user:\(p.username)" : p.id
            if let old = byID[key], old.lastUsed >= p.lastUsed,
               !old.model.isEmpty || p.model.isEmpty { continue }
            byID[key] = p
        }
        return byID.values.sorted { $0.lastUsed > $1.lastUsed }
    }
    static func loadAllAsync() async -> [Profile] {
        await Task.detached(priority: .userInitiated) { loadAll() }.value
    }
    static func profile(matchingFingerprint fp: String) -> Profile? {
        let n = normalizeFingerprint(fp)
        return loadAll().first { $0.id == n && $0.isComplete }
    }
    static func hasCompleteCredentials() -> Bool {
        loadAll().contains { $0.isComplete }
    }
    static func hasCompleteCredentialsAsync() async -> Bool {
        await Task.detached(priority: .userInitiated) { hasCompleteCredentials() }.value
    }
    static func load() -> (username: String, password: String, fingerprint: String)? {
        guard let p = loadAll().first(where: { $0.isComplete }) ?? loadAll().first
        else { return nil }
        return (p.username, p.password, p.fingerprint)
    }
    static func loadAsync() async
        -> (username: String, password: String, fingerprint: String)? {
        await Task.detached(priority: .userInitiated) { load() }.value
    }

    @discardableResult
    static func save(username: String, password: String,
                     fingerprint: String, model: String = "",
                     serial: String = "") -> Bool {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else { return false }
        let fp = normalizeFingerprint(fingerprint)
        let existing = loadAll().first { $0.id == fp && !fp.isEmpty }
        let profile = Profile(username: user, password: password,
            fingerprint: fp,
            model: model.isEmpty ? (existing?.model ?? "") : model,
            serial: serial.isEmpty ? (existing?.serial ?? "") : serial,
            lastUsed: Date().timeIntervalSince1970)
        guard write(profile) else { return false }
        // 迁移清理:删旧单条目(account=用户名且非 profile.)
        deleteLegacyAccounts(keepUsername: user)
        return true
    }
    static func save(username: String, password: String) -> Bool {
        save(username: username, password: password, fingerprint: "")
    }
    private static func write(_ p: Profile) -> Bool {
        let payload: [String: Any] = [
            "username": p.username, "password": p.password,
            "fingerprint": normalizeFingerprint(p.fingerprint),
            "model": p.model, "serial": p.serial, "lastUsed": p.lastUsed]
        guard let data = try? JSONSerialization.data(withJSONObject: payload)
        else { return false }
        let account = "profile." + normalizeFingerprint(p.fingerprint)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
    private static func deleteLegacyAccounts(keepUsername: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let list = items as? [[String: Any]] else { return }
        for attrs in list {
            guard let account = attrs[kSecAttrAccount as String] as? String,
                  !account.hasPrefix("profile.") else { continue }
            let del: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account]
            SecItemDelete(del as CFDictionary)
        }
    }
    /// 连上后绑定型号/序列号并刷新最近使用(自动记录这台机器)
    static func bind(fingerprint: String, model: String, serial: String) {
        guard var p = profile(matchingFingerprint: fingerprint) else { return }
        if !model.isEmpty { p.model = model }
        if !serial.isEmpty { p.serial = serial }
        p.lastUsed = Date().timeIntervalSince1970
        _ = write(p)
    }
    @discardableResult
    static func deleteProfile(fingerprint: String) -> Bool {
        let account = "profile." + normalizeFingerprint(fingerprint)
        let del: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account]
        let st = SecItemDelete(del as CFDictionary)
        return st == errSecSuccess || st == errSecItemNotFound
    }
    @discardableResult
    static func delete() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service]
        let st = SecItemDelete(query as CFDictionary)
        return st == errSecSuccess || st == errSecItemNotFound
    }
}

/// continuation 只 resume 一次的线程安全盒子(超时与回调竞态)
private final class ResumeBox<T> {
    private let lock = NSLock()
    private var resumed = false
    private let continuation: CheckedContinuation<T, Never>

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        lock.lock()
        let already = resumed
        resumed = true
        lock.unlock()
        guard !already else { return }
        continuation.resume(returning: value)
    }
}

/// SSDP 多目的地响应收集:按 host 去重,失败目的地计数,
/// 全部失败时通知调用方立即返回,不等总超时。
private final class SSDPCollector {
    private let lock = NSLock()
    private var collected: [CameraDiscovery.SSDPResult] = []
    private var connections: [NWConnection] = []
    private var failedDestinations: Set<String> = []
    private let totalDestinations: Int

    init(totalDestinations: Int) {
        self.totalDestinations = totalDestinations
    }

    var results: [CameraDiscovery.SSDPResult] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }

    func retain(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
    }

    /// 返回 true = 全部目的地都已失败,可立即结束
    func markFailed(_ destination: String) -> Bool {
        lock.lock()
        failedDestinations.insert(destination)
        let allFailed = failedDestinations.count >= totalDestinations
        lock.unlock()
        return allFailed
    }

    func cancelAll() {
        lock.lock()
        let all = connections
        lock.unlock()
        for connection in all { connection.cancel() }
    }

    func receiveLoop(connection: NWConnection, queue: DispatchQueue,
                     log: @escaping (String) -> Void) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let text = String(decoding: data, as: UTF8.self)
                if let result = CameraDiscovery.parseSSDP(text) {
                    self.lock.lock()
                    if !self.collected.contains(where: { $0.host == result.host }) {
                        self.collected.append(result)
                    }
                    self.lock.unlock()
                } else {
                    log("[发现] SSDP 收到无法解析的响应(\(data.count) 字节)")
                }
            }
            if error == nil {
                queue.async {
                    self.receiveLoop(connection: connection, queue: queue, log: log)
                }
            }
        }
    }
}
