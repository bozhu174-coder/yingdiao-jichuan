import Foundation
import ImageCaptureCore
import UIKit

/// 有线 PTP 直通客户端(v5.6):经 ICCameraDevice.requestSendPTPCommand
/// 在 USB 上直接发标准 PTP 命令,绕开 ImageCaptureCore 目录枚举。
///
/// 背景:v5.5 真机日志显示会话能打开、能力含
/// ICCameraDeviceCanAcceptPTPCommands,但 mediaFiles/contents 恒为 0、
/// deviceDidBecomeReady 永不回调,重开会话也一样——系统目录枚举
/// 没有启动。PTP 直通不依赖目录枚举:自己 GetStorageIDs →
/// 递归 DCIM → GetObjectInfo/GetThumb/GetPartialObject/DeleteObject,
/// 与无线 PTP/IP 共用同一套解析(ByteReader/PTPObjectInfo)。
/// 尼康走标准 PTP;索尼品牌额外走 SDIO 初始化(1.26:USB 上也
/// 尝试 SDIO_OpenSession FunctionMode,再认证三阶段)。
/// A7M5 真机:PC远程下认证+内容传输均 OK、事件正常,但
/// GetStorageIDs 恒 0x2013——该模式不开放存储卡列表(影像
/// 传输/MTP 下系统枚举 179 张)。故存储不可用不再判失败:
/// 返回空并置 sonyStorageUnavailable,管理器进入远程边拍
/// 等待(D215 轮询+内存下载+存储差分探测)。
///
/// 命令块格式(PTP USB 容器,小端):
/// [UInt32 总长][UInt16 类型=1 命令][UInt16 操作码][UInt32 事务号]
/// [UInt32 参数...]
/// 响应容器同构(类型=3,码=响应码);数据阶段单独以 inData 返回,
/// 个别系统版本会带 12 字节容器头(类型=2),解析时自动剥除。
final class WiredPTPClient {
    private weak var camera: ICCameraDevice?
    private var transactionID: UInt32 = 1
    private var didLogFirstResponse = false
    private let gate = AsyncSemaphore(value: 1)
    /// 1.27 尼康流水线读:最多 2 个 GetPartialObject 在飞
    /// (32MB/片×2,缓冲上限约 64MB),重叠相机读卡与 USB 传输;
    /// 索尼绝不走流水线(PC远程 SDIO 语义不变)。
    private let pipelineGate = AsyncSemaphore(value: 2)
    private let tidLock = NSLock()
    private var thumbCacheBytes = 0
    var log: ((String) -> Void)?
    /// 索尼 SDIO 序列开关:管理器按所选品牌设置;准备时先读
    /// GetDeviceInfo 按厂家名校正,绝不把索尼厂商码发给尼康。
    var sonySDIOEnabled = false
    /// 1.26 索尼有线远程边拍:管理器按边拍开关设置(默认关)。
    /// true 时不开启内容传输(不锁屏),走 D25A/D222 使能+
    /// D215 轮询+内存对象下载;存储列表不可用是 PC远程常态。
    var sonyRemoteTetherMode = false
    /// 边拍开关是否真的打开(远程等待但边拍关时为 false):
    /// 关时绝不跑 D222 使能序列,只探测存储。
    var sonyTetherActive = false
    /// 对象信息缓存命名空间(品牌|机型):两品牌同句柄不串缓存。
    var cacheNamespace = "unknown"
    private(set) var sonyStorageUnavailable = false
    private(set) var sonyLastD215Value: UInt16?
    private(set) var sonySaveDestination: UInt16?
    private var sonySDIOOpenSessionAttempted = false
    private var sonyFunctionMode: UInt32?
    private var sonyOperations: [UInt16] = []
    private var sonyD215LastLoggedValue: UInt16?
    private var sonyD215PollError = ""
    private var sonyAuthenticated = false
    private var sonyContentsTransferEnabled = false
    private var sonyPriorityModeAttempted = false
    private var sonyDeviceProperties: [UInt16] = []
    private var sonyManufacturerChecked = false
    private(set) var sonyProfile: SonyModelProfile = .unknown
    private var sonyThumbCache: [String: Data] = [:]
    private var sonyGetThumbFailedExts: Set<String> = []
    /// 本会话已确认标准 GetPartialObject(0x101B)不可用(build 30:
    /// A7M5 回 0x2009)。记住后导入直走 GetObject、缩略图不再试
    /// 标准分片;新会话新 client 自动重置。与无线一致。
    private var sonyPartialObjectUnavailable = false
    /// 本会话已确认 SDIO_GetPartialLargeObject 不支持(0x2005)
    private var sonySDIOPartialUnavailable = false

    init(camera: ICCameraDevice) {
        self.camera = camera
    }

    // MARK: - 底层操作(串行门:同一时刻只允许一个命令在飞)

    /// 发一条 PTP 操作,返回数据阶段载荷;响应码非 OK 抛错。
    /// timeout 秒内无回调按超时抛错(迟到回调被丢弃,不重复 resume)。
    /// outData 为数据流出阶段载荷(索尼 SetExtDevicePropValue 用),
    /// 经 requestSendPTPCommand 的 outData 参数交给框架发送。
    func perform(_ op: PTPOperation, parameters: [UInt32] = [],
                 timeout: TimeInterval = 30, outData: Data? = nil,
                 tidOverride: UInt32? = nil,
                 pipelined: Bool = false,
                 priority: Int = 0) async throws -> Data {
        // 流水线调用走独立 2 并发门;普通命令仍全局串行。
        // 下载 priority>0 插队到已排队的缩略图(最多 6 并发
        // 请求)/扫描 GetObjectInfo 前面——旧版 FIFO 时点导入
        // 要等整队缩略图逐个收尾,是准备延迟主因。只等正在飞
        // 的那一个,不打断在飞命令(协议流安全)。
        let activeGate = pipelined ? pipelineGate : gate
        let gateWaitStarted = Date()
        let queuedAhead = activeGate.waiterCount
        await activeGate.acquire(priority: priority)
        let gateWaitMs = Int(Date().timeIntervalSince(gateWaitStarted) * 1000)
        if gateWaitMs > 300 {
            log?(String(format: "[计时] 有线命令门等待 %dms op=0x%04X 优先级=%d 入队时前方等待者=%d", gateWaitMs, op.rawValue, priority, queuedAhead))
        }
        defer { activeGate.release() }
        // 扫描预取(priority<0)排队期间被取消(早停/换组):
        // 拿到门也别再发命令,免得无用查询堵住缩略图/导入。
        if priority < 0, Task.isCancelled {
            throw PTPIPError.closed
        }
        guard let camera else { throw PTPIPError.closed }
        // SDIO_OpenSession 按规范事务号为 0(与无线一致);
        // 流水线并发分配事务号必须加锁防重复
        tidLock.lock()
        let tid = tidOverride ?? transactionID
        if tidOverride == nil {
            transactionID &+= 1
            if transactionID == 0 { transactionID = 1 }
        }
        tidLock.unlock()

        var writer = ByteWriter()
        writer.u32(UInt32(clamping: 12 + 4 * parameters.count))
        writer.u16(1) // 命令容器
        writer.u16(op.rawValue)
        writer.u32(tid)
        for parameter in parameters { writer.u32(parameter) }
        let command = writer.data

        let (first, second): (Data, Data) = try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func resumeOnce(_ result: Result<(Data, Data), Error>) {
                lock.lock()
                if resumed { lock.unlock(); return }
                resumed = true
                lock.unlock()
                continuation.resume(with: result)
            }
            // 回调参数顺序 Apple 文档表述含糊(「response, data, error」
            // 与旧 selector 的 inData 在前不一致),不赌顺序:两个 Data
            // 都收下,下面按容器类型自动辨认哪个是响应、哪个是数据。
            camera.requestSendPTPCommand(command, outData: outData) { a, b, error in
                if let error {
                    resumeOnce(.failure(error))
                } else {
                    resumeOnce(.success((a, b)))
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                resumeOnce(.failure(PTPIPError.timeout(
                    String(format: "有线 PTP 0x%04X 超时(%.0f 秒)", op.rawValue, timeout))))
            }
        }

        // 自动辨认响应/数据:响应容器类型=3(或裸 2 字节响应码 0x2xxx
        // 且总长很小),数据容器类型=2 或裸载荷。首次调用打 hex 日志,
        // 真机一次即可确认本机 iOS 的实际顺序与容器头有无。
        tidLock.lock()
        let shouldLogFirst = !didLogFirstResponse
        didLogFirstResponse = true
        tidLock.unlock()
        if shouldLogFirst {
            log?(String(format: "[有线PTP] 首次响应辨认 op=0x%04X first=%ld字节[%@] second=%ld字节[%@]",
                        op.rawValue, first.count, Self.hexPrefix(first),
                        second.count, Self.hexPrefix(second)))
        }
        let (response, data) = Self.identify(first: first, second: second)
        var code: UInt16 = 0x2001
        if response.count >= 8 {
            var reader = ByteReader(data: response)
            _ = try? reader.u32()
            let type = (try? reader.u16()) ?? 0
            if type == 3 {
                code = (try? reader.u16()) ?? 0x2001
            } else {
                var bare = ByteReader(data: response)
                code = (try? bare.u16()) ?? 0x2001
            }
        } else if response.count >= 2 {
            var bare = ByteReader(data: response)
            code = (try? bare.u16()) ?? 0x2001
        }
        guard code == 0x2001 else {
            throw PTPIPError.responseError(
                code: code, operation: String(format: "0x%04X", op.rawValue))
        }
        return Self.payload(data)
    }

    private static func hexPrefix(_ data: Data) -> String {
        data.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    /// 辨认回调两个 Data 谁是响应:优先容器类型 3;其次小体积且
    /// 首 2 字节落在响应码范围 0x2000...0x2FFF 的一方;都不像时
    /// 按旧 selector 顺序(first=数据, second=响应)。
    private static func identify(first: Data, second: Data) -> (response: Data, data: Data) {
        func containerType(_ d: Data) -> UInt16? {
            guard d.count >= 12 else { return nil }
            var r = ByteReader(data: d)
            guard let length = try? r.u32(), Int(length) == d.count,
                  let type = try? r.u16() else { return nil }
            return type
        }
        if containerType(first) == 3 { return (first, second) }
        if containerType(second) == 3 { return (second, first) }
        if containerType(first) == 2 { return (second, first) }
        if containerType(second) == 2 { return (first, second) }
        func looksLikeBareResponse(_ d: Data) -> Bool {
            guard d.count >= 2, d.count <= 32 else { return false }
            var r = ByteReader(data: d)
            guard let code = try? r.u16() else { return false }
            return (0x2000...0x2FFF).contains(code)
        }
        if looksLikeBareResponse(first), !looksLikeBareResponse(second) {
            return (first, second)
        }
        return (second, first)
    }

    /// 剥除数据阶段可能带的 12 字节容器头(类型=2)
    private static func payload(_ data: Data) -> Data {
        guard data.count >= 12 else { return data }
        var reader = ByteReader(data: data)
        guard let length = try? reader.u32(), Int(length) == data.count,
              let type = try? reader.u16(), type == 2
        else { return data }
        return data.dropFirst(12)
    }

    // MARK: - 列文件(递归遍历,与无线一致)

    /// 存储卡列表。索尼存储不可用(PC远程常态)时返回空数组
    /// 并置 sonyStorageUnavailable,绝不抛错判失败——管理器
    /// 据此进入远程边拍等待。尼康行为不变(单次标准调用)。
    func storageIDs() async throws -> [UInt32] {
        await checkSonyManufacturerIfNeeded()
        guard sonySDIOEnabled else {
            let data = try await perform(.getStorageIDs, timeout: 15)
            var reader = ByteReader(data: data)
            return try reader.u32Array()
        }
        if sonyRemoteTetherMode {
            // 远程边拍:只发原始 GetStorageIDs 探测,绝不开启
            // 内容传输锁屏。不可用即如实返回空,靠 D215/事件。
            if !sonyAuthenticated {
                do {
                    if sonyTetherActive {
                        try await prepareSonyRemoteTether()
                    } else {
                        try await sonyAuthenticate()
                        await closeSonyContentsTransfer()
                    }
                } catch {
                    log?("[索尼有线边拍] 远程准备失败,仍探测存储:\(error.localizedDescription)")
                }
            }
            return await sonyRawStorageProbe(context: "远程边拍")
        }
        if !sonyAuthenticated || !sonyContentsTransferEnabled {
            do {
                try await prepareSonyContentsTransfer()
            } catch {
                log?("[索尼SDIO] 读卡前准备失败,仍进入 GetStorageIDs 轮询:\(error.localizedDescription)")
            }
        }
        guard sonySDIOEnabled else {
            let data = try await perform(.getStorageIDs, timeout: 15)
            var reader = ByteReader(data: data)
            return try reader.u32Array()
        }
        // 1.26:轮询上限 30 秒/16 次→约 12 秒。A7M5 PC远程
        // 下 16 次全 0x2013 已证明等再久也不会挂载;分阶段
        // 升级只保留有意义的三步,不再试 (1,1,0) 相机选择
        // (可能弹界面)与内容模式关/开循环。等满转远程等待。
        let deadline = Date().addingTimeInterval(12)
        let started = Date()
        var attempt = 0
        var lastResult = "尚未尝试"
        var stageIndex = 0
        let stageTimes: [TimeInterval] = [2.5, 5.5, 8.5]
        let backoffs: [TimeInterval] = [0.5, 1, 1.5, 2, 2.5]
        while true {
            attempt += 1
            let elapsed = Date().timeIntervalSince(started)
            do {
                let data = try await perform(.getStorageIDs, timeout: 15)
                var reader = ByteReader(data: data)
                let ids = try reader.u32Array()
                lastResult = "0x2001(OK),存储卡 \(ids.count) 张"
                log?(String(format: "[索尼SDIO] GetStorageIDs 第 %d 次(已等 %.1fs)← %@%@",
                            attempt, elapsed, lastResult,
                            ids.isEmpty ? "" : ":" + ids.map { String(format: "0x%08X", $0) }.joined(separator: ",")))
                if !ids.isEmpty {
                    sonyStorageUnavailable = false
                    return ids
                }
            } catch let error as PTPIPError {
                if case .responseError(let code, _) = error {
                    lastResult = String(format: "0x%04X(%@)", code, PTPIPError.responseName(code))
                    log?(String(format: "[索尼SDIO] GetStorageIDs 第 %d 次(已等 %.1fs)← %@",
                                attempt, elapsed, lastResult))
                    guard code == 0x2013 || code == 0x2019 else { throw error }
                } else {
                    throw error
                }
            }
            let nowElapsed = Date().timeIntervalSince(started)
            guard Date() < deadline else { break }
            if stageIndex < stageTimes.count, nowElapsed >= stageTimes[stageIndex] {
                let stage = stageIndex
                stageIndex += 1
                log?(String(format: "[索尼SDIO] 存储卡仍未就绪(%.1fs),升级阶段 %d/3…", nowElapsed, stage + 1))
                do {
                    switch stage {
                    case 0:
                        try await prepareSonyContentsTransfer()
                    case 1:
                        await sonyPokePropInfo()
                        try await prepareSonyContentsTransfer()
                    default:
                        try await prepareSonyContentsTransfer(forceReauth: true)
                    }
                } catch {
                    log?("[索尼SDIO] 升级阶段 \(stage + 1) 失败(继续轮询):\(error.localizedDescription)")
                }
                continue
            }
            let backoff = backoffs[min(attempt - 1, backoffs.count - 1)]
            let remain = deadline.timeIntervalSinceNow
            guard remain > 0 else { break }
            log?(String(format: "[索尼SDIO] 等待存储卡就绪,%.1fs 后重试…", min(backoff, remain)))
            try await Task.sleep(for: .seconds(min(backoff, remain)))
        }
        let waited = Date().timeIntervalSince(started)
        sonyStorageUnavailable = true
        log?(String(format: "[索尼SDIO] GetStorageIDs 轮询结束:共 %d 次/%.1fs,最后结果 %@。PC远程模式不开放存储卡列表属常态,不判失败,转远程边拍等待;浏览旧照片请改 USB「影像传输/MTP」重插",
                    attempt, waited, lastResult))
        return []
    }

    /// 原始存储探测(远程模式/等待期差分):单次 GetStorageIDs,
    /// 空/0x2013/0x2019 一律返回空并置标志,其余错误也只记
    /// 日志返回空——等待期探测绝不把连接打成失败。
    private func sonyRawStorageProbe(context: String) async -> [UInt32] {
        do {
            let data = try await perform(.getStorageIDs, timeout: 10)
            var reader = ByteReader(data: data)
            let ids = try reader.u32Array()
            if !ids.isEmpty {
                if sonyStorageUnavailable {
                    log?("[索尼SDIO] \(context)存储探测:存储卡已可用 \(ids.map { String(format: "0x%08X", $0) }.joined(separator: ","))")
                }
                sonyStorageUnavailable = false
            } else {
                sonyStorageUnavailable = true
            }
            return ids
        } catch {
            if !sonyStorageUnavailable {
                log?("[索尼SDIO] \(context)存储探测不可用(等待中,继续 D215/事件):\(error.localizedDescription)")
            }
            sonyStorageUnavailable = true
            return []
        }
    }

    // MARK: - 索尼 SDIO(有线)
    //
    // 1.26 顺序与无线对齐:GetDeviceInfo 校正厂家名
    // →SDIO_OpenSession(1,FunctionMode 2→1,USB 上也尝试;
    // ImageCaptureCore 已开标准会话,被拒/SessionAlreadyOpen
    // 只记日志继续)→Connect(1,0,0)→Connect(2,0,0)
    // →GetExtDeviceInfo(0x012C,1;被拒重跑 1/2 后改 0x00C8,1)
    // →Connect(3,0,0)→使能序列(GetAll 属性表→D25A=1;
    // 远程边拍再加 D312/D313+D222=0x0011)
    // →内容模式才 SetContentsTransferMode(2,1,0),远程模式
    // 绝不开启(锁屏)。数据阶段由框架收发,perform 返回的
    // 载荷即已消费的数据阶段。

    @discardableResult
    private func sonyStep(_ name: String, op: PTPOperation,
                          parameters: [UInt32], outData: Data? = nil,
                          tidOverride: UInt32? = nil) async throws -> Data {
        do {
            let data = try await perform(op, parameters: parameters, timeout: 15, outData: outData, tidOverride: tidOverride)
            log?("[索尼SDIO] \(name) ← 0x2001(OK),数据 \(data.count) 字节")
            return data
        } catch let error as PTPIPError {
            if case .responseError(let code, _) = error {
                log?(String(format: "[索尼SDIO] %@ ← 0x%04X(%@)", name, code, PTPIPError.responseName(code)))
            } else {
                log?("[索尼SDIO] \(name) 失败:\(error.localizedDescription)")
            }
            throw error
        }
    }

    /// 首次准备前读一次 GetDeviceInfo 校正品牌:厂家名非索尼则
    /// 停用 SDIO(防把 0x9201 等索尼码发给尼康);同时拿到声明的
    /// 属性表供 PriorityMode 判断。读失败不阻断,维持品牌开关。
    private func checkSonyManufacturerIfNeeded() async {
        guard !sonyManufacturerChecked else { return }
        sonyManufacturerChecked = true
        do {
            let data = try await perform(.getDeviceInfo, timeout: 15)
            let info = try PTPIPClient.parseDeviceInfo(data)
            log?("[索尼SDIO] 有线设备信息:\(info.manufacturer) \(info.model)")
            if info.manufacturer.uppercased().contains("SONY") {
                if !sonySDIOEnabled {
                    sonySDIOEnabled = true
                    log?("[索尼SDIO] 厂家名为索尼,自动启用 SDIO 序列")
                }
                sonyDeviceProperties = info.devicePropertiesSupported
                sonyOperations = info.operationsSupported
                let sdioOps: [UInt16] = [0x9201, 0x9202, 0x9205, 0x9207,
                                         0x9209, 0x9210, 0x9211, 0x9212]
                log?("[索尼SDIO] 机身声明 SDIO 操作:\(sdioOps.filter { sonyOperations.contains($0) }.map { String(format: "0x%04X", $0) }.joined(separator: ","))(未声明:\(sdioOps.filter { !sonyOperations.contains($0) }.map { String(format: "0x%04X", $0) }.joined(separator: ",")))")
                if let detected = SonyModelProfile.detect(rawModel: info.model) {
                    sonyProfile = detected
                    UserDefaults.standard.set(info.model, forKey: "sonyLastModelRaw")
                    log?("[索尼SDIO] 机型识别:\(detected.displayName)(原始型号 \(info.model),\(detected.generation.label))")
                }
            } else if !info.manufacturer.isEmpty {
                sonySDIOEnabled = false
                sonyRemoteTetherMode = false
                sonyTetherActive = false
                log?("[索尼SDIO] 厂家名非索尼(\(info.manufacturer)),停用 SDIO 序列与索尼边拍标记,走标准 PTP")
            }
        } catch {
            log?("[索尼SDIO] GetDeviceInfo 校正失败,维持品牌开关:\(error.localizedDescription)")
        }
    }

    /// USB 上尝试 SDIO_OpenSession(1.26):无线序列以
    /// SDIO_OpenSession(1,FunctionMode=2 遥控+传输)开头,
    /// 有线旧版因 ImageCaptureCore 已开会话而跳过——A7M5
    /// PC远程下存储恒 0x2013,FunctionMode 未声明是首要
    /// 嫌疑。每 client 只试一次:2 被拒退 1,SessionAlreadyOpen
    /// (0x201E)视为会话可用,其余拒绝/超时只记日志继续认证,
    /// 绝不因此把连接打失败。响应码进日志供真机定位。
    private func sonyTrySDIOOpenSession() async {
        guard !sonySDIOOpenSessionAttempted else { return }
        sonySDIOOpenSessionAttempted = true
        for mode: UInt32 in [2, 1] {
            do {
                _ = try await sonyStep(
                    "SDIO_OpenSession(session=1,FunctionMode=\(mode))",
                    op: .sonySDIOOpenSession, parameters: [1, mode],
                    tidOverride: 0)
                sonyFunctionMode = mode
                log?("[索尼SDIO] SDIO_OpenSession 成功(FunctionMode=\(mode)),继续认证三阶段")
                return
            } catch let error as PTPIPError {
                if case .responseError(let code, _) = error {
                    if code == 0x201E {
                        sonyFunctionMode = mode
                        log?("[索尼SDIO] SDIO_OpenSession(FunctionMode=\(mode))回 SessionAlreadyOpen,会话可用,继续认证")
                        return
                    }
                    log?(String(format: "[索尼SDIO] SDIO_OpenSession FunctionMode=%u 被拒(0x%04X %@)%@",
                                mode, code, PTPIPError.responseName(code),
                                mode == 2 ? ",退 FunctionMode=1" : ",继续认证三阶段"))
                } else {
                    log?("[索尼SDIO] SDIO_OpenSession(FunctionMode=\(mode))未完成(\(error.localizedDescription)),继续认证三阶段")
                    return
                }
            } catch {
                log?("[索尼SDIO] SDIO_OpenSession(FunctionMode=\(mode))失败(\(error.localizedDescription)),继续认证三阶段")
                return
            }
        }
    }

    private func sonyAuthenticate() async throws {
        await sonyTrySDIOOpenSession()
        let versions = sonyProfile.generation.protocolVersions
        log?("[索尼SDIO] 开始认证三阶段(有线 FunctionMode=\(sonyFunctionMode.map { String($0) } ?? "未声明");\(sonyProfile.displayName),\(sonyProfile.generation.label),协议顺序 \(versions.map { String(format: "0x%04X", $0) }.joined(separator: "→")))…")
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
                log?("[索尼SDIO] 认证完成(协议 \(String(format: "0x%04X", version)))")
                return
            } catch let error as PTPIPError {
                lastError = error
                guard case .responseError = error, index + 1 < versions.count else { throw error }
                log?("[索尼SDIO] 本轮认证被拒,换协议版本重跑三阶段…")
            }
        }
        if let lastError { throw lastError }
    }

    private func sonyPokePropInfo() async {
        do {
            let data = try await sonyStep(
                "SDIO_GetAllExtDevicePropInfo(flagDifference=0,flagOption=1)",
                op: .sonySDIOGetAllExtDevicePropInfo, parameters: [0, 1])
            log?("[索尼SDIO] 属性表刷新完成(\(data.count) 字节),继续等存储卡")
        } catch {
            log?("[索尼SDIO] 属性表刷新失败(忽略,继续轮询):\(error.localizedDescription)")
        }
    }


    // MARK: - 索尼有线远程边拍使能(1.26,与无线同序)
    //
    // GetAllExtDevicePropInfo 全量表 → PositionKey 0xD25A=1
    // (按声明 datatype 编码,旧版写死 1 字节且只看
    // DeviceInfo,A7M5 未声明故从未发送)→ D312/D313=2
    // (声明才发)→ 保存目的地 0xD222=0x0011 并回读。
    // 属性解析复用无线 PTPIPClient.parseSonySDIOProperty。

    private func sonyFetchPropTable() async -> [UInt8]? {
        do {
            let data = try await perform(
                .sonySDIOGetAllExtDevicePropInfo, parameters: [0, 1],
                timeout: 10)
            return [UInt8](data)
        } catch {
            log?("[索尼有线边拍] 读取全量属性表失败(忽略):\(error.localizedDescription)")
            return nil
        }
    }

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
                    log?("[索尼有线边拍] PriorityMode 设置失败(可选,忽略):\(error.localizedDescription)")
                }
            } else if !sonyPriorityModeAttempted {
                sonyPriorityModeAttempted = true
                log?("[索尼SDIO] 机身未声明 PriorityMode/PositionKey(0xD25A,DeviceInfo 与全量属性表均无),跳过可选步骤")
            }
            return
        }
        sonyPriorityModeAttempted = true
        log?("[索尼有线边拍] PositionKey 0xD25A 已声明:datatype=0x\(String(format: "%04X", parsed.datatype)) getSet=\(parsed.getSet) isEnabled=\(parsed.isEnabled) current=\(parsed.currentValue)")
        guard parsed.currentValue != 1 else {
            log?("[索尼有线边拍] PositionKey 0xD25A 已是 1(主机优先),不重复设置")
            return
        }
        do {
            try await sonySetExtDeviceProp(
                code: 0xD25A, value: 1, datatype: parsed.datatype,
                label: "PositionKey 0xD25A=1 主机优先")
        } catch {
            log?("[索尼有线边拍] PositionKey 设置失败(可选,忽略):\(error.localizedDescription)")
        }
    }

    private func sonyEnablePostAndLiveView(bytes: [UInt8]) async {
        for (code, name) in [(UInt16(0xD312), "SetPostViewEnable"),
                             (UInt16(0xD313), "SetLiveViewEnable")] {
            guard let parsed = PTPIPClient.parseSonySDIOProperty(
                bytes, code: code),
                parsed.entryLength <= parsed.entry.count
            else {
                log?("[索尼有线边拍] \(name) 0x\(String(format: "%04X", code)) 未在属性表中声明,跳过使能")
                continue
            }
            guard parsed.currentValue != 2 else { continue }
            let size = PTPIPClient.ptpDatatypeSize(parsed.datatype) ?? 2
            var payload = Data()
            for k in 0..<min(size, 8) {
                payload.append(UInt8((UInt64(2) >> (8 * k)) & 0xFF))
            }
            do {
                _ = try await sonyStep(
                    "SDIO_ControlDevice(\(name) 0x\(String(format: "%04X", code))=2 ENABLE)",
                    op: .sonySDIOControlDevice,
                    parameters: [UInt32(code), 1],
                    outData: payload)
            } catch {
                log?("[索尼有线边拍] \(name) 使能失败(忽略):\(error.localizedDescription)")
            }
        }
    }

    /// 远程边拍使能序列:每次激活完整执行,失败只记日志。
    @discardableResult
    func ensureSonySaveDestinationBoth() async -> UInt16? {
        guard sonySDIOEnabled else { return nil }
        guard let bytes = await sonyFetchPropTable() else {
            return sonySaveDestination
        }
        if let d215 = PTPIPClient.parseSonySDIOProperty(bytes, code: 0xD215) {
            let value = UInt16(d215.currentValue & 0xFFFF)
            sonyLastD215Value = value
            log?("[索尼有线边拍] 使能序列:0xD215 当前 \(String(format: "0x%04X", value))(ready=\(value & 0x8000 != 0) count=\(value & 0x7FFF))")
        }
        await sonyEnsurePriorityMode(bytes: bytes)
        await sonyEnablePostAndLiveView(bytes: bytes)
        guard let parsed = PTPIPClient.parseSonySDIOProperty(
            bytes, code: 0xD222) else {
            log?("[索尼有线边拍] 保存目的地 0xD222 未在属性表中找到(数据 \(bytes.count) 字节),请在相机菜单手动确认:网络→连接/遥控拍摄→遥控拍摄设置→静态影像保存目的地=目的地+相机")
            return sonySaveDestination
        }
        let current = UInt16(parsed.currentValue & 0xFFFF)
        sonySaveDestination = current
        log?("[索尼有线边拍] 保存目的地 0xD222 当前 \(PTPIPClient.sonySaveDestinationLabel(current))(datatype=0x\(String(format: "%04X", parsed.datatype)) getSet=\(parsed.getSet) isEnabled=\(parsed.isEnabled))")
        if current == 0x0011 { return current }
        do {
            try await sonySetExtDeviceProp(
                code: 0xD222, value: 0x0011, datatype: parsed.datatype,
                label: "保存目的地 0xD222=0x0011 目的地+相机")
        } catch {
            log?("[索尼有线边拍] 自动设置保存目的地失败:\(error.localizedDescription)。请在相机菜单手动设置静态影像保存目的地=目的地+相机")
            return current
        }
        if let reread = await sonyFetchPropTable(),
           let reparsed = PTPIPClient.parseSonySDIOProperty(
               reread, code: 0xD222) {
            let after = UInt16(reparsed.currentValue & 0xFFFF)
            sonySaveDestination = after
            log?("[索尼有线边拍] 保存目的地 0xD222 回读 \(PTPIPClient.sonySaveDestinationLabel(after))")
            return after
        }
        return sonySaveDestination
    }

    /// 关闭内容传输解锁屏幕(远程等待/边拍激活时)。
    func closeSonyContentsTransfer() async {
        guard sonySDIOEnabled, sonyContentsTransferEnabled else { return }
        do {
            _ = try await sonyStep(
                "SDIO_SetContentsTransferMode(ContentsSelectType=2,TransferMode=0,Additional=0) 关闭内容传输解锁屏幕",
                op: .sonySDIOSetContentsTransferMode, parameters: [2, 0, 0])
            sonyContentsTransferEnabled = false
            log?("[索尼有线边拍] 内容传输模式已关闭,相机屏幕解锁,可正常拍摄")
        } catch {
            log?("[索尼有线边拍] 关闭内容传输被拒(\(error.localizedDescription));若相机仍锁屏,请重插数据线后先开边拍再连接")
        }
    }

    /// 远程边拍准备:认证(含 SDIO_OpenSession)→关内容
    /// 传输→使能序列。绝不开启内容传输。
    func prepareSonyRemoteTether() async throws {
        guard sonySDIOEnabled else { return }
        await checkSonyManufacturerIfNeeded()
        guard sonySDIOEnabled else { return }
        sonyRemoteTetherMode = true
        sonyTetherActive = true
        if !sonyAuthenticated {
            try await sonyAuthenticate()
        }
        await closeSonyContentsTransfer()
        _ = await ensureSonySaveDestinationBoth()
        log?("[索尼有线边拍] 远程拍摄模式就绪:未开启内容传输,相机可拍摄;保存目的地 \(PTPIPClient.sonySaveDestinationLabel(sonySaveDestination));等待 0xD215/事件+存储差分")
    }

    /// 退出远程边拍,恢复内容传输列图(关边拍且存储可用时)。
    func exitSonyRemoteTether() async throws {
        sonyRemoteTetherMode = false
        sonyTetherActive = false
        try await prepareSonyContentsTransfer()
    }

    /// 轮询 0xD215 ObjectInMemory(全量属性表,解析与无线
    /// 共用)。变化才记日志;失败同错只记一次。
    func sonyPollObjectInMemory() async -> UInt16? {
        guard sonySDIOEnabled else { return nil }
        if !sonyAuthenticated {
            do { try await prepareSonyRemoteTether() } catch {
                log?("[索尼有线边拍] 轮询前远程准备失败:\(error.localizedDescription)")
                return nil
            }
        }
        do {
            let data = try await perform(
                .sonySDIOGetAllExtDevicePropInfo, parameters: [0, 1],
                timeout: 10)
            let bytes = [UInt8](data)
            guard let parsed = PTPIPClient.parseSonySDIOProperty(
                bytes, code: 0xD215) else {
                if sonyD215PollError != "未找到0xD215条目" {
                    sonyD215PollError = "未找到0xD215条目"
                    log?("[索尼有线边拍] 0xD215 条目未在属性表中找到(数据 \(bytes.count) 字节),靠事件+存储差分")
                }
                return nil
            }
            sonyD215PollError = ""
            let value = UInt16(parsed.currentValue & 0xFFFF)
            sonyLastD215Value = value
            if value != sonyD215LastLoggedValue {
                let hex = parsed.entry.map { String(format: "%02X", $0) }
                    .joined(separator: " ")
                let previous = sonyD215LastLoggedValue.map {
                    String(format: "0x%04X→", $0)
                } ?? "首次 "
                log?("[索尼有线边拍] 0xD215 \(previous)\(String(format: "0x%04X", value))(ready=\(value & 0x8000 != 0) count=\(value & 0x7FFF)) 条目:\(hex)")
                sonyD215LastLoggedValue = value
            }
            return value
        } catch {
            let message = error.localizedDescription
            if message != sonyD215PollError {
                sonyD215PollError = message
                log?("[索尼有线边拍] 0xD215 轮询失败(忽略,靠事件+存储差分):\(message)")
            }
            return nil
        }
    }

    func prepareSonyContentsTransfer(forceReauth: Bool = false,
                                     contentsParams: [UInt32] = [2, 1, 0]) async throws {
        guard sonySDIOEnabled else { return }
        await checkSonyManufacturerIfNeeded()
        guard sonySDIOEnabled else { return }
        if forceReauth || !sonyAuthenticated {
            sonyContentsTransferEnabled = false
            try await sonyAuthenticate()
        }
        // 1.26:开内容传输前先读全量属性表确认 D25A 声明
        // 并按 datatype 编码设置(旧版只看 DeviceInfo+写死
        // 1 字节,A7M5 从未真正发送过主机优先)。
        if !sonyPriorityModeAttempted {
            await sonyEnsurePriorityMode(bytes: await sonyFetchPropTable())
        }
        _ = try await sonyStep(
            "SDIO_SetContentsTransferMode(ContentsSelectType=\(contentsParams[0]),TransferMode=\(contentsParams[1]),Additional=\(contentsParams[2]))",
            op: .sonySDIOSetContentsTransferMode,
            parameters: contentsParams)
        sonyContentsTransferEnabled = contentsParams[1] == 1
        log?("[索尼SDIO] 内容传输模式已\(sonyContentsTransferEnabled ? "开启" : "关闭"),参数 \(contentsParams)")
    }

    func objectHandles(storageID: UInt32, parent: UInt32) async throws -> [UInt32] {
        let data = try await perform(
            .getObjectHandles,
            parameters: [storageID, 0, parent], timeout: 45)
        var reader = ByteReader(data: data)
        return try reader.u32Array()
    }

    func objectInfo(handle: UInt32,
                    timeout: TimeInterval = 15,
                    priority: Int = 0) async throws -> PTPObjectInfo {
        let data = try await perform(.getObjectInfo, parameters: [handle], timeout: timeout, priority: priority)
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
        info.fileName = try r.ptpString()
        let capture = (try? r.ptpString()) ?? ""
        info.captureDateRaw = capture
        info.captureDate = PTPIPClient.parsePTPDate(capture)
        if r.remaining > 0, let modification = try? r.ptpString() {
            info.modificationDate = PTPIPClient.parsePTPDate(modification)
            if info.captureDate == nil {
                info.captureDate = info.modificationDate
            }
        }
        return info
    }

    // MARK: - 对象信息缓存(v5.8 提速)
    //
    // GetObjectInfo 逐文件串行往返是全卡扫描的瓶颈(3386+ 文件)。
    // 把已查过的信息按 存储卡+句柄 持久化,下次连接同卡直接命中,
    // 只对新句柄发命令。防句柄复用(删图/格式化/换卡后同句柄指向
    // 不同文件):每次扫描前抽验最多 3 个缓存命中,名字+大小对不上
    // 立即整表作废重查。删除文件时同步清掉对应缓存条目。

    private struct CachedInfo: Codable {
        var name: String
        var size: UInt32
        var dateStamp: Double
        var formatCode: UInt16
        var associationType: UInt16
        var isFolder: Bool { formatCode == 0x3001 || (associationType != 0 && size == 0) }
        var date: Date? { dateStamp > 0 ? Date(timeIntervalSince1970: dateStamp) : nil }
    }

    private var infoCache: [String: CachedInfo] = [:]
    private var infoCacheLoaded = false
    private var infoCacheDirty = 0

    private var cacheURL: URL? {
        let docs = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        return docs?.appendingPathComponent("ZTransfer/ptp-info-cache.json")
    }

    private func loadInfoCacheIfNeeded() {
        guard !infoCacheLoaded else { return }
        infoCacheLoaded = true
        guard let url = cacheURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: CachedInfo].self, from: data)
        else { return }
        infoCache = decoded
        // 缓存封顶 24000 条:超限任意淘汰 excess(抽验机制
        // 保证句柄复用安全,淘汰只影响下次扫描速度)
        if infoCache.count > 24_000 {
            for key in Array(infoCache.keys.prefix(infoCache.count - 24_000)) {
                infoCache.removeValue(forKey: key)
            }
            infoCacheDirty += 1
            log?("[有线PTP] 对象信息缓存超限,已淘汰至 \(infoCache.count) 条")
        }
        log?("[有线PTP] 对象信息缓存载入 \(infoCache.count) 条")
    }

    private var lastCacheSaveAt = Date.distantPast
    private let cacheSaveQueue = DispatchQueue(
        label: "ZTransfer.ptpInfoCacheSave", qos: .utility)

    /// 落盘节流+异步:旧版扫描中每满 200 条就同步编码整个
    /// 缓存(可达 24000 条/数 MB)并原子写,扫描越久单次越贵,
    /// 直接卡在枚举路径上。现在非强制保存最多每 2 秒一次且
    /// 在后台队列编码快照;扫描收尾 force 同步落盘保证持久化。
    private func saveInfoCache(force: Bool = false,
                               immediate: Bool = false) {
        guard infoCacheDirty > 0, let url = cacheURL else { return }
        if !force, !immediate,
           Date().timeIntervalSince(lastCacheSaveAt) < 2 { return }
        infoCacheDirty = 0
        lastCacheSaveAt = Date()
        if infoCache.count > 24_000 {
            for key in Array(infoCache.keys.prefix(infoCache.count - 24_000)) {
                infoCache.removeValue(forKey: key)
            }
        }
        let snapshot = infoCache
        let write = {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
        if force {
            // 等后台在飞的旧快照先写完,免得它后写覆盖新快照
            cacheSaveQueue.sync(execute: write)
        } else {
            cacheSaveQueue.async(execute: write)
        }
    }

    private func cacheKey(storage: UInt32, handle: UInt32) -> String {
        "\(cacheNamespace)|\(storage)-\(handle)"
    }

    /// 删除后清缓存:该句柄可能被相机复用给新文件,不能再命中旧信息。
    func invalidateCache(handle: UInt32) {
        loadInfoCacheIfNeeded()
        let suffix = "-\(handle)"
        let keys = infoCache.keys.filter {
            $0.hasPrefix("\(cacheNamespace)|") && $0.hasSuffix(suffix)
        }
        for key in keys { infoCache.removeValue(forKey: key) }
        if !keys.isEmpty {
            infoCacheDirty += keys.count
            // 删除失效不等节流窗口,立即后台落盘(防句柄复用
            // 命中旧信息);批量删除时快照在后台串行写。
            saveInfoCache(immediate: true)
        }
    }

    /// 扫描结果:items 为本次新查/命中得到的文件(不含 knownHandles 跳过的),
    /// complete=false 表示日期组早停、卡内还有更旧文件未读。
    struct ScanResult {
        var items: [CameraFileItem]
        var complete: Bool
        var cacheHits: Int
        var infoRequests: Int
        /// 1.26 索尼 PC远程存储列表不可用:items 为空但不是
        /// 失败,管理器进入远程边拍等待而非报错。
        var storageUnavailable: Bool = false
    }

    /// 扫描文件(提速版):
    /// - 尼康深度优先直达照片:根目录一见到 DCIM 就立即下钻,
    ///   DCIM 内一见到最新序号文件夹(句柄降序第一个 xxxNIKON)
    ///   立即下钻,不再先逐个查完 PRIVATE/其余序号文件夹的
    ///   信息才开始出图(旧版队列按名字降序,PRIVATE 还排在
    ///   DCIM 前面)。索尼保持旧队列顺序不变,不回归。
    /// - 句柄降序(新文件在前),首批 12 张即发布;慢卡时首批
    ///   满 4 张且已等 0.4 秒也先发布,不干等凑满。
    /// - 尼康 GetObjectInfo 预取:提前把接下来最多 4 条查询
    ///   以低优先级排进串行命令门,上一条完成即刻发下一条,
    ///   消费端处理(缓存/分组/发布)与查询重叠;线缆上仍是
    ///   一条命令在飞,不改变 PTP 请求-响应语义。缩略图(0)/
    ///   导入(>0)/列文件夹(0)都可插队到预取前面。
    /// - maxDateGroups 非 nil 时日期组早停:集满所需拍摄日组
    ///   且连续 30 个更旧文件后停止;knownHandles 已知文件也
    ///   用缓存日期参与早停判定,边拍轮询不再走完整卡句柄表。
    /// - 对象信息走持久缓存,同卡重连只查新句柄;缓存落盘
    ///   节流异步,收尾强制同步。
    func scanFiles(knownHandles: Set<UInt32> = [],
                   maxDateGroups: Int? = nil,
                   onBatch: @escaping ([CameraFileItem]) -> Void) async throws -> ScanResult {
        let entryAt = Date()
        loadInfoCacheIfNeeded()
        let storages = try await storageIDs()
        if storages.isEmpty {
            log?("[有线PTP] 无可用存储卡列表(索尼 PC远程常态),返回等待状态,不判失败")
            return ScanResult(items: [], complete: false, cacheHits: 0,
                              infoRequests: 0, storageUnavailable: true)
        }
        log?("[有线PTP] 存储卡:\(storages.map { String(format: "0x%08X", $0) }.joined(separator: ", "))")
        let scanStarted = Date()
        var all: [CameraFileItem] = []
        var batch: [CameraFileItem] = []
        var batchThreshold = 12
        var lastBatchFlushAt = entryAt
        var firstBatchPublished = false
        var cacheHits = 0
        var infoRequests = 0
        var prefetchIssued = 0
        var infoFailures = 0
        var failedHandles: [(storage: UInt32, handle: UInt32)] = []
        var nextVerifyAtHit = 0
        var dateGroups: [String] = []       // 按出现顺序的拍摄日(新→旧)
        var allowedDays: Set<String> = []
        var outOfGroupStreak = 0
        var earlyStopped = false
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        // 同日文件连续出现:缓存当日区间,免每文件跑 DateFormatter
        var cachedDayKey = ""
        var cachedDayStart = Date.distantPast
        var cachedDayEnd = Date.distantPast

        func flushBatch(force: Bool = false) {
            guard !batch.isEmpty else { return }
            let waited = Date().timeIntervalSince(lastBatchFlushAt)
            let timed = firstBatchPublished
                ? (batch.count >= 8 && waited > 0.8)
                : (batch.count >= 4 && waited > 0.4)
            guard force || batch.count >= batchThreshold || timed else { return }
            if !firstBatchPublished {
                firstBatchPublished = true
                log?(String(format: "[有线PTP] 首批 %d 张已发布(距扫描开始 %.2f 秒)",
                            batch.count, Date().timeIntervalSince(entryAt)))
            }
            onBatch(batch)
            batch = []
            batchThreshold = 96
            lastBatchFlushAt = Date()
        }

        // 日期组早停判定(新查/缓存命中/已知文件共用):
        // 集满所需组数后,连续 30 个组外旧文件即停。
        func noteDate(_ date: Date?) {
            guard let limit = maxDateGroups, !earlyStopped else { return }
            guard let date else { return }
            let day: String
            if date >= cachedDayStart, date < cachedDayEnd {
                day = cachedDayKey
            } else {
                let start = Calendar.current.startOfDay(for: date)
                cachedDayStart = start
                cachedDayEnd = Calendar.current.date(
                    byAdding: .day, value: 1, to: start) ?? start
                cachedDayKey = dayFormatter.string(from: start)
                day = cachedDayKey
            }
            if !dateGroups.contains(day) {
                dateGroups.append(day)
                allowedDays = Set(dateGroups.prefix(limit))
            }
            guard dateGroups.count > limit else { return }
            if allowedDays.contains(day) {
                outOfGroupStreak = 0
            } else {
                outOfGroupStreak += 1
                if outOfGroupStreak >= 30 {
                    earlyStopped = true
                    log?("[有线PTP] 日期组早停:已集满 \(limit) 个拍摄日组,跳过更旧文件")
                }
            }
        }

        // 尼康 GetObjectInfo:8 秒超时+超时/忙重试一次(旧 15 秒
        // 单次,慢响应逐个拖全卡);预取查询低优先级排队。
        // 索尼保持 15 秒单次、全局串行,不回归。
        func scanObjectInfo(_ handle: UInt32,
                            prefetched: Bool = false) async -> PTPObjectInfo? {
            if sonySDIOEnabled {
                return try? await objectInfo(handle: handle)
            }
            let priority = prefetched ? -10 : 0
            do {
                return try await objectInfo(
                    handle: handle, timeout: 8, priority: priority)
            } catch let error as PTPIPError {
                let retryable: Bool
                switch error {
                case .timeout: retryable = true
                case .responseError(let code, _): retryable = code == 0x2019
                default: retryable = false
                }
                guard retryable, !Task.isCancelled else { return nil }
                try? await Task.sleep(for: .seconds(0.4))
                return try? await objectInfo(
                    handle: handle, timeout: 8, priority: priority)
            } catch {
                return nil
            }
        }

        // 预取池:键为缓存键,值是已排进命令门的查询任务。
        // 结果按句柄降序消费,发布顺序与旧版一致。
        var prefetch: [String: Task<PTPObjectInfo?, Never>] = [:]
        let prefetchEnabled = !sonySDIOEnabled

        func cancelPrefetch() {
            for task in prefetch.values { task.cancel() }
            prefetch = [:]
        }

        struct ScanFrame {
            var handles: [UInt32]
            var index: Int
            var depth: Int
        }

        // 把当前文件夹接下来几条缓存未命中查询提前排进命令门。
        // 浅层(根/DCIM,多为文件夹)窗口 2,照片层窗口 4;
        // 前瞻扫描封顶 64 个句柄,已知/命中密集时不做 O(n²) 扫。
        func topUpPrefetch(storage: UInt32, frame: ScanFrame) {
            guard prefetchEnabled, !earlyStopped else { return }
            let window = frame.depth >= 2 ? 4 : 2
            guard prefetch.count < window else { return }
            var cursor = frame.index
            var scanned = 0
            while prefetch.count < window,
                  cursor < frame.handles.count, scanned < 64 {
                let handle = frame.handles[cursor]
                cursor += 1
                scanned += 1
                if knownHandles.contains(handle) { continue }
                let key = cacheKey(storage: storage, handle: handle)
                if infoCache[key] != nil || prefetch[key] != nil {
                    continue
                }
                infoRequests += 1
                prefetchIssued += 1
                prefetch[key] = Task { await scanObjectInfo(handle, prefetched: true) }
            }
        }

        // 尼康优先下钻的文件夹:DCIM 本身、序号文件夹
        // (100NIKON)、日期文件夹(20261213)。
        func isPriorityFolder(_ name: String) -> Bool {
            let upper = name.uppercased()
            if upper == "DCIM" { return true }
            let chars = Array(upper)
            if chars.count >= 4,
               chars[0].isNumber, chars[1].isNumber,
               chars[2].isNumber, chars[3].isLetter {
                return true
            }
            if chars.count >= 8,
               chars.prefix(8).allSatisfy({ $0.isNumber }) {
                return true
            }
            return false
        }

        // 列文件夹:尼康失败重试一次再跳过(整分支丢失代价大);
        // 索尼保持单次,差分轮询下轮自愈。
        func fetchHandles(storage: UInt32,
                          parent: UInt32) async -> [UInt32]? {
            do {
                return try await objectHandles(
                    storageID: storage, parent: parent)
            } catch {
                if !sonySDIOEnabled,
                   let retry = try? await objectHandles(
                       storageID: storage, parent: parent) {
                    log?("[有线PTP] 列文件夹重试成功 parent=0x\(String(parent, radix: 16))")
                    return retry
                }
                log?("[有线PTP] 列文件夹失败 parent=0x\(String(parent, radix: 16)):\(error.localizedDescription),跳过该分支")
                return nil
            }
        }

        for storage in storages {
            if earlyStopped { break }
            // 待访文件夹队列(名字供排序);尼康优先下钻时把当前
            // 文件夹剩余句柄压栈,下钻返回后再继续,顺序不丢。
            var queue: [(parent: UInt32, depth: Int, name: String)] =
                [(0xFFFF_FFFF, 0, "")]
            var stack: [ScanFrame] = []
            var current: ScanFrame?
            var visitedFolders: Set<UInt32> = []
            var folderCount = 0
            while !earlyStopped {
                if current == nil
                    || current!.index >= current!.handles.count {
                    if let suspended = stack.popLast() {
                        current = suspended
                        continue
                    }
                    guard !queue.isEmpty else { break }
                    // 尼康 DCIM 排最前(旧版名字降序 PRIVATE 在
                    // DCIM 前,白查一整个分支才出图);其余名字
                    // 降序,最新序号文件夹在前。索尼顺序不变。
                    queue.sort { a, b in
                        if !sonySDIOEnabled {
                            let aDCIM = a.name.uppercased() == "DCIM"
                            let bDCIM = b.name.uppercased() == "DCIM"
                            if aDCIM != bDCIM { return aDCIM }
                        }
                        return a.name > b.name
                    }
                    let next = queue.removeFirst()
                    guard next.depth <= 6, folderCount <= 200 else {
                        continue
                    }
                    guard let handles = await fetchHandles(
                        storage: storage, parent: next.parent)
                    else { continue }
                    // 句柄降序:新拍文件句柄通常更大,最近照片先出
                    current = ScanFrame(
                        handles: handles.sorted(by: >),
                        index: 0, depth: next.depth)
                    continue
                }
                var frame = current!
                topUpPrefetch(storage: storage, frame: frame)
                let handle = frame.handles[frame.index]
                frame.index += 1
                current = frame
                let key = cacheKey(storage: storage, handle: handle)
                if knownHandles.contains(handle) {
                    // 已知文件不查询,但用缓存日期参与早停:
                    // 边拍轮询集满最近组+30 个旧文件即停,
                    // 不再每轮走完整卡句柄表。
                    if let cached = infoCache[key], !cached.isFolder {
                        noteDate(cached.date)
                    } else if maxDateGroups != nil {
                        // 已知但无缓存日期:保守重置连串计数,不误停
                        outOfGroupStreak = 0
                    }
                    continue
                }
                var info: CachedInfo?
                if let cached = infoCache[key] {
                    // 抽验缓存:首个命中+每 750 次命中再抽验,
                    // 覆盖新旧文件夹(旧版只验最前 3 个);
                    // 句柄复用时名字/大小会对不上→整表作废
                    if cacheHits >= nextVerifyAtHit {
                        nextVerifyAtHit = cacheHits + 750
                        infoRequests += 1
                        if let fresh = await scanObjectInfo(handle) {
                            if fresh.fileName == cached.name
                                && fresh.compressedSize == cached.size {
                                info = cached
                                cacheHits += 1
                            } else {
                                log?("[有线PTP] 缓存抽验不一致(句柄已复用),整表作废重查")
                                infoCache = [:]
                                infoCacheDirty += 1
                                nextVerifyAtHit = Int.max
                                info = CachedInfo(
                                    name: fresh.fileName, size: fresh.compressedSize,
                                    dateStamp: fresh.captureDate?.timeIntervalSince1970 ?? 0,
                                    formatCode: fresh.formatCode,
                                    associationType: fresh.associationType)
                                infoCache[key] = info
                            }
                        } else {
                            info = cached
                            cacheHits += 1
                        }
                    } else {
                        info = cached
                        cacheHits += 1
                    }
                }
                if info == nil {
                    let fresh: PTPObjectInfo?
                    if let task = prefetch.removeValue(forKey: key) {
                        fresh = await task.value
                    } else {
                        infoRequests += 1
                        fresh = await scanObjectInfo(handle)
                    }
                    guard let fresh else {
                        infoFailures += 1
                        failedHandles.append((storage, handle))
                        continue
                    }
                    let entry = CachedInfo(
                        name: fresh.fileName, size: fresh.compressedSize,
                        dateStamp: fresh.captureDate?.timeIntervalSince1970 ?? 0,
                        formatCode: fresh.formatCode,
                        associationType: fresh.associationType)
                    infoCache[key] = entry
                    infoCacheDirty += 1
                    // 200 条触发落盘(节流异步,见 saveInfoCache):
                    // 扫描被打断/App 被杀少丢缓存
                    if infoCacheDirty >= 200 { saveInfoCache() }
                    info = entry
                }
                guard let entry = info else { continue }
                if entry.isFolder {
                    if visitedFolders.insert(handle).inserted {
                        folderCount += 1
                        let childDepth = frame.depth + 1
                        // 尼康见到 DCIM/最新序号文件夹立即下钻:
                        // 不等同级其余文件夹逐个查完。列子文件
                        // 夹失败则跳过该分支(与旧版一致)。
                        if !sonySDIOEnabled,
                           isPriorityFolder(entry.name),
                           childDepth <= 6, folderCount <= 200,
                           let childHandles = await fetchHandles(
                               storage: storage, parent: handle) {
                            if let suspended = current,
                               suspended.index < suspended.handles.count {
                                stack.append(suspended)
                            }
                            current = ScanFrame(
                                handles: childHandles.sorted(by: >),
                                index: 0, depth: childDepth)
                        } else {
                            queue.append((handle, childDepth, entry.name))
                        }
                    }
                    continue
                }
                guard entry.size > 0, !entry.name.isEmpty else { continue }
                let item = CameraFileItem(
                    id: "ptp-\(storage)-\(handle)",
                    name: entry.name,
                    sizeBytes: Int64(entry.size),
                    date: entry.date,
                    handle: handle)
                all.append(item)
                batch.append(item)
                flushBatch()
                noteDate(entry.date)
            }
            cancelPrefetch()
        }
        // 信息查询失败的文件末尾统一重试一轮——旧版直接跳过
        // 且 complete=true,「全部」永远读不全还不自知。
        // 重试仍失败则 complete=false 触发补扫。
        if !failedHandles.isEmpty, !earlyStopped {
            var stillFailed = 0
            for (storage, handle) in failedHandles {
                guard let fresh = await scanObjectInfo(handle),
                      !fresh.fileName.isEmpty, fresh.compressedSize > 0 else {
                    stillFailed += 1
                    continue
                }
                let entry = CachedInfo(
                    name: fresh.fileName, size: fresh.compressedSize,
                    dateStamp: fresh.captureDate?.timeIntervalSince1970 ?? 0,
                    formatCode: fresh.formatCode,
                    associationType: fresh.associationType)
                infoCache[cacheKey(storage: storage, handle: handle)] = entry
                infoCacheDirty += 1
                if entry.isFolder { continue }
                let item = CameraFileItem(
                    id: "ptp-\(storage)-\(handle)",
                    name: entry.name,
                    sizeBytes: Int64(entry.size),
                    date: entry.date,
                    handle: handle)
                all.append(item)
                batch.append(item)
                flushBatch()
            }
            log?("[有线PTP] 失败句柄重试:\(failedHandles.count - stillFailed)/\(failedHandles.count) 恢复")
            infoFailures = stillFailed
        }
        flushBatch(force: true)
        saveInfoCache(force: true)
        let scanElapsed = max(Date().timeIntervalSince(scanStarted), 0.001)
        log?(String(format: "[有线PTP] 扫描完成:文件 %d 个,缓存命中 %d,实际查询 %d 次(预取 %d),失败 %d,耗时 %.1f 秒(%.0f 文件/秒)%@",
                    all.count, cacheHits, infoRequests, prefetchIssued,
                    infoFailures,
                    scanElapsed, Double(all.count) / scanElapsed,
                    earlyStopped ? ",已早停(还有更旧文件未读)" : ""))
        return ScanResult(items: all, complete: !earlyStopped && infoFailures == 0,
                          cacheHits: cacheHits, infoRequests: infoRequests)
    }

    // MARK: - 缩略图 / 下载 / 删除

    /// 缩略图:尼康 GetThumb 原样;索尼 GetThumb 失败/空/非 JPEG
    /// 时分片读头部 256KB→1MB 提取内嵌 JPEG(与无线一致,build 20)。
    func thumbnail(handle: UInt32, fileName: String = "",
                   sizeBytes: Int64 = -1) async throws -> Data {
        guard sonySDIOEnabled else {
            // 尼康缩略图也走缓存(滚动回看不重复发命令)+
            // 10 秒超时,超时/忙重试一次
            let nikonKey = "nikon|\(handle)|\(fileName)|\(sizeBytes)"
            if let cached = sonyThumbCache[nikonKey] { return cached }
            var lastError: Error?
            for attempt in 0..<2 {
                do {
                    let data = try await perform(
                        .getThumb, parameters: [handle], timeout: 10)
                    guard !data.isEmpty else {
                        throw PTPIPError.malformedData("GetThumb 返回空数据")
                    }
                    cacheSonyThumb(nikonKey, data)
                    return data
                } catch let error as PTPIPError {
                    lastError = error
                    let retryable: Bool
                    switch error {
                    case .timeout: retryable = true
                    case .responseError(let code, _): retryable = code == 0x2019
                    default: retryable = false
                    }
                    guard retryable, attempt == 0 else { throw error }
                    try? await Task.sleep(for: .seconds(0.3))
                }
            }
            throw lastError ?? PTPIPError.malformedData("GetThumb 失败")
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        let cacheKey = "\(handle)|\(fileName)|\(sizeBytes)"
        if let cached = sonyThumbCache[cacheKey] {
            log?("[索尼缩略图] 缓存命中 \(fileName)(\(cached.count) 字节)")
            return cached
        }
        var getThumbError: Error?
        if !sonyGetThumbFailedExts.contains(ext) {
            do {
                let data = try await perform(.getThumb, parameters: [handle], timeout: 15)
                // build 30:A7M5 的 GetThumb 载荷不以 FFD8FF 开头
                // (疑似带索尼头),扫描 SOI 提取 JPEG 流并校验解码;
                // 提取成功绝不把该扩展名标为失败。日志带首 16 字节
                // 与 SOI 偏移,真机可确认索尼头的实际形状。
                let soiText = EmbeddedJPEGExtractor.firstJPEGSOIOffset(in: data)
                    .map { String($0) } ?? "无"
                if let extracted = EmbeddedJPEGExtractor.extractJPEGStream(from: data) {
                    log?("[索尼缩略图] GetThumb 成功 \(fileName):载荷 \(data.count) 字节,首16字节 \(EmbeddedJPEGExtractor.hexPrefix(data)),SOI偏移 \(soiText),\(extracted.path)")
                    cacheSonyThumb(cacheKey, extracted.data)
                    return extracted.data
                }
                getThumbError = PTPIPError.malformedData(
                    "GetThumb 载荷内无可解码 JPEG(\(data.count) 字节,首16字节 \(EmbeddedJPEGExtractor.hexPrefix(data)),SOI偏移 \(soiText))")
            } catch {
                getThumbError = error
            }
            sonyGetThumbFailedExts.insert(ext)
            log?("[索尼缩略图] GetThumb 不可用(\(getThumbError?.localizedDescription ?? "未知")),\(fileName) 改 SDIO 分片读头部提取内嵌 JPEG;同类 .\(ext) 后续直接走兜底")
        }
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
            // 小图;ARW 整文件几十 MB,绝不为缩略图整下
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

    /// 缩略图数据缓存(尼康/索尼共用):条数+字节双封顶
    /// (160 条 / 24MB,单条 >2MB 不缓存),防大图缩略图爆内存。
    private func cacheSonyThumb(_ key: String, _ data: Data) {
        guard data.count <= 2 * 1024 * 1024 else { return }
        if let old = sonyThumbCache[key] {
            thumbCacheBytes -= old.count
        }
        sonyThumbCache[key] = data
        thumbCacheBytes += data.count
        while sonyThumbCache.count > 160
                || thumbCacheBytes > 24 * 1024 * 1024 {
            guard let victim = sonyThumbCache.keys.first(where: { $0 != key }),
                  let evicted = sonyThumbCache.removeValue(forKey: victim)
            else { break }
            thumbCacheBytes -= evicted.count
        }
    }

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
            log?("[索尼缩略图] 已读头部 \(head.count) 字节 \(fileName),尝试提取…")
            if let result = EmbeddedJPEGExtractor.extract(from: head, fileName: fileName) {
                log?("[索尼缩略图] 提取成功 \(fileName):\(result.path)")
                return result.data
            }
            if sizeBytes > 0, Int64(head.count) >= sizeBytes { break }
        }
        if let result = EmbeddedJPEGExtractor.truncatedJPEGHead(from: head, fileName: fileName) {
            log?("[索尼缩略图] 无内嵌图,最后手段 \(fileName):\(result.path)")
            return result.data
        }
        throw PTPIPError.malformedData(
            "头部 \(head.count) 字节内未找到可解码的内嵌 JPEG")
    }

    /// 读一段文件头部(build 30,与无线一致):索尼
    /// SDIO_GetPartialLargeObject(0x9211,参数 handle/OffsetLower/
    /// OffsetUpper/MaxBytes)优先——A7M5 标准 GetPartialObject 全
    /// 文件回 0x2009,旧版只在 0x2005 时退 SDIO 永远走不到。SDIO
    /// 被拒且本会话未确认标准分片不可用时试一次标准分片兼容旧
    /// 机型;它回 0x2009/0x2005 即记入会话标记,后续不再试。
    private func sonyReadHeadChunk(handle: UInt32, offset: Int64,
                                   want: UInt32, fileName: String) async throws -> Data {
        if !sonySDIOPartialUnavailable {
            do {
                return try await perform(
                    .sonySDIOGetPartialLargeObject,
                    parameters: [handle,
                                 UInt32(truncatingIfNeeded: offset),
                                 UInt32(truncatingIfNeeded: offset >> 32),
                                 want],
                    timeout: 20)
            } catch let error as PTPIPError {
                guard case .responseError(let code, _) = error else { throw error }
                if code == 0x2005 { sonySDIOPartialUnavailable = true }
                log?(String(format: "[索尼缩略图] SDIO_GetPartialLargeObject 返回 0x%04X(%@) %@,改试标准 GetPartialObject",
                            code, PTPIPError.responseName(code), fileName))
                if sonyPartialObjectUnavailable { throw error }
            }
        } else if sonyPartialObjectUnavailable {
            throw PTPIPError.malformedData(
                "本会话已确认 SDIO 与标准分片读均不可用,跳过头部提取")
        }
        do {
            return try await perform(
                .getPartialObject,
                parameters: [handle, UInt32(truncatingIfNeeded: offset), want],
                timeout: 20)
        } catch let error as PTPIPError {
            if case .responseError(let code, _) = error,
               code == 0x2009 || code == 0x2005 {
                sonyPartialObjectUnavailable = true
                log?(String(format: "[索尼] GetPartialObject 返回 0x%04X(%@),本会话记住:后续导入直走 GetObject、缩略图不再试标准分片",
                            code, PTPIPError.responseName(code)))
            }
            throw error
        }
    }

    /// 缩略图最后手段(仅 JPG):整文件 GetObject,先从头部 2MB
    /// 提取内嵌 JPEG,提取不到再整图降采样 600px 重编码小图;
    /// 缓存的永远是小图,不是整文件。
    private func sonyWholeObjectThumb(handle: UInt32,
                                      fileName: String) async throws -> Data {
        log?("[索尼缩略图] 最后手段 GetObject 整文件 \(fileName)(仅 JPG)…")
        let started = Date()
        let data = try await perform(.getObject, parameters: [handle], timeout: 300)
        let elapsed = max(Date().timeIntervalSince(started), 0.001)
        log?(String(format: "[索尼缩略图] GetObject 完成 %@:%d 字节,%.1f 秒,%.1f MB/s",
                    fileName, data.count, elapsed,
                    Double(data.count) / elapsed / 1_048_576))
        let head = Data(data.prefix(2 * 1024 * 1024))
        if let result = EmbeddedJPEGExtractor.extract(from: head, fileName: fileName) {
            log?("[索尼缩略图] GetObject 后提取成功 \(fileName):\(result.path)")
            return result.data
        }
        if let image = ImageDownscaler.image(fromData: data, maxPixel: 600),
           let jpeg = image.jpegData(compressionQuality: 0.85) {
            log?("[索尼缩略图] GetObject 后降采样成功 \(fileName):\(jpeg.count) 字节")
            return jpeg
        }
        throw PTPIPError.malformedData("GetObject 整文件仍解不出缩略图:\(fileName)")
    }

    /// 分片下载。1.27 尼康提速:32MB/片×2 路流水线并发读
    /// (单片 64MB 重试代价与进度粒度太差,32×2 缓冲同为
    /// 约 64MB 但重叠读卡/USB/落盘);流水线中断从已落盘
    /// 偏移串行续传(8MB 片+重试),首片被拒逐级缩小分片,
    /// 最后才整文件 GetObject 兜底。索尼保持 16MB 串行与
    /// 原有 0x2009/0x2005 会话标记语义,绝不流水线。
    /// 落盘后校验大小由调用方负责;逐文件 MB/s 进日志。
    func download(handle: UInt32, to dest: URL, expectedSize: Int64,
                  progress: @escaping (Double) -> Void) async throws -> URL {
        try? FileManager.default.removeItem(at: dest)
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let fileHandle = try FileHandle(forWritingTo: dest)
        defer { try? fileHandle.close() }

        let total = expectedSize > 0 ? expectedSize : 0
        // 尼康首片 4MB 串行高优先:首进度尽快落地(旧版首片
        // 32MB,进度条要等 32MB 全到才动,像卡在准备阶段);
        // 首片完成后剩余 >16MB 再走 32MBx2 流水线,吞吐不变。
        // 索尼保持 16MB 串行不变。
        var chunkSize: UInt32 = sonySDIOEnabled
            ? 16 * 1024 * 1024 : 4 * 1024 * 1024
        var offset: Int64 = 0
        var modeLabel = sonySDIOEnabled
            ? "GetPartialObject分片16MB" : "GetPartialObject首片4MB+流水线32MBx2"
        let downloadStarted = Date()
        progress(0)
        // build 30:索尼本会话已确认 GetPartialObject 不可用
        // (A7M5 回 0x2009),跳过逐张试错直走 GetObject
        var usePartial = total > 0 && total <= Int64(UInt32.max)
            && !(sonySDIOEnabled && sonyPartialObjectUnavailable)
        if sonySDIOEnabled, sonyPartialObjectUnavailable {
            log?("[有线PTP] 索尼本会话已确认 GetPartialObject 不可用,跳过分片直走 GetObject")
        }
        var firstSlicePending = usePartial && !sonySDIOEnabled
        var chunkRetries = 0
        while usePartial, offset < total {
            let want = UInt32(clamping: min(Int64(chunkSize), total - offset))
            do {
                let data = try await perform(
                    .getPartialObject,
                    parameters: [handle, UInt32(truncatingIfNeeded: offset), want],
                    timeout: 60,
                    priority: sonySDIOEnabled ? 0 : 10)
                if data.isEmpty {
                    if offset == 0 {
                        log?("[有线PTP] GetPartialObject 返回空,改整文件下载")
                        usePartial = false
                        break
                    }
                    throw PTPIPError.malformedData(
                        "分片下载中断:已下 \(offset)/\(total) 字节后返回空数据")
                }
                try autoreleasepool { try fileHandle.write(contentsOf: data) }
                offset += Int64(data.count)
                chunkRetries = 0
                progress(min(Double(offset) / Double(total), 1))
                // 短读不再判完成:按实际字节推进续读下一片
                // (旧版 break 后落盘小于报告,整文件判失败)
                if data.count < Int(want), offset < total {
                    log?("[有线PTP] 分片短读 \(data.count)/\(want) 字节,续读剩余 \(total - offset) 字节")
                }
                // 尼康首片落地后:剩余较大走流水线,较小直接
                // 32MB 串行收尾。流水线中断改 8MB 串行续传。
                if firstSlicePending {
                    firstSlicePending = false
                    log?(String(format: "[计时] 有线首片 %lld 字节落地,距下载调用 %dms", offset, Int(Date().timeIntervalSince(downloadStarted) * 1000)))
                    if offset < total, total - offset > 16 * 1024 * 1024 {
                        let pipelined = await pipelineDownload(
                            handle: handle, total: total,
                            chunkSize: 32 * 1024 * 1024,
                            startOffset: offset,
                            fileHandle: fileHandle, progress: progress)
                        offset = pipelined.written
                        if offset < total {
                            if let error = pipelined.error {
                                log?("[有线PTP] 尼康流水线在 \(offset)/\(total) 字节处中断(\(error.localizedDescription)),改 8MB 串行续传")
                            } else {
                                log?("[有线PTP] 尼康流水线提前结束(\(offset)/\(total) 字节),改 8MB 串行续传")
                            }
                            chunkSize = 8 * 1024 * 1024
                            modeLabel = "GetPartialObject首片+流水线+串行续传"
                        }
                    } else {
                        chunkSize = 32 * 1024 * 1024
                    }
                }
            } catch {
                var responseCode: UInt16?
                var isTimeout = false
                if let ptpError = error as? PTPIPError {
                    switch ptpError {
                    case .responseError(let code, _): responseCode = code
                    case .timeout: isTimeout = true
                    default: break
                    }
                }
                // 索尼 0x2009/0x2005:记入会话标记,后续文件不再
                // 试分片;本文件立即整文件兜底(已下部分作废重下,
                // 否则后续还会撞同一错误)
                if sonySDIOEnabled, let responseCode,
                   responseCode == 0x2009 || responseCode == 0x2005 {
                    sonyPartialObjectUnavailable = true
                    log?(String(format: "[有线PTP] 索尼 GetPartialObject 返回 0x%04X(%@),本会话记住:后续导入直走 GetObject;本文件改整文件下载",
                                responseCode, PTPIPError.responseName(responseCode)))
                    usePartial = false
                    break
                }
                // 超时/相机忙:同偏移重试两次续传,不整文件重下
                if (isTimeout || responseCode == 0x2019), chunkRetries < 2 {
                    chunkRetries += 1
                    log?("[有线PTP] 分片下载\(isTimeout ? "超时" : "相机忙"),偏移 \(offset) 第 \(chunkRetries) 次重试…")
                    try? await Task.sleep(
                        for: .seconds(chunkRetries == 1 ? 0.5 : 1.5))
                    continue
                }
                if offset == 0 {
                    // 尼康首片被拒先逐级缩小分片(32→8→2MB),
                    // 某些机身/卡对大分片有上限;缩到底才整文件
                    if !sonySDIOEnabled, chunkSize > 2 * 1024 * 1024 {
                        chunkSize /= 4
                        chunkRetries = 0
                        log?("[有线PTP] 首片被拒(\(error.localizedDescription)),缩小分片至 \(chunkSize / 1024 / 1024)MB 重试")
                        continue
                    }
                    log?("[有线PTP] GetPartialObject 不可用(\(error.localizedDescription)),改整文件下载")
                    usePartial = false
                    break
                }
                throw error
            }
        }
        var downloadedBytes = offset
        if !usePartial {
            if total > 256 * 1024 * 1024 {
                log?("[有线PTP] ⚠️ 整文件 GetObject 下载 \(total / 1024 / 1024)MB 将整块进内存")
            }
            let data = try await perform(.getObject, parameters: [handle], timeout: 300)
            try fileHandle.truncate(atOffset: 0)
            try fileHandle.seek(toOffset: 0)
            try autoreleasepool { try fileHandle.write(contentsOf: data) }
            downloadedBytes = Int64(data.count)
            modeLabel = "GetObject整文件"
            progress(1)
        } else if offset < total {
            throw PTPIPError.malformedData(
                "分片下载不完整:已下 \(offset)/\(total) 字节")
        }
        let downloadElapsed = max(Date().timeIntervalSince(downloadStarted), 0.001)
        log?(String(format: "[有线PTP] 下载完成(%@):%.1f MB,%.1f 秒,%.1f MB/s",
                    modeLabel,
                    Double(downloadedBytes) / 1_048_576, downloadElapsed,
                    Double(downloadedBytes) / downloadElapsed / 1_048_576))
        return dest
    }

    /// 尼康流水线读:2 路并发 GetPartialObject(不同偏移),
    /// 按偏移顺序落盘;任一路失败/短读即停发新片、等在飞
    /// 收尾,返回已连续落盘字节数供串行续传。缓冲上限
    /// 2 片在飞+至多 1 片乱序等待,约 96MB 封顶。
    private func pipelineDownload(
        handle: UInt32, total: Int64, chunkSize: UInt32,
        startOffset: Int64 = 0,
        fileHandle: FileHandle,
        progress: @escaping (Double) -> Void
    ) async -> (written: Int64, error: Error?) {
        await withTaskGroup(
            of: (Int64, Result<Data, Error>).self
        ) { group in
            var nextIssue: Int64 = startOffset
            var nextWrite: Int64 = startOffset
            var inFlight = 0
            var buffered: [Int64: Data] = [:]
            var failure: Error?
            while nextWrite < total {
                while failure == nil, inFlight < 2, nextIssue < total {
                    let issueOffset = nextIssue
                    let want = UInt32(clamping: min(
                        Int64(chunkSize), total - issueOffset))
                    group.addTask { [self] in
                        do {
                            let data = try await perform(
                                .getPartialObject,
                                parameters: [
                                    handle,
                                    UInt32(truncatingIfNeeded: issueOffset),
                                    want],
                                timeout: 90, pipelined: true)
                            return (issueOffset, .success(data))
                        } catch {
                            return (issueOffset, .failure(error))
                        }
                    }
                    nextIssue += Int64(want)
                    inFlight += 1
                }
                guard let (doneOffset, result) = await group.next() else {
                    break
                }
                inFlight -= 1
                switch result {
                case .success(let data):
                    if data.isEmpty {
                        if failure == nil {
                            failure = PTPIPError.malformedData(
                                "流水线分片返回空数据(偏移 \(doneOffset))")
                        }
                    } else {
                        buffered[doneOffset] = data
                    }
                case .failure(let error):
                    if failure == nil { failure = error }
                }
                while failure == nil,
                      let data = buffered.removeValue(forKey: nextWrite) {
                    let expected = min(Int64(chunkSize), total - nextWrite)
                    do {
                        try autoreleasepool {
                            try fileHandle.write(contentsOf: data)
                        }
                    } catch {
                        failure = error
                        break
                    }
                    nextWrite += Int64(data.count)
                    progress(min(Double(nextWrite) / Double(total), 1))
                    if Int64(data.count) < expected, nextWrite < total {
                        // 短读使后续偏移错位:停流水线,串行续传
                        failure = PTPIPError.malformedData(
                            "流水线分片短读 \(data.count)/\(expected) 字节")
                    }
                }
                if failure != nil {
                    group.cancelAll()
                    while await group.next() != nil {}
                    break
                }
            }
            return (nextWrite, failure)
        }
    }

    func deleteObject(handle: UInt32) async throws {
        _ = try await perform(.deleteObject, parameters: [handle, 0], timeout: 30)
        invalidateCache(handle: handle)
    }
}
