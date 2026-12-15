import Foundation
import Network
import Combine
import UIKit
import ImageIO

/// FTP 边拍边传服务端:本机开 FTP 服务器,相机用自带「FTP传输」
/// 拍一张传一张,不依赖 PTP/IP 会话与访问认证。
///
/// 背景:索尼新机型访问认证固定开启,PTP/IP 无线边拍不稳定;
/// 相机内置 FTP 传输是官方功能——相机与 iPad 连同一个 Wi-Fi,
/// 相机 MENU → 网络 → FTP传输,服务器填本机 IP + 端口 2121,
/// 自动FTP传输开,拍摄后相机自己把 JPG/ARW/MP4 推过来。
/// 尼康带 FTP 功能的机型(Z 8/Z 9 等)同理。
///
/// 端口用 2121 不用 21:iOS 沙盒绑定 1024 以下端口不可靠,
/// 相机服务器设置里有「端口号」一项,填 2121 即可。
/// 用户名/密码任意填都接受(相机要求非空,界面给出建议值);
/// 只在局域网监听,App 切后台即被系统挂起,拍摄时保持前台。
///
/// 协议实现(够相机用,不是通用 FTP 服务器):
/// - USER/PASS 任意、SYST/FEAT/OPTS/TYPE/MODE/STRU/NOOP
/// - PASV/EPSV 被动模式(相机默认开被动),PORT/EPRT 主动模式兜底
/// - STOR/APPE 接收:先写临时文件,收完改名落 Documents/ZTransfer,
///   再存系统相册 + 登记已导入列表(TetherStore),与有线/无线导入一致
/// - PWD/CWD/CDUP/MKD/RMD 虚拟目录(相机设的目录一律接受,文件拍平存)
/// - LIST/NLST/SIZE/MDTM/MFMT/RNFR/RNTO/DELE/REST/ALLO/ABOR/QUIT
/// - AUTH/PBSZ/PROT 明确拒绝:相机「安全协议」须关(明文 FTP)
/// 同名同大小已导入过的文件仍完整接收(相机要 226 才算成功),
/// 但跳过相册重复导入,避免相机重试在相册里堆副本。
final class FTPTetherServer: ObservableObject {
    static let shared = FTPTetherServer()

    /// 相机「端口号」填这个
    static let port: UInt16 = 2121
    /// 界面建议相机填的用户名/密码(任意值都接受,这两个好记)
    static let suggestedUser = "ztransfer"
    static let suggestedPassword = "1234"

    /// 开关持久化:进边拍边传页时若上次开着,自动恢复监听
    static var preferenceEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "ftpTetherEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "ftpTetherEnabled") }
    }

    @Published private(set) var isRunning = false
    /// 本机 Wi-Fi IPv4(相机「主机名」填这个),未连 Wi-Fi 时 nil
    @Published private(set) var localIP: String?
    /// 已连上控制连接的相机地址,nil = 还没有相机连进来
    @Published private(set) var clientAddress: String?
    @Published private(set) var statusText = "未开启"
    /// 正在接收的文件名,nil = 空闲
    @Published private(set) var receivingName: String?
    @Published private(set) var receivingBytes: Int64 = 0
    /// 相机 ALLO 告知的总大小,0 = 未知(FTP 的 STOR 本身不带大小)
    @Published private(set) var receivingTotal: Int64 = 0
    @Published private(set) var receivingSpeedMBps: Double = 0
    @Published private(set) var receivedCount = 0
    @Published private(set) var lastReceivedText = ""

    /// 诊断日志出口(边拍边传页注入 LogStore.append)
    var logHandler: ((String) -> Void)?

    /// 全部监听/会话状态只在这条串行队列上动,Published 更新切主线程
    private let queue = DispatchQueue(label: "ztransfer.ftp.server")
    private var listener: NWListener?
    private var sessions: [FTPSession] = []
    private var pathMonitor: NWPathMonitor?
    /// queue 上缓存的本机 IP(PASV 回复兜底用)
    private var cachedLocalIP: String?

    private init() {}

    // MARK: - 启停(主线程调用)

    func start() {
        refreshLocalIP()
        Self.preferenceEnabled = true
        isRunning = true
        statusText = "正在启动 FTP 服务器…"
        // 拍摄期间防息屏:屏幕一锁 App 被挂起,监听就断了
        UIApplication.shared.isIdleTimerDisabled = true
        startPathMonitor()
        queue.async { [weak self] in
            guard let self, self.listener == nil else { return }
            guard let endpointPort = NWEndpoint.Port(rawValue: Self.port) else {
                self.publish { server in
                    server.isRunning = false
                    server.statusText = "启动失败:端口 \(Self.port) 无效"
                }
                return
            }
            do {
                let newListener = try NWListener(
                    using: Self.tcpParameters(), on: endpointPort)
                self.listener = newListener
                newListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.log("[FTP] 服务器已监听 \(self.cachedLocalIP ?? "?"):\(Self.port),等待相机连接")
                        self.publish { server in
                            server.isRunning = true
                            if server.clientAddress == nil {
                                server.statusText = "等待相机连接…相机与本机须连同一个 Wi-Fi"
                            }
                        }
                    case .waiting(let error):
                        self.log("[FTP] 监听等待网络:\(error.localizedDescription)")
                        self.publish { server in
                            server.statusText = "等待网络…请确认已连 Wi-Fi(\(error.localizedDescription))"
                        }
                    case .failed(let error):
                        self.log("[FTP] 监听失败:\(error.localizedDescription)")
                        self.listener = nil
                        self.publish { server in
                            server.isRunning = false
                            server.statusText = "启动失败:\(error.localizedDescription)。端口可能被占用,关开一次重试"
                        }
                    case .cancelled:
                        self.listener = nil
                    default:
                        break
                    }
                }
                newListener.newConnectionHandler = { [weak self] connection in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    let session = FTPSession(
                        connection: connection, queue: self.queue, server: self)
                    self.sessions.append(session)
                    session.start()
                }
                newListener.start(queue: self.queue)
            } catch {
                self.log("[FTP] 创建监听失败:\(error.localizedDescription)")
                self.publish { server in
                    server.isRunning = false
                    server.statusText = "启动失败:\(error.localizedDescription)"
                }
            }
        }
    }

    func stop() {
        Self.preferenceEnabled = false
        isRunning = false
        clientAddress = nil
        receivingName = nil
        receivingBytes = 0
        receivingTotal = 0
        receivingSpeedMBps = 0
        statusText = "未开启"
        UIApplication.shared.isIdleTimerDisabled = false
        pathMonitor?.cancel()
        pathMonitor = nil
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            let current = self.sessions
            self.sessions = []
            for session in current {
                session.closeFromServer()
            }
            self.log("[FTP] 服务器已停止")
        }
    }

    /// 刷新本机 Wi-Fi IP(进页面/网络变化时调,任意线程)
    func refreshLocalIP() {
        let ip = CameraDiscovery.interfaceInfo().wifiIP
        queue.async { [weak self] in
            self?.cachedLocalIP = ip
        }
        publish { server in
            server.localIP = ip
        }
    }

    /// 网络变化(换 Wi-Fi/IP 变了)时更新显示的 IP;
    /// 监听绑全部接口不受影响,只有相机里填的主机名要跟着改。
    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] _ in
            self?.refreshLocalIP()
        }
        monitor.start(queue: DispatchQueue(label: "ztransfer.ftp.path"))
    }

    // MARK: - 会话回调(queue 上调用)

    func log(_ message: String) {
        logHandler?(message)
    }

    func publish(_ work: @escaping (FTPTetherServer) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            work(self)
        }
    }

    func sessionConnected(address: String) {
        publish { server in
            server.clientAddress = address
            if server.receivingName == nil {
                server.statusText = "相机已连接(\(address)),拍一张自动传一张"
            }
        }
    }

    fileprivate func sessionDisconnected(_ session: FTPSession) {
        sessions.removeAll { $0 === session }
        let remaining = sessions.count
        publish { server in
            guard server.isRunning else { return }
            if remaining == 0 {
                server.clientAddress = nil
                if server.receivingName == nil {
                    server.statusText = "等待相机连接…相机与本机须连同一个 Wi-Fi"
                }
            }
        }
    }

    func noteReceiving(name: String, bytes: Int64, total: Int64, speedMBps: Double) {
        publish { server in
            server.receivingName = name
            server.receivingBytes = bytes
            server.receivingTotal = total
            server.receivingSpeedMBps = speedMBps
            server.statusText = "正在接收 \(name)…"
        }
    }

    func noteTransferEnded(name: String) {
        publish { server in
            // 下一张可能已经开始接收,别把它的进度清掉
            guard server.receivingName == name else { return }
            server.receivingName = nil
            server.receivingBytes = 0
            server.receivingTotal = 0
            server.receivingSpeedMBps = 0
            server.statusText = server.clientAddress == nil
                ? "等待相机连接…相机与本机须连同一个 Wi-Fi"
                : "相机已连接,拍一张自动传一张"
        }
    }

    /// 文件已完整落盘 Documents:存相册 + 登记已导入列表。
    /// 与有线/无线导入同一条收尾管线(PhotoLibraryImporter +
    /// ImportLedger + TetherStore),source 记 "FTP"。
    func finalizeStoredFile(url: URL, name: String, size: Int64) {
        let captureDate = Self.exifCaptureDate(of: url) ?? Date()
        let item = CameraFileItem(
            id: "ftp-\(name)-\(size)", name: name,
            sizeBytes: size, date: captureDate, handle: nil)
        let alreadyImported = ImportLedger.isImported(item)
        let mediaExtensions: Set<String> = [
            "jpg", "jpeg", "heic", "heif", "hif", "png", "tif", "tiff",
            "nef", "nrw", "arw", "srf", "sr2", "dng", "cr2", "cr3",
            "raf", "orf", "rw2", "mov", "mp4", "m4v"
        ]
        let isMedia = mediaExtensions.contains(item.fileExtension)
        Task { [weak self] in
            var note = ""
            if alreadyImported {
                note = "已导入过,跳过相册重复导入"
            } else if isMedia {
                do {
                    try await PhotoLibraryImporter.save(fileURL: url, item: item)
                    ImportLedger.markImported(item)
                } catch {
                    note = "存相册失败:\(error.localizedDescription)(原文件已保留在 Documents/ZTransfer)"
                }
            } else {
                note = "非照片/视频文件,只保留在 Documents/ZTransfer"
            }
            TetherStore.shared.add(item: item, localPath: url.path, source: "FTP")
            let sizeText = ByteCountFormatter.string(
                fromByteCount: size, countStyle: .file)
            self?.log("[FTP] 接收完成 \(name) · \(sizeText)"
                + (note.isEmpty ? ",已存入相册" : " · \(note)"))
            self?.publish { server in
                server.receivedCount += 1
                server.lastReceivedText = "\(name) · \(sizeText)"
                    + (note.isEmpty ? " · 已存入相册" : " · \(note)")
            }
        }
    }

    /// JPG/ARW 的 EXIF 拍摄时间(相册里按拍摄时间排,不按传输时间)
    private static func exifCaptureDate(of url: URL) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [String: Any],
              let exif = properties[kCGImagePropertyExifDictionary as String]
                as? [String: Any],
              let text = exif[kCGImagePropertyExifDateTimeOriginal as String]
                as? String
        else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: text)
    }

    static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }
}

// MARK: - 单个相机控制连接

/// 一条 FTP 控制连接的全部状态。所有方法都在服务器串行队列上跑,
/// 不加锁。数据连接(PASV 监听/PORT 主动)也归本会话管。
private final class FTPSession {
    private weak var server: FTPTetherServer?
    private let connection: NWConnection
    private let queue: DispatchQueue

    private var closed = false
    private var buffer = Data()
    private var username: String?
    private var currentDirectory = "/"

    private var dataListener: NWListener?
    private var dataConnection: NWConnection?
    private var dataReady = false
    private var passiveTimeout: DispatchWorkItem?

    /// 等数据连接就绪后要执行的事(STOR/LIST)
    private enum PendingAction {
        case store(name: String, expected: Int64, appendOffset: Int64)
        case list(namesOnly: Bool)
    }
    private var pendingAction: PendingAction?
    private var pendingTimeout: DispatchWorkItem?

    private var allocatedSize: Int64 = 0
    private var restartOffset: Int64 = 0
    private var renameFrom: String?

    /// 正在接收的文件
    private final class ActiveTransfer {
        let name: String
        let tempURL: URL
        /// REST 续传时直接写已有文件,收完不用改名
        let presetFinalURL: URL?
        let handle: FileHandle
        let expected: Int64
        let started = Date()
        var bytes: Int64
        var lastProgressPublish = Date.distantPast
        init(name: String, tempURL: URL, presetFinalURL: URL?,
             handle: FileHandle, expected: Int64, initialBytes: Int64) {
            self.name = name
            self.tempURL = tempURL
            self.presetFinalURL = presetFinalURL
            self.handle = handle
            self.expected = expected
            self.bytes = initialBytes
        }
    }
    private var activeTransfer: ActiveTransfer?
    /// 每次开始接收递增,旧数据连接的回调凭代次作废,防重复收尾
    private var transferGeneration = 0

    /// 已落盘但等 RNTO 改名再导入的文件(STOR 临时名 → 改名定稿)
    private struct StoredFile {
        let url: URL
        let name: String
        let size: Int64
    }
    private var pendingRenameFile: StoredFile?
    private var pendingRenameTimeout: DispatchWorkItem?

    init(connection: NWConnection, queue: DispatchQueue, server: FTPTetherServer) {
        self.connection = connection
        self.queue = queue
        self.server = server
    }

    func start() {
        let address = Self.hostText(of: connection.endpoint) ?? "未知地址"
        server?.log("[FTP] 相机连入 \(address)")
        server?.sessionConnected(address: address)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed(let error):
                self.server?.log("[FTP] 控制连接失败(\(address)):\(error.localizedDescription)")
                self.cleanup()
            case .cancelled:
                self.cleanup()
            default:
                break
            }
        }
        connection.start(queue: queue)
        reply("220 ZTransfer FTP ready")
        receiveControl()
    }

    func closeFromServer() {
        cleanup()
    }

    /// 幂等清理:断数据连接、丢弃未收完的临时文件、从服务器注销。
    /// 已落盘等改名的文件不丢:立即按现名导入,不让照片消失。
    private func cleanup() {
        guard !closed else { return }
        closed = true
        passiveTimeout?.cancel()
        pendingTimeout?.cancel()
        pendingRenameTimeout?.cancel()
        dataListener?.cancel()
        dataListener = nil
        dataConnection?.cancel()
        dataConnection = nil
        if let transfer = activeTransfer {
            activeTransfer = nil
            try? transfer.handle.close()
            if transfer.presetFinalURL == nil {
                try? FileManager.default.removeItem(at: transfer.tempURL)
            }
            server?.log("[FTP] 连接中断,\(transfer.name) 未收完已丢弃(\(transfer.bytes) 字节)")
            server?.noteTransferEnded(name: transfer.name)
        }
        if let stored = pendingRenameFile {
            pendingRenameFile = nil
            server?.finalizeStoredFile(
                url: stored.url, name: stored.name, size: stored.size)
        }
        connection.cancel()
        server?.sessionDisconnected(self)
    }

    // MARK: 控制连接收发

    private func receiveControl() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.drainCommandLines()
                if self.closed { return }
            }
            if isComplete || error != nil {
                self.cleanup()
                return
            }
            self.receiveControl()
        }
    }

    private func drainCommandLines() {
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = Data(buffer[buffer.startIndex ..< newlineIndex])
            buffer.removeSubrange(buffer.startIndex ... newlineIndex)
            var line = String(decoding: lineData, as: UTF8.self)
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            handleCommand(line)
            if closed { return }
        }
        // 防呆:无换行的超长垃圾不无限攒
        if buffer.count > 8192 {
            buffer.removeAll()
            reply("500 Command line too long")
        }
    }

    private func reply(_ text: String) {
        guard !closed else { return }
        let payload = Data((text + "\r\n").utf8)
        connection.send(content: payload, completion: .contentProcessed { _ in })
    }

    private func replyAndClose(_ text: String) {
        let payload = Data((text + "\r\n").utf8)
        connection.send(content: payload, completion: .contentProcessed {
            [weak self] _ in
            self?.cleanup()
        })
    }

    // MARK: 命令分发

    private func handleCommand(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let verb: String
        let argument: String
        if let spaceIndex = trimmed.firstIndex(of: " ") {
            verb = String(trimmed[trimmed.startIndex ..< spaceIndex]).uppercased()
            argument = String(trimmed[trimmed.index(after: spaceIndex)...])
                .trimmingCharacters(in: .whitespaces)
        } else {
            verb = trimmed.uppercased()
            argument = ""
        }
        // 密码不进日志
        if verb == "PASS" {
            server?.log("[FTP] ← PASS ****")
        } else {
            server?.log("[FTP] ← \(trimmed)")
        }

        switch verb {
        case "USER":
            username = argument
            reply("331 Password required")
        case "PASS":
            reply("230 Login successful")
            server?.log("[FTP] 相机已登录(用户 \(username ?? "anonymous"))")
        case "SYST":
            reply("215 UNIX Type: L8")
        case "FEAT":
            reply("211-Features:\r\n UTF8\r\n SIZE\r\n MDTM\r\n REST STREAM\r\n211 End")
        case "OPTS":
            reply("200 OK")
        case "TYPE", "MODE", "STRU":
            reply("200 OK")
        case "NOOP":
            reply("200 OK")
        case "HELP":
            reply("214 ZTransfer FTP tether server")
        case "STAT":
            reply("211 ZTransfer FTP, user \(username ?? "anonymous")")
        case "ALLO":
            let firstToken = argument.split(separator: " ").first.map(String.init) ?? ""
            allocatedSize = Int64(firstToken) ?? 0
            reply("202 Allocation accepted")
        case "REST":
            let offset = Int64(argument) ?? 0
            restartOffset = max(offset, 0)
            reply("350 Restart position accepted (\(restartOffset))")
        case "PWD", "XPWD":
            reply("257 \"\(currentDirectory)\" is the current directory")
        case "CWD", "XCWD":
            currentDirectory = Self.normalizedDirectory(
                argument: argument, current: currentDirectory)
            reply("250 Directory successfully changed")
        case "CDUP", "XCUP":
            currentDirectory = "/"
            reply("250 Directory successfully changed")
        case "MKD", "XMKD":
            let dir = Self.normalizedDirectory(
                argument: argument, current: currentDirectory)
            reply("257 \"\(dir)\" created")
        case "RMD", "XRMD":
            reply("250 Directory removed")
        case "PASV":
            startPassiveListener(extended: false)
        case "EPSV":
            startPassiveListener(extended: true)
        case "PORT":
            startActiveConnection(argument: argument, extended: false)
        case "EPRT":
            startActiveConnection(argument: argument, extended: true)
        case "STOR", "APPE":
            beginStore(argument: argument, append: verb == "APPE")
        case "LIST":
            beginList(namesOnly: false)
        case "NLST":
            beginList(namesOnly: true)
        case "MLSD":
            beginList(namesOnly: true)
        case "MLST":
            reply("250- Listing \(argument)\r\n type=dir; \(currentDirectory)\r\n250 End")
        case "SIZE":
            handleSize(argument: argument)
        case "MDTM":
            handleMdtm(argument: argument)
        case "MFMT":
            reply("213 Modify=\(Self.mdtmText(Date()))")
        case "DELE":
            handleDelete(argument: argument)
        case "RNFR":
            handleRenameFrom(argument: argument)
        case "RNTO":
            handleRenameTo(argument: argument)
        case "ABOR":
            if let transfer = activeTransfer {
                abortTransfer(transfer, reason: "相机中止传输")
                reply("226 Abort successful")
            } else {
                reply("225 No transfer in progress")
            }
        case "AUTH", "PBSZ", "PROT", "CCC":
            reply("502 TLS not supported, turn off secure protocol on camera")
        case "QUIT":
            replyAndClose("221 Goodbye")
        default:
            reply("502 Command not implemented")
        }
    }

    // MARK: 数据连接(被动/主动)

    private func startPassiveListener(extended: Bool) {
        guard activeTransfer == nil else {
            reply("450 Transfer in progress")
            return
        }
        passiveTimeout?.cancel()
        dataListener?.cancel()
        dataListener = nil
        dataConnection?.cancel()
        dataConnection = nil
        dataReady = false
        do {
            let newListener = try NWListener(using: FTPTetherServer.tcpParameters())
            dataListener = newListener
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed,
                      self.dataListener === newListener else { return }
                switch state {
                case .ready:
                    guard let port = newListener.port?.rawValue, port > 0 else {
                        self.reply("425 Cannot open passive connection")
                        return
                    }
                    if extended {
                        self.reply("229 Entering Extended Passive Mode (|||\(port)|)")
                    } else if let ip = self.localIPv4ForReply() {
                        let parts = ip.split(separator: ".").map(String.init)
                        guard parts.count == 4 else {
                            self.reply("425 Cannot determine local IP")
                            return
                        }
                        self.reply("227 Entering Passive Mode "
                            + "(\(parts[0]),\(parts[1]),\(parts[2]),\(parts[3]),"
                            + "\(port / 256),\(port % 256))")
                    } else {
                        self.reply("425 Cannot determine local IP, check Wi-Fi")
                    }
                case .failed(let error):
                    self.server?.log("[FTP] 被动数据监听失败:\(error.localizedDescription)")
                    self.reply("425 Cannot open passive connection")
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                guard let self, !self.closed else {
                    connection.cancel()
                    return
                }
                self.passiveTimeout?.cancel()
                self.dataListener?.cancel()
                self.dataListener = nil
                self.adoptDataConnection(connection)
            }
            newListener.start(queue: queue)
            // 相机迟迟不连数据连接就回收监听,不占端口
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.closed, self.dataListener != nil else { return }
                self.dataListener?.cancel()
                self.dataListener = nil
                self.server?.log("[FTP] 被动数据连接等待超时,已回收")
            }
            passiveTimeout = timeout
            queue.asyncAfter(deadline: .now() + 90, execute: timeout)
        } catch {
            server?.log("[FTP] 创建被动监听失败:\(error.localizedDescription)")
            reply("425 Cannot open passive connection")
        }
    }

    private func startActiveConnection(argument: String, extended: Bool) {
        guard activeTransfer == nil else {
            reply("450 Transfer in progress")
            return
        }
        let host: String
        let portValue: Int
        if extended {
            // EPRT |1|192.168.1.10|5000|
            let fields = argument.split(separator: "|").map(String.init)
            guard fields.count >= 3, let parsedPort = Int(fields[2]) else {
                reply("501 Invalid EPRT argument")
                return
            }
            host = fields[1]
            portValue = parsedPort
        } else {
            // PORT 192,168,1,10,19,136
            let fields = argument.split(separator: ",").map(String.init)
            guard fields.count == 6,
                  let high = Int(fields[4]), let low = Int(fields[5]) else {
                reply("501 Invalid PORT argument")
                return
            }
            host = fields[0] + "." + fields[1] + "." + fields[2] + "." + fields[3]
            portValue = high * 256 + low
        }
        guard portValue > 0, portValue <= 65535,
              let endpointPort = NWEndpoint.Port(rawValue: UInt16(portValue)) else {
            reply("501 Invalid port")
            return
        }
        dataListener?.cancel()
        dataListener = nil
        dataConnection?.cancel()
        dataConnection = nil
        dataReady = false
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: endpointPort,
            using: FTPTetherServer.tcpParameters())
        adoptDataConnection(connection)
        reply("200 \(extended ? "EPRT" : "PORT") command successful")
    }

    private func adoptDataConnection(_ connection: NWConnection) {
        dataConnection = connection
        dataReady = false
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed,
                  self.dataConnection === connection else { return }
            switch state {
            case .ready:
                self.dataReady = true
                self.runPendingActionIfPossible()
            case .failed(let error):
                self.server?.log("[FTP] 数据连接失败:\(error.localizedDescription)")
                if self.activeTransfer == nil {
                    self.dataConnection = nil
                    self.dataReady = false
                    if self.pendingAction != nil {
                        self.pendingAction = nil
                        self.pendingTimeout?.cancel()
                        self.reply("425 Data connection failed")
                    }
                }
                // 传输中失败由 receive 回调收尾(带字节数)
            case .cancelled:
                if self.activeTransfer == nil {
                    self.dataConnection = nil
                    self.dataReady = false
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func runPendingActionIfPossible() {
        guard dataReady, dataConnection != nil,
              let action = pendingAction else { return }
        pendingAction = nil
        pendingTimeout?.cancel()
        switch action {
        case .store(let name, let expected, let appendOffset):
            startReceiving(name: name, expected: expected, appendOffset: appendOffset)
        case .list(let namesOnly):
            sendListing(namesOnly: namesOnly)
        }
    }

    /// STOR/LIST 到达时数据连接还没就绪:挂起等待,30 秒不来报 425。
    /// 既没 PASV/PORT 也没数据连接则直接 425,让相机走被动模式重试。
    private func queuePendingAction(_ action: PendingAction) {
        guard dataConnection != nil || dataListener != nil else {
            reply("425 Use PASV first")
            return
        }
        pendingAction = action
        pendingTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.closed, self.pendingAction != nil else { return }
            self.pendingAction = nil
            self.reply("425 Data connection timeout")
        }
        pendingTimeout = timeout
        queue.asyncAfter(deadline: .now() + 30, execute: timeout)
        runPendingActionIfPossible()
    }

    // MARK: STOR 接收

    private func beginStore(argument: String, append: Bool) {
        guard activeTransfer == nil, pendingAction == nil else {
            reply("450 Transfer in progress")
            return
        }
        guard let name = Self.sanitizedFileName(argument) else {
            reply("501 Invalid file name")
            return
        }
        var appendOffset = restartOffset
        if append, appendOffset == 0,
           let existing = Self.existingFile(named: name) {
            appendOffset = existing.size
        }
        let expected = allocatedSize
        allocatedSize = 0
        restartOffset = 0
        queuePendingAction(.store(
            name: name, expected: expected, appendOffset: appendOffset))
    }

    private func startReceiving(name: String, expected: Int64, appendOffset: Int64) {
        guard let connection = dataConnection else {
            reply("425 No data connection")
            return
        }
        do {
            let directory = try SaveLocation.directory()
            let tempURL: URL
            var presetFinalURL: URL?
            var initialBytes: Int64 = 0
            if appendOffset > 0,
               let existing = Self.existingFile(named: name),
               existing.size == appendOffset {
                // REST 续传:直接往已有文件尾部写
                tempURL = existing.url
                presetFinalURL = existing.url
                initialBytes = appendOffset
            } else {
                tempURL = directory.appendingPathComponent(
                    ".ftp-\(UUID().uuidString)-\(name)")
                FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: tempURL)
            if initialBytes > 0 {
                try handle.seekToEnd()
            }
            let transfer = ActiveTransfer(
                name: name, tempURL: tempURL, presetFinalURL: presetFinalURL,
                handle: handle, expected: expected, initialBytes: initialBytes)
            activeTransfer = transfer
            transferGeneration += 1
            let generation = transferGeneration
            reply("150 Opening BINARY mode data connection for \(name)")
            server?.log("[FTP] 开始接收 \(name)"
                + (expected > 0 ? "(相机告知 \(expected) 字节)" : "")
                + (initialBytes > 0 ? "(续传自 \(initialBytes) 字节)" : ""))
            server?.noteReceiving(
                name: name, bytes: initialBytes, total: expected, speedMBps: 0)
            receiveData(connection: connection, transfer: transfer, generation: generation)
        } catch {
            server?.log("[FTP] 无法创建接收文件 \(name):\(error.localizedDescription)")
            reply("550 Cannot create file: \(error.localizedDescription)")
            dataConnection?.cancel()
            dataConnection = nil
            dataReady = false
        }
    }

    private func receiveData(connection: NWConnection,
                             transfer: ActiveTransfer, generation: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262144) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.closed,
                  generation == self.transferGeneration,
                  self.activeTransfer === transfer else { return }
            if let data, !data.isEmpty {
                do {
                    try transfer.handle.write(contentsOf: data)
                    transfer.bytes += Int64(data.count)
                } catch {
                    self.server?.log("[FTP] 写盘失败 \(transfer.name):\(error.localizedDescription)")
                    self.abortTransfer(transfer, reason: "写盘失败")
                    self.reply("426 Transfer aborted: \(error.localizedDescription)")
                    return
                }
                let now = Date()
                if now.timeIntervalSince(transfer.lastProgressPublish) >= 0.25 {
                    transfer.lastProgressPublish = now
                    let elapsed = max(now.timeIntervalSince(transfer.started), 0.001)
                    self.server?.noteReceiving(
                        name: transfer.name, bytes: transfer.bytes,
                        total: transfer.expected,
                        speedMBps: Double(transfer.bytes) / 1_000_000.0 / elapsed)
                }
            }
            if let error {
                self.server?.log("[FTP] 数据连接中断 \(transfer.name):\(error.localizedDescription)")
                self.abortTransfer(transfer, reason: "数据连接中断")
                self.reply("426 Transfer aborted")
                return
            }
            if isComplete {
                self.finishTransfer(transfer)
                return
            }
            self.receiveData(
                connection: connection, transfer: transfer, generation: generation)
        }
    }

    private func finishTransfer(_ transfer: ActiveTransfer) {
        activeTransfer = nil
        try? transfer.handle.close()
        dataConnection?.cancel()
        dataConnection = nil
        dataReady = false
        server?.noteTransferEnded(name: transfer.name)
        let elapsed = max(Date().timeIntervalSince(transfer.started), 0.001)
        let speed = Double(transfer.bytes) / 1_000_000.0 / elapsed
        server?.log(String(
            format: "[FTP] 收完 %@ · %lld 字节 · %.1f 秒 · %.1f MB/s",
            transfer.name, transfer.bytes, elapsed, speed))

        guard transfer.bytes > 0 else {
            if transfer.presetFinalURL == nil {
                try? FileManager.default.removeItem(at: transfer.tempURL)
            }
            reply("226 Transfer complete (empty file discarded)")
            return
        }

        let finalURL: URL
        if let preset = transfer.presetFinalURL {
            finalURL = preset
        } else {
            do {
                finalURL = try SaveLocation.uniqueURL(for: transfer.name)
                try FileManager.default.moveItem(at: transfer.tempURL, to: finalURL)
            } catch {
                server?.log("[FTP] 落盘改名失败 \(transfer.name):\(error.localizedDescription)")
                reply("550 Cannot store file: \(error.localizedDescription)")
                return
            }
        }
        // 先回 226 让相机确认成功/继续拍,存相册在后台慢慢来
        reply("226 Transfer complete")

        if Self.looksLikeTemporaryName(transfer.name) {
            // 有些客户端先传 .tmp 再 RNFR/RNTO 定稿:等 8 秒改名,
            // 没等到就按现名导入,不让照片卡住
            pendingRenameTimeout?.cancel()
            pendingRenameFile = StoredFile(
                url: finalURL, name: transfer.name, size: transfer.bytes)
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, let stored = self.pendingRenameFile else { return }
                self.pendingRenameFile = nil
                self.server?.finalizeStoredFile(
                    url: stored.url, name: stored.name, size: stored.size)
            }
            pendingRenameTimeout = timeout
            queue.asyncAfter(deadline: .now() + 8, execute: timeout)
        } else {
            server?.finalizeStoredFile(
                url: finalURL, name: transfer.name, size: transfer.bytes)
        }
    }

    private func abortTransfer(_ transfer: ActiveTransfer, reason: String) {
        guard activeTransfer === transfer else { return }
        activeTransfer = nil
        transferGeneration += 1
        try? transfer.handle.close()
        if transfer.presetFinalURL == nil {
            try? FileManager.default.removeItem(at: transfer.tempURL)
        }
        dataConnection?.cancel()
        dataConnection = nil
        dataReady = false
        server?.log("[FTP] 接收中止(\(reason)):\(transfer.name),已收 \(transfer.bytes) 字节丢弃")
        server?.noteTransferEnded(name: transfer.name)
    }

    // MARK: LIST / SIZE / MDTM / DELE / RNFR / RNTO

    private func beginList(namesOnly: Bool) {
        guard activeTransfer == nil, pendingAction == nil else {
            reply("450 Transfer in progress")
            return
        }
        queuePendingAction(.list(namesOnly: namesOnly))
    }

    private func sendListing(namesOnly: Bool) {
        guard let connection = dataConnection else {
            reply("425 No data connection")
            return
        }
        reply("150 Opening data connection for listing")
        var lines: [String] = []
        if let directory = try? SaveLocation.directory(),
           let urls = try? FileManager.default.contentsOfDirectory(
               at: directory,
               includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
               options: [.skipsHiddenFiles]) {
            for url in urls.prefix(500) {
                if namesOnly {
                    lines.append(url.lastPathComponent)
                } else {
                    let values = try? url.resourceValues(
                        forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let size = values?.fileSize ?? 0
                    let modified = values?.contentModificationDate ?? Date()
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = "MMM dd HH:mm"
                    lines.append("-rw-r--r-- 1 user group \(size) "
                        + "\(formatter.string(from: modified)) \(url.lastPathComponent)")
                }
            }
        }
        let payload = Data(lines.map { $0 + "\r\n" }.joined().utf8)
        connection.send(content: payload.isEmpty ? nil : payload,
                        completion: .contentProcessed { [weak self] _ in
            guard let self, !self.closed else { return }
            self.dataConnection?.cancel()
            self.dataConnection = nil
            self.dataReady = false
            self.reply("226 Listing complete")
        })
    }

    private func handleSize(argument: String) {
        guard let name = Self.sanitizedFileName(argument),
              let existing = Self.existingFile(named: name) else {
            reply("550 File not found")
            return
        }
        reply("213 \(existing.size)")
    }

    private func handleMdtm(argument: String) {
        // MDTM YYYYMMDDHHMMSS name 是设时间形式,直接接受
        let fields = argument.split(separator: " ").map(String.init)
        if fields.count >= 2, fields[0].count == 14,
           fields[0].allSatisfy({ $0.isNumber }) {
            reply("213 Modify=\(fields[0])")
            return
        }
        guard let name = Self.sanitizedFileName(argument),
              let existing = Self.existingFile(named: name) else {
            reply("550 File not found")
            return
        }
        let modified = (try? existing.url.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
        reply("213 \(Self.mdtmText(modified))")
    }

    private func handleDelete(argument: String) {
        guard let name = Self.sanitizedFileName(argument),
              Self.isDeletableName(name),
              let existing = Self.existingFile(named: name) else {
            reply("550 File not found")
            return
        }
        do {
            try FileManager.default.removeItem(at: existing.url)
            reply("250 File deleted")
        } catch {
            reply("550 Delete failed: \(error.localizedDescription)")
        }
    }

    private func handleRenameFrom(argument: String) {
        guard let name = Self.sanitizedFileName(argument) else {
            reply("501 Invalid file name")
            return
        }
        if pendingRenameFile?.name == name || Self.existingFile(named: name) != nil {
            renameFrom = name
            reply("350 Ready for RNTO")
        } else {
            reply("550 File not found")
        }
    }

    private func handleRenameTo(argument: String) {
        guard let from = renameFrom,
              let newName = Self.sanitizedFileName(argument) else {
            reply("503 RNFR required first")
            return
        }
        renameFrom = nil
        // 临时名定稿:改名后才导入,相册里是正式文件名
        if let stored = pendingRenameFile, stored.name == from {
            pendingRenameTimeout?.cancel()
            pendingRenameFile = nil
            do {
                let destination = try SaveLocation.uniqueURL(for: newName)
                try FileManager.default.moveItem(at: stored.url, to: destination)
                reply("250 Rename successful")
                server?.finalizeStoredFile(
                    url: destination, name: newName, size: stored.size)
            } catch {
                reply("550 Rename failed: \(error.localizedDescription)")
                server?.finalizeStoredFile(
                    url: stored.url, name: stored.name, size: stored.size)
            }
            return
        }
        guard let existing = Self.existingFile(named: from) else {
            reply("550 File not found")
            return
        }
        do {
            let destination = try SaveLocation.uniqueURL(for: newName)
            try FileManager.default.moveItem(at: existing.url, to: destination)
            reply("250 Rename successful")
            server?.log("[FTP] 已改名 \(from) → \(newName)(已导入记录保留原名)")
        } catch {
            reply("550 Rename failed: \(error.localizedDescription)")
        }
    }

    // MARK: 辅助

    /// PASV 回复要填相机能连到的本机 IPv4:优先控制连接的本地端点
    /// (相机实际连进来的那张网卡),其次 Wi-Fi 接口地址。
    private func localIPv4ForReply() -> String? {
        if let path = connection.currentPath,
           case .hostPort(let host, _) = path.localEndpoint,
           case .ipv4(let address) = host {
            let bytes = [UInt8](address.rawValue)
            if bytes.count == 4 {
                return bytes.map { String($0) }.joined(separator: ".")
            }
        }
        return CameraDiscovery.interfaceInfo().wifiIP
    }

    private static func hostText(of endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address):
            let bytes = [UInt8](address.rawValue)
            return bytes.count == 4
                ? bytes.map { String($0) }.joined(separator: ".")
                : "\(address)"
        case .ipv6(let address):
            return "\(address)"
        case .name(let name, _):
            return name
        @unknown default:
            return nil
        }
    }

    /// 相机给的路径拍平成文件名:/DCIM/100MSDCF/DSC0001.JPG → DSC0001.JPG
    private static func sanitizedFileName(_ argument: String) -> String? {
        let lastComponent = argument
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last.map(String.init) ?? ""
        let cleaned = lastComponent
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return nil }
        return cleaned
    }

    private static func normalizedDirectory(argument: String, current: String) -> String {
        let cleaned = argument.replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty || cleaned == "." {
            return current
        }
        if cleaned == ".." {
            return "/"
        }
        var result = cleaned.hasPrefix("/")
            ? cleaned
            : (current == "/" ? "/" + cleaned : current + "/" + cleaned)
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func existingFile(named name: String) -> (url: URL, size: Int64)? {
        guard let directory = try? SaveLocation.directory() else { return nil }
        let url = directory.appendingPathComponent(name)
        guard let attributes = try? FileManager.default
                .attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value
        else { return nil }
        return (url, size)
    }

    /// DELE 只许删媒体文件,别让相机误删已导入记录等 App 数据
    private static func isDeletableName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "heic", "heif", "hif", "png", "tif", "tiff",
                "nef", "nrw", "arw", "srf", "sr2", "dng", "cr2", "cr3",
                "raf", "orf", "rw2", "mov", "mp4", "m4v"].contains(ext)
    }

    private static func looksLikeTemporaryName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["tmp", "part", "partial", "crdownload", "uploading"].contains(ext)
            || name.hasPrefix(".")
    }

    private static func mdtmText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.string(from: date)
    }
}
