import Foundation
import Network
import UIKit

// MARK: - PTP/IP 协议常量(CIPA DC-005)
//
// 包格式:[UInt32 总长度(含包头 8 字节)][UInt32 包类型][负载],全部小端。
// 两条 TCP 连接(端口 15740):命令/数据连接 + 事件连接。
// 握手:InitCommandRequest(GUID+友好名+协议版本)
//     → InitCommandAck(连接号+相机 GUID+相机名)
//     → (事件连接)InitEventRequest(连接号) → InitEventAck
// 之后在命令连接上发 PTP 操作:OperationRequest / StartData / Data /
// EndData / OperationResponse。
//
// DataPhaseInfo 语义(以发起方=手机为准):
//   1 = 无数据阶段,或数据流入手机(Get 类操作)
//   2 = 数据流出手机(Send 类操作,本 App 不用)

enum PTPIPPacketType: UInt32 {
    case initCommandRequest = 1
    case initCommandAck = 2
    case initEventRequest = 3
    case initEventAck = 4
    case initFail = 5
    case operationRequest = 6
    case operationResponse = 7
    case event = 8
    case startData = 9
    case data = 10
    case cancel = 11
    case endData = 12
    case probeRequest = 13
    case probeResponse = 14
}

/// PTP 操作码(ISO 15740 标准部分)
enum PTPOperation: UInt16 {
    case getDeviceInfo = 0x1001
    case openSession = 0x1002
    case closeSession = 0x1003
    case getStorageIDs = 0x1004
    case getStorageInfo = 0x1005
    case getNumObjects = 0x1006
    case getObjectHandles = 0x1007
    case getObjectInfo = 0x1008
    case getObject = 0x1009
    case getThumb = 0x100A
    case deleteObject = 0x100B
    case getPartialObject = 0x101B
    // 索尼 SDIO 厂商操作(仅索尼品牌/索尼机身发送;注意 0x9201/0x9205
    // 在尼康上是 StartLiveView/ChangeAfArea,绝不能发给尼康机身)
    case sonySDIOConnect = 0x9201
    case sonySDIOGetExtDeviceInfo = 0x9202
    case sonySDIOSetExtDevicePropValue = 0x9205
    case sonySDIOControlDevice = 0x9207
    case sonySDIOGetAllExtDevicePropInfo = 0x9209
    case sonySDIOOpenSession = 0x9210
    case sonySDIOSetContentsTransferMode = 0x9212
    case sonySDIOGetPartialLargeObject = 0x9211
    case sonyGetCapturedDateList = 0x923B
    case sonyGetContentsInfoList = 0x923C
    case sonyDeleteContent = 0x9250
}

enum PTPIPError: LocalizedError {
    case connectionFailed(String)
    case timeout(String)
    case initFailed(reasonCode: UInt32)
    case unexpectedPacket(type: UInt32, context: String)
    case responseError(code: UInt16, operation: String)
    case malformedData(String)
    case closed

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): return "连接失败:\(m)"
        case .timeout(let m): return "超时:\(m)"
        case .initFailed(let code): return String(format: "相机拒绝初始化(InitFail,原因码 0x%08X)", code)
        case .unexpectedPacket(let type, let ctx): return "意外的数据包类型 \(type)(\(ctx))"
        case .responseError(let code, let op):
            return String(format: "%@ 返回错误码 0x%04X(%@)", op, code, PTPIPError.responseName(code))
        case .malformedData(let m): return "数据格式异常:\(m)"
        case .closed: return "连接已关闭"
        }
    }

    static func responseName(_ code: UInt16) -> String {
        switch code {
        case 0x2001: return "OK"
        case 0x2002: return "GeneralError"
        case 0x2003: return "SessionNotOpen"
        case 0x2004: return "InvalidTransactionID"
        case 0x2005: return "OperationNotSupported"
        case 0x2006: return "ParameterNotSupported"
        case 0x2007: return "IncompleteTransfer"
        case 0x2008: return "InvalidStorageID"
        case 0x2009: return "InvalidObjectHandle"
        case 0x200A: return "DevicePropNotSupported"
        case 0x200B: return "InvalidObjectFormatCode"
        case 0x200C: return "InvalidObjectPropCode"
        case 0x200D: return "InvalidObjectPropFormat"
        case 0x200E: return "InvalidObjectPropValue"
        case 0x200F: return "AccessDenied"
        case 0x2010: return "NoThumbnailPresent"
        case 0x2011: return "SelfTestFailed"
        case 0x2012: return "PartialDeletion"
        case 0x2013: return "StoreNotAvailable"
        case 0x2014: return "SpecificationByFormatUnsupported"
        case 0x2015: return "NoValidObjectInfo"
        case 0x2019: return "DeviceBusy"
        case 0x201A: return "InvalidParentObject"
        case 0x201E: return "SessionAlreadyOpen"
        case 0x201F: return "TransactionCancelled"
        default: return "未知"
        }
    }
}

// MARK: - 小端读写辅助

struct ByteWriter {
    private(set) var data = Data()
    mutating func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    mutating func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }
    /// PTP 字符串:1 字节字符数(含结尾 NUL)+ UTF-16LE
    mutating func ptpString(_ s: String) {
        let units = Array(s.utf16.prefix(254))
        data.append(UInt8(units.count + 1))
        for u in units { u16(u) }
        u16(0)
    }
}

struct ByteReader {
    let data: Data
    private(set) var offset = 0
    var remaining: Int { data.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw PTPIPError.malformedData("读取 u8 越界") }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }
    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw PTPIPError.malformedData("读取 u16 越界") }
        let i = data.startIndex + offset
        defer { offset += 2 }
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }
    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw PTPIPError.malformedData("读取 u32 越界") }
        let i = data.startIndex + offset
        defer { offset += 4 }
        return UInt32(data[i]) | (UInt32(data[i + 1]) << 8) | (UInt32(data[i + 2]) << 16) | (UInt32(data[i + 3]) << 24)
    }
    mutating func u64() throws -> UInt64 {
        let lo = try u32()
        let hi = try u32()
        return UInt64(lo) | (UInt64(hi) << 32)
    }
    mutating func skip(_ n: Int) throws {
        guard remaining >= n else { throw PTPIPError.malformedData("跳过 \(n) 字节越界") }
        offset += n
    }
    /// PTP 字符串:1 字节字符数(含 NUL)+ UTF-16LE
    mutating func ptpString() throws -> String {
        let count = Int(try u8())
        guard count > 0 else { return "" }
        var units: [UInt16] = []
        for _ in 0..<count {
            let u = try u16()
            if u != 0 { units.append(u) }
        }
        return String(decoding: units, as: UTF16.self)
    }
    mutating func u16Array() throws -> [UInt16] {
        // 64 位计数 + 剩余字节校验:计数损坏/错位时不溢出、不预分配
        let rawCount = try u32()
        let count64 = UInt64(rawCount)
        guard count64 <= 100_000, count64 * 2 <= UInt64(remaining) else {
            throw PTPIPError.malformedData("u16 数组长度异常:\(rawCount)(剩余\(remaining)字节)")
        }
        return try (0..<Int(count64)).map { _ in try u16() }
    }
    mutating func u32Array() throws -> [UInt32] {
        // 索尼内容传输兜底后偶发首字不是计数(句柄本身>100万)导致旧版误报
        // 「u32 数组长度异常」。64 位校验;计数与剩余字节不符时,若整个
        // 载荷恰好是 4 的倍数,按无计数句柄数组重解析(首字也算句柄)。
        let startOffset = offset
        let rawCount = try u32()
        let count64 = UInt64(rawCount)
        if count64 <= 1_000_000, count64 * 4 <= UInt64(remaining) {
            return try (0..<Int(count64)).map { _ in try u32() }
        }
        let totalBytes = data.count - startOffset
        if totalBytes >= 4, totalBytes % 4 == 0, totalBytes / 4 <= 1_000_000 {
            offset = startOffset
            return try (0..<(totalBytes / 4)).map { _ in try u32() }
        }
        throw PTPIPError.malformedData("u32 数组长度异常:\(rawCount)(剩余\(remaining)字节)")
    }
}

// MARK: - TCP 连接封装(带缓冲的精确读取)

/// NWConnection 的 async 封装:内部持续接收并缓冲,
/// receiveExact(n) 保证读满 n 字节才返回(TCP 是字节流,不能假设一次 receive = 一个包)。
protocol PTPByteStream: AnyObject {
    var onDisconnect: (() -> Void)? { get set }
    func send(_ data: Data) async throws
    func receiveExact(_ count: Int, timeout: TimeInterval) async throws -> Data
    func cancel(intentional: Bool)
}
extension SSHChannelStream: PTPByteStream {}

final class TCPConnection: PTPByteStream {
    /// 连接建立(ready)之后意外断开时回调一次(相机息屏关 Wi-Fi、TCP 被重置等)。
    /// 主动 cancel(intentional: true)不回调。回调线程不确定,接收方自行切主线程。
    var onDisconnect: (() -> Void)?

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ztransfer.tcp")
    private var buffer = Data()
    /// 已消费字节偏移:用偏移推进代替 removeFirst 逐包拷贝
    /// (大文件下载时 buffer 拷贝是纯 CPU 浪费,拖慢吞吐)
    private var bufferOffset = 0
    private var waiters: [(id: UUID, count: Int, continuation: CheckedContinuation<Data, Error>)] = []
    private var failure: Error?
    private var started = false
    // 以下三个标志可能在连接队列 / 调用方线程同时访问,用锁保护
    private let flagLock = NSLock()
    private var readyReached = false
    private var intentionalCancel = false
    private var disconnectNotified = false

    init(host: String, port: UInt16) {
        let params = NWParameters.tcp
        // 相机热点直连的批量传输:responsiveData 让 Wi-Fi 走
        // 更高优先级的 WMM 队列,不与后台流量同等排队。
        params.serviceClass = .responsiveData
        // 局域网直连,禁用 Nagle 延迟,小包更跟手
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            // 关键提速:关 ACK 拉伸。尼康固件按约 64KB 一包发
            // 数据且疑似等 ACK 才发下一包(Nagle 式),本机延迟
            // ACK(约 40-50ms)与之相撞,实测把尼康无线钉死在
            // 64KB/50ms≈1.3MB/s(日志 build 62:首进度 64228
            // 字节、整段恒定 1.2-1.7MB/s,无缩略图/扫描插队)。
            // 索尼走 SSH 隧道窗口流式发送,不受此影响(17MB/s)。
            // 关拉伸后 ACK 立即发出,相机可连续灌数据。
            tcp.disableAckStretching = true
            // TCP keepalive:相机 Wi-Fi 静默消失时尽早发现,而不是等下一次操作超时
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 15
            tcp.keepaliveInterval = 5
            tcp.keepaliveCount = 3
        }
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(integerLiteral: 15740),
            using: params)
    }

    func connect(timeout: TimeInterval = 10) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            let lock = NSLock()
            func resumeOnce(_ result: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(with: result)
            }
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let self {
                        self.flagLock.lock()
                        self.readyReached = true
                        self.flagLock.unlock()
                    }
                    self?.beginReceiving()
                    resumeOnce(.success(()))
                case .failed(let error):
                    resumeOnce(.failure(PTPIPError.connectionFailed(error.localizedDescription)))
                    // ready 之后失败 = 意外断开(相机 Wi-Fi 关闭等),通知上层
                    self?.notifyDisconnectIfNeeded()
                case .waiting(let error):
                    // waiting 常见于连错 Wi-Fi(路由不可达);不立即失败,等超时
                    _ = error
                case .cancelled:
                    resumeOnce(.failure(PTPIPError.closed))
                    self?.notifyDisconnectIfNeeded()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                // 只有还没连上(未 resume)才算超时;已 ready 的连接绝不能在这里掐断
                lock.lock()
                let alreadyResumed = resumed
                lock.unlock()
                guard !alreadyResumed else { return }
                resumeOnce(.failure(PTPIPError.timeout("TCP 连接 \(Int(timeout)) 秒无响应——请确认已加入相机 Wi-Fi")))
                self?.connection.cancel()
            }
        }
    }

    /// 发送有界等待(1.27):NWConnection 在 waiting 状态下
    /// contentProcessed 可能永不回调,旧版会把连接/操作无限
    /// 挂住。15 秒未完成即掐断连接并抛超时(协议流已不可信)。
    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false
            func resumeOnce(_ result: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(with: result)
            }
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    resumeOnce(.failure(PTPIPError.connectionFailed(error.localizedDescription)))
                } else {
                    resumeOnce(.success(()))
                }
            })
            queue.asyncAfter(deadline: .now() + 15) { [weak self] in
                lock.lock()
                let alreadyResumed = resumed
                lock.unlock()
                guard !alreadyResumed else { return }
                resumeOnce(.failure(PTPIPError.timeout("发送数据 15 秒未完成,连接已掐断")))
                self?.cancel(intentional: false)
            }
        }
    }

    /// 读满 count 字节;timeout 秒内读不满则断开连接并抛超时。
    /// 不再每包建 withThrowingTaskGroup+sleep 任务:尼康数据
    /// 阶段约 64KB 一包,每包两组任务调度是纯开销。超时改
    /// 连接队列上的 asyncAfter,等待者按 id 摘除,只 resume 一次。
    func receiveExact(_ count: Int, timeout: TimeInterval = 30) async throws -> Data {
        if count == 0 { return Data() }
        let id = UUID()
        return try await withCheckedThrowingContinuation { cont in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: PTPIPError.closed)
                    return
                }
                if let failure = self.failure {
                    cont.resume(throwing: failure)
                    return
                }
                self.waiters.append((id: id, count: count, continuation: cont))
                self.fulfillWaiters()
                // 已被 fulfillWaiters 满足则不必再排超时
                guard self.waiters.contains(where: { $0.id == id }) else { return }
                self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self,
                          let index = self.waiters.firstIndex(where: { $0.id == id })
                    else { return } // 已满足/已失败,超时作废
                    let waiter = self.waiters.remove(at: index)
                    waiter.continuation.resume(throwing: PTPIPError.timeout(
                        "等待相机数据超过 \(Int(timeout)) 秒"))
                    // 超时后套接字已不可用(协议流对不上),按意外断开通知上层
                    self.cancel(intentional: false)
                }
            }
        }
    }

    private func beginReceiving() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.pump()
        }
    }

    private func pump() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_194_304) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            // 先立即重挂下一次 receive 再处理本批数据:旧版等
            // queue.async 处理完才重挂,期间无在飞 receive,
            // Network 框架会对相机施加接收背压、窗口停滞,
            // 与延迟 ACK 叠加进一步压低尼康吞吐。回调本就在
            // 连接串行队列上,先重挂后入队处理,数据顺序不变
            // (下一批回调排在本批处理块之后)。
            if error == nil, !isComplete {
                self.pump()
            }
            self.queue.async {
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.fulfillWaiters()
                }
                if let error {
                    self.failAll(PTPIPError.connectionFailed(error.localizedDescription))
                    self.notifyDisconnectIfNeeded()
                    return
                }
                if isComplete {
                    // 对端关闭(相机息屏关 Wi-Fi 时常见):通知上层,UI 不能再显示已连接
                    self.failAll(PTPIPError.closed)
                    self.notifyDisconnectIfNeeded()
                    return
                }
            }
        }
    }

    /// 必须在 queue 上调用。偏移推进 + 摊还压缩,不逐包拷贝。
    private func fulfillWaiters() {
        while let first = waiters.first,
              buffer.count - bufferOffset >= first.count {
            waiters.removeFirst()
            let start = buffer.startIndex + bufferOffset
            let chunk = Data(buffer[start..<(start + first.count)])
            bufferOffset += first.count
            first.continuation.resume(returning: chunk)
        }
        if bufferOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferOffset = 0
        } else if bufferOffset > 262_144, bufferOffset * 2 > buffer.count {
            buffer.removeFirst(bufferOffset)
            bufferOffset = 0
        }
    }

    private func failAll(_ error: Error) {
        if failure == nil { failure = error }
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.continuation.resume(throwing: error) }
    }

    /// intentional=true:上层主动断开,不触发 onDisconnect;
    /// intentional=false:超时等异常路径掐断,按意外断开通知。
    func cancel(intentional: Bool = true) {
        if intentional {
            flagLock.lock()
            intentionalCancel = true
            flagLock.unlock()
        }
        connection.cancel()
        queue.async { [weak self] in self?.failAll(PTPIPError.closed) }
        if !intentional {
            notifyDisconnectIfNeeded()
        }
    }

    /// ready 之后、非主动取消、且只通知一次
    private func notifyDisconnectIfNeeded() {
        flagLock.lock()
        let shouldNotify = readyReached && !intentionalCancel && !disconnectNotified
        if shouldNotify { disconnectNotified = true }
        let callback = onDisconnect
        flagLock.unlock()
        if shouldNotify { callback?() }
    }
}

// MARK: - PTP/IP 客户端

struct PTPDeviceInfo {
    var manufacturer = ""
    var model = ""
    var deviceVersion = ""
    var serialNumber = ""
    var operationsSupported: [UInt16] = []
    var devicePropertiesSupported: [UInt16] = []
}

struct PTPObjectInfo {
    var handle: UInt32 = 0
    var storageID: UInt32 = 0
    var formatCode: UInt16 = 0
    var compressedSize: UInt32 = 0
    var fileName = ""
    var captureDate: Date?
    /// 相机返回的原始 CaptureDate 字符串(诊断用,核对日期解析)
    var captureDateRaw = ""
    var modificationDate: Date?
    /// 父对象句柄(0 = 根);尼康文件通常指向所在 xxxNIKON 文件夹
    var parentObject: UInt32 = 0
    /// AssociationType:文件夹通常为 1(GenericFolder),普通文件为 0
    var associationType: UInt16 = 0

    /// 是否文件夹:格式码 0x3001(Association)为准;
    /// AssociationType 非 0 且大小为 0 时也按文件夹处理(双保险,不误伤有大小的文件)
    var isFolder: Bool {
        formatCode == 0x3001 || (associationType != 0 && compressedSize == 0)
    }
}

/// FIFO 异步信号量:PTP 命令通道同一时刻只允许一个操作在飞,
/// 缩略图 / 列文件 / 下载全部排队串行,绝不交错(交错会让响应对不上号)。
/// 等待者按到达顺序唤醒;release 把许可直接交给队首,不经 available 中转。
final class AsyncSemaphore {
    private let lock = NSLock()
    private var available: Int
    /// 优先级等待队列:下载(高)插队到已排队的扫描/缩略图(低)
    /// 前面,只等正在飞的那一个操作收尾,不再等整队低优先操作。
    /// 同优先级 FIFO。release 时挑最高优先级队首。
    private var waiters: [(id: UUID, priority: Int,
                            continuation: CheckedContinuation<Bool, Never>)] = []
    var waiterCount: Int {
        lock.lock(); defer { lock.unlock() }
        return waiters.count
    }

    init(value: Int = 1) {
        available = value
    }

    func acquire(priority: Int = 0) async {
        _ = await acquire(timeout: nil, priority: priority)
    }

    /// 有界等待(1.27):timeout 内没拿到许可返回 false 并把
    /// 自己从队列摘除——旧版无界排队,持门操作一旦卡死,
    /// 后面所有操作(含连接开会话)永久挂起。返回 true 才
    /// 持有许可,调用方必须 release;false 时绝不能 release。
    func acquire(timeout: TimeInterval?, priority: Int = 0) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if available > 0 {
                available -= 1
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            waiters.append((id: id, priority: priority, continuation: continuation))
            lock.unlock()
            if let timeout {
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    if let index = self.waiters.firstIndex(where: { $0.id == id }) {
                        let waiter = self.waiters.remove(at: index)
                        self.lock.unlock()
                        waiter.continuation.resume(returning: false)
                    } else {
                        self.lock.unlock() // 已被 release 唤醒
                    }
                }
            }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            available += 1
            lock.unlock()
        } else {
            // 最高优先级优先,同级 FIFO(下标最小者)
            var best = 0
            for i in waiters.indices where waiters[i].priority > waiters[best].priority {
                best = i
            }
            let next = waiters.remove(at: best)
            lock.unlock()
            next.continuation.resume(returning: true)
        }
    }
}

final class PTPIPClient {
    /// 所有命令通道操作共用一把门(performOperation / downloadObject / openSession)
    private let operationGate = AsyncSemaphore(value: 1)
    private var command: PTPByteStream?
    private var sshTunnel: SSHTunnel?
    private var event: PTPByteStream?
    private var transactionID: UInt32 = 0
    private(set) var cameraName = ""
    var onLog: ((String) -> Void)?
    /// 连接建立后意外断开时回调一次(参数为来源说明,供日志)。
    /// 命令通道 / 事件通道任一先断都触发;主动 disconnect() 不触发。
    var onDisconnect: ((String) -> Void)?
    /// 相机事件回调(事件码, 参数):ObjectAdded=0x4002 参数为新对象句柄,
    /// 边拍边传靠它即时发现新照片;ObjectRemoved=0x4003。
    var onCameraEvent: ((UInt16, [UInt32]) -> Void)?
    private let disconnectLock = NSLock()
    private var intentionalDisconnect = false
    private var disconnectNotified = false
    /// 事件通道探活(ProbeRequest/ProbeResponse)任务与状态。
    /// 探活只走事件通道,绝不占用命令通道,因此不可能与 GetObject 等
    /// 传输操作在串行门上相撞——旧版用命令通道 GetDeviceInfo 做心跳,
    /// 传输时要么排队等门、要么在传输后抢门且失败即误判定线。
    private var probeTask: Task<Void, Never>?
    private let probeLock = NSLock()
    private var probeAwaitingSince: Date?
    private var probeEverAnswered = false
    private var probeMissedRounds = 0
    /// 事件日志节流(1.14):同码+同参数只记首次,其后计数,
    /// 满 10 秒或出现不同事件时汇总一行。0xC203 在索尼遥控
    /// 模式下高频到达,不节流会把诊断日志刷满。仅事件监听
    /// 任务单线程访问。
    private var eventLogLastKey = ""
    private var eventLogLastAt = Date.distantPast
    private var eventLogSuppressed = 0
    /// 索尼 SDIO 序列开关:管理器按所选品牌设置;GetDeviceInfo 后按
    /// 厂家名再校正(选错品牌时:索尼机身自动启用、尼康机身自动停用,
    /// 避免把索尼厂商码发给尼康)。尼康路径完全不走 SDIO。
    var sonySDIOEnabled = false
    /// 索尼边拍边传遥控模式(1.13):true 时全程不发
    /// SDIO_SetContentsTransferMode——内容传输模式会锁相机屏
    /// (「正在导入…」)无法拍摄。只做 SDIO 认证,留在遥控拍摄
    /// 模式,靠事件 0xC201/0xC206 + 属性 0xD215 轮询发现新图,
    /// 从内存对象句柄(0xFFFFC001 起)下载。管理器按边拍边传
    /// 开关设置;普通连接/列图仍走内容传输,不受影响。
    var sonyRemoteTetherMode = false
    private var sonyAuthenticated = false
    private var sonyContentsTransferEnabled = false
    /// 索尼静态影像保存目的地 0xD222 当前值(1.16):
    /// 0x0010 = 仅相机(只写卡,0xD215 永不变,边拍内存通道
    /// 无新图——A7M5 真机根因)、0x0001 = 仅目的地、
    /// 0x0011 = 目的地+相机(卡+内存双写,边拍正解)。
    private(set) var sonySaveDestination: UInt16?
    /// 1.22:最近一次 0xD215 原始值(ready 位 0x8000 + 数量)。
    /// 管理器据此决定是否允许内存 GetObject——未 ready 绝不直探
    /// 句柄(A7M5 真机:未 ready 直探 GetObjectInfo/GetObject
    /// 均回 0xA106)。
    private(set) var sonyLastD215Value: UInt16?
    /// PositionKey 未声明日志只打一次(防每次激活刷屏)
    private var sonyPositionKeyAttempted = false
    /// D2xx 属性全量诊断 dump 每连接只打一次(边拍激活时;
    /// 兜底复核 ensureSonySaveDestinationBoth 不重复刷屏)。
    /// D215 永不 ready 且 D25A=1/D222=0x0011 已确认,靠这份
    /// dump 找未知的使能/传输尺寸属性(如 SaveImageSize 类)。
    private var sonyPropDumpDone = false
    /// 遥控边拍兜底卡内检查的文件夹缓存(句柄 → 文件夹名),
    /// 避免每轮轮询对根目录对象逐个 GetObjectInfo。
    private var sonyRemoteFolderNames: [UInt32: String] = [:]
    private var sonyRemoteRootFileHandles: Set<UInt32> = []
    var sonyContentsTransferIsEnabled: Bool { sonyContentsTransferEnabled }
    var sonySaveDestinationIsBoth: Bool { sonySaveDestination == 0x0011 }
    private var sonyPriorityModeAttempted = false
    private var sonyDeviceProperties: [UInt16] = []
    private(set) var operationsSupported: [UInt16] = []
    private var sonyDevicePropertiesKnown = false
    private var sonySessionViaSDIO = false
    /// 识别到的索尼机型档案(世代决定序列顺序与指引;未知按主流处理)
    private(set) var sonyProfile: SonyModelProfile = .unknown
    private var sonyProfileKnown = false
    /// 索尼缩略图兜底缓存(handle+文件名+大小→提取的 JPEG),封顶淘汰一半
    private var sonyThumbCache: [String: Data] = [:]
    /// 已确认 GetThumb 不可用/提取不到 JPEG 的扩展名(同类直接走兜底)
    private var sonyGetThumbFailedExts: Set<String> = []
    /// 本会话已确认标准 GetPartialObject(0x101B)不可用(build 30:
    /// A7M5 全文件回 0x2009 InvalidObjectHandle)。记住后导入/缩略图
    /// 不再逐张试错往返,导入直走 GetObject;新连接新 client 自动重置。
    private var sonyPartialObjectUnavailable = false
    /// 本会话已确认 SDIO_GetPartialLargeObject 不支持(0x2005)
    private var sonySDIOPartialUnavailable = false
    /// 1.27 尼康分块上限(本会话自适应):4MB 起步,连续成功
    /// 升 8MB;被相机以响应码拒绝则减半并记住上限,后续文件
    /// 不再试错。索尼不走此路径(保持 1MB,见 downloadObjectChunked)。
    private var nikonChunkCeiling: UInt32 = 8 * 1024 * 1024

    /// 固定 GUID:相机可能用它识别「已配对的设备」,保持不变有助于重连稳定
    private let clientGUID: [UInt8] = [
        0x5A, 0x54, 0x52, 0x41, 0x4E, 0x53, 0x46, 0x45,
        0x52, 0x2D, 0x49, 0x4F, 0x53, 0x2D, 0x76, 0x31
    ] // "ZTRANSFER-IOS-v1"
    private let clientName = "Z Transfer iOS"

    private func log(_ message: String) { onLog?(message) }

    // MARK: 连接与握手

    func connect(host: String, port: UInt16 = 15740, tcpTimeout: TimeInterval = 8) async throws {
        let connectStarted = Date()
        log("[无线] 连接命令通道 \(host):\(port)…")
        let cmd = TCPConnection(host: host, port: port)
        cmd.onDisconnect = { [weak self] in
            self?.notifyUnexpectedDisconnect(source: "命令通道已断开")
        }
        try await cmd.connect(timeout: tcpTimeout)
        command = cmd
        log("[计时] TCP 命令通道 \(Int(Date().timeIntervalSince(connectStarted) * 1000))ms,发送 InitCommandRequest…")

        // InitCommandRequest:GUID(16) + 友好名(UTF-16LE,NUL 结尾) + 协议版本(0x00010000)
        var payload = ByteWriter()
        payload.bytes(clientGUID)
        for unit in clientName.utf16 { payload.u16(unit) }
        payload.u16(0)
        payload.u32(0x0001_0000)
        try await sendPacket(cmd, type: .initCommandRequest, payload: payload.data)

        let ack = try await readPacket(cmd, context: "InitCommandAck", timeout: 6)
        if ack.type == .initFail {
            var r = ByteReader(data: ack.payload)
            let reason = (try? r.u32()) ?? 0
            throw PTPIPError.initFailed(reasonCode: reason)
        }
        guard ack.type == .initCommandAck else {
            throw PTPIPError.unexpectedPacket(type: ack.type.rawValue, context: "等待 InitCommandAck")
        }
        var reader = ByteReader(data: ack.payload)
        let connectionNumber = try reader.u32()
        try reader.skip(16) // 相机 GUID
        // 相机友好名:UTF-16LE,NUL 结尾(无长度前缀,读到 NUL 或版本字段前)
        var nameUnits: [UInt16] = []
        while reader.remaining > 4 {
            let u = try reader.u16()
            if u == 0 { break }
            nameUnits.append(u)
        }
        cameraName = String(decoding: nameUnits, as: UTF16.self)
        log("[无线] InitCommandAck:连接号=\(connectionNumber),相机名=\(cameraName.isEmpty ? "(空)" : cameraName)")

        // 事件连接
        log("[无线] 连接事件通道…")
        let evt = TCPConnection(host: host, port: port)
        evt.onDisconnect = { [weak self] in
            self?.notifyUnexpectedDisconnect(source: "事件通道已断开")
        }
        try await evt.connect(timeout: tcpTimeout)
        event = evt
        var eventPayload = ByteWriter()
        eventPayload.u32(connectionNumber)
        try await sendPacket(evt, type: .initEventRequest, payload: eventPayload.data)
        let eventAck = try await readPacket(evt, context: "InitEventAck", timeout: 6)
        guard eventAck.type == .initEventAck else {
            throw PTPIPError.unexpectedPacket(type: eventAck.type.rawValue, context: "等待 InitEventAck")
        }
        log("[计时] PTP/IP 双通道握手完成,合计 \(Int(Date().timeIntervalSince(connectStarted) * 1000))ms")
        startEventListener()
    }


    /// 索尼访问认证:SSH 隧道到相机 22,双通道 direct-tcpip 到 localhost:15740
    func connectViaSSH(host: String, username: String, password: String,
                       fingerprint: String, timeout: TimeInterval = 10) async throws {
        let connectStarted = Date()
        log("[SSH] 建立隧道 \(host):22(指纹核对通过后才发密码)…")
        let tunnel = SSHTunnel(host: host, username: username, password: password,
                               expectedFingerprint: fingerprint,
                               onLog: { [weak self] m in self?.log(m) })
        try await tunnel.connect(timeout: timeout)
        sshTunnel = tunnel
        log("[计时] SSH 隧道建立 \(Int(Date().timeIntervalSince(connectStarted) * 1000))ms,打开命令通道…")
        let cmd = try await tunnel.openChannel(host: "localhost", port: 15740, timeout: 6)
        cmd.onDisconnect = { [weak self] in
            self?.notifyUnexpectedDisconnect(source: "SSH 命令通道已断开")
        }
        command = cmd
        var payload = ByteWriter()
        payload.bytes(clientGUID)
        for unit in clientName.utf16 { payload.u16(unit) }
        payload.u16(0)
        payload.u32(0x0001_0000)
        try await sendPacket(cmd, type: .initCommandRequest, payload: payload.data)
        let ack = try await readPacket(cmd, context: "InitCommandAck(SSH)", timeout: 8)
        if ack.type == .initFail {
            var r = ByteReader(data: ack.payload)
            throw PTPIPError.initFailed(reasonCode: (try? r.u32()) ?? 0)
        }
        guard ack.type == .initCommandAck else {
            throw PTPIPError.unexpectedPacket(type: ack.type.rawValue, context: "等待 InitCommandAck(SSH)")
        }
        var reader = ByteReader(data: ack.payload)
        let connectionNumber = try reader.u32()
        try reader.skip(16)
        var nameUnits: [UInt16] = []
        while reader.remaining > 4 {
            let u = try reader.u16()
            if u == 0 { break }
            nameUnits.append(u)
        }
        cameraName = String(decoding: nameUnits, as: UTF16.self)
        log("[SSH] InitCommandAck:连接号=\(connectionNumber),相机名=\(cameraName)")
        let evt = try await tunnel.openChannel(host: "localhost", port: 15740, timeout: 6)
        evt.onDisconnect = { [weak self] in
            self?.notifyUnexpectedDisconnect(source: "SSH 事件通道已断开")
        }
        event = evt
        var eventPayload = ByteWriter()
        eventPayload.u32(connectionNumber)
        try await sendPacket(evt, type: .initEventRequest, payload: eventPayload.data)
        let eventAck = try await readPacket(evt, context: "InitEventAck(SSH)", timeout: 8)
        guard eventAck.type == .initEventAck else {
            throw PTPIPError.unexpectedPacket(type: eventAck.type.rawValue, context: "等待 InitEventAck(SSH)")
        }
        log("[计时] SSH+PTP/IP 双通道握手完成,合计 \(Int(Date().timeIntervalSince(connectStarted) * 1000))ms")
        startEventListener()
    }

    /// 1.33 传输卡死看门狗:长时间无字节进度时主动掐断
    /// 双通道,按意外断开通知上层——导入循环随即自动重连
    /// 并从断点续传,不用用户手动重连相机 Wi-Fi。
    func forceCloseForStall() {
        log("[无线] 传输长时间无进度,主动掐断连接触发自动重连续传")
        command?.cancel(intentional: false)
        event?.cancel(intentional: false)
        sshTunnel?.disconnect()
        notifyUnexpectedDisconnect(source: "传输卡死看门狗掐断")
    }

    func disconnect() {
        probeTask?.cancel()
        probeTask = nil
        disconnectLock.lock()
        intentionalDisconnect = true
        disconnectLock.unlock()
        command?.cancel(intentional: true)
        event?.cancel(intentional: true)
        sshTunnel?.disconnect()
        sshTunnel = nil
        command = nil
        event = nil
        sonyAuthenticated = false
        sonyContentsTransferEnabled = false
        sonySaveDestination = nil
        sonyLastD215Value = nil
        sonyD215LastLoggedValue = nil
        sonyPositionKeyAttempted = false
        sonyPropDumpDone = false
        sonyRemoteFolderNames = [:]
        sonyRemoteRootFileHandles = []
        sonyPriorityModeAttempted = false
        sonyDevicePropertiesKnown = false
        sonySessionViaSDIO = false
        sonyProfileKnown = false
        sonyRemoteTetherMode = false
        log("[无线] 已断开")
    }

    /// 意外断开只通知一次;主动 disconnect() 之后一律不通知
    private func notifyUnexpectedDisconnect(source: String) {
        disconnectLock.lock()
        let shouldNotify = !intentionalDisconnect && !disconnectNotified
        if shouldNotify { disconnectNotified = true }
        let callback = onDisconnect
        disconnectLock.unlock()
        guard shouldNotify else { return }
        log("[无线] \(source)(可能是相机息屏关闭了 Wi-Fi)")
        callback?(source)
    }

    private func startEventListener() {
        guard let event else { return }
        Task { [weak self] in
            while true {
                do {
                    guard let self else { return }
                    // 事件通道平时没数据,超时放宽到一天,避免空闲被自己掐断误报
                    let packet = try await self.readPacket(event, context: "事件通道", timeout: 86_400)
                    switch packet.type {
                    case .probeRequest:
                        // ★ 关键修复:CIPA DC-005 规定收到 ProbeRequest 必须
                        // 立即在事件通道回 ProbeResponse;不回,相机有权在
                        // 约 10 秒后关闭整个 PTP/IP 会话乃至 Wi-Fi 热点。
                        // 旧版只打日志不回复,是「待机设为无限仍断连/关 Wi-Fi」
                        // 的首要嫌疑。回复不经命令门,传输中也照常进行。
                        try await self.sendPacket(event, type: .probeResponse, payload: Data())
                    case .probeResponse:
                        self.noteProbeAnswered()
                    case .event:
                        if packet.payload.count >= 2 {
                            var r = ByteReader(data: packet.payload)
                            let code = (try? r.u16()) ?? 0
                            _ = try? r.u32() // transactionID
                            var params: [UInt32] = []
                            while r.remaining >= 4, let v = try? r.u32() {
                                params.append(v)
                            }
                            self.logCameraEvent(code: code, params: params)
                            self.onCameraEvent?(code, params)
                        }
                    default:
                        self.log("[无线] 事件通道收到包类型 \(packet.type.rawValue)")
                    }
                } catch {
                    self?.log("[无线] 事件通道结束:\(error.localizedDescription)")
                    // 事件通道先死也算意外断开(主动 disconnect 时内部会抑制)
                    self?.notifyUnexpectedDisconnect(source: "事件通道结束")
                    return
                }
            }
        }
        startProbeKeepalive(event: event)
    }

    /// 事件码命名(1.14):标准码通用;0xC2xx 为索尼 SDIE_*
    /// (libgphoto2 PTP_EC_Sony_* / 索尼 SDIO 规范)。已核实:
    /// 0xC201 SDIE_ObjectAdded、0xC202 SDIE_ObjectRemoved、
    /// 0xC203 SDIE_DevicePropChanged(参数 0 = 泛型属性变化,
    /// 不带属性码,遥控模式下高频)、0xC206 SDIE_CapturedEvent
    /// (拍摄完成)、0xC20D SDIE_ContentsTransferEvent。
    /// 厂商码只在索尼会话命名,尼康 0xC1xx 是另一套,不套用。
    private func cameraEventName(_ code: UInt16) -> String {
        switch code {
        case 0x4002: return "ObjectAdded"
        case 0x4003: return "ObjectRemoved"
        case 0x4006: return "DevicePropChanged"
        case 0x400D: return "CaptureComplete"
        default: break
        }
        guard sonySDIOEnabled else { return "厂商事件" }
        switch code {
        case 0xC201: return "SDIE_ObjectAdded"
        case 0xC202: return "SDIE_ObjectRemoved"
        case 0xC203: return "SDIE_DevicePropChanged"
        case 0xC205: return "SDIE_DateTimeSettingResult"
        case 0xC206: return "SDIE_CapturedEvent"
        case 0xC20D: return "SDIE_ContentsTransferEvent"
        case 0xC20F: return "SDIE_DisplayListChangedEvent"
        case 0xC223: return "SDIE_AFStatus"
        default: return "SDIE_未知"
        }
    }

    /// 事件日志(节流):同码+同参数 10 秒内只记首次,被压的
    /// 条数在下次放行时汇总。回调不受节流影响,管理器另行
    /// 对 0xC203 触发轮询做合并。
    private func logCameraEvent(code: UInt16, params: [UInt32]) {
        let key = "\(code)|" + params.map { String($0) }.joined(separator: ",")
        let now = Date()
        if key == eventLogLastKey, now.timeIntervalSince(eventLogLastAt) < 10 {
            eventLogSuppressed += 1
            return
        }
        let suppressed = eventLogSuppressed
        eventLogSuppressed = 0
        eventLogLastKey = key
        eventLogLastAt = now
        var text = String(format: "[无线] 相机事件:0x%04X %@", code, cameraEventName(code))
        if !params.isEmpty {
            text += " 参数=" + params.map { String(format: "0x%08X", $0) }.joined(separator: ",")
        }
        if suppressed > 0 {
            text += "(此前同事件已节流 \(suppressed) 条)"
        }
        log(text)
    }

    /// 每 8 秒在事件通道发一次 ProbeRequest 探活(不占命令通道,
    /// 传输期间照常,不与下载相撞)。只有「曾经回过、后来连续 2 轮
    /// 不回」才判定线,避免个别机身不回探活时误杀正常连接;
    /// 真断线仍由 TCP 断开回调兜底。
    private func startProbeKeepalive(event: PTPByteStream) {
        probeTask?.cancel()
        probeLock.lock()
        probeAwaitingSince = nil
        probeEverAnswered = false
        probeMissedRounds = 0
        probeLock.unlock()
        probeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                if Task.isCancelled { return }
                guard let self else { return }
                self.probeLock.lock()
                let awaiting = self.probeAwaitingSince
                let everAnswered = self.probeEverAnswered
                if let awaiting, Date().timeIntervalSince(awaiting) > 7 {
                    self.probeMissedRounds += 1
                } else if awaiting != nil {
                    // 上一轮还在等且未超时:本轮不重复发
                    self.probeLock.unlock()
                    continue
                }
                let missed = self.probeMissedRounds
                self.probeAwaitingSince = Date()
                self.probeLock.unlock()
                if everAnswered, missed >= 2 {
                    self.log("[无线] 事件通道探活连续 \(missed) 轮无回复,判定连接已断开")
                    self.notifyUnexpectedDisconnect(source: "探活无回复")
                    return
                }
                do {
                    try await self.sendPacket(event, type: .probeRequest, payload: Data())
                } catch {
                    if Task.isCancelled { return }
                    self.log("[无线] 探活发送失败:\(error.localizedDescription)")
                    self.notifyUnexpectedDisconnect(source: "探活发送失败")
                    return
                }
            }
        }
    }

    private func noteProbeAnswered() {
        probeLock.lock()
        let first = !probeEverAnswered
        probeEverAnswered = true
        probeAwaitingSince = nil
        probeMissedRounds = 0
        probeLock.unlock()
        if first { log("[无线] 事件通道探活正常(相机已回复 ProbeResponse)") }
    }

    // MARK: 包收发

    private func sendPacket(_ conn: PTPByteStream, type: PTPIPPacketType, payload: Data) async throws {
        var header = ByteWriter()
        header.u32(UInt32(clamping: 8 + payload.count))
        header.u32(type.rawValue)
        try await conn.send(header.data + payload)
    }

    private func readPacketHeader(_ conn: PTPByteStream, timeout: TimeInterval,
                                  maxLength: UInt32 = 32 * 1024 * 1024) async throws -> (length: Int, type: PTPIPPacketType) {
        let header = try await conn.receiveExact(8, timeout: timeout)
        var r = ByteReader(data: header)
        let length = try r.u32()
        let typeRaw = try r.u32()
        guard length >= 8, length <= maxLength else {
            throw PTPIPError.malformedData("包长度异常:\(length)")
        }
        guard let type = PTPIPPacketType(rawValue: typeRaw) else {
            throw PTPIPError.unexpectedPacket(type: typeRaw, context: "未知包类型")
        }
        return (Int(length), type)
    }

    private func readPacket(_ conn: PTPByteStream, context: String, timeout: TimeInterval = 30) async throws -> (type: PTPIPPacketType, payload: Data) {
        let (length, type) = try await readPacketHeader(conn, timeout: timeout)
        let payload = try await conn.receiveExact(length - 8, timeout: timeout)
        return (type, payload)
    }

    // MARK: PTP 操作

    /// 执行一个带数据流入(Get 类)或无数据阶段的操作,返回数据阶段内容。
    /// 数据量小的操作用这个;大文件下载用 downloadObject 流式写盘。
    /// 经 operationGate 串行化:与列文件 / 缩略图 / 下载互不交错。
    /// timeout 是整个操作的时限(不是单个包)。
    /// quiet=true 时不打逐操作日志(心跳、批量列文件用,避免刷屏);错误照常抛出。
    /// outData 非 nil 时为数据流出操作(DataPhaseInfo=2):发完
    /// OperationRequest 后依次发 StartData(tid+总长 u64)与
    /// EndData(tid+数据),再读响应。索尼 SDIO_SetExtDevicePropValue 用。
    @discardableResult
    func performOperation(_ op: PTPOperation, parameters: [UInt32] = [], timeout: TimeInterval = 20, quiet: Bool = false, outData: Data? = nil, priority: Int = 0, onDataProgress: ((Int) -> Void)? = nil) async throws -> Data {
        // 等门有界:排在长下载后可以等,但不能无界挂死。
        // 下载传 priority>0 插队到扫描/缩略图队列前(导入准备
        // 延迟主因之一:旧版 FIFO 要等整队低优先操作)。
        let gateWaitStarted = Date()
        let queuedAhead = operationGate.waiterCount
        // 低优先(扫描/缩略图)被下载插队时等门时限放宽:
        // 长导入期间它们本就暂停,等导入结束再跑即可,绝不能
        // 45 秒等门超时被误判失败/漏扫一个对象。持门操作自带
        // 包级超时,门不会被永久占住。
        let gateTimeout = priority > 0 ? timeout + 30 : max(timeout + 30, 600)
        guard await operationGate.acquire(timeout: gateTimeout, priority: priority) else {
            throw PTPIPError.timeout(
                "操作 0x\(String(op.rawValue, radix: 16)) 等待命令通道超过 \(Int(gateTimeout)) 秒")
        }
        let gateWaitMs = Int(Date().timeIntervalSince(gateWaitStarted) * 1000)
        if gateWaitMs > 300 {
            log(String(format: "[计时] 命令门等待 %dms op=0x%04X 优先级=%d 入队时前方等待者=%d", gateWaitMs, op.rawValue, priority, queuedAhead))
        }
        do {
            let data = try await performOperationLocked(op, parameters: parameters, timeout: timeout, quiet: quiet, outData: outData, onDataProgress: onDataProgress)
            operationGate.release()
            return data
        } catch {
            operationGate.release()
            throw error
        }
    }

    private func performOperationLocked(_ op: PTPOperation, parameters: [UInt32], timeout: TimeInterval, quiet: Bool, outData: Data? = nil, onDataProgress: ((Int) -> Void)? = nil) async throws -> Data {
        guard let command else { throw PTPIPError.closed }
        let deadline = Date().addingTimeInterval(timeout)
        transactionID += 1
        let tid = transactionID
        if !quiet {
            log(String(format: "[无线] → 操作 0x%04X tid=%u 参数=%@", op.rawValue, tid,
                       parameters.map { String(format: "0x%08X", $0) }.joined(separator: ",")))
        }

        var payload = ByteWriter()
        payload.u32(outData == nil ? 1 : 2) // DataPhaseInfo:1=无数据/流入,2=流出
        payload.u16(op.rawValue)
        payload.u32(tid)
        for p in parameters { payload.u32(p) }
        try await sendPacket(command, type: .operationRequest, payload: payload.data)

        if let outData {
            var start = ByteWriter()
            start.u32(tid)
            start.u64(UInt64(outData.count))
            try await sendPacket(command, type: .startData, payload: start.data)
            var end = ByteWriter()
            end.u32(tid)
            end.bytes([UInt8](outData))
            try await sendPacket(command, type: .endData, payload: end.data)
            if !quiet { log("[无线] 已发送数据阶段 \(outData.count) 字节") }
        }

        var dataPhase = Data()
        while true {
            if Task.isCancelled {
                command.cancel(intentional: false)
                throw CancellationError()
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw PTPIPError.timeout("操作 0x\(String(op.rawValue, radix: 16)) 超过 \(Int(timeout)) 秒未完成")
            }
            let packet = try await readPacket(command, context: "操作 0x\(String(op.rawValue, radix: 16))", timeout: remaining)
            switch packet.type {
            case .startData:
                var r = ByteReader(data: packet.payload)
                _ = try r.u32() // tid
                let total = try r.u64()
                // 按宣告总长预留,避免 4-8MB 数据阶段逐包扩容拷贝
                if total > 0, total <= 64 * 1024 * 1024 {
                    dataPhase.reserveCapacity(Int(total))
                }
                if !quiet { log("[无线] StartData:数据阶段共 \(total) 字节") }
            case .data, .endData:
                // 负载前 4 字节是 tid,其余是数据;小数据操作封顶 64MB 防异常相机撑爆内存
                if packet.payload.count > 4 {
                    dataPhase.append(packet.payload.dropFirst(4))
                    // 数据阶段内即时报进度:首字节一到 UI 就动,
                    // 不等整块(4-8MB)收完才显示传输开始
                    onDataProgress?(dataPhase.count)
                    guard dataPhase.count <= 64 * 1024 * 1024 else {
                        throw PTPIPError.malformedData("数据阶段超过 64MB 上限(操作 0x\(String(op.rawValue, radix: 16)))")
                    }
                }
            case .operationResponse:
                var r = ByteReader(data: packet.payload)
                let code = try r.u16()
                let respTid = try r.u32()
                if !quiet {
                    log(String(format: "[无线] ← 响应码 0x%04X(%@) tid=%u,数据 %ld 字节",
                               code, PTPIPError.responseName(code), respTid, dataPhase.count))
                }
                guard code == 0x2001 else {
                    throw PTPIPError.responseError(code: code, operation: String(format: "0x%04X", op.rawValue))
                }
                return dataPhase
            case .initFail:
                var r = ByteReader(data: packet.payload)
                throw PTPIPError.initFailed(reasonCode: (try? r.u32()) ?? 0)
            default:
                throw PTPIPError.unexpectedPacket(type: packet.type.rawValue, context: "操作响应阶段")
            }
        }
    }

    func openSession() async throws {
        guard await operationGate.acquire(timeout: 20) else {
            throw PTPIPError.timeout("开会话等待命令通道超过 20 秒")
        }
        do {
            try await openSessionLocked()
            operationGate.release()
        } catch {
            operationGate.release()
            throw error
        }
        // SDIO_OpenSession 成功后紧接着认证三阶段+内容传输模式,
        // 与参考序列保持连续(中间不插 GetDeviceInfo)。失败先不
        // 抛:getDeviceInfo/GetStorageIDs 还会重试并如实报错。
        // 标准 OpenSession 兜底时不在此认证——等 GetDeviceInfo
        // 厂家名确认是索尼再说,防误发尼康。
        if sonySDIOEnabled, sonySessionViaSDIO, !sonyAuthenticated {
            do {
                if sonyRemoteTetherMode {
                    try await prepareSonyRemoteTether()
                } else {
                    try await prepareSonyContentsTransfer()
                }
            } catch {
                log("[索尼SDIO] 开会话后认证准备失败(后续将重试):\(error.localizedDescription)")
            }
        }
    }

    private func openSessionLocked() async throws {
        // 索尼:先 SDIO_OpenSession(0x9210,session=1,FunctionMode
        // 2=REMOTE_AND_CONTENT_TRANSFER,被拒退 1=CONTENT_TRANSFER),
        // 仍被拒才退标准 OpenSession。仅响应码拒绝才退下一档;
        // 超时/断线时协议流已不可信,直接抛错不叠加发送。
        // 尼康(sonySDIOEnabled=false)走原标准路径,不变。
        // 品牌隔离防线:相机名指向尼康时无条件停用 SDIO,
        // 绝不把索尼厂商码发给尼康(上次索尼型号缓存也不算数)。
        if CameraBrand.inferred(model: cameraName) == .nikon {
            if sonySDIOEnabled {
                log("[索尼SDIO] 相机名\(cameraName)为尼康,停用 SDIO,走标准 OpenSession")
            }
            sonySDIOEnabled = false
            sonyRemoteTetherMode = false
        }
        if sonySDIOEnabled {
            // 开会话前先按 InitCommandAck 相机名/上次连接型号定世代:
            // 早期机型可能没有 SDIO_OpenSession,先标准会话,认证留到
            // GetDeviceInfo 确认厂家名后再走(失败再退 SDIO 序列)。
            if !sonyProfileKnown {
                let stored = UserDefaults.standard.string(forKey: "sonyLastModelRaw")
                if let detected = SonyModelProfile.detect(rawModel: cameraName)
                    ?? SonyModelProfile.detect(rawModel: stored) {
                    sonyProfile = detected
                    sonyProfileKnown = true
                    log("[索尼SDIO] 机型识别:\(detected.displayName)(\(detected.code),\(detected.generation.label))")
                }
            }
            if sonyProfileKnown, !sonyProfile.generation.prefersSDIOOpenSession {
                log("[索尼SDIO] 早期机型:先标准 OpenSession,不先发 SDIO_OpenSession")
                try await openSessionRawLocked(
                    op: .openSession, parameters: [1],
                    label: "[无线] OpenSession(session=1,早期索尼)")
                return
            }
            for mode: UInt32 in [2, 1] {
                do {
                    try await openSessionRawLocked(
                        op: .sonySDIOOpenSession, parameters: [1, mode],
                        label: "[索尼SDIO] SDIO_OpenSession(session=1,FunctionMode=\(mode))")
                    sonySessionViaSDIO = true
                    return
                } catch let error as PTPIPError {
                    guard case .responseError(let code, _) = error else { throw error }
                    log(String(format: "[索尼SDIO] SDIO_OpenSession FunctionMode=%u 被拒(0x%04X %@),退下一档",
                               mode, code, PTPIPError.responseName(code)))
                }
            }
            log("[索尼SDIO] SDIO_OpenSession 均被拒,退标准 OpenSession(后续仍尝试 SDIO 认证)")
        }
        try await openSessionRawLocked(
            op: .openSession, parameters: [1],
            label: "[无线] OpenSession(session=1)")
    }

    /// 开会话原始发送:transaction ID 按规范为 0;容忍响应前的数据
    /// 阶段包(StartData/Data/EndData 直接消费丢弃,防协议流错位)。
    private func openSessionRawLocked(op: PTPOperation, parameters: [UInt32], label: String) async throws {
        guard let command else { throw PTPIPError.closed }
        log("[无线] → \(label)")
        var payload = ByteWriter()
        payload.u32(1)
        payload.u16(op.rawValue)
        payload.u32(0) // tid = 0
        for p in parameters { payload.u32(p) }
        try await sendPacket(command, type: .operationRequest, payload: payload.data)
        let deadline = Date().addingTimeInterval(15)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw PTPIPError.timeout("\(label) 超过 15 秒未完成") }
            let packet = try await readPacket(command, context: label, timeout: remaining)
            switch packet.type {
            case .startData, .data, .endData:
                continue // 消费数据阶段,等 OperationResponse
            case .operationResponse:
                var r = ByteReader(data: packet.payload)
                let code = try r.u16()
                log(String(format: "[无线] ← %@ 响应码 0x%04X(%@)", label, code, PTPIPError.responseName(code)))
                // 0x201E SessionAlreadyOpen 视为可用(重连场景)
                guard code == 0x2001 || code == 0x201E else {
                    throw PTPIPError.responseError(code: code, operation: label)
                }
                transactionID = 0
                return
            case .initFail:
                var r = ByteReader(data: packet.payload)
                throw PTPIPError.initFailed(reasonCode: (try? r.u32()) ?? 0)
            default:
                throw PTPIPError.unexpectedPacket(type: packet.type.rawValue, context: label)
            }
        }
    }

    // MARK: - 索尼 SDIO 认证 + 内容传输模式
    //
    // 背景:A7M4 无线下 GetDeviceInfo 正常但 GetStorageIDs 返回
    // 0x2013 StoreNotAvailable——索尼 PC远程 会话默认不开放卡内
    // 容,必须先走 SDIO 认证三阶段并开启内容传输模式:
    //   SDIO_Connect(1,0,0) → SDIO_Connect(2,0,0)
    //   → SDIO_GetExtDeviceInfo(0x012C=3.00,1;被拒重跑阶段1/2
    //     后改 0x00C8=2.00,1)
    //   → SDIO_Connect(3,0,0)
    //   → (可选)PriorityMode 0xD25A=1
    //   → SDIO_SetContentsTransferMode(2=HOST,1=ENABLE,0)
    // Connect/GetExtDeviceInfo 有相机→主机数据阶段(uint64/扩展
    // 设备信息),performOperation 已完整消费。每步打 [索尼SDIO]
    // 日志含响应码,真机一次即可定位卡在哪一步。

    /// 执行一步 SDIO 操作并打日志(成功码恒 0x2001,失败带码)。
    @discardableResult
    private func sonyStep(_ name: String, op: PTPOperation,
                          parameters: [UInt32], outData: Data? = nil) async throws -> Data {
        let stepStarted = Date()
        do {
            let data = try await performOperation(
                op, parameters: parameters, timeout: 15, quiet: true, outData: outData)
            log("[索尼SDIO] \(name) ← 0x2001(OK),数据 \(data.count) 字节,\(Int(Date().timeIntervalSince(stepStarted) * 1000))ms")
            return data
        } catch let error as PTPIPError {
            if case .responseError(let code, _) = error {
                log(String(format: "[索尼SDIO] %@ ← 0x%04X(%@)", name, code, PTPIPError.responseName(code)))
            } else {
                log("[索尼SDIO] \(name) 失败:\(error.localizedDescription)")
            }
            throw error
        }
    }

    private func sonyAuthenticate() async throws {
        // 协议版本顺序按世代:早期先 2.00,其余先 3.00;被拒则
        // 重跑阶段 1/2 后换另一版本。Connect/GetExtDeviceInfo 的
        // 数据阶段由 performOperation 完整消费。
        let versions = sonyProfile.generation.protocolVersions
        log("[索尼SDIO] 开始认证三阶段(\(sonyProfile.displayName),\(sonyProfile.generation.label),协议顺序 \(versions.map { String(format: "0x%04X", $0) }.joined(separator: "→")))…")
        var lastError: Error?
        for (index, version) in versions.enumerated() {
            do {
                _ = try await sonyStep("SDIO_Connect(phase=1)", op: .sonySDIOConnect, parameters: [1, 0, 0])
                _ = try await sonyStep("SDIO_Connect(phase=2)", op: .sonySDIOConnect, parameters: [2, 0, 0])
                _ = try await sonyStep(
                    String(format: "SDIO_GetExtDeviceInfo(initiatorVersion=0x%04X,flag=1)", version),
                    op: .sonySDIOGetExtDeviceInfo, parameters: [version, 1])
                _ = try await sonyStep("SDIO_Connect(phase=3)", op: .sonySDIOConnect, parameters: [3, 0, 0])
                sonyAuthenticated = true
                log("[索尼SDIO] 认证完成(协议 \(String(format: "0x%04X", version)))")
                return
            } catch let error as PTPIPError {
                lastError = error
                // 仅响应码拒绝才换版本重试;超时/断线协议流已不可信,直接抛
                guard case .responseError = error, index + 1 < versions.count else { throw error }
                log("[索尼SDIO] 本轮认证被拒,换协议版本重跑三阶段…")
            }
        }
        if let lastError { throw lastError }
    }

    /// SDIO_GetAllExtDevicePropInfo(0x9209)轻触:规范要求主机定期
    /// 发送以刷新相机状态;内容传输刚开启、存储卡未就绪时发一次,
    /// 可能推动相机状态机。只记日志,失败不阻断轮询。
    private func sonyPokePropInfo() async {
        do {
            let data = try await sonyStep(
                "SDIO_GetAllExtDevicePropInfo(flagDifference=0,flagOption=1)",
                op: .sonySDIOGetAllExtDevicePropInfo, parameters: [0, 1])
            log("[索尼SDIO] 属性表刷新完成(\(data.count) 字节),继续等存储卡")
        } catch {
            log("[索尼SDIO] 属性表刷新失败(忽略,继续轮询):\(error.localizedDescription)")
        }
    }

    /// 索尼边拍边传遥控模式准备(1.13):只做 SDIO 认证三阶段,
    /// 不发 SDIO_SetContentsTransferMode。相机停留在遥控拍摄
    /// 界面可正常按快门;新图经事件/0xD215 轮询从内存取。
    /// 若此前已开内容传输(普通连接后开边拍边传),先发
    /// (2,0,0) 关闭解锁屏幕;关闭被拒也继续并如实日志。
    func prepareSonyRemoteTether() async throws {
        guard sonySDIOEnabled else { return }
        sonyRemoteTetherMode = true
        if !sonyAuthenticated {
            try await sonyAuthenticate()
        }
        if sonyContentsTransferEnabled {
            do {
                _ = try await sonyStep(
                    "SDIO_SetContentsTransferMode(ContentsSelectType=2,TransferMode=0,Additional=0) 关闭内容传输解锁屏幕",
                    op: .sonySDIOSetContentsTransferMode, parameters: [2, 0, 0])
                sonyContentsTransferEnabled = false
                log("[索尼边拍] 内容传输模式已关闭,相机屏幕解锁,可正常拍摄")
            } catch {
                log("[索尼边拍] 关闭内容传输模式被拒(\(error.localizedDescription));若相机仍锁屏,请断开后先开边拍边传再连接")
            }
        }
        // 1.16 根因修复:保存目的地若为「仅相机」(0x0010),
        // 新图只写卡、不进内存,0xD215 永远 0x0000,事件只有
        // CapturedEvent。遥控边拍前把 0xD222 设为 0x0011
        // (目的地+相机)并回读确认;设不上也不阻断,管理器
        // 还有卡内句柄差分兜底 + 界面菜单指引。
        _ = await ensureSonySaveDestinationBoth()
        log("[索尼边拍] 遥控拍摄模式就绪:未开启内容传输,相机可拍摄;保存目的地 \(PTPIPClient.sonySaveDestinationLabel(sonySaveDestination));等待新图事件/0xD215 轮询+卡内句柄兜底")
    }

    static func sonySaveDestinationLabel(_ value: UInt16?) -> String {
        switch value {
        case 0x0011: return "目的地+相机(0x0011)"
        case 0x0010: return "仅相机(0x0010,只写卡)"
        case 0x0001: return "仅目的地(0x0001,不写卡)"
        case .some(let other):
            return String(format: "未知值 0x%04X", other)
        case .none: return "未知(未读到)"
        }
    }

    /// 1.22 SDIO 属性写编码审计结论:SDIO_SetExtDevicePropValue
    /// (0x9205)参数 = [DevicePropCode, flagOfDevicePropertyOption]
    /// (1=ENABLE 扩展属性),值走数据阶段小端、长度必须等于该
    /// 属性 datatype 大小。旧代码参数 [属性码, 1] 本身正确;
    /// 真正的问题是:(a) D25A 数据阶段写死 1 字节,若机身声明
    /// datatype 为 UINT16 会被拒;(b) 保存目的地已是 0x0011 时
    /// 提前 return,PositionKey 0xD25A 在遥控模式从未发送过,
    /// 内容传输路径又因 DeviceInfo 未声明 D25A 直接跳过——
    /// 主机优先从未开启,内存对象可能因此不暴露(0xD215 永不
    /// ready、句柄直探 0xA106)。以下按属性表声明的 datatype
    /// 编码,并在每次遥控激活时完整走使能序列。
    private func sonySetExtDeviceProp(code: UInt16, value: UInt64,
                                      datatype: UInt16?,
                                      label: String) async throws {
        let size = datatype.flatMap { PTPIPClient.ptpDatatypeSize($0) } ?? 2
        var payload = Data()
        for k in 0..<min(size, 8) {
            payload.append(UInt8((value >> (8 * k)) & 0xFF))
        }
        let hex = payload.map { String(format: "%02X", $0) }
            .joined(separator: " ")
        _ = try await sonyStep(
            "SDIO_SetExtDevicePropValue(\(label) 参数=[0x\(String(format: "%04X", code)), flag=1] 数据=\(hex))",
            op: .sonySDIOSetExtDevicePropValue,
            parameters: [UInt32(code), 1],
            outData: payload)
    }

    /// 全量属性表 SDIO_GetAllExtDevicePropInfo(0x9209,
    /// 参数 [flagOfGetOnlyDifferenceData=0, flagOption=1])。
    /// 使能序列与 D215 轮询共用;失败返回 nil 只记日志。
    private func sonyFetchPropTable() async -> [UInt8]? {
        do {
            let data = try await performOperation(
                .sonySDIOGetAllExtDevicePropInfo, parameters: [0, 1],
                timeout: 10, quiet: true)
            return [UInt8](data)
        } catch {
            log("[索尼边拍] 读取全量属性表失败(忽略):\(error.localizedDescription)")
            return nil
        }
    }

    /// PositionKey/PriorityMode 0xD25A=1(主机优先):声明来源
    /// 以全量属性表为准(DeviceInfo 可能不声明,A7M5 即如此),
    /// DeviceInfo 声明而属性表缺条目时按 UINT8 兜底尝试。
    /// 已是 1 不重复发;未声明只记一次日志。失败不阻断。
    private func sonyEnsurePriorityMode(bytes: [UInt8]?) async {
        let parsed = bytes.flatMap {
            PTPIPClient.parseSonySDIOProperty($0, code: 0xD25A)
        }
        guard let parsed else {
            if sonyDeviceProperties.contains(0xD25A) {
                do {
                    try await sonySetExtDeviceProp(
                        code: 0xD25A, value: 1, datatype: 0x0002,
                        label: "PriorityMode 0xD25A=1 主机优先(DeviceInfo 声明,属性表无条目)")
                } catch {
                    log("[索尼边拍] PriorityMode 设置失败(可选步骤,忽略):\(error.localizedDescription)")
                }
            } else if !sonyPositionKeyAttempted {
                sonyPositionKeyAttempted = true
                log("[索尼SDIO] 机身未声明 PriorityMode/PositionKey(0xD25A,DeviceInfo 与全量属性表均无),跳过可选步骤")
            }
            return
        }
        log("[索尼边拍] PositionKey 0xD25A 已声明:datatype=0x\(String(format: "%04X", parsed.datatype)) getSet=\(parsed.getSet) isEnabled=\(parsed.isEnabled) current=\(parsed.currentValue)")
        guard parsed.currentValue != 1 else {
            log("[索尼边拍] PositionKey 0xD25A 已是 1(主机优先),不重复设置")
            return
        }
        do {
            try await sonySetExtDeviceProp(
                code: 0xD25A, value: 1, datatype: parsed.datatype,
                label: "PositionKey 0xD25A=1 主机优先")
        } catch {
            log("[索尼边拍] PositionKey 设置失败(可选步骤,忽略):\(error.localizedDescription)")
        }
    }

    /// 已知 D2xx 属性名(公开 Camera Remote Command 注册表;
    /// dump 里无名代码即注册表外属性,正是要找的候选——
    /// SaveImageSize/RAW+J 保存影像在注册表里没有代码,
    /// 若机身以扩展属性暴露,只能从无名条目里认)。
    private static let sonyKnownD2xxNames: [UInt16: String] = [
        0xD203: "ImageSize", 0xD207: "OsdImageMode",
        0xD20D: "ShutterSpeed", 0xD20F: "ColorTemperature",
        0xD211: "AspectRatio", 0xD213: "FocusIndication",
        0xD214: "ZoomPosition", 0xD215: "ShootingFileInfo/ObjectInMemory",
        0xD21D: "MovieRecordingState", 0xD21E: "ISO",
        0xD221: "LiveViewStatus", 0xD222: "StillImageSaveDestination",
        0xD223: "DateTimeSetting(字符串型,扫描解析跳过)",
        0xD22C: "FocusArea", 0xD23F: "PictureProfile",
        0xD240: "CreativeStyle", 0xD241: "MovieFileFormat",
        0xD242: "MovieRecordingSetting",
        0xD251: "DeviceOverheatingState", 0xD252: "JpegQuality",
        0xD253: "StillFileFormat", 0xD25A: "PositionKey/PriorityMode",
        0xD25B: "ZoomEnableStatus", 0xD25C: "ZoomScale",
        0xD25D: "ZoomBarInfo", 0xD25E: "ZoomSpeedRange",
        0xD25F: "ZoomSetting", 0xD260: "ZoomTypeStatus",
        0xD26A: "LiveViewImageQuality",
        0xD286: "MovieRecordingFrameRate",
        0xD288: "RawFileCompressionType",
        0xD295: "ContentTransferEnable",
        0xD2C1: "ShutterHalfRelease(S1)",
        0xD2C2: "ShutterRelease(S2)",
        0xD2C8: "MovieRecButtonHold", 0xD2E6: "S1S2Button",
    ]

    private static func sonyDatatypeName(_ datatype: UInt16) -> String {
        switch datatype {
        case 0x0001: return "INT8"
        case 0x0002: return "UINT8"
        case 0x0003: return "INT16"
        case 0x0004: return "UINT16"
        case 0x0005: return "INT32"
        case 0x0006: return "UINT32"
        case 0x0007: return "INT64"
        case 0x0008: return "UINT64"
        case 0xFFFF: return "STR"
        default: return "?"
        }
    }

    /// D2xx 属性全量诊断 dump:对 0xD200–0xD2FF 逐码用既有
    /// parseSonySDIOProperty 扫描全量属性表,命中的逐行打
    /// code/datatype/getSet/isEnabled/default/current/form
    /// (enum 列可选值,range 列 min/max/step)。条目必须完整
    /// 落在表内(entryLength 不超实际字节)才算命中,压低
    /// 把其它属性值里的偶然字节误认成条目的概率;索尼新
    /// 机身 enum 后可能跟第二份枚举表,本解析只读第一份,
    /// 不影响 form 前字段。未出现的代码 = 机身未声明,或
    /// 字符串/数组型被扫描跳过(如 D223)。
    private func sonyDumpD2xxProperties(bytes: [UInt8]) {
        log("[索尼诊断] D2xx 属性全量 dump 开始(属性表 \(bytes.count) 字节,使能序列执行前原始值,每连接一次)——")
        var found: [UInt16] = []
        for raw in 0xD200...0xD2FF {
            let code = UInt16(raw)
            guard let parsed = PTPIPClient.parseSonySDIOProperty(
                bytes, code: code),
                parsed.entryLength <= parsed.entry.count
            else { continue }
            found.append(code)
            let name = PTPIPClient.sonyKnownD2xxNames[code]
                .map { " \($0)" } ?? " (注册表外/未知)"
            let formText: String
            switch parsed.formFlag {
            case 1:
                let r = parsed.rangeValues
                formText = r.count == 3
                    ? "1(range \(r[0])..\(r[1]) step \(r[2]))"
                    : "1(range 不完整)"
            case 2:
                let shown = parsed.enumValues.prefix(24)
                    .map { "\($0)" }.joined(separator: ",")
                let more = parsed.enumValues.count > 24
                    ? ",…共\(parsed.enumValues.count)个" : ""
                formText = "2(enum [\(shown)\(more)])"
            default:
                formText = "0(none)"
            }
            log("[索尼诊断] 0x\(String(format: "%04X", code))\(name)"
                + " datatype=0x\(String(format: "%04X", parsed.datatype))"
                + "(\(PTPIPClient.sonyDatatypeName(parsed.datatype)))"
                + " getSet=\(parsed.getSet) isEnabled=\(parsed.isEnabled)"
                + " default=\(parsed.defaultValue)"
                + " current=\(parsed.currentValue)"
                + "(0x\(String(format: "%04X", UInt32(parsed.currentValue & 0xFFFF))))"
                + " form=\(formText)")
        }
        // 关键代码缺席单独点名,免得在长 dump 里逐个找
        let watchlist: [UInt16] = [0xD215, 0xD221, 0xD222,
                                   0xD25A, 0xD295]
        let missing = watchlist.filter { !found.contains($0) }
        log("[索尼诊断] D2xx dump 结束:共 \(found.count) 个属性"
            + (missing.isEmpty
                ? ",关键代码 D215/D221/D222/D25A/D295 均在表内"
                : ",关键代码缺席:\(missing.map { String(format: "0x%04X", $0) }.joined(separator: ","))"))
    }

    /// SetPostViewEnable 0xD312 / SetLiveViewEnable 0xD313
    /// = ENABLE(2):公开注册表注明「在 Remote Control with
    /// Transfer Mode(FunctionMode=2)下使用 Live View 时必须
    /// 先使能」——本 App 边拍从未发过这两个控制码。若机身
    /// 把内存对象暴露与 postview/liveview 使能挂钩,D215
    /// 永不 ready 的缺口可能在此。经 SDIO_ControlDevice
    /// (0x9207,参数 [控制码, flag=1],数据阶段 UINT16 小端)
    /// 发送;仅属性表中声明了该控制码且当前非 2 时才发,
    /// 失败只记日志不阻断。绝不在 D222 已是 0x0011 的
    /// 提前 return 之后调用(重蹈 D25A 被跳过的覆辙)。
    private func sonyEnablePostAndLiveView(bytes: [UInt8]) async {
        for (code, name) in [(UInt16(0xD312), "SetPostViewEnable"),
                             (UInt16(0xD313), "SetLiveViewEnable")] {
            guard let parsed = PTPIPClient.parseSonySDIOProperty(
                bytes, code: code),
                parsed.entryLength <= parsed.entry.count
            else {
                log("[索尼边拍] \(name) 0x\(String(format: "%04X", code)) 未在属性表中声明,跳过使能")
                continue
            }
            log("[索尼边拍] \(name) 0x\(String(format: "%04X", code)) 已声明:datatype=0x\(String(format: "%04X", parsed.datatype)) getSet=\(parsed.getSet) isEnabled=\(parsed.isEnabled) current=\(parsed.currentValue)")
            guard parsed.currentValue != 2 else {
                log("[索尼边拍] \(name) 已是 ENABLE(2),不重复设置")
                continue
            }
            let size = PTPIPClient.ptpDatatypeSize(parsed.datatype) ?? 2
            var payload = Data()
            for k in 0..<min(size, 8) {
                payload.append(UInt8((UInt64(2) >> (8 * k)) & 0xFF))
            }
            do {
                _ = try await sonyStep(
                    "SDIO_ControlDevice(\(name) 0x\(String(format: "%04X", code))=2 ENABLE 参数=[0x\(String(format: "%04X", code)), flag=1])",
                    op: .sonySDIOControlDevice,
                    parameters: [UInt32(code), 1],
                    outData: payload)
            } catch {
                log("[索尼边拍] \(name) 使能失败(忽略,继续使能序列):\(error.localizedDescription)")
            }
        }
    }

    /// 遥控边拍使能序列(1.22,每次激活/兜底前完整执行):
    /// GetAllExtDevicePropInfo 全量表(首次先 D2xx 全量诊断
    /// dump)→ PositionKey 0xD25A=1(声明才发)→
    /// SetPostViewEnable 0xD312/SetLiveViewEnable 0xD313=2
    /// (声明才发)→ 保存目的地 0xD222=0x0011(已是则不发,
    /// 但不再提前 return 跳过 D25A)→ 回读确认;同时记录
    /// 0xD215 当前原始值。任何失败只记日志+菜单指引,不抛错。
    @discardableResult
    func ensureSonySaveDestinationBoth() async -> UInt16? {
        guard sonySDIOEnabled else { return nil }
        guard let bytes = await sonyFetchPropTable() else {
            return sonySaveDestination
        }
        // 诊断 dump:边拍激活首次拿到全量表时,在任何使能
        // 写入之前打原始值;兜底复核走同一函数靠标志防重复。
        if !sonyPropDumpDone {
            sonyPropDumpDone = true
            sonyDumpD2xxProperties(bytes: bytes)
        }
        if let d215 = PTPIPClient.parseSonySDIOProperty(bytes, code: 0xD215) {
            let value = UInt16(d215.currentValue & 0xFFFF)
            sonyLastD215Value = value
            log("[索尼边拍] 使能序列:0xD215 当前 \(String(format: "0x%04X", value))(ready=\(value & 0x8000 != 0) count=\(value & 0x7FFF))")
        }
        await sonyEnsurePriorityMode(bytes: bytes)
        // PostView/LiveView 使能(D312/D313)必须在下面 D222
        // 「已是 0x0011 提前 return」之前,每次激活完整执行。
        await sonyEnablePostAndLiveView(bytes: bytes)
        guard let parsed = PTPIPClient.parseSonySDIOProperty(
            bytes, code: 0xD222) else {
            log("[索尼边拍] 保存目的地 0xD222 未在属性表中找到(数据 \(bytes.count) 字节),无法自动设置,请在相机菜单手动确认")
            return sonySaveDestination
        }
        let current = UInt16(parsed.currentValue & 0xFFFF)
        sonySaveDestination = current
        let enumText = parsed.enumValues
            .map { String(format: "0x%04X", $0) }
            .joined(separator: ",")
        log("[索尼边拍] 保存目的地 0xD222 当前 \(PTPIPClient.sonySaveDestinationLabel(current))(datatype=0x\(String(format: "%04X", parsed.datatype)) getSet=\(parsed.getSet) isEnabled=\(parsed.isEnabled) 可选值:\(enumText.isEmpty ? "未声明" : enumText))")
        if current == 0x0011 {
            log("[索尼边拍] 保存目的地已是目的地+相机,新图将同时进内存通道(0xD215)与存储卡")
            return current
        }
        do {
            try await sonySetExtDeviceProp(
                code: 0xD222, value: 0x0011, datatype: parsed.datatype,
                label: "保存目的地 0xD222=0x0011 目的地+相机")
        } catch {
            log("[索尼边拍] 自动设置保存目的地失败:\(error.localizedDescription)。请在相机菜单手动设置:MENU → 网络 → 连接/遥控拍摄 → 遥控拍摄设置 → 静态影像保存目的地 = 目的地+相机;App 仍会用卡内句柄差分兜底传图")
            return current
        }
        var after: UInt16?
        if let reread = await sonyFetchPropTable(),
           let reparsed = PTPIPClient.parseSonySDIOProperty(
               reread, code: 0xD222) {
            after = UInt16(reparsed.currentValue & 0xFFFF)
            sonySaveDestination = after
            log("[索尼边拍] 保存目的地 0xD222 回读 \(PTPIPClient.sonySaveDestinationLabel(after))")
        }
        if after == 0x0011 {
            log("[索尼边拍] 保存目的地已自动设为目的地+相机并回读确认,拍一张应见 0xD215 变为 0x8001")
        } else {
            log("[索尼边拍] 保存目的地回读仍为 \(PTPIPClient.sonySaveDestinationLabel(after)),相机未接受主机设置。请在相机菜单手动设置:MENU → 网络 → 连接/遥控拍摄 → 遥控拍摄设置 → 静态影像保存目的地 = 目的地+相机(另:保存影像尺寸=原始;要连 RAW 时 RAW+J 保存影像=RAW和JPEG);App 仍会用卡内句柄差分兜底传图")
        }
        return after
    }

    /// 兜底最后手段:短暂开启内容传输检查存储卡(会短暂
    /// 锁屏),检查/下载后必须调 sonyCloseContentsAfterBriefCheck
    /// 恢复遥控模式。仅当遥控模式下卡内句柄不可用、且保存
    /// 目的地不是目的地+相机时,管理器才在拍摄事件后调用。
    func sonyOpenContentsForBriefCheck() async throws {
        try await prepareSonyContentsTransfer()
    }

    func sonyCloseContentsAfterBriefCheck() async {
        do {
            try await prepareSonyRemoteTether()
        } catch {
            log("[索尼边拍] 短暂检查后恢复遥控模式失败:\(error.localizedDescription),请重新连接")
        }
    }

    /// 遥控模式卡内句柄快照(1.16 兜底):只发原始
    /// GetStorageIDs/GetObjectHandles/GetObjectInfo,
    /// 绝不发 SDIO_SetContentsTransferMode,不锁屏。
    /// 根目录对象逐个识别文件夹(缓存);日期文件夹/
    /// xxxMSDCF 视为叶子层,其子句柄即文件句柄,不逐个
    /// 读信息,每轮开销 = 存储卡+根目录+最新几个文件夹
    /// 的句柄表。管理器拿快照做句柄差分找新图。
    struct SonyRemoteCardSnapshot {
        var storageIDs: [UInt32] = []
        var fileHandles: Set<UInt32> = []
        var folderCount: Int = 0
    }

    private func sonyRawObjectHandles(storageID: UInt32,
                                      parent: UInt32) async throws -> [UInt32] {
        let data = try await performOperation(
            .getObjectHandles,
            parameters: [storageID, 0, parent],
            timeout: 10, quiet: true)
        var reader = ByteReader(data: data)
        return try reader.u32Array()
    }

    private static func sonyIsLeafFolderName(_ name: String) -> Bool {
        if name.contains("-") { return true }
        let prefix = name.prefix(3)
        return prefix.count == 3 && prefix.allSatisfy { $0.isNumber }
    }

    func sonyRemoteCardSnapshot() async throws -> SonyRemoteCardSnapshot {
        let storageData = try await performOperation(
            .getStorageIDs, timeout: 10, quiet: true)
        var storageReader = ByteReader(data: storageData)
        let storageIDs = try storageReader.u32Array()
        guard !storageIDs.isEmpty else {
            throw PTPIPError.malformedData("遥控模式下未返回存储卡")
        }
        var snapshot = SonyRemoteCardSnapshot()
        snapshot.storageIDs = storageIDs
        for storageID in storageIDs {
            let rootHandles = try await sonyRawObjectHandles(
                storageID: storageID, parent: 0xFFFF_FFFF)
            var folders: [(handle: UInt32, name: String)] = []
            for handle in rootHandles {
                if let name = sonyRemoteFolderNames[handle] {
                    folders.append((handle: handle, name: name))
                    continue
                }
                if sonyRemoteRootFileHandles.contains(handle) {
                    snapshot.fileHandles.insert(handle)
                    continue
                }
                let info = try await getObjectInfo(handle: handle, quiet: true)
                if info.isFolder {
                    let name = info.fileName.isEmpty
                        ? String(format: "0x%08X", handle) : info.fileName
                    sonyRemoteFolderNames[handle] = name
                    folders.append((handle: handle, name: name))
                } else {
                    sonyRemoteRootFileHandles.insert(handle)
                    snapshot.fileHandles.insert(handle)
                }
            }
            // 最新文件夹优先(日期名降序),每卡最多查 4 个,
            // 跨午夜新日期文件夹也会被包含
            let orderedFolders = folders
                .sorted { $0.name > $1.name }
                .prefix(4)
            snapshot.folderCount += orderedFolders.count
            for folder in orderedFolders {
                let handles = try await sonyRawObjectHandles(
                    storageID: storageID, parent: folder.handle)
                if PTPIPClient.sonyIsLeafFolderName(folder.name) {
                    snapshot.fileHandles.formUnion(handles)
                    continue
                }
                // DCIM 等中间层:子项多为日期文件夹,只识别
                // 最新 8 个子句柄,叶子层句柄即文件句柄
                var subfolders: [(handle: UInt32, name: String)] = []
                for handle in handles.sorted(by: >).prefix(8) {
                    if let name = sonyRemoteFolderNames[handle] {
                        subfolders.append((handle: handle, name: name))
                        continue
                    }
                    if sonyRemoteRootFileHandles.contains(handle) {
                        snapshot.fileHandles.insert(handle)
                        continue
                    }
                    let info = try await getObjectInfo(handle: handle, quiet: true)
                    if info.isFolder {
                        let name = info.fileName.isEmpty
                            ? String(format: "0x%08X", handle) : info.fileName
                        sonyRemoteFolderNames[handle] = name
                        subfolders.append((handle: handle, name: name))
                    } else {
                        sonyRemoteRootFileHandles.insert(handle)
                        snapshot.fileHandles.insert(handle)
                    }
                }
                let orderedSubfolders = subfolders
                    .sorted { $0.name > $1.name }
                    .prefix(4)
                snapshot.folderCount += orderedSubfolders.count
                for subfolder in orderedSubfolders {
                    let subHandles = try await sonyRawObjectHandles(
                        storageID: storageID, parent: subfolder.handle)
                    snapshot.fileHandles.formUnion(subHandles)
                }
            }
        }
        return snapshot
    }

    /// 退出遥控边拍模式,恢复内容传输列图(关边拍边传时调用)。
    func exitSonyRemoteTether() async throws {
        sonyRemoteTetherMode = false
        try await prepareSonyContentsTransfer()
    }

    /// 轮询属性 0xD215 ObjectInMemory(ShootingFileInfo):
    /// 高位 0x8000 表示内存中有可下载的新图,低位为数量
    /// (libgphoto2 PTP_DPC_SONY_ObjectInMemory 同法)。经
    /// SDIO_GetAllExtDevicePropInfo(0x9209)全量读取(1.16,见下)。
    ///
    /// 条目结构(SonyDevicePropDesc,libgphoto2
    /// _ptp_sony_getalldevicepropdesc 同序):
    /// [code u16][datatype u16][getSet u8][isEnabled u8]
    /// [defaultValue: datatype 大小][currentValue: datatype 大小]
    /// [formFlag u8][range: min/max/step 各 datatype 大小 |
    ///  enum: count u16 + 值数组]。
    /// 1.13 根因:真机条目 15 D2 04 00 00 01 00 00 00 00 01…
    /// datatype=0x0004(UINT16,2 字节),current 在偏移 8-9
    /// =0x0000(基线无新图);旧版扫描候选偏移、无高位时取
    /// 偏移 9-10,把 formFlag=01 拼成 0x0100=256 当基线,
    /// 之后真值 0x8001 与基线逻辑对不上,新图永不触发。
    /// 1.14 按 datatype 大小通用计算偏移,不再猜:
    /// current 偏移 = 2+2+1+1+size。原始字节+解析值只在
    /// 首次与每次变化时记日志,轮询本身不刷屏。
    func sonyPollObjectInMemory() async -> UInt16? {
        guard sonySDIOEnabled else { return nil }
        if !sonyAuthenticated {
            do { try await prepareSonyRemoteTether() } catch {
                log("[索尼边拍] 轮询前认证失败:\(error.localizedDescription)")
                return nil
            }
        }
        do {
            // 1.16:用全量属性表(flagDifference=0)而非差分表。
            // 差分表在值未变时可能不含 0xD215 条目,激活时又
            // 刚全量读过保存目的地,首轮差分缺条目会让基线
            // 迟迟不定,真值 0x8001 出现时被误当基线吞掉。
            // 全量表只有几 KB,1.5 秒一轮开销可忽略。
            let data = try await performOperation(
                .sonySDIOGetAllExtDevicePropInfo, parameters: [0, 1],
                timeout: 10, quiet: true)
            let value = parseSonyObjectInMemory(data)
            if value != nil { sonyD215PollError = "" }
            return value
        } catch {
            // 同一错误只记首次/变化,避免 1.5 秒一轮刷屏
            let message = error.localizedDescription
            if message != sonyD215PollError {
                sonyD215PollError = message
                log("[索尼边拍] 0xD215 轮询失败(忽略,靠卡内句柄兜底):\(message)")
            }
            return nil
        }
    }

    private var sonyD215LastLoggedValue: UInt16?
    private var sonyD215PollError = ""

    /// PTP datatype 码 → 标量字节数(ISO 15740:1=INT8 2=UINT8
    /// 3=INT16 4=UINT16 5=INT32 6=UINT32 7=INT64 8=UINT64
    /// 9=INT128 10=UINT128)。数组(0x4xxx)/字符串(0xFFFF)
    /// 变长,返回 nil 不参与定长偏移计算。
    static func ptpDatatypeSize(_ datatype: UInt16) -> Int? {
        switch datatype {
        case 0x0001, 0x0002: return 1
        case 0x0003, 0x0004: return 2
        case 0x0005, 0x0006: return 4
        case 0x0007, 0x0008: return 8
        case 0x0009, 0x000A: return 16
        default: return nil
        }
    }

    /// 在 SDIO 属性表字节流里找指定 code 的条目并按 datatype
    /// 通用解析。校验 getSet/isEnabled ∈ {0,1}、formFlag
    /// ∈ {0,1,2},避免把其它属性值里偶然出现的 code 字节
    /// 当条目。返回 datatype/default/current(小端,≤8 字节)
    /// 与条目原始字节(按 form 推算长度,截断时取到数据尾)。
    static func parseSonySDIOProperty(
        _ bytes: [UInt8], code: UInt16
    ) -> (datatype: UInt16, getSet: UInt8, isEnabled: UInt8,
          defaultValue: UInt64, currentValue: UInt64,
          entry: [UInt8], enumValues: [UInt64],
          formFlag: UInt8, rangeValues: [UInt64],
          entryLength: Int)? {
        let codeLow = UInt8(code & 0xFF)
        let codeHigh = UInt8((code >> 8) & 0xFF)
        var i = 0
        while i + 6 <= bytes.count {
            defer { i += 1 }
            guard bytes[i] == codeLow, bytes[i + 1] == codeHigh else { continue }
            let datatype = UInt16(bytes[i + 2]) | (UInt16(bytes[i + 3]) << 8)
            guard let size = ptpDatatypeSize(datatype), size <= 8 else { continue }
            let getSet = bytes[i + 4]
            let isEnabled = bytes[i + 5]
            guard getSet <= 1, isEnabled <= 1 else { continue }
            let defaultOffset = i + 6
            let currentOffset = defaultOffset + size
            let formOffset = currentOffset + size
            guard formOffset < bytes.count else { continue }
            let formFlag = bytes[formOffset]
            guard formFlag <= 2 else { continue }
            func value(at offset: Int) -> UInt64 {
                var result: UInt64 = 0
                for k in 0..<size {
                    result |= UInt64(bytes[offset + k]) << (8 * k)
                }
                return result
            }
            var entryLength = formOffset - i + 1
            var enumValues: [UInt64] = []
            var rangeValues: [UInt64] = []
            if formFlag == 1 {
                entryLength += 3 * size
                // range:min/max/step,各 datatype 大小(截断则少给)
                for index in 0..<3 {
                    let offset = formOffset + 1 + index * size
                    guard offset + size <= bytes.count else { break }
                    rangeValues.append(value(at: offset))
                }
            } else if formFlag == 2, formOffset + 2 < bytes.count {
                let count = Int(bytes[formOffset + 1])
                    | (Int(bytes[formOffset + 2]) << 8)
                entryLength += 2 + count * size
                for index in 0..<count {
                    let offset = formOffset + 3 + index * size
                    guard offset + size <= bytes.count else { break }
                    enumValues.append(value(at: offset))
                }
            }
            let entryEnd = min(i + entryLength, bytes.count)
            return (datatype: datatype,
                    getSet: getSet, isEnabled: isEnabled,
                    defaultValue: value(at: defaultOffset),
                    currentValue: value(at: currentOffset),
                    entry: Array(bytes[i..<entryEnd]),
                    enumValues: enumValues,
                    formFlag: formFlag, rangeValues: rangeValues,
                    entryLength: entryLength)
        }
        return nil
    }

    private func parseSonyObjectInMemory(_ data: Data) -> UInt16? {
        let bytes = [UInt8](data)
        guard let parsed = PTPIPClient.parseSonySDIOProperty(bytes, code: 0xD215) else {
            if sonyD215PollError != "未找到0xD215条目" {
                sonyD215PollError = "未找到0xD215条目"
                log("[索尼边拍] 0xD215 条目未在属性表中找到(数据 \(bytes.count) 字节),靠卡内句柄兜底")
            }
            return nil
        }
        let value = UInt16(parsed.currentValue & 0xFFFF)
        sonyLastD215Value = value
        if value != sonyD215LastLoggedValue {
            let hex = parsed.entry.map { String(format: "%02X", $0) }
                .joined(separator: " ")
            let previous = sonyD215LastLoggedValue.map {
                String(format: "0x%04X→", $0)
            } ?? "首次 "
            log("[索尼边拍] 0xD215 \(previous)\(String(format: "0x%04X", value))"
                + "(datatype=0x\(String(format: "%04X", parsed.datatype))"
                + " default=\(parsed.defaultValue) current=\(value)"
                + " ready=\(value & 0x8000 != 0) count=\(value & 0x7FFF)) 条目:\(hex)")
            sonyD215LastLoggedValue = value
        }
        return value
    }

    /// 认证(需要时)+ 可选 PriorityMode + 开内容传输模式。
    /// forceReauth=true 时即使已认证也重跑三阶段(0x2013 兜底)。
    func prepareSonyContentsTransfer(forceReauth: Bool = false,
                                     contentsParams: [UInt32] = [2, 1, 0]) async throws {
        guard sonySDIOEnabled else { return }
        if forceReauth || !sonyAuthenticated {
            sonyContentsTransferEnabled = false
            try await sonyAuthenticate()
        }
        // PriorityMode(0xD25A)=1(1.22):声明以全量属性表为准
        // (DeviceInfo 可能不声明),按声明 datatype 编码;本会话
        // 只尝试一次,失败不影响卡访问。属性表未知时(开会话后
        // 立即认证)先 defer,等 GetDeviceInfo 后再补,不把
        // 「未尝试」误记为已尝试。
        if !sonyPriorityModeAttempted, !sonyDevicePropertiesKnown {
            log("[索尼SDIO] PriorityMode 待 DeviceInfo 属性表确认后再定,先跳过")
        } else if !sonyPriorityModeAttempted {
            sonyPriorityModeAttempted = true
            await sonyEnsurePriorityMode(bytes: await sonyFetchPropTable())
        }
        // 参数语义(索尼规范):ContentsSelectType 1=CAMERA(相机上选)
        // 2=HOST(主机选);TransferMode 0=DISABLE 1=ENABLE;
        // AdditionalInformation 0=NONE 1=CANCEL。主机读卡正解 (2,1,0);
        // (1,1,0) 仅作轮询升级时的备选(相机可能弹选择界面)。
        _ = try await sonyStep(
            "SDIO_SetContentsTransferMode(ContentsSelectType=\(contentsParams[0]),TransferMode=\(contentsParams[1]),Additional=\(contentsParams[2]))",
            op: .sonySDIOSetContentsTransferMode,
            parameters: contentsParams)
        sonyContentsTransferEnabled = contentsParams[1] == 1
        log("[索尼SDIO] 内容传输模式已\(sonyContentsTransferEnabled ? "开启" : "关闭"),参数 \(contentsParams)")
    }

    /// DeviceInfo 数据集解析(无线/有线共用)。
    static func parseDeviceInfo(_ data: Data) throws -> PTPDeviceInfo {
        var r = ByteReader(data: data)
        var info = PTPDeviceInfo()
        _ = try r.u16()          // StandardVersion
        _ = try r.u32()          // VendorExtensionID
        _ = try r.u16()          // VendorExtensionVersion
        _ = try r.ptpString()    // VendorExtensionDesc
        _ = try r.u16()          // FunctionalMode
        info.operationsSupported = try r.u16Array()
        _ = try r.u16Array()     // EventsSupported
        info.devicePropertiesSupported = try r.u16Array()
        _ = try r.u16Array()     // CaptureFormats
        _ = try r.u16Array()     // ImageFormats
        // 尾部字符串容错:个别机身可能截断/省略,已读到的信息照样可用,不因此断开
        info.manufacturer = (try? r.ptpString()) ?? ""
        info.model = (try? r.ptpString()) ?? ""
        info.deviceVersion = (try? r.ptpString()) ?? ""
        info.serialNumber = (try? r.ptpString()) ?? ""
        return info
    }

    func getDeviceInfo(quiet: Bool = false, timeout: TimeInterval = 20) async throws -> PTPDeviceInfo {
        let data = try await performOperation(.getDeviceInfo, timeout: timeout, quiet: quiet)
        let info = try PTPIPClient.parseDeviceInfo(data)
        if !quiet {
            log("[无线] 设备信息:\(info.manufacturer) \(info.model),固件 \(info.deviceVersion),序列号 \(info.serialNumber)")
            log("[无线] 支持的操作数:\(info.operationsSupported.count)")
        }
        // 品牌校正:厂家名说了算。索尼机身自动启用 SDIO(用户选错
        // 品牌也能读卡);非索尼机身自动停用,绝不把索尼厂商码
        // (0x9201 在尼康=StartLiveView)发给尼康。厂家名为空时
        // 维持管理器按所选品牌设的开关。
        if info.manufacturer.uppercased().contains("SONY"),
           let detected = SonyModelProfile.detect(rawModel: info.model) {
            sonyProfile = detected
            sonyProfileKnown = true
            UserDefaults.standard.set(info.model, forKey: "sonyLastModelRaw")
            log("[索尼SDIO] 机型识别:\(detected.displayName)(原始型号 \(info.model),\(detected.generation.label))")
            log("[索尼SDIO] 指引:\(detected.generation.wirelessGuidance)")
        }
        let manufacturer = info.manufacturer.uppercased()
        operationsSupported = info.operationsSupported
        sonyDeviceProperties = info.devicePropertiesSupported
        sonyDevicePropertiesKnown = true
        if manufacturer.contains("SONY") {
            if !sonySDIOEnabled {
                sonySDIOEnabled = true
                log("[索尼SDIO] 厂家名为索尼,自动启用 SDIO 序列")
            }
        } else if !manufacturer.isEmpty, sonySDIOEnabled {
            sonySDIOEnabled = false
            // 品牌选错/连接中途切品牌时,遥控边拍标记必须一并
            // 清除:旧版只关 SDIO,管理器仍按索尼遥控边拍对尼康
            // 做卡内差分轮询、拦缩略图/预览(build 62 日志:
            // 已连接 Sony Z 6_2)。清掉后尼康走正常列图/边拍。
            sonyRemoteTetherMode = false
            log("[索尼SDIO] 厂家名非索尼(\(info.manufacturer)),停用 SDIO 序列与索尼遥控边拍标记,走标准 PTP")
        }
        // 索尼:读卡前先认证+开内容传输模式。失败先不抛——让
        // GetStorageIDs 的 0x2013 重试路径再试并如实报错,UI 也
        // 能先显示「已连接」;断线重连导入同样靠这里恢复卡访问。
        if sonySDIOEnabled, sonyRemoteTetherMode {
            // 边拍边传:只认证,绝不开启内容传输模式(会锁屏)
            if !sonyAuthenticated {
                do { try await prepareSonyRemoteTether() } catch {
                    log("[索尼边拍] 遥控模式认证失败(轮询时将重试):\(error.localizedDescription)")
                }
            }
        } else if sonySDIOEnabled,
           !sonyAuthenticated || !sonyContentsTransferEnabled || !sonyPriorityModeAttempted {
            do {
                try await prepareSonyContentsTransfer()
            } catch {
                log("[索尼SDIO] 认证/内容传输模式准备失败(读卡时将重试):\(error.localizedDescription)")
            }
        }
        return info
    }

    /// 旧心跳 API 保留兼容:探活已改走事件通道 Probe(见 startProbeKeepalive),
    /// 这里绝不再往命令通道插 GetDeviceInfo,避免与传输操作相撞。
    func heartbeat() async throws {
        // no-op:事件通道探活常驻运行,传输期间也不暂停、不占命令门
    }

    func getStorageIDs(quiet: Bool = false) async throws -> [UInt32] {
        // 尼康:单次标准调用,行为不变。
        // 索尼(build 20,A7M4 fw3.02 实测):认证+SetContentsTransferMode
        // (2,1,0) 成功、相机屏显「正在从遥控连接的设备导入…」,但
        // GetStorageIDs 立即回 OK+空列表(旧版只重试 0x2013,空列表
        // 直接判「没有返回存储卡」)。根因多为内容传输刚开启时卡
        // 尚未挂载/索引未就绪。改:空列表/0x2013/0x2019 一律轮询
        // 约 30 秒(退避),期间按时升级:重开内容模式→属性表刷新→
        // 整套重新认证→备选参数 (1,1,0)→关/开内容模式循环→
        // 重新认证+(1,1,0)。每步日志含尝试次/已等秒数/响应/卡数。
        guard sonySDIOEnabled else {
            let data = try await performOperation(.getStorageIDs)
            var r = ByteReader(data: data)
            let ids = try r.u32Array()
            if !quiet {
                log("[无线] 存储卡:\(ids.map { String(format: "0x%08X", $0) }.joined(separator: ", "))")
            }
            return ids
        }
        if sonyRemoteTetherMode {
            // 1.16:遥控边拍中读卡绝不自动开启内容传输锁屏。
            // 只发一次原始 GetStorageIDs,如实返回/抛错;
            // 卡内新图发现走 sonyRemoteCardSnapshot 句柄差分。
            let data = try await performOperation(
                .getStorageIDs, timeout: 10, quiet: true)
            var reader = ByteReader(data: data)
            let ids = try reader.u32Array()
            log("[索尼边拍] 遥控模式原始 GetStorageIDs:\(ids.count) 张存储卡(未开启内容传输,不锁屏)")
            return ids
        }
        if !sonyAuthenticated || !sonyContentsTransferEnabled {
            do {
                try await prepareSonyContentsTransfer()
            } catch {
                log("[索尼SDIO] 读卡前准备失败,仍进入 GetStorageIDs 轮询:\(error.localizedDescription)")
            }
        }
        let deadline = Date().addingTimeInterval(30)
        let started = Date()
        var attempt = 0
        var lastResult = "尚未尝试"
        // 升级阶段:(触发秒数, 说明);每阶段只执行一次
        var stageIndex = 0
        let stageTimes: [TimeInterval] = [2, 5, 9, 14, 19, 24]
        let backoffs: [TimeInterval] = [0.5, 1, 1.5, 2, 2.5, 3, 4, 5]
        while true {
            attempt += 1
            let elapsed = Date().timeIntervalSince(started)
            do {
                let data = try await performOperation(.getStorageIDs, quiet: true)
                var r = ByteReader(data: data)
                let ids = try r.u32Array()
                lastResult = "0x2001(OK),存储卡 \(ids.count) 张"
                log(String(format: "[索尼SDIO] GetStorageIDs 第 %d 次(已等 %.1fs)← %@%@",
                           attempt, elapsed, lastResult,
                           ids.isEmpty ? "" : ":" + ids.map { String(format: "0x%08X", $0) }.joined(separator: ",")))
                if !ids.isEmpty { return ids }
            } catch let error as PTPIPError {
                if case .responseError(let code, _) = error {
                    lastResult = String(format: "0x%04X(%@)", code, PTPIPError.responseName(code))
                    log(String(format: "[索尼SDIO] GetStorageIDs 第 %d 次(已等 %.1fs)← %@",
                               attempt, elapsed, lastResult))
                    // 仅 StoreNotAvailable/DeviceBusy 视为「还没就绪」继续等;
                    // 其它响应码(AccessDenied/不支持等)立即如实抛出
                    guard code == 0x2013 || code == 0x2019 else { throw error }
                } else {
                    throw error
                }
            }
            let nowElapsed = Date().timeIntervalSince(started)
            guard Date() < deadline else { break }
            // 到时升级(一次轮询间隙最多推进一个阶段,避免连发)
            if stageIndex < stageTimes.count, nowElapsed >= stageTimes[stageIndex] {
                let stage = stageIndex
                stageIndex += 1
                log(String(format: "[索尼SDIO] 存储卡仍未就绪(%.1fs),升级阶段 %d/6…", nowElapsed, stage + 1))
                do {
                    switch stage {
                    case 0:
                        try await prepareSonyContentsTransfer()
                    case 1:
                        await sonyPokePropInfo()
                        try await prepareSonyContentsTransfer()
                    case 2:
                        try await prepareSonyContentsTransfer(forceReauth: true)
                    case 3:
                        log("[索尼SDIO] 试备选参数 (1,1,0)=CAMERA 选择:相机若弹选择界面请在相机上确认")
                        try await prepareSonyContentsTransfer(contentsParams: [1, 1, 0])
                    case 4:
                        log("[索尼SDIO] 内容模式关/开循环 (2,0,0)→(2,1,0)")
                        try await prepareSonyContentsTransfer(contentsParams: [2, 0, 0])
                        try await prepareSonyContentsTransfer(contentsParams: [2, 1, 0])
                    default:
                        try await prepareSonyContentsTransfer(forceReauth: true,
                                                             contentsParams: [1, 1, 0])
                    }
                } catch {
                    log("[索尼SDIO] 升级阶段 \(stage + 1) 失败(继续轮询):\(error.localizedDescription)")
                }
                continue
            }
            let backoff = backoffs[min(attempt - 1, backoffs.count - 1)]
            let remain = deadline.timeIntervalSinceNow
            guard remain > 0 else { break }
            log(String(format: "[索尼SDIO] 等待存储卡就绪,%.1fs 后重试(相机屏显导入中时请勿退出)…",
                       min(backoff, remain)))
            try await Task.sleep(for: .seconds(min(backoff, remain)))
        }
        let waited = Date().timeIntervalSince(started)
        log(String(format: "[索尼SDIO] GetStorageIDs 轮询结束:共 %d 次/%.1fs,最后结果 %@",
                   attempt, waited, lastResult))
        throw PTPIPError.malformedData(
            "索尼 \(sonyProfile.displayName) 已连接且已进入内容传输,但等待约 \(Int(waited)) 秒仍未返回存储卡(共尝试 \(attempt) 次,最后结果 \(lastResult))。"
            + "请确认:①卡已插入且相机能正常回放照片 ②相机停留在「正在从遥控连接的设备导入」界面不要退出/关机"
            + "③断开智能手机连接占用 ④\(sonyProfile.generation.wirelessGuidance) "
            + "仍不行请断开重连一次,或改用有线;把诊断日志中 [索尼SDIO] 每步响应码发来定位。")
    }

    /// 列对象句柄。参数:StorageID, ObjectFormatCode(0=全部), ParentHandle。
    /// 注意尼康的实际行为:parent=0xFFFFFFFF 只返回根目录一层(通常只有 DCIM 文件夹),
    /// 必须拿文件夹句柄当 parent 逐层往下查(DCIM → xxxNIKON → 文件),
    /// 并不是规范字面上的「全部对象」。parent=0 表示根目录的直接子项。
    func getObjectHandles(
        storageID: UInt32,
        parent: UInt32 = 0xFFFF_FFFF,
        formatCode: UInt16 = 0,
        quiet: Bool = false
    ) async throws -> [UInt32] {
        let data = try await performOperation(
            .getObjectHandles,
            parameters: [storageID, UInt32(formatCode), parent],
            timeout: 45,
            quiet: quiet)
        var r = ByteReader(data: data)
        let handles = try r.u32Array()
        if !quiet {
            log(String(format: "[无线] 存储 0x%08X parent=0x%08X 格式=0x%04X 共 %ld 个对象",
                       storageID, parent, formatCode, handles.count))
        }
        return handles
    }

    func getObjectInfo(handle: UInt32, quiet: Bool = false, priority: Int = 0) async throws -> PTPObjectInfo {
        let data = try await performOperation(.getObjectInfo, parameters: [handle], timeout: 15, quiet: quiet, priority: priority)
        var r = ByteReader(data: data)
        var info = PTPObjectInfo()
        info.handle = handle
        info.storageID = try r.u32()
        info.formatCode = try r.u16()
        _ = try r.u16() // ProtectionStatus
        info.compressedSize = try r.u32()
        _ = try r.u16() // ThumbFormat
        _ = try r.u32() // ThumbCompressedSize
        _ = try r.u32() // ThumbPixWidth
        _ = try r.u32() // ThumbPixHeight
        _ = try r.u32() // ImagePixWidth
        _ = try r.u32() // ImagePixHeight
        _ = try r.u32() // ImageBitDepth
        info.parentObject = try r.u32()
        info.associationType = try r.u16()
        _ = try r.u32() // AssociationDesc
        _ = try r.u32() // SequenceNumber
        // ObjectInfo 字段序(ISO 15740 §5.3.1,已核对):
        // StorageID/Format/Protection/CompressedSize/ThumbFormat/ThumbSize/
        // ThumbW/ThumbH/ImageW/ImageH/BitDepth/Parent/AssociationType/
        // AssociationDesc/SequenceNumber/Filename/CaptureDate/ModificationDate/Keywords
info.fileName = try r.ptpString()
        let capture = (try? r.ptpString()) ?? ""
        info.captureDateRaw = capture
        info.captureDate = PTPIPClient.parsePTPDate(capture)
        // CaptureDate 缺失/不可解析时退回 ModificationDate(部分机身只填后者)
        if r.remaining > 0, let modification = try? r.ptpString() {
            info.modificationDate = PTPIPClient.parsePTPDate(modification)
            if info.captureDate == nil {
                info.captureDate = info.modificationDate
            }
        }
        return info
    }

    /// 取缩略图,返回 JPEG 数据。尼康:GetThumb 原样(不变)。
    /// 索尼(build 20,A7M4 实测 GetThumb 全失败):GetThumb 失败/空/
    /// 非 JPEG 时,分片读文件头部 256KB→1MB 提取内嵌 JPEG
    /// (EXIF 缩略图/ARW 内嵌预览),结果缓存;日志标明路径。
    func getThumb(handle: UInt32, fileName: String = "",
                  sizeBytes: Int64 = -1) async throws -> Data {
        guard sonySDIOEnabled else {
            let data = try await performOperation(.getThumb, parameters: [handle], timeout: 15, quiet: true)
            guard !data.isEmpty else {
                throw PTPIPError.malformedData("GetThumb 返回空数据(handle=0x\(String(handle, radix: 16)))")
            }
            return data
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        let cacheKey = "\(handle)|\(fileName)|\(sizeBytes)"
        if let cached = sonyThumbCache[cacheKey] {
            log("[索尼缩略图] 缓存命中 \(fileName)(\(cached.count) 字节)")
            return cached
        }
        var getThumbError: Error?
        if !sonyGetThumbFailedExts.contains(ext) {
            do {
                let data = try await performOperation(.getThumb, parameters: [handle], timeout: 15, quiet: true)
                // build 30:A7M5 的 GetThumb 载荷不以 FFD8FF 开头
                // (疑似带索尼头),扫描 SOI 提取 JPEG 流并校验解码;
                // 提取成功绝不把该扩展名标为失败,后续同类继续走
                // GetThumb(最快路径)。日志带首 16 字节与 SOI 偏移,
                // 真机可据此确认索尼头的实际形状。
                let soiText = EmbeddedJPEGExtractor.firstJPEGSOIOffset(in: data)
                    .map { String($0) } ?? "无"
                if let extracted = EmbeddedJPEGExtractor.extractJPEGStream(from: data) {
                    log("[索尼缩略图] GetThumb 成功 \(fileName):载荷 \(data.count) 字节,首16字节 \(EmbeddedJPEGExtractor.hexPrefix(data)),SOI偏移 \(soiText),\(extracted.path)")
                    cacheSonyThumb(cacheKey, extracted.data)
                    return extracted.data
                }
                getThumbError = PTPIPError.malformedData(
                    "GetThumb 载荷内无可解码 JPEG(\(data.count) 字节,首16字节 \(EmbeddedJPEGExtractor.hexPrefix(data)),SOI偏移 \(soiText))")
            } catch {
                getThumbError = error
            }
            sonyGetThumbFailedExts.insert(ext)
            log("[索尼缩略图] GetThumb 不可用(\(getThumbError?.localizedDescription ?? "未知")),\(fileName) 改 SDIO 分片读头部提取内嵌 JPEG;同类 .\(ext) 后续直接走兜底")
        }
        // 视频头部无内嵌 JPEG,不做无谓分片读/整文件下载
        if ["mov", "mp4", "m4v", "avi", "mkv"].contains(ext) {
            throw getThumbError ?? PTPIPError.malformedData("视频无内嵌缩略图:\(fileName)")
        }
        do {
            let extracted = try await sonyEmbeddedThumb(
                handle: handle, fileName: fileName, sizeBytes: sizeBytes)
            cacheSonyThumb(cacheKey, extracted)
            return extracted
        } catch let embeddedError {
            // 最后手段:仅 JPG 整文件 GetObject 后提取/降采样并缓存
            // 小图;ARW 整文件几十 MB,绝不为缩略图整下,直接报失败
            guard ["jpg", "jpeg"].contains(ext) else {
                throw PTPIPError.malformedData(
                    "索尼缩略图失败 \(fileName):GetThumb \(getThumbError?.localizedDescription ?? "已跳过(同类已确认不可用)");SDIO头部提取 \(embeddedError.localizedDescription);ARW 不整文件下载兜底")
            }
            do {
                let thumb = try await sonyWholeObjectThumb(
                    handle: handle, fileName: fileName)
                cacheSonyThumb(cacheKey, thumb)
                return thumb
            } catch {
                throw PTPIPError.malformedData(
                    "索尼缩略图失败 \(fileName):GetThumb \(getThumbError?.localizedDescription ?? "已跳过(同类已确认不可用)");SDIO头部提取 \(embeddedError.localizedDescription);GetObject兜底 \(error.localizedDescription)")
            }
        }
    }

    private func cacheSonyThumb(_ key: String, _ data: Data) {
        if sonyThumbCache.count >= 240 {
            for k in Array(sonyThumbCache.keys.prefix(120)) {
                sonyThumbCache[k] = nil
            }
        }
        sonyThumbCache[key] = data
    }

    /// 分片读头部(256KB,提取不到再补到 1MB)提取内嵌 JPEG。
    /// build 30 顺序:索尼 SDIO_GetPartialLargeObject(0x9211,参数
    /// handle/OffsetLower/OffsetUpper/MaxBytes)优先——A7M5 标准
    /// GetPartialObject(0x101B)全文件回 0x2009,旧版只在 0x2005
    /// 时才退 SDIO,永远走不到。SDIO 被拒(响应错误)且本会话尚未
    /// 确认标准分片不可用时,才试一次标准 GetPartialObject 兼容
    /// 旧机型;它回 0x2009/0x2005 即记入会话标记,后续不再试。
    private func sonyEmbeddedThumb(handle: UInt32, fileName: String,
                                   sizeBytes: Int64) async throws -> Data {
        var head = Data()
        for target in [256 * 1024, 1024 * 1024] {
            let wantTotal = sizeBytes > 0 ? min(Int64(target), sizeBytes) : Int64(target)
            if Int64(head.count) >= wantTotal { break }
            let want = UInt32(clamping: wantTotal - Int64(head.count))
            let chunk = try await sonyReadHeadChunk(
                handle: handle, offset: Int64(head.count), want: want,
                fileName: fileName)
            if chunk.isEmpty { break }
            head.append(chunk)
            log("[索尼缩略图] 已读头部 \(head.count) 字节 \(fileName),尝试提取…")
            if let result = EmbeddedJPEGExtractor.extract(from: head, fileName: fileName) {
                log("[索尼缩略图] 提取成功 \(fileName):\(result.path)")
                return result.data
            }
            if sizeBytes > 0, Int64(head.count) >= sizeBytes { break }
        }
        if let result = EmbeddedJPEGExtractor.truncatedJPEGHead(from: head, fileName: fileName) {
            log("[索尼缩略图] 无内嵌图,最后手段 \(fileName):\(result.path)")
            return result.data
        }
        throw PTPIPError.malformedData(
            "头部 \(head.count) 字节内未找到可解码的内嵌 JPEG")
    }

    /// 读一段文件头部:SDIO_GetPartialLargeObject 优先,标准
    /// GetPartialObject 只作旧机型兼容且会话内确认不可用后跳过。
    private func sonyReadHeadChunk(handle: UInt32, offset: Int64,
                                   want: UInt32, fileName: String) async throws -> Data {
        if !sonySDIOPartialUnavailable {
            do {
                return try await performOperation(
                    .sonySDIOGetPartialLargeObject,
                    parameters: [handle,
                                 UInt32(truncatingIfNeeded: offset),
                                 UInt32(truncatingIfNeeded: offset >> 32),
                                 want],
                    timeout: 20, quiet: true)
            } catch let error as PTPIPError {
                guard case .responseError(let code, _) = error else { throw error }
                if code == 0x2005 { sonySDIOPartialUnavailable = true }
                log(String(format: "[索尼缩略图] SDIO_GetPartialLargeObject 返回 0x%04X(%@) %@,改试标准 GetPartialObject",
                           code, PTPIPError.responseName(code), fileName))
                if sonyPartialObjectUnavailable { throw error }
            }
        } else if sonyPartialObjectUnavailable {
            throw PTPIPError.malformedData(
                "本会话已确认 SDIO 与标准分片读均不可用,跳过头部提取")
        }
        do {
            return try await performOperation(
                .getPartialObject,
                parameters: [handle, UInt32(truncatingIfNeeded: offset), want],
                timeout: 20, quiet: true)
        } catch let error as PTPIPError {
            if case .responseError(let code, _) = error,
               code == 0x2009 || code == 0x2005 {
                sonyPartialObjectUnavailable = true
                log(String(format: "[索尼] GetPartialObject 返回 0x%04X(%@),本会话记住:后续导入直走 GetObject、缩略图不再试标准分片",
                           code, PTPIPError.responseName(code)))
            }
            throw error
        }
    }

    /// 缩略图最后手段(仅 JPG):整文件 GetObject 流式落临时文件,
    /// 先从头部 2MB 提取内嵌 JPEG,提取不到再整图降采样 600px
    /// 重编码小图;缓存的永远是小图,不是整文件。临时文件用后删。
    private func sonyWholeObjectThumb(handle: UInt32,
                                      fileName: String) async throws -> Data {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("sony-thumb-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: dest) }
        log("[索尼缩略图] 最后手段 GetObject 整文件 \(fileName)(仅 JPG)…")
        let started = Date()
        let written = try await downloadObjectWhole(
            handle: handle, to: dest, onProgress: { _, _ in })
        let elapsed = max(Date().timeIntervalSince(started), 0.001)
        log(String(format: "[索尼缩略图] GetObject 完成 %@:%lld 字节,%.1f 秒,%.1f MB/s",
                   fileName, written, elapsed,
                   Double(written) / elapsed / 1_048_576))
        if let fileHandle = try? FileHandle(forReadingFrom: dest) {
            defer { try? fileHandle.close() }
            let head = try? fileHandle.read(upToCount: 2 * 1024 * 1024)
            if let head, let result = EmbeddedJPEGExtractor.extract(
                from: head, fileName: fileName) {
                log("[索尼缩略图] GetObject 后提取成功 \(fileName):\(result.path)")
                return result.data
            }
        }
        if let image = ImageDownscaler.image(fromFile: dest, maxPixel: 600),
           let jpeg = image.jpegData(compressionQuality: 0.85) {
            log("[索尼缩略图] GetObject 后降采样成功 \(fileName):\(jpeg.count) 字节")
            return jpeg
        }
        throw PTPIPError.malformedData("GetObject 整文件仍解不出缩略图:\(fileName)")
    }

    /// 删除相机内一个对象(DeleteObject 0x100B)。
    /// 参数:对象句柄 + 格式码 0(不限制格式,删除该对象本身)。
    /// 经 performOperation 串行门执行,绝不与扫描/下载并发。
    /// 相机拒绝(写保护/AccessDenied/PartialDeletion 等)以
    /// PTPIPError.responseError 抛出,由调用方逐个报告,不重试。
    func deleteObject(handle: UInt32, formatCode: UInt16 = 0) async throws {
        _ = try await performOperation(.deleteObject,
                                       parameters: [handle, UInt32(formatCode)],
                                       timeout: 15, priority: 10)
    }

    struct SonyDeleteTarget { let name: String; let handle: UInt32?; let formatCode: UInt16 }
    struct SonyDeleteOutcome { var deletedNames: Set<String> = []; var errors: [String: String] = [:] }

    /// 索尼无线删图(build 64):标准 DeleteObject 在内容传输
    /// 预览模式下 FX3/A7M4 真机无响应直至超时断线(日志
    /// 13:14:24 发 0x100B 后 29 秒无响应、StoreRemoved 事件
    /// 后断开,文件未删;有线同命令秒删)。正解是索尼厂商
    /// 内容操作(遥控模式,不锁屏):先关内容传输 → 0x923B
    /// 日期表探槽 → 0x923C 内容列表按文件名映射 contentID
    /// → 0x9250 DeleteContent(contentID, slot) → 重开内容
    /// 传输恢复预览。仅当内容内全部文件都被选中才走厂商
    /// 删除(它删整组 RAW+JPG,绝不连带删未选配对);其余
    /// (机身未声明厂商码/只删配对一半)关→开内容模式
    /// 重新挂载后标准 DeleteObject(带真实格式码)兜底。
    func deleteSonyContents(targets: [SonyDeleteTarget]) async -> SonyDeleteOutcome {
        var outcome = SonyDeleteOutcome()
        var remaining = targets
        let vendorOK = sonySDIOEnabled
            && operationsSupported.contains(PTPOperation.sonyDeleteContent.rawValue)
            && operationsSupported.contains(PTPOperation.sonyGetContentsInfoList.rawValue)
        log("[索尼删除] 开始 \(targets.count) 个,厂商删除码声明=\(vendorOK),内容模式=\(sonyContentsTransferEnabled)")
        if vendorOK {
            do {
                if sonyContentsTransferEnabled {
                    try await prepareSonyContentsTransfer(contentsParams: [2, 0, 0])
                    try? await Task.sleep(for: .milliseconds(350))
                }
                let wanted = Set(targets.map { $0.name.uppercased() })
                var found: [(id: UInt32, slot: UInt32, names: [String])] = []
                for slot: UInt32 in [1, 2] {
                    if wanted.isSubset(of: Set(found.flatMap { $0.names })) { break }
                    do {
                        let dates = try await performOperation(
                            .sonyGetCapturedDateList, parameters: [slot],
                            timeout: 10, quiet: true, priority: 10)
                        var dr = ByteReader(data: dates)
                        let n = (try? dr.u32()) ?? 0
                        if n == 0 { continue }
                    } catch { continue }
                    var cursor: UInt64 = 0
                    for _ in 0..<200 {
                        let data = try await performOperation(
                            .sonyGetContentsInfoList,
                            parameters: [UInt32(cursor & 0xFFFF_FFFF),
                                         UInt32(cursor >> 32), 100, slot, 0],
                            timeout: 20, quiet: true, priority: 10)
                        let page = try Self.parseSonyContentsPage(data)
                        for content in page.contents
                        where !Set(content.names).isDisjoint(with: wanted) {
                            found.append((content.id, slot, content.names))
                        }
                        if page.contents.count < 100 { break }
                        guard let last = page.contents.last,
                              last.createdUTC > cursor else { break }
                        cursor = last.createdUTC
                        if wanted.isSubset(of: Set(found.flatMap { $0.names })) { break }
                    }
                }
                log("[索尼删除] 内容列表映射命中 \(found.count) 组")
                for content in found {
                    let names = content.names.filter { wanted.contains($0) }
                    guard Set(content.names).isSubset(of: wanted) else {
                        log("[索尼删除] \(names.joined(separator: ",")) 配对文件未全选,厂商删除会连带整组,改走标准删除")
                        continue
                    }
                    do {
                        _ = try await performOperation(
                            .sonyDeleteContent,
                            parameters: [content.id, content.slot],
                            timeout: 15, priority: 10)
                        outcome.deletedNames.formUnion(names)
                        log("[索尼删除] 厂商删除成功 contentID=0x\(String(content.id, radix: 16)) slot=\(content.slot):\(names.joined(separator: ","))")
                    } catch {
                        for name in names { outcome.errors[name] = error.localizedDescription }
                        log("[索尼删除] 厂商删除失败 \(names.joined(separator: ",")):\(error.localizedDescription)")
                    }
                }
                remaining = targets.filter {
                    !outcome.deletedNames.contains($0.name.uppercased())
                        && outcome.errors[$0.name.uppercased()] == nil
                }
            } catch {
                log("[索尼删除] 厂商路径异常,转标准删除:\(error.localizedDescription)")
            }
        }
        // 恢复/重挂内容传输(预览模式),剩余走标准 DeleteObject
        do {
            if sonyContentsTransferEnabled {
                try await prepareSonyContentsTransfer(contentsParams: [2, 0, 0])
                try? await Task.sleep(for: .milliseconds(350))
            }
            try await prepareSonyContentsTransfer(contentsParams: [2, 1, 0])
            _ = try await getStorageIDs(quiet: true)
        } catch {
            log("[索尼删除] 内容模式恢复失败:\(error.localizedDescription)")
        }
        for target in remaining {
            guard let handle = target.handle else {
                outcome.errors[target.name.uppercased()] = "无有效句柄"
                continue
            }
            do {
                try await deleteObject(handle: handle, formatCode: target.formatCode)
                outcome.deletedNames.insert(target.name.uppercased())
            } catch {
                outcome.errors[target.name.uppercased()] = error.localizedDescription
                if !(error is PTPIPError) { break }
                if case .responseError = error as! PTPIPError { continue }
                break
            }
        }
        return outcome
    }

    struct SonyContentEntry { let id: UInt32; let names: [String]; let createdUTC: UInt64 }

    static func parseSonyContentsPage(_ data: Data) throws -> (contents: [SonyContentEntry], count: Int) {
        var r = ByteReader(data: data)
        try r.skip(0x90)
        let count = Int(try r.u32())
        guard count >= 0, count <= 1000 else {
            throw PTPIPError.malformedData("索尼内容列表计数异常:\(count)")
        }
        var contents: [SonyContentEntry] = []
        for _ in 0..<count {
            _ = try r.u32()                 // type
            let id = try r.u32()            // content ID
            _ = try r.u32(); _ = try r.u32() // directory/file number
            _ = try r.u32(); _ = try r.u32() // group type/id
            _ = try r.u32()                 // representative
            let created = try r.u64()
            _ = try r.u64(); _ = try r.u64(); _ = try r.u64()
            _ = try r.u32(); _ = try r.u32(); _ = try r.u32()
            let marks = Int(try r.u32())
            guard marks >= 0, marks <= 4096 else { throw PTPIPError.malformedData("shot mark 计数异常") }
            try r.skip(marks)
            let fileCount = Int(try r.u32())
            guard fileCount >= 0, fileCount <= 64 else { throw PTPIPError.malformedData("内容文件计数异常") }
            var names: [String] = []
            for _ in 0..<fileCount {
                _ = try r.u16(); try r.skip(2) // file ID + padding
                let pathLen = Int(try r.u32())
                guard pathLen > 0, pathLen <= 4096, r.remaining >= pathLen else {
                    throw PTPIPError.malformedData("内容路径长度异常")
                }
                var bytes: [UInt8] = []
                for _ in 0..<pathLen { bytes.append(try r.u8()) }
                let path = String(decoding: bytes.filter { $0 != 0 }, as: UTF8.self)
                names.append((path as NSString).lastPathComponent.uppercased())
                _ = try r.u32()             // format
                _ = try r.u64()             // size
                try r.skip(32)              // UMID
                if try r.u32() != 0 { _ = try r.u32(); _ = try r.u32() }
                if try r.u32() != 0 { for _ in 0..<19 { _ = try r.u32() } }
                if try r.u32() != 0 { for _ in 0..<4 { _ = try r.u32() } }
            }
            contents.append(SonyContentEntry(id: id, names: names, createdUTC: created))
        }
        return (contents, count)
    }

    /// PTP 日期格式:YYYYMMDDThhmmss(.s)(Z|±hhmm)
    /// 带时区偏移时按偏移换算;无偏移按本机时区(相机时钟通常与手机同区)。
    static func parsePTPDate(_ s: String) -> Date? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 15 else { return nil }
        let head = String(trimmed.prefix(15)) // YYYYMMDDThhmmss
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        let rest = String(trimmed.dropFirst(15))
        if rest.hasPrefix("Z") || rest.hasPrefix("z") {
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
        } else if let sign = rest.first, sign == "+" || sign == "-" {
            let digits = rest.dropFirst().prefix(4).filter { $0.isNumber }
            if digits.count == 4,
               let hours = Int(digits.prefix(2)),
               let minutes = Int(digits.suffix(2)) {
                let offset = (hours * 3600 + minutes * 60) * (sign == "-" ? -1 : 1)
                formatter.timeZone = TimeZone(secondsFromGMT: offset)
            } else {
                formatter.timeZone = .current
            }
        } else {
            // 可能带小数秒(.s)后跟时区:扫描尾部找 Z 或 ±hhmm
            if rest.contains("Z") || rest.contains("z") {
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
            } else if let idx = rest.firstIndex(where: { $0 == "+" || $0 == "-" }) {
                let tail = String(rest[idx...])
                let digits = tail.dropFirst().prefix(4).filter { $0.isNumber }
                if digits.count == 4,
                   let hours = Int(digits.prefix(2)),
                   let minutes = Int(digits.suffix(2)) {
                    let offset = (hours * 3600 + minutes * 60) * (tail.hasPrefix("-") ? -1 : 1)
                    formatter.timeZone = TimeZone(secondsFromGMT: offset)
                } else {
                    formatter.timeZone = .current
                }
            } else {
                formatter.timeZone = .current
            }
        }
        return formatter.date(from: head)
    }

    /// 下载一个对象到文件(v5 分块续传):
    /// - 默认用 GetPartialObject(0x101B)分块拉取。1.27 尼康
    ///   自适应大块:4MB 起步、连续成功升 8MB(索尼无线明显
    ///   快于尼康,瓶颈在每块一次往返+门调度);被响应码拒绝
    ///   自动减半(下限 1MB)并记住本会话上限。旧注释记录的
    ///   尼康大请求停滞风险由减半兜底+单块超时+断点续传覆盖,
    ///   超时/断线仍抛上层重连续传,不在本连接内盲重试。
    ///   索尼保持 1MB 不变。每块独立走串行门。
    /// - destination 已有部分文件且 resume=true 时从已有大小续传,
    ///   断线重连后不从头再来;expectedSize 已知时下满即停。
    /// - 机身不支持 GetPartialObject(0x2005)或文件 >4GB(32 位偏移
    ///   溢出)时回退整文件 GetObject 流式写盘。
    /// onProgress(已下载字节[含续传部分], 总字节[未知为 -1])
    func downloadObject(
        handle: UInt32,
        to destination: URL,
        expectedSize: Int64 = -1,
        resume: Bool = false,
        onProgress: @escaping (Int64, Int64) -> Void
    ) async throws -> Int64 {
        let fm = FileManager.default
        var offset: Int64 = 0
        if resume,
           let attrs = try? fm.attributesOfItem(atPath: destination.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 {
            offset = size
            if expectedSize > 0, offset >= expectedSize {
                log("[无线] 文件已完整存在(\(offset) 字节),无需重复下载")
                onProgress(offset, expectedSize)
                return offset
            }
            log(String(format: "[无线] 断点续传 handle=0x%08X,从 %lld 字节继续", handle, offset))
        }
        // >4GB:32 位偏移装不下,走整文件流式(不续传)
        if expectedSize > Int64(UInt32.max) || offset > Int64(UInt32.max) {
            log("[无线] 文件超过 4GB,回退整文件 GetObject 下载")
            return try await downloadObjectWhole(handle: handle, to: destination, onProgress: onProgress)
        }
        // build 30:索尼本会话已确认 GetPartialObject 不可用
        // (A7M5 回 0x2009),跳过逐张试错往返直走 GetObject;
        // 有续传进度也只能整文件重下(分片读已确认走不通)
        if sonySDIOEnabled, sonyPartialObjectUnavailable {
            log("[无线] 索尼本会话已确认 GetPartialObject 不可用,跳过分片直走 GetObject\(offset > 0 ? "(续传进度 \(offset) 字节作废,整文件重下)" : "")")
            return try await downloadObjectWhole(handle: handle, to: destination, onProgress: onProgress)
        }
        // 尼康整文件流式优先(build 62 日志定版):GetPartialObject
        // 分块在 Z6II 上恒定 1.2-1.7MB/s(4MB 块 3 秒+,与块大小
        // 无关,瓶颈在相机分块服务/包级 ACK 节奏,不是往返次数);
        // 整文件 GetObject 由相机连续流式发送、本地 1MB 子块
        // 边收边写盘、全程持命令门(索尼同路径实测 17MB/s)。
        // 断线不丢续传:中途断开已落盘部分保留,管理器重连后
        // resume offset>0 自动改走下方 GetPartialObject 从断点
        // 续传;整文件被响应码拒绝且一字节未落盘才回退分块。
        // 索尼不走此分支,原分块/整文件判定不变。
        if !sonySDIOEnabled, offset == 0 {
            do {
                log("[无线] 尼康整文件 GetObject 流式下载(分块仅作断点续传/兜底)")
                return try await downloadObjectWhole(
                    handle: handle, to: destination, onProgress: onProgress)
            } catch let error as PTPIPError {
                let landed = ((try? fm.attributesOfItem(atPath: destination.path))?[.size]
                    as? NSNumber)?.int64Value ?? 0
                guard case .responseError(let code, _) = error, landed == 0 else {
                    throw error
                }
                log(String(format: "[无线] 尼康 GetObject 首包被拒(0x%04X)且无数据落盘,回退 GetPartialObject 分块", code))
            }
        }
        do {
            return try await downloadObjectChunked(
                handle: handle, to: destination,
                expectedSize: expectedSize, startingOffset: offset,
                onProgress: onProgress)
        } catch let error as PTPIPError {
            if case .responseError(let code, _) = error {
                // 索尼 0x2009/0x2005:记入会话标记,后续文件不再试
                // 分片;本文件立即整文件兜底(有续传进度也重下,
                // 否则重连后还会撞同一错误死循环)
                if sonySDIOEnabled, code == 0x2009 || code == 0x2005 {
                    sonyPartialObjectUnavailable = true
                    log(String(format: "[无线] 索尼 GetPartialObject 返回 0x%04X(%@),本会话记住:后续导入直走 GetObject;本文件改整文件下载",
                               code, PTPIPError.responseName(code)))
                    return try await downloadObjectWhole(handle: handle, to: destination, onProgress: onProgress)
                }
                // 尼康等:仅在还没下到任何新数据时回退整文件;
                // 中途断线绝不回退(会把已续传进度清零),抛给上层重连续传
                if offset == 0 {
                    log(String(format: "[无线] GetPartialObject 首块返回错误码 0x%04X,回退整文件 GetObject", code))
                    return try await downloadObjectWhole(handle: handle, to: destination, onProgress: onProgress)
                }
            }
            throw error
        }
    }

    /// 分块下载入口:尼康全程持命令门——旧版每块独立抢门,
    /// 块与块之间排队的缩略图/扫描(优先级 0)会在下一块
    /// 入队前被 release 唤醒插进来,预览/下载原图路径
    /// (不暂停缩略图)被逐块拖慢。持门后缩略图只在整文件
    /// 结束后继续。索尼保持每块独立抢门原样,不回归边拍轮询。
    private func downloadObjectChunked(
        handle: UInt32,
        to destination: URL,
        expectedSize: Int64,
        startingOffset: Int64,
        onProgress: @escaping (Int64, Int64) -> Void
    ) async throws -> Int64 {
        guard !sonySDIOEnabled else {
            return try await downloadObjectChunkedBody(
                handle: handle, to: destination, expectedSize: expectedSize,
                startingOffset: startingOffset, gateHeld: false,
                onProgress: onProgress)
        }
        guard await operationGate.acquire(timeout: 60, priority: 10) else {
            throw PTPIPError.timeout("分块下载等待命令通道超过 60 秒")
        }
        do {
            let written = try await downloadObjectChunkedBody(
                handle: handle, to: destination, expectedSize: expectedSize,
                startingOffset: startingOffset, gateHeld: true,
                onProgress: onProgress)
            operationGate.release()
            return written
        } catch {
            operationGate.release()
            throw error
        }
    }

    private func downloadObjectChunkedBody(
        handle: UInt32,
        to destination: URL,
        expectedSize: Int64,
        startingOffset: Int64,
        gateHeld: Bool,
        onProgress: @escaping (Int64, Int64) -> Void
    ) async throws -> Int64 {
        // 1.27:尼康 4MB 起步→连续 2 块成功升 8MB;响应码拒绝
        // 减半重试同偏移(下限 1MB)并记会话上限。索尼固定 1MB。
        // 尼康首块 1MB:首字节/首进度尽快落地(旧版首块 4MB,
        // 慢 Wi-Fi 下数秒无任何进度像卡在准备阶段),随后
        // 1→4→8MB 升档,总吞吐基本不受影响。索尼固定 1MB 不变。
        var chunkSize: UInt32 = sonySDIOEnabled
            ? 4 * 1024 * 1024
            : min(4 * 1024 * 1024, nikonChunkCeiling)
        var consecutiveSuccesses = 0
        let fm = FileManager.default
        if startingOffset == 0 {
            _ = fm.createFile(atPath: destination.path, contents: nil)
        } else if !fm.fileExists(atPath: destination.path) {
            _ = fm.createFile(atPath: destination.path, contents: nil)
        }
        let fileHandle = try FileHandle(forWritingTo: destination)
        defer { try? fileHandle.close() }
        try fileHandle.seek(toOffset: UInt64(startingOffset))

        var written = startingOffset
        let chunkStarted = Date()
        var lastRateLogAt = Date()
        var lastRateLogBytes = written
        log(String(format: "[无线] → GetPartialObject 分块下载 handle=0x%08X 起点=%lld 总=%lld 块=%uKB%@",
                   handle, startingOffset, expectedSize, chunkSize / 1024,
                   sonySDIOEnabled ? "(索尼固定)" : "(尼康自适应,上限 \(nikonChunkCeiling / 1024)KB)"))
        while true {
            if expectedSize > 0, written >= expectedSize { break }
            let want: UInt32
            if expectedSize > 0 {
                want = UInt32(clamping: min(Int64(chunkSize), expectedSize - written))
            } else {
                want = chunkSize
            }
            // 每块独立操作:参数 = handle, offset, maxBytes。
            // 单块超时按块大小放宽(8MB 慢网也要给够),但封顶
            // 45 秒判定滞抛上层重连续传,不无限挂。
            let data: Data
            do {
                let chunkBase = written
                var lastPartialReport = Date.distantPast
                let reportProgress: (Int) -> Void = { partial in
                    let now = Date()
                    if now.timeIntervalSince(lastPartialReport) >= 0.25 {
                        lastPartialReport = now
                        onProgress(chunkBase + Int64(partial), expectedSize)
                    }
                }
                if gateHeld {
                    // 已持门:直走 Locked 版,块间不释放、不被插队
                    data = try await performOperationLocked(
                        .getPartialObject,
                        parameters: [handle, UInt32(truncatingIfNeeded: written), want],
                        timeout: min(30, max(15, Double(chunkSize) / 262_144)),
                        quiet: true,
                        onDataProgress: reportProgress)
                } else {
                    data = try await performOperation(
                        .getPartialObject,
                        parameters: [handle, UInt32(truncatingIfNeeded: written), want],
                        timeout: min(30, max(15, Double(chunkSize) / 262_144)),
                        quiet: true,
                        priority: 10,
                        onDataProgress: reportProgress)
                }
            } catch let error as PTPIPError {
                // 仅响应码拒绝(协议流仍同步)才减半重试同偏移;
                // 超时/断线时流已不可信,抛上层重连断点续传。
                if !sonySDIOEnabled, chunkSize > 1024 * 1024,
                   case .responseError(let code, _) = error {
                    chunkSize = max(1024 * 1024, chunkSize / 2)
                    nikonChunkCeiling = chunkSize
                    consecutiveSuccesses = 0
                    log(String(format: "[无线] GetPartialObject %uKB 块被拒(0x%04X),降为 %uKB 重试同偏移,本会话上限同步下调",
                               want / 1024, code, chunkSize / 1024))
                    continue
                }
                throw error
            }
            if data.isEmpty {
                if expectedSize > 0, written < expectedSize {
                    throw PTPIPError.malformedData(
                        "分块下载提前结束:已收到 \(written) 字节,相机报告 \(expectedSize) 字节")
                }
                break // 大小未知且返回空块 = 文件结束
            }
            try fileHandle.write(contentsOf: data)
            written += Int64(data.count)
            onProgress(written, expectedSize)
            // 尼康升档:首块 1MB 成功即升 4MB;之后连续 2 块
            // 满块成功且未达会话上限→翻倍至 8MB
            if !sonySDIOEnabled, data.count >= Int(want) {
                consecutiveSuccesses += 1
                if chunkSize < 4 * 1024 * 1024, chunkSize < nikonChunkCeiling {
                    chunkSize = min(nikonChunkCeiling, 4 * 1024 * 1024)
                    consecutiveSuccesses = 0
                    log("[无线] 首块完成,分块升档至 \(chunkSize / 1024)KB")
                } else if consecutiveSuccesses >= 2, chunkSize < nikonChunkCeiling {
                    chunkSize = min(nikonChunkCeiling, chunkSize * 2)
                    consecutiveSuccesses = 0
                    log("[无线] 分块升档至 \(chunkSize / 1024)KB")
                }
            }
            // 速率日志:每约 5 秒一行,不逐块刷屏
            if Date().timeIntervalSince(lastRateLogAt) >= 5 {
                let dt = max(Date().timeIntervalSince(lastRateLogAt), 0.001)
                let rate = Double(written - lastRateLogBytes) / dt / 1_048_576
                log(String(format: "[无线] 下载中 %lld/%lld 字节,近段 %.1f MB/s,块 %uKB",
                           written, expectedSize, rate, chunkSize / 1024))
                lastRateLogAt = Date()
                lastRateLogBytes = written
            }
            // 大小未知时,短块即最后一块
            if expectedSize <= 0, data.count < Int(want) { break }
        }
        try fileHandle.synchronize()
        let chunkElapsed = max(Date().timeIntervalSince(chunkStarted), 0.001)
        log(String(format: "[无线] 分块下载完成:共 %lld 字节(本次 %lld 字节,%.1f 秒,%.1f MB/s,末块 %uKB)",
                   written, written - startingOffset, chunkElapsed,
                   Double(written - startingOffset) / chunkElapsed / 1_048_576,
                   chunkSize / 1024))
        return written
    }

    /// 整文件 GetObject 流式写盘(回退路径:>4GB 或机身不支持分块)。
    /// 经 operationGate 串行化,全程占门。
    private func downloadObjectWhole(
        handle: UInt32,
        to destination: URL,
        onProgress: @escaping (Int64, Int64) -> Void
    ) async throws -> Int64 {
        let gateWaitStarted = Date()
        guard await operationGate.acquire(timeout: 60, priority: 10) else {
            throw PTPIPError.timeout("整文件下载等待命令通道超过 60 秒")
        }
        let gateWaitMs = Int(Date().timeIntervalSince(gateWaitStarted) * 1000)
        if gateWaitMs > 300 {
            log("[计时] 整文件下载命令门等待 \(gateWaitMs)ms")
        }
        let wholeStarted = Date()
        do {
            let written = try await downloadObjectLocked(handle: handle, to: destination, onProgress: onProgress)
            operationGate.release()
            let wholeElapsed = max(Date().timeIntervalSince(wholeStarted), 0.001)
            log(String(format: "[无线] GetObject 下载完成:%lld 字节,%.1f 秒,%.1f MB/s",
                       written, wholeElapsed,
                       Double(written) / wholeElapsed / 1_048_576))
            return written
        } catch {
            operationGate.release()
            throw error
        }
    }

    private func downloadObjectLocked(
        handle: UInt32,
        to destination: URL,
        onProgress: @escaping (Int64, Int64) -> Void
    ) async throws -> Int64 {
        guard let command else { throw PTPIPError.closed }
        transactionID += 1
        let tid = transactionID
        log(String(format: "[无线] → GetObject handle=0x%08X tid=%u", handle, tid))

        var payload = ByteWriter()
        payload.u32(1)
        payload.u16(PTPOperation.getObject.rawValue)
        payload.u32(tid)
        payload.u32(handle)
        try await sendPacket(command, type: .operationRequest, payload: payload.data)

        _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
        let fileHandle = try FileHandle(forWritingTo: destination)
        defer { try? fileHandle.close() }

        var totalBytes: Int64 = -1
        var written: Int64 = 0
        var lastProgressReport = Date.distantPast

        while true {
            // 取消绝不能中途弃流:残留数据会被下一操作误读
            // (日志实测预览取消后 ARW/JPG 对调、缩略图读到整文件)。
            // 取消时掐断连接强制重连,协议流从干净状态重建。
            if Task.isCancelled {
                command.cancel(intentional: false)
                throw CancellationError()
            }
            // 下载阶段超时放宽:只要数据在流动就不算卡死
            let (length, type) = try await readPacketHeader(command, timeout: 25,
                                                            maxLength: 512 * 1024 * 1024)
            let payloadLength = length - 8
            switch type {
            case .startData:
                let body = try await command.receiveExact(payloadLength, timeout: 25)
                var r = ByteReader(data: body)
                _ = try r.u32()
                let rawTotal = try r.u64()
                // 0xFFFF... 是规范里的「总长未知」哨兵;直接 Int64() 转换会溢出崩溃
                totalBytes = rawTotal > UInt64(Int64.max) ? -1 : Int64(rawTotal)
                log("[无线] StartData:文件共 \(totalBytes) 字节")
            case .data, .endData:
                // 负载:tid(4) + 数据;分 256KB 子块读+写,避免大包占内存
                var remaining = payloadLength
                if remaining >= 4 {
                    _ = try await command.receiveExact(4, timeout: 25)
                    remaining -= 4
                }
                while remaining > 0 {
                    let chunkSize = min(remaining, 1_048_576)
                    let chunk = try await command.receiveExact(chunkSize, timeout: 25)
                    try fileHandle.write(contentsOf: chunk)
                    written += Int64(chunk.count)
                    remaining -= chunk.count
                    if Date().timeIntervalSince(lastProgressReport) > 0.2 {
                        lastProgressReport = Date()
                        onProgress(written, totalBytes)
                    }
                }
                if type == .endData {
                    onProgress(written, totalBytes)
                    log("[无线] EndData:已写入 \(written) 字节")
                }
            case .operationResponse:
                let body = try await command.receiveExact(payloadLength, timeout: 25)
                var r = ByteReader(data: body)
                let code = try r.u16()
                log(String(format: "[无线] ← GetObject 响应码 0x%04X(%@)", code, PTPIPError.responseName(code)))
                guard code == 0x2001 else {
                    throw PTPIPError.responseError(code: code, operation: "GetObject")
                }
                if totalBytes > 0, written < totalBytes {
                    throw PTPIPError.malformedData(
                        "下载不完整:收到 \(written) 字节,StartData 报告 \(totalBytes) 字节")
                }
                try fileHandle.synchronize()
                return written
            case .initFail:
                let body = try await command.receiveExact(payloadLength, timeout: 25)
                var r = ByteReader(data: body)
                throw PTPIPError.initFailed(reasonCode: (try? r.u32()) ?? 0)
            default:
                throw PTPIPError.unexpectedPacket(type: type.rawValue, context: "GetObject 数据阶段")
            }
        }
    }
}
