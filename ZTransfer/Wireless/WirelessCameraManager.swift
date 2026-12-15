import Foundation
import Combine
import UIKit

/// 1.33 导入卡死看门狗的进度跟踪(线程安全盒子)
final class StallTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastAt = Date()
    private var lastBytes: Int64 = -1
    func note(bytes: Int64) {
        lock.lock(); defer { lock.unlock() }
        if bytes > lastBytes {
            lastBytes = bytes
            lastAt = Date()
        }
    }
    func secondsSinceProgress() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastAt)
    }
    func reset() {
        lock.lock(); defer { lock.unlock() }
        lastAt = Date()
    }
}

/// 无线传输管理器:相机 Wi-Fi 热点 + PTP/IP。
/// 前提:用户已在 iOS「设置 → Wi-Fi」里手动加入相机热点
/// (相机菜单:设定菜单 → 连接至智能设备 → 建立 Wi-Fi 连接)。
/// iOS 不允许 App 擅自切换 Wi-Fi,所以这一步必须手动,App 只负责连 192.168.1.1:15740。
///
/// v2 修复要点(v1 在尼康机身上其实握手成功,却看起来像「永远连不上」):
/// - 连接一开始就清掉旧的失败状态,UI 不再停留在上次的失败画面;
/// - 握手 + 设备信息一成功就先报「已连接」,不等列文件;
/// - 每张存储卡独立容错:空卡槽 / 读卡失败只记日志,不拖垮整个列表;
/// - 文件列表增量发布(每查 8 个刷一次),不再等全部查完才出现;
/// - 缩略图走串行队列(PTP 命令通道同一时刻只跑一个操作),导入时暂停。
/// v5:日期分组(最近/其次/全部,句柄降序+越过目标组后连续 20 个早停)、
/// 扫描中可选择/导入(导入时暂停扫描、完成后恢复)、事件通道 Probe 探活
/// (命令通道不再插心跳)、1MB 分块下载+断线自动重连续传导入队列。
/// v4:日期范围扫描、
/// 索尼品牌支持(默认 IP 192.168.122.1、ILCE 型号映射;未经索尼实机测试)。
/// v3 修复要点(v2 在尼康机身上只列到 2 个对象、0 张照片):
/// - 尼康 parent=0xFFFFFFFF 只返回根目录一层(DCIM 文件夹),改为 BFS 递归
///   遍历 DCIM → xxxNIKON → 文件,递归无果时兜底 parent=0 / 按格式码查询;
/// - 就绪后每 ~20 秒心跳探活 + TCP 断开回调:相机息屏关 Wi-Fi 后立刻切
///   失败态并置 disconnectedUnexpectedly,不再一直显示「已连接」,可 reconnect()。
/// 全程相机文件安全,绝不删除 / 修改相机上的任何文件。
final class WirelessCameraManager: ObservableObject {

    @Published var state: LinkState = .idle
    @Published var stage: ConnectionStage = .idle
    @Published var cameraName: String = ""
    @Published var deviceInfoText: String = ""
    @Published var cameraModelText: String = ""
    @Published var firmwareText: String = ""
    @Published var files: [CameraFileItem] = []
    @Published var totalObjectCount: Int = 0
    @Published var thumbnails: [String: UIImage] = [:]
    @Published var thumbnailLoading: Set<String> = []
    @Published var thumbnailFailed: Set<String> = []
    @Published var progress: Double = 0
    @Published var progressText: String = ""
    @Published var lastResult: TransferResult?
    @Published var isBusy: Bool = false
    @Published var isListing: Bool = false
    @Published var importSummaryText: String = ""
    /// 连接后意外断开(相机息屏关 Wi-Fi 等);UI 据此显示「重新连接」
    @Published var disconnectedUnexpectedly: Bool = false
    /// 上次连接用的相机 IP,「重新连接」直接复用
    @Published var lastHost: String = "192.168.1.1"
    /// 日期范围(持久化;连接页/照片页选择器共用,变更时已连接则自动重扫)
    @Published var dateRange: DateRangeFilter = .persisted
    /// 当前品牌:连接前=所选品牌,设备信息确认后=实际品牌。
    /// 会话存续期间禁止改成另一品牌(切品牌页不串会话)。
    @Published var brand: CameraBrand = .persisted {
        didSet {
            if let sessionBrand, brand != sessionBrand {
                brand = sessionBrand
            }
        }
    }
    /// 1.17:实际已连接会话的品牌(设备信息确认后才置位,断开/失败清除)。
    /// UI 只认它判断当前品牌页是否已连接,禁止拿另一品牌会话冒充。
    @Published var sessionBrand: CameraBrand? = nil
    /// 扫描进度文案(已扫描/匹配数)
    @Published var scanProgressText: String = ""
    @Published var scannedObjectCount: Int = 0
    /// 导入进行中(与扫描互不阻塞:isBusy 只表示连接/导入,扫描看 isListing)
    @Published var isImporting: Bool = false
    /// 扫描因导入暂停中(UI 提示用)
    @Published var isScanPausedForImport: Bool = false
    /// 删除机内照片进行中(v5.1;与导入互斥,扫描自动暂停)
    @Published var isDeleting: Bool = false
    /// 删除结果摘要(成功/失败数),照片页据此清选择
    @Published var deleteSummaryText: String = ""
    /// 边拍边传(v5.5):开启后新拍照片自动下载到相册+已导入列表。
    /// 1.16:开关持久化,重启/重连后保持开启并自动激活,
    /// 不再需要每次手动关开一次。
    @Published var tetherEnabled: Bool =
        TetherPreferences.initialEnabled(for: .persisted)
    /// 边拍开关所属品牌:与实际会话品牌不一致时绝不激活。
    @Published private(set) var tetherBrand: CameraBrand = .persisted
    /// 1.23:索尼仅本次手动开启才激活边拍
    private var sonyTetherManuallyEnabled = false
    @Published var tetherIncludeRAW: Bool =
        TetherPreferences.includeRAW(for: .persisted)
    @Published var tetherStatusText: String = ""
    /// 1.21 边拍传输进度:当前文件+队列总进度(0-1),nil=无传输
    @Published var tetherTransferProgress: Double? = nil
    @Published var tetherTransferText: String = ""
    /// 发现确诊索尼访问认证的 SSH 主机(空=未确诊);连接页据此
    /// 高亮凭据输入区。失败后保留,下次连接/断开时清除。
    @Published var sonyAuthHost: String = ""
    @Published var sonyAuthBanner: String = ""
    /// SSH 指纹不一致详情(1.9):相机实际指纹 vs 填写指纹,
    /// 连接页逐字对比高亮,用户对照相机屏幕后可一键采用。
    /// 只存内存,不写日志(日志仅首尾各 4 位)。
    @Published var fingerprintMismatch: FingerprintMismatch? = nil
    /// 这台索尼是否需要钥匙:实测决定——直连通=false(隐藏
    /// 输入框),确诊 SSH 且无匹配档案=true(展开输入框)。
    @Published var sonyNeedsCredentials: Bool = false
    @Published var sonyActiveProfileLabel: String = ""
    private var activeSonyFingerprint: String = ""

    struct FingerprintMismatch: Equatable {
        var actual: String
        var entered: String
    }

    weak var log: LogStore?

    private var client: PTPIPClient?
    /// 连接代次:断开 / 重连后旧任务的结果一律作废,避免旧失败覆盖新状态。
    /// 1.27:锁保护的计算属性——主线程写(连接/断开/看门狗),
    /// 后台连接/扫描任务读,裸 Int 跨线程读写是数据竞态。
    private let generationLock = NSLock()
    private var generationStorage: Int = 0
    private var generation: Int {
        get {
            generationLock.lock()
            defer { generationLock.unlock() }
            return generationStorage
        }
        set {
            generationLock.lock()
            generationStorage = newValue
            generationLock.unlock()
        }
    }
    /// 1.27:在飞连接任务 + 总时限看门狗。点连接后无论卡在
    /// 哪一步(钥匙串/发现/SSH/握手/开会话),45 秒内必出结果
    /// 或切失败态,isBusy 绝不永久卡住导致按钮像冻死。
    private var connectTask: Task<Void, Never>?
    private var connectWatchdogTask: Task<Void, Never>?
    private static let connectWatchdogSeconds: TimeInterval = 45
    /// 导入代次:手动断开时作废在飞导入;扫描代次(generation)与之分离,
    /// 导入不再 bump 扫描代次,因此扫描可暂停后原地恢复、不丢状态。
    private var importGeneration: Int = 0
    /// 导入期间暂停扫描循环(主线程读写;扫描循环每步检查)
    private var scanPausedForImport = false
    /// 导入中发生过断线重连:旧扫描循环绑定的 client 已失效,
    /// 导入结束后需用新连接重扫,而不是恢复旧循环
    private var scanNeedsRestartAfterImport = false
    /// 当前连接是否已意外断开(导入循环据此走自动重连)
    private var connectionLost = false
    /// 自动重连也失败时保留的导入队列:下次连接成功后自动继续
    private var pendingImport: (items: [CameraFileItem], keepOriginals: Bool, allowReimport: Bool)?
    /// 日期分组在导入期间被切换:导入结束后按新分组重扫
    private var rescanAfterImport = false
    /// 预览原图缓存文件(item.id → 本地完整文件),导入直接复用不重下
    private var previewFiles: [String: URL] = [:]
    // 边拍边传状态:baseline 为开启时卡内已有文件键集合,只传之后新增的
    private var tetherBaselinePending = false
    private var tetherKnownKeys: Set<String> = []
    private var tetherQueue: [CameraFileItem] = []
    private var tetherBaselineLatestDate: Date?
    private var deletedIdentityKeys: Set<String> = []
    private var tetherRescanWorkItem: DispatchWorkItem?
    private var tetherPollWorkItem: DispatchWorkItem?
    /// 尼康边拍增量差分缓存:句柄→(名字,是否文件夹)。
    /// 轮询只查未知句柄的 ObjectInfo,不再每 12 秒全卡重扫
    /// (日志实测:64 个对象全扫一遍,反复抢命令门堵导入/UI)。
    private var tetherInfoCache: [UInt32: (name: String, isFolder: Bool)] = [:]
    private var tetherSeenHandles: Set<UInt32> = []
    private var tetherPollInFlight = false
    private var tetherDirectInFlight: Set<UInt32> = []
    /// 边拍边传断线自动重连任务(v5.6):相机 Wi-Fi 自动关闭后,
    /// 只要边拍边传还开着就持续尝试重连,恢复后继续传新照片
    private var tetherReconnectTask: Task<Void, Never>?
    /// 索尼遥控边拍(1.13):0xD215 轮询任务 + 在飞内存句柄集。
    /// 句柄会被相机复用(下一张仍 0xFFFFC001),故只防在飞重复,
    /// 下载完成后释放,下一张同句柄照样传。
    private var sonyTetherPollTask: Task<Void, Never>?
    private var sonyTetherInFlight: Set<UInt32> = []
    private var sonyTetherBaselineDone = false
    /// 1.14:上次 0xD215 读数,只在变化(或数量增加)时触发
    /// 下载,同一 ready 值持续存在不重复排队/刷日志
    private var sonyTetherLastValue: UInt16?
    private var sonyTetherPollInFlight = false
    /// 0xC203 高频触发轮询的合并节流(上次事件触发时刻)
    private var sonyTetherLastEventPoll = Date.distantPast
    private var sonyTetherDoneKeys: Set<String> = []
    /// 1.16 卡内句柄差分兜底:保存目的地为仅相机时内存
    /// 通道无新图,靠遥控模式下原始句柄表差分发现卡内
    /// 新文件,不开启内容传输、不锁屏。
    private var sonyCardKnownHandles: Set<UInt32> = []
    private var sonyCardBaselineDone = false
    private var sonyCardFallbackAvailable: Bool?
    private var sonyCardFallbackFailures = 0
    private var sonyCardLastError = ""
    private var sonyCardCheckInFlight = false
    /// 1.20:短暂内容传输检查进行中,轮询/自愈不得关闭内容传输
    private var sonyBriefCheckInProgress = false
    private var sonyMemoryHandleUnsupported = false
    private var sonyCardLastCheckAt = Date.distantPast
    private var sonyCapturedPending = 0
    /// 1.18:拍摄事件时刻/兜底升级次数。检测到拍摄后若
    /// 内存通道迟迟不就绪,必须超时升级,不能无限等待。
    private var sonyCapturedPendingSince: Date?
    private var sonyBriefEscalations = 0
    private var sonyLastMemoryAttemptAt = Date.distantPast
    private var sonyLastBriefCheckAt = Date.distantPast
    private var sonyTetherActivatedAt: Date?
    private weak var sonyTetherPollClient: PTPIPClient?
    /// 1.22:拍摄后 0xD215 快轮询任务(0.4 秒一轮,至多约
    /// 6 秒;连拍时延长截止)。只有 D215 ready(0x8000)且
    /// count>0 才允许内存 GetObject,未 ready 绝不直探句柄。
    private var sonyCaptureFastPollTask: Task<Void, Never>?
    private var sonyCaptureFastPollDeadline = Date.distantPast

    // 缩略图串行队列(只在主线程增删;处理循环也在主线程调度,仅等待网络时挂起)
    private var thumbnailQueue: [(item: CameraFileItem, generation: Int)] = []
    private var isProcessingThumbnails: Bool = false
    /// 在飞缩略图数(硬上限 1:PTP 命令通道串行,缩略图绝不
    /// 与导入/扫描并发抢门;导入开始即暂停队列,见下方循环)
    private var thumbnailInFlight: Int = 0
    private let thumbnailQueueCap: Int = 60
    /// 缩略图失败重试(build 62):旧版一次失败永久标记,
    /// 格子再出现也不重试,占位图永远留着。现最多重试 3 次、
    /// 间隔 8 秒;边拍/导入/断线造成的失败不计入(见下方)。
    private var thumbnailAttempts: [String: Int] = [:]
    private var thumbnailLastFailAt: [String: Date] = [:]
    /// 边拍中网格请求过的缩略图(延后集):边拍不抢通道后台
    /// 批量取;用户显式点预览短暂开内容传输时顺带补齐,
    /// 关边拍后也立即补请求。只存条目,封顶防膨胀。
    private var deferredThumbnails: [String: CameraFileItem] = [:]
    /// 预览任务去重+防取消(build 62):TabView 翻页会取消
    /// 页面 .task,旧版预览下载随之取消甚至掐断连接失步;
    /// 现预览跑在管理器持有的非结构化任务里,翻走也继续
    /// 完成并缓存,同图重复点只等同一任务。
    private var previewTasks: [String: Task<UIImage?, Never>] = [:]

    /// 大图预览缓存(与网格缩略图分开,分辨率更高)
    private var previewCache: [String: UIImage] = [:]

    // MARK: - 连接 + 列文件

    /// 品牌页切换:已连上的实际会话保留(隔离显示),但未连上
    /// 的连接尝试/边拍自动重连属于旧品牌,必须取消——旧版切到
    /// 尼康后索尼自动重连仍在跑,发现尼康后按索尼连了上去。
    private var isFailedStageForBrandSwitch: Bool {
        if case .failed = stage { return true }
        return false
    }

    func applySelectedBrand(_ newBrand: CameraBrand) {
        if sessionBrand == newBrand { return } // 同品牌会话原样保留
        if let sessionBrand, sessionBrand != newBrand,
           stage == .ready || stage == .transferring || isListing {
            return // 实际会话保留,brand 由 didSet 守住不串
        }
        if isBusy || tetherReconnectTask != nil
            || disconnectedUnexpectedly || isFailedStageForBrandSwitch {
            log?.append("[无线] 品牌切换为\(newBrand.displayName):取消\(brand.displayName)的连接/自动重连,不跨品牌续连")
            disconnect()
        }
        sessionBrand = nil
        brand = newBrand
        if tetherBrand != newBrand {
            // 边拍页切品牌只看本品牌开关状态,不继承另一品牌
            tetherIncludeRAW = TetherPreferences.includeRAW(for: newBrand)
        }
    }

    func connectAndList(host: String, brand: CameraBrand = .persisted) {
        // 1.27:上一次连接还没出结果时再次点连接 = 取消旧尝试、
        // 以新请求为准(旧任务靠代次作废+下方 client 断开收尾),
        // 不再让用户对着「连接中…」干等。导入/删除进行中则不打断。
        if isBusy {
            switch stage {
            case .connectingTCP, .handshake, .openingSession, .searching, .waitingHotspot:
                log?.append("[无线] 上一次连接未完成,取消旧尝试并重新连接…")
            default:
                log?.append("[无线] 正在忙,忽略重复的连接请求")
                return
            }
        }
        connectTask?.cancel()
        connectTask = nil
        connectWatchdogTask?.cancel()
        connectWatchdogTask = nil
        // 立刻清掉上次的失败 / 旧列表,让 UI 马上进入「连接中」
        generation += 1
        let gen = generation
        stopHeartbeat()
        // 品牌隔离:旧会话品牌先清,sessionBrand 只在设备信息
        // 确认实际机身后置位;为另一品牌打开的边拍不带过来。
        sessionBrand = nil
        if tetherEnabled, tetherBrand != brand {
            tetherEnabled = false
            tetherStatusText = ""
            log?.append("[无线] 边拍开关属于\(tetherBrand.displayName),与本次连接品牌\(brand.displayName)不一致,已关闭边拍(不跨品牌激活)")
        }
        self.brand = brand
        if brand == .sony, !sonyTetherManuallyEnabled {
            tetherEnabled = false
        }
        lastHost = host
        disconnectedUnexpectedly = false
        client?.disconnect()
        client = nil
        thumbnailQueue.removeAll()
        previewCache.removeAll()
        previewFiles.removeAll()
        connectionLost = false
        tetherInfoCache = [:]
        tetherSeenHandles = []
        tetherDirectInFlight = []
        scanPausedForImport = false
        isScanPausedForImport = false
        scanNeedsRestartAfterImport = false
        isBusy = true
        isListing = false
        stage = .connectingTCP
        state = .connecting
        files = []
        thumbnails = [:]
        thumbnailLoading = []
        thumbnailFailed = []
        totalObjectCount = 0
        progress = 0
        progressText = ""
        importSummaryText = ""
        lastResult = nil
        cameraName = ""
        deviceInfoText = ""
        cameraModelText = ""
        firmwareText = ""
        sonyAuthHost = ""
        sonyAuthBanner = ""
        fingerprintMismatch = nil
        sonyNeedsCredentials = false

        let client = makeWirelessClient(brand: brand, tetherEnabled: tetherEnabled)
        self.client = client
        log?.append("[无线] 开始连接 \(host):15740(品牌:\(brand.displayName),日期范围:\(dateRange.label))…")

        // 1.27:连接全程跑 detached 后台任务——钥匙串读取、
        // getifaddrs/sysctl、自动发现、SSH 握手等同步/阻塞步骤
        // 绝不落在主线程;所有 @Published 写回都经 MainActor.run。
        // 看门狗在主线程计时,超时强制切失败态解锁 UI。
        startConnectWatchdog(generation: gen)
        let tetherOnAtStart = tetherEnabled
        connectTask = Task.detached(priority: .userInitiated) { [self] in
            let connectStarted = Date()
            var fastSSHFailedHost: String? = nil
            let cachedRoute = LastRouteCache.load(brand: brand)
            if let cachedRoute, cachedRoute.brand == brand {
                log?.append("[计时] 上次成功路由缓存:\(cachedRoute.brand.shortName) \(cachedRoute.host) \(cachedRoute.useSSH ? "SSH 隧道" : "直连")\(cachedRoute.model.isEmpty ? "" : " · \(cachedRoute.model)")")
            }
            // 1.14 快速路径:索尼凭据三项齐全(且上次不是直连
            // 成功)时直接走 SSH 隧道,跳过注定超时的直连 15740
            // (访问认证开启时被过滤)与整套自动发现。候选 IP
            // 多个时并行探 :22(0.7 秒)选第一个通的;指纹/密码
            // 类失败直接报错(相机已找到,回退发现没意义),其余
            // 失败回退原直连+发现流程,不把用户堵死。
            // 缓存直连仅在用户没手填新 IP 时生效,不覆盖手填值
            let cachedDirect = cachedRoute?.brand == brand
                && cachedRoute?.useSSH == false
                && (host == brand.defaultHost || host == cachedRoute?.host)
            if brand == .sony, !cachedDirect,
               await SonyCredentialStore.hasCompleteCredentialsAsync() {
                var candidates: [String] = []
                func addCandidate(_ candidate: String?) {
                    guard let candidate, !candidate.isEmpty,
                          !candidates.contains(candidate) else { return }
                    candidates.append(candidate)
                }
                if host != brand.defaultHost, host != cachedRoute?.host {
                    addCandidate(host)
                }
                if cachedRoute?.brand == .sony, cachedRoute?.useSSH == true {
                    addCandidate(cachedRoute?.host)
                }
                addCandidate(host)
                addCandidate(brand.defaultHost)
                var sshHost: String? = candidates.first
                if candidates.count > 1 {
                    let probeStarted = Date()
                    let outcomes = await CameraDiscovery.probeBatch(
                        hosts: candidates, ports: [22], timeout: 0.7)
                    guard gen == self.generation else { return }
                    sshHost = candidates.first(where: {
                        outcomes[$0]?[22]?.isOpen == true
                    })
                    log?.append("[计时] 快速路径并行探 SSH \(candidates.joined(separator: ", ")):\(Int(Date().timeIntervalSince(probeStarted) * 1000))ms,选定 \(sshHost ?? "(无通)")")
                }
                if let sshHost {
                    log?.append("[SSH] 凭据齐全,直走 SSH 隧道 \(sshHost):22(跳过直连 15740 超时与自动发现)…")
                    let sshClient = self.makeWirelessClient(brand: brand, tetherEnabled: tetherOnAtStart)
                    await MainActor.run {
                        guard gen == self.generation else { return }
                        self.client = sshClient
                        self.lastHost = sshHost
                        self.stage = .connectingTCP
                    }
                    do {
                        try await self.performWirelessSession(
                            client: sshClient, host: sshHost, brand: brand,
                            generation: gen, useSSH: true, sshTimeout: 8)
                        log?.append("[计时] 快速路径连接完成,点击到就绪合计 \(Int(Date().timeIntervalSince(connectStarted) * 1000))ms")
                        return
                    } catch {
                        guard gen == self.generation else { return }
                        sshClient.disconnect()
                        if let sshError = error as? SSHTunnelError {
                            switch sshError {
                            case .hostKeyMismatch, .hostKeySignatureInvalid,
                                 .authenticationFailed, .invalidConfiguration:
                                var resolution = CameraDiscovery.Resolution()
                                resolution.sshHost = sshHost
                                resolution.candidates = candidates
                                await self.reportConnectFailure(
                                    error, client: sshClient, host: sshHost,
                                    brand: brand, generation: gen,
                                    resolution: resolution)
                                return
                            default:
                                break
                            }
                        }
                        fastSSHFailedHost = sshHost
                        log?.append("[SSH] 快速路径失败(\(error.localizedDescription)),回退直连+自动发现…")
                        await MainActor.run {
                            guard gen == self.generation else { return }
                            self.client = client
                            self.stage = .connectingTCP
                        }
                    }
                } else {
                    log?.append("[SSH] 候选地址 :22 均不通,回退直连+自动发现(访问认证可能已关闭)")
                }
            }
            // 索尼:先记录全部接口。品牌默认 IP(192.168.122.1)
            // 永远先试,绝不被网关抢先——A7M5 实测本机
            // 192.168.0.4/16 时 122.1 与 0.1 同在 /16 内,
            // 旧版按 /24 误判不同网段。只有用户填的是非默认的
            // 旧地址、且与本机不同子网(按真实掩码)、网关又是
            // 另一个地址时,才先试网关省一次注定超时的等待。
            var firstHost = host
            if cachedDirect, let cachedRoute {
                firstHost = cachedRoute.host
                log?.append("[计时] 按上次成功直连缓存连接 \(firstHost)(跳过接口记录/发现,失败再发现)")
            } else if brand == .sony {
                let info = await CameraDiscovery.localInfo { [weak self] message in
                    self?.log?.append(message)
                }
                guard gen == self.generation else { return }
                if CameraDiscovery.sameSubnet(brand.defaultHost, info.wifiIP,
                                              netmask: info.netmask) {
                    log?.append("[发现] 品牌默认 \(brand.defaultHost) 与本机 \(info.wifiIP ?? "未知")/\(info.netmask ?? "未知") 同子网,先直连默认地址;失败后自动发现会全端口探测默认+同段 .1/.2/.254+ARP 邻居")
                }
                if host != brand.defaultHost,
                   let gateway = info.gateway, gateway != host,
                   !CameraDiscovery.sameSubnet(host, info.wifiIP, netmask: info.netmask) {
                    firstHost = gateway
                    log?.append("[发现] 填写的 IP \(host) 与本机 Wi-Fi(\(info.wifiIP ?? "未知"))不在同一子网,先试网关 \(gateway)(品牌默认地址仍会在自动发现第一批全端口探测)")
                }
            }
            do {
                try await self.performWirelessSession(client: client, host: firstHost,
                                                      brand: brand, generation: gen)
                await MainActor.run {
                    guard gen == self.generation else { return }
                    self.lastHost = firstHost
                }
            } catch {
                guard gen == self.generation else { return }
                client.disconnect()
                // 只有 TCP 层失败(超时/拒绝/关闭)才值得换地址重试;
                // 相机已应答(InitFail/响应码)说明地址是对的,问题在别处。
                guard WirelessCameraManager.isConnectionError(error) else {
                    await self.reportConnectFailure(error, client: client, host: firstHost,
                                                    brand: brand, generation: gen,
                                                    resolution: nil)
                    return
                }
                log?.append("[发现] \(firstHost):15740 连接失败(\(error.localizedDescription)),开始自动发现(SSDP+网关+候选探测)…")
                await MainActor.run {
                    guard gen == self.generation else { return }
                    self.stage = .searching
                }
                let resolution = await CameraDiscovery.discover(
                    brand: brand, preferred: host, excluding: [firstHost]) { [weak self] message in
                    self?.log?.append(message)
                }
                guard gen == self.generation else { return }
                if let altHost = resolution.ptpHost {
                    log?.append("[发现] 改用发现的地址 \(altHost) 重新连接…")
                    let retryClient = self.makeWirelessClient(brand: brand, tetherEnabled: tetherOnAtStart)
                    await MainActor.run {
                        guard gen == self.generation else { return }
                        self.client = retryClient
                        self.lastHost = altHost
                        self.stage = .connectingTCP
                    }
                    do {
                        try await self.performWirelessSession(client: retryClient, host: altHost,
                                                              brand: brand, generation: gen)
                        return
                    } catch {
                        guard gen == self.generation else { return }
                        retryClient.disconnect()
                        await self.reportConnectFailure(error, client: retryClient, host: altHost,
                                                        brand: brand, generation: gen,
                                                        resolution: resolution)
                        return
                    }
                }
                if brand == .sony, let sshHost = resolution.sshHost,
                   sshHost != fastSSHFailedHost {
                    if let creds = await SonyCredentialStore.loadAsync(), !creds.fingerprint.isEmpty {
                        log?.append("[SSH] 发现确诊访问认证(\(sshHost):22),凭据齐全,走 SSH 隧道连接…")
                        let sshClient = self.makeWirelessClient(brand: brand, tetherEnabled: tetherOnAtStart)
                        await MainActor.run {
                            guard gen == self.generation else { return }
                            self.client = sshClient
                            self.lastHost = sshHost
                            self.stage = .connectingTCP
                        }
                        do {
                            try await self.performWirelessSession(client: sshClient, host: sshHost,
                                                                  brand: brand, generation: gen,
                                                                  useSSH: true)
                            return
                        } catch {
                            guard gen == self.generation else { return }
                            sshClient.disconnect()
                            await self.reportConnectFailure(error, client: sshClient, host: sshHost,
                                                            brand: brand, generation: gen,
                                                            resolution: resolution)
                            return
                        }
                    }
                    log?.append("[SSH] 访问认证开启但凭据/指纹未保存完整,请在连接页填写三项后重试")
                }
                await self.reportConnectFailure(error, client: client, host: firstHost,
                                                brand: brand, generation: gen,
                                                resolution: resolution)
            }
        }
    }

    /// 1.27 连接看门狗(主线程):45 秒内仍停留在连接阶段
    /// (未连上、isBusy 未解除)即判定卡死——取消连接任务、
    /// 断开当前 client 逼其等待者失败、代次作废旧结果、切
    /// 失败态并解锁 isBusy,UI 永远能再次点连接/断开。
    /// 已连上(isBusy=false,列文件/边拍中)不触发:大卡扫描
    /// 超过 45 秒是正常现象,不能误杀。
    private func startConnectWatchdog(generation gen: Int) {
        connectWatchdogTask?.cancel()
        connectWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                for: .seconds(WirelessCameraManager.connectWatchdogSeconds))
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            guard self.isBusy else { return }
            // 已走到握手/开会话(相机已应答)只差临门一脚:
            // 再宽限 15 秒,避免把即将成功的慢连接误杀。
            if self.stage == .openingSession || self.stage == .handshake {
                self.log?.append("[无线] 连接已到握手/开会话阶段,看门狗宽限 15 秒…")
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, gen == self.generation,
                      self.isBusy else { return }
            }
            switch self.stage {
            case .connectingTCP, .handshake, .openingSession,
                 .searching, .waitingHotspot:
                break
            default:
                return
            }
            self.log?.append("[无线] 连接超过 \(Int(WirelessCameraManager.connectWatchdogSeconds)) 秒未完成,判定卡死,已取消并解锁,请确认相机 Wi-Fi/热点后重试")
            self.connectTask?.cancel()
            self.connectTask = nil
            self.generation += 1 // 作废卡死任务的迟到结果
            self.client?.disconnect()
            self.client = nil
            self.isBusy = false
            self.isListing = false
            self.sessionBrand = nil
            self.disconnectedUnexpectedly = true
            let message = "连接超时(超过 \(Int(WirelessCameraManager.connectWatchdogSeconds)) 秒未完成),已自动取消。请确认:①本机已加入相机 Wi-Fi 热点(不是家里 Wi-Fi)②相机停留在 Wi-Fi/遥控拍摄连接界面③索尼访问认证三项凭据已保存;然后重新点「连接相机」。"
            self.stage = .failed(message)
            self.state = .failed(message)
        }
    }

    /// 建无线 client 并挂回调(首次连接与发现后重试共用)
    /// tetherEnabled 由调用方在主线程快照后传入:本函数会被
    /// 后台连接任务调用,不能在这里读 @Published。
    private func makeWirelessClient(brand: CameraBrand,
                                    tetherEnabled: Bool) -> PTPIPClient {
        let client = PTPIPClient()
        // 索尼品牌走 SDIO 序列(SDIO_OpenSession+认证+内容传输模式);
        // 尼康标准 PTP 不变。厂家名校正在 client.getDeviceInfo 内。
        client.sonySDIOEnabled = brand == .sony
        // 索尼+边拍边传:遥控模式连接,全程不开启内容传输(锁屏)。
        // 索尼默认关、仅手动开启才为 true(connectAndList 已守)。
        client.sonyRemoteTetherMode = brand == .sony && tetherEnabled
        client.onLog = { [weak self] message in self?.log?.append(message) }
        // 意外断开回调:用 client 身份(而非代次)判活——导入会 bump 代次,
        // 但连接还是同一个,断线仍须生效;旧 client 的迟到回调则忽略。
        client.onDisconnect = { [weak self, weak client] reason in
            guard let self, let client else { return }
            self.handleUnexpectedDisconnect(client: client, reason: reason)
        }
        client.onCameraEvent = { [weak self] code, params in
            DispatchQueue.main.async {
                self?.handleCameraEvent(code: code, params: params)
            }
        }
        return client
    }

    /// 相机事件分发(1.14 按索尼 SDIE 命名核实):
    /// 0xC201 SDIE_ObjectAdded 参数=内存句柄,直接下载;
    /// 0xC202 SDIE_ObjectRemoved 是内存对象被取走/清除,
    /// 绝不能当新图下载(旧版误处理),只触发一次轮询确认;
    /// 0xC203 SDIE_DevicePropChanged 参数 0 为泛型属性变化
    /// (不带属性码,遥控模式高频),合并节流后触发 0xD215
    /// 轮询;0xC206 SDIE_CapturedEvent 拍摄完成,立即轮询
    /// 并 0.7 秒后再补一次(文件可能尚未进内存)。定时轮询
    /// 仍作兜底。0x4002 标准 ObjectAdded 走尼康重扫路径。
    private func handleCameraEvent(code: UInt16, params: [UInt32]) {
        switch code {
        case 0xC201:
            guard sessionBrand == .sony, tetherEnabled else { return }
            sonyMemoryObjectEvent(handle: params.first ?? 0xFFFFC001,
                                  code: code)
        case 0xC202:
            // libgphoto2 实测:拍摄后事件常为 0xC202 且参数=
            // 内存句柄 0xFFFFC001;带内存句柄时按新图处理,
            // 无参数才只轮询确认。1.22:事件本身不直下——
            // 先等 0xD215 ready 再 GetObject(未 ready 直探
            // A7M5 回 0xA106)。
            if sessionBrand == .sony, tetherEnabled,
               let h = params.first, h >= 0xFFFFC000 {
                sonyMemoryObjectEvent(handle: h, code: code)
            } else {
                sonyTetherEventPoll(reason: "ObjectRemoved", throttle: 0.8)
            }
        case 0xC203:
            sonyTetherEventPoll(reason: "DevicePropChanged", throttle: 0.8)
        case 0xC206:
            guard sessionBrand == .sony, tetherEnabled else { return }
            if sonyCapturedPending == 0 {
                sonyCapturedPendingSince = Date()
                sonyBriefEscalations = 0
            }
            sonyCapturedPending += 1
            log?.append("[索尼边拍] 检测到拍摄(待传 \(sonyCapturedPending) 张),0xD215 就绪后内存直下(不跳导入画面);2 秒未就绪才兜底检查存储卡")
            tetherStatusText = "索尼边拍:检测到拍摄,等待新照片写入…"
            startSonyCaptureFastPoll()
            // 文件写卡需要一点时间,1.2 秒后做一次卡内句柄
            // 差分兜底(保存目的地仅相机时内存通道无新图)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.tetherEnabled, self.sessionBrand == .sony,
                      let client = self.client,
                      client.sonyRemoteTetherMode else { return }
                Task { [weak self] in
                    await self?.sonyCardFallbackCheck(
                        client: client, reason: "拍摄事件")
                }
            }
            // 1.22:不再直探内存句柄(未 ready 必 0xA106)。
            // 快轮询 0.4 秒一轮等 D215 ready(至多约 6 秒);
            // 拍摄后 2 秒仍未传则兜底内容传输检查(不再等
            // 7/16 秒),8/20 秒为失败重试安全网。
            for delay in [2.0, 8.0, 20.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.sonyCaptureEscalation(reason: "拍摄后\(Int(delay))秒未传")
                }
            }
        case 0x4002:
            tetherObjectAdded(handle: params.first)
        default:
            break
        }
    }

    /// 事件触发的即时 0xD215 轮询(与定时轮询共用 pollOnce
    /// 在飞防重)。throttle 内重复触发直接合并丢弃。
    private func sonyTetherEventPoll(reason: String, throttle: TimeInterval) {
        guard sessionBrand == .sony, tetherEnabled, let client,
              client.sonyRemoteTetherMode, state == .connected else { return }
        let now = Date()
        if throttle > 0, now.timeIntervalSince(sonyTetherLastEventPoll) < throttle {
            return
        }
        sonyTetherLastEventPoll = now
        Task { [weak self] in
            await self?.sonyTetherPollOnce(client: client, reason: reason)
        }
    }

    /// 连接失败统一报错:结合发现诊断(SSH/智能手机模式/全不通)
    /// 给可执行的下一步,而不是一句「连接失败请重试」。
    private func reportConnectFailure(_ error: Error, client: PTPIPClient, host: String,
                                      brand: CameraBrand, generation gen: Int,
                                      resolution: CameraDiscovery.Resolution?) async {
        var message = "连接失败:\(error.localizedDescription)。"
        var mismatch: FingerprintMismatch? = nil
        if let sshError = error as? SSHTunnelError,
           case .hostKeyMismatch(let actual, let entered) = sshError {
            mismatch = FingerprintMismatch(actual: actual, entered: entered)
            message = "连接失败:填写的指纹与相机实际指纹不一致,已中止(未发送密码)。"
                + "多为照片识别/抄录错了个别字符(指纹大小写敏感)。连接页顶部已把两串指纹"
                + "并排标出不同位置:请先对照相机 网络 > 网络选项 > 访问身份验证信息 "
                + "屏幕确认「相机指纹」那串与屏幕一致,再点「使用相机指纹并保存」,然后重新连接。"
        }
        var authHost = ""
        var authBanner = ""
        if mismatch != nil, let resolution, let sshHost = resolution.sshHost {
            authHost = sshHost
            authBanner = resolution.sshBanner ?? ""
        }
        if mismatch == nil, brand == .sony, let resolution, let sshHost = resolution.sshHost {
            authHost = sshHost
            authBanner = resolution.sshBanner ?? ""
            message += "已确诊:\(sshHost) 开着索尼「访问认证」(SSH \(authBanner))。"
                + CameraDiscovery.sonyAuthGuide + "。"
                + "A7M5 等新机型访问认证固定开启、无法关闭,PTP/IP(15740)只在 SSH 隧道内,"
                + "局域网直连会被挡住——这不是 IP 填错,也不是没加入热点。"
                + "请在连接页填入用户名/密码/指纹保存后重新连接,App 会自动走 SSH 隧道;"
                + "旧机型(A7M4 等)可在相机 网络 > 网络选项 > 访问认证设置 里关闭后重试。"
            log?.append("[无线] 确诊:索尼访问认证开启(\(sshHost):22 SSH 通、15740 不通)。\(CameraDiscovery.sonyAuthGuide);填齐三项凭据后自动走 SSH 隧道转发 15740")
        } else if brand == .sony, let resolution, let phoneHost = resolution.smartphoneHost {
            message += "检测到 \(phoneHost):8080 通、15740 不通:相机多半在「智能手机连接/用智能手机控制」模式,"
                + "那是另一套 HTTP 协议。请改走相机 网络→连接/遥控拍摄→遥控拍摄功能→开启,"
                + "选「Wi-Fi Direct 信息」加入热点,并断开与智能手机的连接后重试。"
            log?.append("[无线] 确诊:智能手机模式(\(phoneHost):8080 通)。须改遥控拍摄功能 Wi-Fi Direct,断开智能手机占用")
        } else if let resolution {
            message += "自动发现试过 \(resolution.candidates.joined(separator: ", ")) 均未直连通"
                + "(品牌默认地址已全端口探测 15740/22/8080"
                + (resolution.neighborHosts.isEmpty
                   ? ""
                   : ";ARP 邻居:\(resolution.neighborHosts.joined(separator: ", "))")
                + ")。若已确认加入相机 DIRECT 热点,全部超时多半是访问认证过滤或相机地址不在候选内——"
                + CameraDiscovery.sonyAuthGuide + ",并把诊断日志发来定位(日志含全部接口与 ARP 邻居)。"
                + "也请确认:①相机停留在 Wi-Fi 连接界面②遥控拍摄功能已开启(Wi-Fi Direct 信息界面)"
                + "③已断开智能手机连接④频段一致⑤本地网络权限已允许(设置→隐私与安全性→本地网络→影调即传)。"
            if brand != .sony {
                message = "连接失败:\(error.localizedDescription)。"
                    + "自动发现试过 \(resolution.candidates.joined(separator: ", ")) 的 15740 均不通。"
                    + "请确认:①本机已加入相机热点(不是家里 Wi-Fi)②相机停留在 Wi-Fi 连接界面"
                    + "③相机 IP 与填写一致④本地网络权限已允许(设置→隐私与安全性→本地网络→影调即传)。"
                    + "诊断日志里有每一步探测结果。"
            }
        } else {
            message += "请确认已在系统 Wi-Fi 里加入相机热点、相机停留在 Wi-Fi 连接界面,再重试。"
        }
        await MainActor.run {
            guard gen == self.generation else { return }
            self.sonyAuthHost = authHost
            if !authHost.isEmpty { self.sonyNeedsCredentials = true }
            self.sonyAuthBanner = authBanner
            self.fingerprintMismatch = mismatch
            self.sessionBrand = nil
            stage = .failed(message)
            self.state = .failed(message)
            self.isBusy = false
            self.isListing = false
            self.disconnectedUnexpectedly = true
            if self.client === client { self.client = nil }
        }
        log?.append("[无线] 连接失败:\(error.localizedDescription)")
        if brand == .sony {
            log?.append("[无线] 索尼排查:①遥控拍摄功能开启+Wi-Fi Direct 信息加入热点(智能手机连接是另一套协议)②断开智能手机连接占用(连着手机时不能遥控)③旧机型关访问认证或开「不配对连接」;A7M5 等新机型认证固定开启,直连 15740 不通属正常,见上方确诊与凭据指引 ④经路由器时 IP 由路由器分配,自动发现会找 ⑤频段 2.4/5GHz 一致")
        } else {
            log?.append("[无线] 排查:① iPhone/iPad 是否已加入相机 Wi-Fi 热点 ② 相机是否停留在 Wi-Fi 连接界面 ③ IP 是否为 \(host)")
        }
    }

    /// 一次完整的无线会话:TCP+握手→开会话→设备信息→列文件。
    /// 连接层错误向上抛(调用方决定是否换地址重试);列文件硬失败
    /// 在内部切失败态并正常返回(地址是对的,换地址没用)。
    private func performWirelessSession(client: PTPIPClient, host: String,
                                        brand: CameraBrand, generation gen: Int,
                                        useSSH: Bool = false,
                                        sshTimeout: TimeInterval = 10) async throws {
        let sessionStarted = Date()
        if useSSH {
            let profiles = await SonyCredentialStore.loadAllAsync()
                .filter { $0.isComplete }
            guard let first = profiles.first else {
                await MainActor.run { self.sonyNeedsCredentials = true }
                throw PTPIPError.connectionFailed("这台索尼需要访问认证钥匙:请在连接页填用户名/密码/指纹并保存(每台机器只填一次,以后自动识别)")
            }
            do {
                try await client.connectViaSSH(host: host, username: first.username,
                                               password: first.password,
                                               fingerprint: first.fingerprint,
                                               timeout: sshTimeout)
                activeSonyFingerprint = first.fingerprint
                await MainActor.run {
                    self.sonyActiveProfileLabel = first.label
                    self.sonyNeedsCredentials = false
                }
            } catch let error as SSHTunnelError {
                // 换了机器:指纹核对在发密码前,实际指纹命中
                // 另一已存档案就自动换那台钥匙重试,不用重输。
                guard case .hostKeyMismatch(let actual, _) = error,
                      let matched = SonyCredentialStore.profile(
                        matchingFingerprint: actual) else {
                    await MainActor.run { self.sonyNeedsCredentials = true }
                    throw error
                }
                log?.append("[SSH] 实际指纹命中已保存的另一台机器(\(matched.label)),自动换用它的钥匙重试")
                client.disconnect()
                try await client.connectViaSSH(host: host, username: matched.username,
                                               password: matched.password,
                                               fingerprint: matched.fingerprint,
                                               timeout: sshTimeout)
                activeSonyFingerprint = matched.fingerprint
                await MainActor.run {
                    self.sonyActiveProfileLabel = matched.label
                    self.sonyNeedsCredentials = false
                }
            }
        } else {
            // 直连超时收短(1.14):相机在时毫秒级连上,超时只
            // 决定失败后多久进发现;尼康快速路径本身不变。
            try await client.connect(host: host, tcpTimeout: brand == .sony ? 2.5 : 4)
        }
        log?.append("[计时] 传输+握手 \(Int(Date().timeIntervalSince(sessionStarted) * 1000))ms(\(useSSH ? "SSH 隧道" : "直连") \(host))")
        guard gen == self.generation else { return }
        // 开会话前先按 InitCommandAck 相机名纠正协议开关:
        // 名字是尼康(如 Z_6_2_…)绝不发索尼 SDIO_OpenSession;
        // 名字是索尼(ILCE…)才启用 SDIO。名字识别不出维持所选。
        let nameBrand = CameraBrand.inferred(model: client.cameraName)
        if let nameBrand {
            let tetherOn = await MainActor.run { self.tetherEnabled }
            client.sonySDIOEnabled = nameBrand == .sony
            client.sonyRemoteTetherMode = nameBrand == .sony && tetherOn
            if nameBrand != brand {
                log?.append("[无线] 相机名\(client.cameraName)指向\(nameBrand.displayName),与所选\(brand.displayName)不一致,按实际机身走\(nameBrand == .sony ? "索尼 SDIO" : "标准 PTP")")
            }
        }
        await MainActor.run {
            guard gen == self.generation else { return }
            self.cameraName = client.cameraName
            self.stage = .openingSession
        }

        let openStarted = Date()
        try await client.openSession()
        log?.append("[计时] 开会话\(client.sonySDIOEnabled ? "+SDIO 认证" : "") \(Int(Date().timeIntervalSince(openStarted) * 1000))ms")
        let infoStarted = Date()
        let info = try await client.getDeviceInfo()
        log?.append("[计时] 设备信息 \(Int(Date().timeIntervalSince(infoStarted) * 1000))ms")
        guard gen == self.generation else { return }

        // 实际品牌以厂家名/型号为准,覆盖所选品牌:之后型号名、
        // 路由缓存、边拍逻辑/文案全部只认 actualBrand。
        let actualBrand = CameraBrand.inferred(
            manufacturer: info.manufacturer, model: info.model) ?? brand
        if actualBrand != brand {
            log?.append("[无线] 实际机身为\(actualBrand.displayName)(\(info.manufacturer) \(info.model)),纠正所选品牌\(brand.displayName);后续逻辑/文案按实际品牌")
        }
        client.sonySDIOEnabled = actualBrand == .sony
        let displayModel = WirelessCameraManager.displayModelName(info.model, manufacturer: info.manufacturer, brand: actualBrand)
        if actualBrand == .sony {
            if useSSH, !activeSonyFingerprint.isEmpty {
                SonyCredentialStore.bind(fingerprint: activeSonyFingerprint,
                    model: displayModel.isEmpty ? info.model : displayModel,
                    serial: info.serialNumber)
                log?.append("[SSH] 已自动记录这台机器的钥匙档案(\(displayModel.isEmpty ? info.model : displayModel)),下次连接自动识别,不用重输")
            }
            await MainActor.run {
                // 直连通=认证已关/旧机型,不需要钥匙,隐藏输入框
                self.sonyNeedsCredentials = false
            }
        }
        LastRouteCache.save(brand: actualBrand, host: host, useSSH: useSSH,
                            model: displayModel.isEmpty ? info.model : displayModel)
        let infoParts = [info.manufacturer, info.model,
                         info.deviceVersion.isEmpty ? "" : "固件 \(info.deviceVersion)"]
            .filter { !$0.isEmpty }
        await MainActor.run {
            guard gen == self.generation, self.client === client else { return }
            // 先报「已连接」:握手成功就该让用户看到成功,列文件在后面慢慢来
            self.cameraModelText = displayModel
            self.cameraName = displayModel.isEmpty ? client.cameraName : displayModel
            self.firmwareText = info.deviceVersion
            self.sessionBrand = actualBrand
            self.brand = actualBrand
            // 边拍开关属于另一品牌时不激活到本机身
            if self.tetherEnabled, self.tetherBrand != actualBrand {
                self.tetherEnabled = false
                self.tetherStatusText = ""
                self.log?.append("[无线] 边拍开关属于\(self.tetherBrand.displayName),实际机身\(actualBrand.displayName),已关闭边拍,不跨品牌激活")
            }
            if actualBrand != .sony {
                client.sonyRemoteTetherMode = false
            }
            self.deviceInfoText = infoParts.joined(separator: " · ")
            self.state = .connected
            self.isListing = true
            // 扫描中不算 busy:已列出的照片可立即选择/导入(导入会暂停扫描)
            self.isBusy = false
            self.stage = .listing(done: 0, total: 0)
        }
        // 索尼边拍边传遥控模式:不列卡、不开内容传输,相机可拍摄。
        // 1.16:开关持久化为开启时,连接即自动激活,不需要
        // 用户再关开一次开关。
        let tetherOnNow = await MainActor.run { self.tetherEnabled }
        if actualBrand == .sony, tetherOnNow, client.sonyRemoteTetherMode {
            await MainActor.run {
                guard gen == self.generation, self.client === client else { return }
                self.isListing = false
                self.stage = .ready
                self.state = .connected
                self.tetherBaselinePending = false
                self.sonyTetherBaselineDone = false
                self.sonyTetherLastValue = nil
                self.sonyCardKnownHandles = []
                self.sonyCardBaselineDone = false
                self.sonyCardFallbackAvailable = nil
                self.sonyCardFallbackFailures = 0
                self.sonyCardLastError = ""
                self.sonyCapturedPending = 0
                self.sonyTetherActivatedAt = Date()
                self.clearThumbnailQueueForSonyTether()
                self.tetherStatusText = self.sonyTetherWaitingText(client: client)
                self.startHeartbeat(client: client)
                self.startSonyTetherPoll(client: client)
            }
            log?.append("[索尼边拍] 已连接 \(displayModel.isEmpty ? info.model : displayModel),边拍边传开关为开启(已记住),自动进入遥控拍摄模式(未开启内容传输,屏幕不锁),等待拍摄")
            return
        }
        log?.append("[无线] 已连接 \(displayModel.isEmpty ? info.model : displayModel),开始读取存储卡…")

        // 递归遍历文件夹列文件(DCIM → xxxNIKON → 文件),细节见 listAllFiles。
        // totalObjectCount 语义:相机内文件总数(不含文件夹)。
        let listingStarted = Date()
        let outcome = await self.listAllFiles(client: client, generation: gen)
        log?.append("[计时] 列文件 \(Int(Date().timeIntervalSince(listingStarted) * 1000))ms,会话合计 \(Int(Date().timeIntervalSince(sessionStarted) * 1000))ms")
        guard gen == self.generation else { return }
        let finalItems = outcome.items

        // 硬失败:一张卡都没读成功,或连续报错中断且一个文件都没列出来。
        // 仅空卡槽报错、另一张卡正常读到 0 个文件 = 相机里没照片,按就绪处理。
        if finalItems.isEmpty, outcome.hardFailure, let listingError = outcome.errorMessage {
            let message = "已连接相机,但读取文件列表失败:\(listingError)。请确认相机里有存储卡且停留在 Wi-Fi 连接界面,再重试。"
            await MainActor.run {
                guard gen == self.generation else { return }
                self.files = []
                self.totalObjectCount = 0
                self.sessionBrand = nil
            stage = .failed(message)
                self.state = .failed(message)
                self.isBusy = false
                self.isListing = false
            }
            log?.append("[无线] 列文件失败:\(listingError)")
            if actualBrand == .sony {
                log?.append("[索尼SDIO] 排查:\(client.sonyProfile.displayName)(\(client.sonyProfile.generation.label)) \(client.sonyProfile.generation.wirelessGuidance) 把上方 [索尼SDIO] 每步响应码发来定位")
            }
            return
        }

        await MainActor.run {
            // 防竞态:断线处理若已先执行(代次已 bump),不能再把状态写回已连接
            guard gen == self.generation, self.client === client else { return }
            self.files = finalItems
            self.checkTether(scanFinished: true)
            self.totalObjectCount = outcome.totalFiles
            self.stage = .ready
            self.state = .connected
            self.isBusy = false
            self.isListing = false
            // 就绪后开始心跳探活:相机息屏关 Wi-Fi 要能及时发现,不能一直显示已连接
            self.startHeartbeat(client: client)
        }
        if outcome.totalFiles == 0 {
            log?.append("[无线] 日期范围「\(self.dateRange.label)」内没有匹配文件(已扫描 \(outcome.scannedHandles) 个对象,见到文件 \(outcome.seenFiles) 个)")
        } else {
            log?.append("[无线] 文件列表就绪:显示最新 \(finalItems.count) 个(范围「\(self.dateRange.label)」匹配 \(outcome.totalFiles) 个,已扫描 \(outcome.scannedHandles) 个对象,见到文件 \(outcome.seenFiles) 个)")
        }
        if let first = finalItems.first {
            log?.append("[无线] 最新文件:\(first.name) \(first.sizeText) \(first.dateText)")
        }
        await MainActor.run { self.resumePendingImportIfNeeded() }
    }

    func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        connectWatchdogTask?.cancel()
        connectWatchdogTask = nil
        tetherReconnectTask?.cancel()
        tetherReconnectTask = nil
        sonyTetherPollTask?.cancel()
        sonyTetherPollTask = nil
        sonyCaptureFastPollTask?.cancel()
        sonyCaptureFastPollTask = nil
        sonyTetherPollClient = nil
        sonyTetherInFlight = []
        sonyTetherLastValue = nil
        sonyTetherBaselineDone = false
        sonyCardKnownHandles = []
        sonyCardBaselineDone = false
        sonyCardFallbackAvailable = nil
        sonyCardFallbackFailures = 0
        sonyCardLastError = ""
        sonyCapturedPending = 0
        generation += 1
        importGeneration += 1
        pendingImport = nil
        UserDefaults.standard.removeObject(
            forKey: Self.pendingImportKey(for: sessionBrand ?? brand))
        tetherStatusText = ""
        connectionLost = false
        scanPausedForImport = false
        isScanPausedForImport = false
        isImporting = false
        stopHeartbeat()
        disconnectedUnexpectedly = false
        client?.disconnect()
        client = nil
        thumbnailQueue.removeAll()
        previewCache.removeAll()
        previewFiles.removeAll()
        state = .idle
        stage = .idle
        sonyAuthHost = ""
        sonyAuthBanner = ""
        cameraName = ""
        deviceInfoText = ""
        cameraModelText = ""
        firmwareText = ""
        sessionBrand = nil
        files = []
        totalObjectCount = 0
        thumbnails = [:]
        thumbnailLoading = []
        thumbnailFailed = []
        progress = 0
        progressText = ""
        lastResult = nil
        isBusy = false
        isListing = false
        importSummaryText = ""
    }

    // MARK: - 重新连接 / 心跳 / 意外断开

    /// 用上次的 IP 重新连接并列文件(UI「重新连接」按钮调用)
    func reconnect() {
        let host = lastHost.trimmingCharacters(in: .whitespacesAndNewlines)
        connectAndList(host: host.isEmpty ? brand.defaultHost : host, brand: brand)
    }

    /// 边拍边传自动重连:每 6 秒尝试一次完整连接(握手+会话+扫描),
    /// 直到成功或用户关闭边拍边传/手动断开。连接成功后 connectAndList
    /// 的扫描会发现断线期间新拍的照片,checkTether 自动排队导入;
    /// 基线/已知集不重置,旧照片不重复传。
    private func startTetherAutoReconnect() {
        tetherReconnectTask?.cancel()
        tetherReconnectTask = Task { @MainActor [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self, self.tetherEnabled else { return }
                // 品牌已切换:旧品牌自动重连立即停,不再发现/
                // 连上另一品牌后按旧品牌逻辑处理。
                guard CameraBrand.persisted == self.tetherBrand else {
                    self.log?.append("[无线] 品牌已切换,停止\(self.tetherBrand.displayName)边拍自动重连")
                    return
                }
                if self.state == .connected || self.isListing || self.isImporting {
                    return
                }
                if self.isBusy {
                    // 上一次连接还在进行(看门狗 45 秒兜底),
                    // 不取消重来,否则慢连接永远完不成
                    try? await Task.sleep(for: .seconds(6))
                    continue
                }
                attempt += 1
                self.tetherStatusText = "连接中断,正在自动重连(第 \(attempt) 次)…请唤醒相机、确认 Wi-Fi 开启且本机已加入相机热点"
                self.log?.append("[无线] 边拍边传自动重连第 \(attempt) 次…")
                self.connectAndList(host: self.lastHost, brand: self.tetherBrand)
                // 等本次连接尝试出结果(成功则 state 变 connected/listing)
                try? await Task.sleep(for: .seconds(12))
                if Task.isCancelled { return }
                guard self.tetherEnabled else { return }
                if self.state == .connected || self.isListing || self.isImporting {
                    self.tetherStatusText = "已重新连接,边拍边传继续:新拍照片自动导入"
                    self.log?.append("[无线] 边拍边传自动重连成功,继续传新照片")
                    return
                }
                try? await Task.sleep(for: .seconds(6))
            }
        }
    }

    /// 日期范围变更:持久化;已连接(就绪或扫描中)则自动按新范围重扫,
    /// 传输中只记录,下次连接/扫描生效。重复设置同一范围直接忽略。
    func setDateRange(_ range: DateRangeFilter) {
        guard range != dateRange else { return }
        dateRange = range
        UserDefaults.standard.set(range.rawValue, forKey: "dateRangeFilter")
        log?.append("[无线] 日期范围切换为「\(range.label)」")
        // 1.16:索尼边拍中切到照片页改最近/其次/全部,绝不
        // 重扫列卡——重扫会开启内容传输锁屏并杀掉遥控边拍
        // (真机根因之一)。分组先记住,关边拍后按新分组列图;
        // 边拍轮询照常运行,不需要手动触发。
        if tetherEnabled, sessionBrand == .sony, client != nil,
           state == .connected || state == .transferring || isListing {
            log?.append("[索尼边拍] 边拍中切换日期分组「\(range.label)」:不重扫、不开启内容传输,遥控边拍继续;关闭边拍后按新分组列图")
            if !isImporting, let client {
                tetherStatusText = sonyTetherWaitingText(client: client)
                ensureSonyTetherPollRunning(client: client)
            }
            return
        }
        guard let client, state == .connected || isListing || isImporting else { return }
        if isImporting {
            // 导入中只记录,导入结束后按新分组重扫,不打断传输
            rescanAfterImport = true
            log?.append("[无线] 正在导入,导入结束后按「\(range.label)」重新扫描")
            return
        }
        rescan(client: client)
    }

    /// 复用现有连接按当前日期范围重新扫描(不重连、不重新握手)。
    /// 1.16:索尼边拍开启时一律拦截重扫——列卡会开启内容
    /// 传输锁屏、使遥控句柄失效。改为确保边拍轮询在跑。
    private func rescan(client: PTPIPClient) {
        if tetherEnabled, sessionBrand == .sony {
            log?.append("[索尼边拍] 拦截列卡重扫(边拍中重扫会开启内容传输锁屏),遥控边拍继续等待拍摄")
            if !isImporting {
                tetherStatusText = sonyTetherWaitingText(client: client)
            }
            ensureSonyTetherPollRunning(client: client)
            return
        }
        generation += 1
        let gen = generation
        stopHeartbeat()
        thumbnailQueue.removeAll()
        // 队列被清掉的待加载项必须解除 loading/failed 标记,否则重扫后
        // 同一文件永远卡在「加载中」再也请求不到缩略图
        thumbnailLoading = []
        thumbnailFailed = []
        scanPausedForImport = false
        isScanPausedForImport = false
        isBusy = false
        isListing = true
        stage = .listing(done: 0, total: 0)
        state = .connected
        // 保留旧列表直到新扫描首批结果发布,网格不闪空、选择不丢
        scannedObjectCount = 0
        scanProgressText = "按「\(dateRange.label)」重新扫描…"
        log?.append("[无线] 按日期范围「\(dateRange.label)」重新扫描…")
        Task { [self] in
            let outcome = await self.listAllFiles(client: client, generation: gen)
            guard gen == self.generation else { return }
            await MainActor.run {
                guard gen == self.generation, self.client === client else { return }
                self.files = outcome.items
                self.checkTether(scanFinished: true)
                self.totalObjectCount = outcome.totalFiles
                self.scannedObjectCount = outcome.scannedHandles
                self.isBusy = false
                self.isListing = false
                self.resumePendingImportIfNeeded()
                if outcome.items.isEmpty, outcome.hardFailure {
                    // 硬失败不能假装就绪:切失败态并给「重新连接」
                    let message = "重新扫描失败:\(outcome.errorMessage ?? "读取文件列表失败")。请确认相机停留在 Wi-Fi 连接界面,再点重新连接。"
                    self.scanProgressText = message
                    self.sessionBrand = nil
            stage = .failed(message)
                    self.state = .failed(message)
                    self.disconnectedUnexpectedly = true
                } else {
                    self.scanProgressText = "已扫描 \(outcome.scannedHandles) 个对象,「\(self.dateRange.label)」匹配 \(outcome.totalFiles) 张"
                    self.stage = .ready
                    self.state = .connected
                    self.startHeartbeat(client: client)
                }
            }
            log?.append("[无线] 重扫完成:匹配 \(outcome.totalFiles) 个,已扫描 \(outcome.scannedHandles) 个对象")
        }
    }

    /// 探活已改走事件通道 ProbeRequest/ProbeResponse(PTPIPClient 内部
    /// 常驻运行,传输期间照常回复/发送,不占命令通道、不与下载相撞)。
    /// 旧版命令通道 GetDeviceInfo 心跳已移除:它要么在串行门后排队,
    /// 要么传输刚结束就抢门,失败即误判定线并掐掉导入。
    private func startHeartbeat(client: PTPIPClient) {
        // no-op:见上
    }

    private func stopHeartbeat() {
        // no-op:探活随 client.disconnect() 一起停止
    }

    /// 任意线程可调用(心跳任务 / NWConnection 回调):切主线程后统一处理
    private func handleUnexpectedDisconnect(client: PTPIPClient, reason: String) {
        Task { @MainActor [weak self] in
            self?.applyUnexpectedDisconnect(client: client, reason: reason)
        }
    }

    /// 必须在主线程调用。只处理当前连接、且确实已连接 / 传输中的断开;
    /// 连接建立阶段的失败由 connectAndList 的 catch 报错,不在这里抢。
    /// 导入中途断开:不判失败、不清队列——标记 connectionLost,
    /// 由导入循环自动重连并从断点续传剩余队列。
    private func applyUnexpectedDisconnect(client: PTPIPClient, reason: String) {
        guard self.client === client else { return }
        switch state {
        case .connected, .transferring:
            break
        case .idle, .searching, .connecting, .failed:
            return
        }
        connectionLost = true
        for pending in thumbnailQueue {
            thumbnailLoading.remove(pending.item.id)
        }
        thumbnailQueue.removeAll()
        client.disconnect()
        self.client = nil
        if isImporting {
            scanNeedsRestartAfterImport = true
            progressText = "连接中断(\(reason)),正在自动重新连接并续传…"
            log?.append("[无线] 导入中连接断开(\(reason)),自动重连后续传队列,已选照片与进度保留")
            return
        }
        generation += 1 // 作废在飞的列文件任务(已列出的部分列表保留展示)
        stopHeartbeat()
        isBusy = false
        isListing = false
        if tetherEnabled {
            // 边拍边传:不断线判死,持续自动重连;相机 Wi-Fi 恢复、
            // 本机重新加入热点后自动接上,新照片继续自动传。
            // 已导入/已选/基线全部保留,不重复传旧照片。
            disconnectedUnexpectedly = true
            stage = .searching
            state = .searching
            tetherStatusText = "连接中断(相机 Wi-Fi 可能已关闭),正在自动重连…唤醒相机并确认本机已加入相机热点,恢复后继续边拍边传"
            log?.append("[无线] 边拍边传连接断开(\(reason)),开始自动重连 \(lastHost)(队列与基线保留)")
            startTetherAutoReconnect()
            return
        }
        let message = "连接已断开:相机 Wi-Fi 可能已关闭。请唤醒相机、确认 Wi-Fi 热点开启且本机已加入热点后点「重新连接」;已列出的照片仍可查看。"
        disconnectedUnexpectedly = true
        sessionBrand = nil
            stage = .failed(message)
        state = .failed(message)
        log?.append("[无线] 连接已断开(\(reason)),等待重新连接 \(lastHost)")
    }

    /// 扫描暂停等待:导入期间扫描循环在此挂起,导入结束自动恢复;
    /// 代次变化(断开/重扫)则退出等待,由调用方按代次作废。
    private func waitWhileScanPaused(generation gen: Int) async {
        while gen == generation {
            let paused = await MainActor.run { self.scanPausedForImport }
            if !paused { return }
            try? await Task.sleep(for: .seconds(0.2))
        }
    }

    // MARK: - 递归列文件

    private struct ListingOutcome {
        var items: [CameraFileItem] = [] // 最新在前,最多显示 600 个
        var totalFiles: Int = 0          // 日期范围内匹配的文件数(不含文件夹)
        var seenFiles: Int = 0           // 扫描中见到的全部文件数(含范围外)
        var scannedHandles: Int = 0
        var errorMessage: String?
        var hardFailure: Bool = false
    }

    /// 遍历文件夹列文件(v4 日期范围优化):
    /// - 尼康/索尼 parent=0xFFFFFFFF 多只返回根目录一层,必须拿文件夹句柄
    ///   (格式码 0x3001)当 parent 逐层查 DCIM → xxxNIKON/100MSDCF → 文件;
    /// - 每层句柄按降序处理(句柄通常随拍摄顺序递增,降序≈最新在前),
    ///   文件夹也按新→旧深入,最近的照片最先出现;
    /// - 读 ObjectInfo 的 CaptureDate 做日期过滤;同一文件夹内连续 20 个
    ///   文件日期早于截止时刻则早停该文件夹(保守阈值,防句柄序与日期序
    ///   不完全一致时误停),无日期文件不计入早停且保守保留;
    /// - 每扫描 8 个对象增量发布进度与已匹配列表;
    /// - 递归一无所获时依次兜底:parent=0 查询、按格式码查询。
    /// 上限:深度 6、文件夹 64、扫描 5000、显示 600。
    private func listAllFiles(client: PTPIPClient, generation gen: Int) async -> ListingOutcome {
        let maxDepth = 6
        let maxFolders = 64
        let maxScanned = 20000
        let maxDisplayed = 5000
        // 越过目标日期组后,连续这么多文件仍在组外才早停本文件夹:
        // 句柄降序≈日期降序,但 RAW+JPG/时钟偏差会造成少量乱序,留足余量
        let earlyStopThreshold = 20
        // 本函数在后台跑,@Published 只经 MainActor 快照读取。
        let snapshot = await MainActor.run {
            (tether: self.tetherEnabled, range: self.dateRange)
        }
        // 扫描范围恒为用户所选分组:旧版边拍开启时强制「最近」,
        // 用户点「其次」日志/结果却是最近一组,与界面标签不符。
        // 「其次/全部」本就包含最新一天,边拍发现不受影响;
        // 边拍新图另有事件直达+增量差分,不靠全扫。
        let range = snapshot.range
        let groupLimit = range.groupLimit
        if let groupLimit {
            log?.append("[无线] 扫描日期分组「\(range.label)」:只保留最近 \(groupLimit) 个拍摄日,越过后早停")
        } else {
            log?.append("[无线] 扫描日期分组「全部」,不做早停")
        }
        // 已见拍摄日(按首次见到顺序≈新→旧);前 groupLimit 个为保留组
        var seenDays: [Date] = []
        var lastPublishAt = Date.distantPast

        var outcome = ListingOutcome()
        var items: [CameraFileItem] = []
        var seenItemIDs: Set<String> = []
        var seenHandles: Set<UInt32> = []
        var visitedFolders: Set<UInt32> = []
        var folderCount = 0
        var knownTotal = 0 // 已发现的待查对象数(进度分母,随遍历增长)
        var consecutiveErrors = 0
        var abortedByErrors = false
        var anyStorageRead = false
        var lastError: String?
        var dateSamplesLogged = 0

        // 待查栈元素:在 storageID 上以 parent 为父、按 formatCode 过滤列一层。
        // 用栈(LIFO)保证新文件夹先深入。
        typealias Job = (storageID: UInt32, parent: UInt32, formatCode: UInt16, depth: Int, path: String)
        var stack: [Job] = []

        let storageIDs: [UInt32]
        do {
            storageIDs = try await client.getStorageIDs()
        } catch {
            outcome.errorMessage = error.localizedDescription
            outcome.hardFailure = true
            log?.append("[无线] 读取存储卡列表失败:\(error.localizedDescription)")
            return outcome
        }
        if storageIDs.isEmpty {
            outcome.errorMessage = "相机没有返回存储卡。请确认卡已插入、相机停留在 Wi-Fi/导入界面,断开智能手机连接占用后重新连接;索尼机型 App 已等待存储卡就绪,仍为空请看诊断日志 [索尼SDIO] 每步响应码。"
            outcome.hardFailure = true
            log?.append("[无线] 相机没有返回任何存储卡")
            return outcome
        }
        for storageID in storageIDs.reversed() {
            stack.append((storageID: storageID, parent: 0xFFFF_FFFF, formatCode: 0, depth: 0, path: "根目录"))
        }

        var phase = 0 // 0=递归遍历 1=parent=0 兜底 2=按格式码兜底
        while true {
            while !stack.isEmpty {
                if gen != generation { break }
                await waitWhileScanPaused(generation: gen)
                if gen != generation { break }
                if outcome.scannedHandles >= maxScanned {
                    log?.append("[无线] 已扫描 \(maxScanned) 个对象,达到上限,停止遍历(已匹配 \(outcome.totalFiles) 个文件)")
                    stack.removeAll()
                    break
                }
                let job = stack.removeLast()
                let handles: [UInt32]
                do {
                    handles = try await client.getObjectHandles(
                        storageID: job.storageID, parent: job.parent,
                        formatCode: job.formatCode, quiet: true)
                    anyStorageRead = true
                    consecutiveErrors = 0
                } catch {
                    // 单个文件夹 / 空卡槽失败只记日志,继续其它文件夹和卡
                    lastError = error.localizedDescription
                    log?.append("[无线] 文件夹 \(job.path)(存储 0x\(String(job.storageID, radix: 16)) parent=0x\(String(job.parent, radix: 16)))读取失败,跳过:\(error.localizedDescription)")
                    continue
                }
                knownTotal += handles.count
                // 句柄降序:最新在前,配合日期早停
                let orderedHandles = handles.sorted(by: >)
                log?.append("[无线] 文件夹 \(job.path):\(handles.count) 个对象(句柄降序处理)")
                var formatTally: [UInt16: Int] = [:]
                var folderMatched = 0
                var folderSeen = 0
                var consecutiveOutsideGroups = 0
                var subfolderJobs: [Job] = []
                var earlyStopped = false
                for (handleIndex, handle) in orderedHandles.enumerated() {
                    if gen != generation { break }
                    if outcome.scannedHandles >= maxScanned {
                        log?.append("[无线] 已扫描 \(maxScanned) 个对象,达到上限,停止遍历(已匹配 \(outcome.totalFiles) 个文件)")
                        break
                    }
                    if seenHandles.contains(handle) { continue }
                    // 导入开始则在此暂停(当前这一个 GetObjectInfo 不打断),
                    // 导入结束后从同一句柄继续,不丢扫描进度
                    await waitWhileScanPaused(generation: gen)
                    if gen != generation { break }
                    seenHandles.insert(handle)
                    outcome.scannedHandles += 1
                    do {
                        let info = try await client.getObjectInfo(handle: handle, quiet: true)
                        consecutiveErrors = 0
                        formatTally[info.formatCode, default: 0] += 1
                        if info.isFolder {
                            consecutiveOutsideGroups = 0
                            let name = info.fileName.isEmpty
                                ? String(format: "0x%08X", handle) : info.fileName
                            if visitedFolders.contains(handle) {
                                // 已排队 / 已遍历过,不重复深入
                            } else if job.depth >= maxDepth {
                                log?.append("[无线] 文件夹 \(job.path)/\(name) 超过最大深度 \(maxDepth),不再深入")
                            } else if folderCount >= maxFolders {
                                log?.append("[无线] 文件夹数量达到上限 \(maxFolders),不再深入 \(job.path)/\(name)")
                            } else {
                                visitedFolders.insert(handle)
                                folderCount += 1
                                subfolderJobs.append((storageID: job.storageID, parent: handle,
                                                      formatCode: 0, depth: job.depth + 1,
                                                      path: job.path + "/" + name))
                            }
                        } else if let item = WirelessCameraManager.makeItem(from: info) {
                            folderSeen += 1
                            outcome.seenFiles += 1
                            if dateSamplesLogged < 3 {
                                dateSamplesLogged += 1
                                log?.append("[无线] 日期样本 \(item.name):原始 CaptureDate=\"\(info.captureDateRaw)\" 解析=\(item.dateText.isEmpty ? "(无)" : item.dateText)")
                            }
                            // 日期分组判定:登记拍摄日,前 groupLimit 个日子为保留组。
                            // 无日期文件保守保留且不计入早停(「全部」外最终由
                            // CameraDateGrouping.filtered 裁剪,扫描阶段先留着)。
                            var inKeptGroups = true
                            if let day = CameraDateGrouping.dayKey(for: item.date) {
                                if !seenDays.contains(day) { seenDays.append(day) }
                                if let groupLimit {
                                    let keptDays = Set(seenDays.sorted(by: >).prefix(groupLimit))
                                    inKeptGroups = keptDays.contains(day)
                                }
                            }
                            if inKeptGroups {
                                consecutiveOutsideGroups = 0
                                if !seenItemIDs.contains(item.id) {
                                    seenItemIDs.insert(item.id)
                                    items.append(item)
                                    folderMatched += 1
                                }
                            } else {
                                consecutiveOutsideGroups += 1
                                if consecutiveOutsideGroups >= earlyStopThreshold {
                                    earlyStopped = true
                                    let remaining = orderedHandles.count - handleIndex - 1
                                    log?.append("[无线] 文件夹 \(job.path) 已越过「\(range.label)」的 \(groupLimit ?? 0) 个拍摄日组(连续 \(earlyStopThreshold) 个组外文件),早停本文件夹(跳过其余约 \(remaining) 个对象)")
                                    break
                                }
                            }
                        } else {
                            log?.append("[无线] 跳过非文件对象:\(info.fileName)(格式 0x\(String(info.formatCode, radix: 16)),大小 \(info.compressedSize))")
                        }
                    } catch {
                        consecutiveErrors += 1
                        lastError = error.localizedDescription
                        log?.append("[无线] GetObjectInfo(handle=0x\(String(handle, radix: 16))) 失败:\(error.localizedDescription),跳过")
                        if consecutiveErrors >= 5 {
                            abortedByErrors = true
                            log?.append("[无线] 连续 5 个对象详情读取失败,停止列文件,保留已匹配的 \(outcome.totalFiles) 个文件")
                            break
                        }
                    }
                    // 增量发布(去抖 0.5 秒):扫描中已列出的可立即选择/导入;
                    // 快照按日期分组裁剪+确定性排序,不逐个对象刷新网格
                    if Date().timeIntervalSince(lastPublishAt) > 0.5 {
                        lastPublishAt = Date()
                        let filteredItems = CameraDateGrouping.filtered(
                            WirelessCameraManager.sortedNewestFirst(items), range: range)
                        let snapshot = Array(filteredItems.prefix(maxDisplayed))
                        let done = outcome.scannedHandles
                        let total = max(knownTotal, done)
                        let matchedSoFar = filteredItems.count
                        outcome.totalFiles = matchedSoFar
                        let rangeLabel = range.label
                        await MainActor.run {
                            guard gen == self.generation else { return }
                            self.files = snapshot
                            self.checkTether()
                            self.totalObjectCount = matchedSoFar
                            self.scannedObjectCount = done
                            self.scanProgressText = self.isScanPausedForImport
                                ? "扫描已暂停(导入中),已列出 \(matchedSoFar) 张,导入后自动继续扫描"
                                : "已扫描 \(done) 个对象,「\(rangeLabel)」匹配 \(matchedSoFar) 张,可先选择导入…"
                            if !self.isImporting {
                                self.stage = .listing(done: done, total: total)
                            }
                        }
                    }
                }
                // 子文件夹按名称降序深入(v5.8):103NZ6_2/101MSDCF
                // 等最新文件夹先读,「最近」立即成组,不等全卡;
                // 逆序压栈后栈顶为最新文件夹
                for subJob in subfolderJobs.sorted(by: { $0.path < $1.path }) {
                    stack.append(subJob)
                }
                if !formatTally.isEmpty {
                    let tallyText = formatTally.sorted { $0.key < $1.key }
                        .map { String(format: "0x%04X×%d", $0.key, $0.value) }
                        .joined(separator: ", ")
                    log?.append("[无线] 文件夹 \(job.path) 格式码:\(tallyText);本层见到文件 \(folderSeen) 个,范围匹配 \(folderMatched) 个\(earlyStopped ? "(已早停)" : "")")
                }
                if abortedByErrors {
                    stack.removeAll()
                    break
                }
            }
            // 兜底:递归遍历一个匹配文件都没找到、且没见到任何文件时才尝试
            // (见到文件但全在日期范围外 = 正常结果,不触发兜底全扫)
            if outcome.totalFiles > 0 || outcome.seenFiles > 0 || abortedByErrors || gen != generation { break }
            if outcome.scannedHandles >= maxScanned { break }
            phase += 1
            if phase == 1 {
                log?.append("[无线] 递归遍历未找到文件,兜底尝试 parent=0 查询…")
                for storageID in storageIDs.reversed() {
                    stack.append((storageID: storageID, parent: 0, formatCode: 0,
                                  depth: 0, path: "根目录(parent=0)"))
                }
            } else if phase == 2 {
                // JPEG / TIFF-EP(RAW 系) / TIFF / PNG / 尼康·索尼 RAW 系
                let formats: [UInt16] = [0x3801, 0x380E, 0x380D, 0x3808, 0xB101, 0xB103]
                let formatText = formats.map { String(format: "0x%04X", $0) }.joined(separator: ", ")
                log?.append("[无线] 仍未找到文件,兜底按格式码查询:\(formatText)…")
                for storageID in storageIDs {
                    for format in formats {
                        stack.append((storageID: storageID, parent: 0xFFFF_FFFF, formatCode: format,
                                      depth: 0, path: String(format: "格式 0x%04X", format)))
                    }
                }
            } else {
                break
            }
        }

        let finalFiltered = CameraDateGrouping.filtered(
            WirelessCameraManager.sortedNewestFirst(items), range: range)
        outcome.totalFiles = finalFiltered.count
        outcome.items = Array(finalFiltered.prefix(maxDisplayed))
        outcome.errorMessage = lastError
        outcome.hardFailure = !anyStorageRead || (abortedByErrors && outcome.totalFiles == 0 && outcome.seenFiles == 0)
        return outcome
    }

    // MARK: - 缩略图(GetThumb,串行队列)

    /// UI 在主线程调用。已缓存 / 排队中 / 已失败的不重复请求;
    /// 导入进行中直接返回且不标记失败,导入结束后 UI 再次出现时可重试。
    /// 索尼遥控边拍进行中:卡内旧照片句柄在遥控模式下
    /// 不可用(真机全回 InvalidObjectHandle),缩略图/预览/
    /// 手动导入/删除一律不发,避免刷失败日志与抢命令通道。
    private var sonyRemoteTetherActive: Bool {
        tetherEnabled && sessionBrand == .sony
            && (client?.sonyRemoteTetherMode ?? false)
    }

    private func clearThumbnailQueueForSonyTether() {
        for pending in thumbnailQueue {
            thumbnailLoading.remove(pending.item.id)
        }
        thumbnailQueue.removeAll()
    }

    func loadThumbnail(for item: CameraFileItem) {
        // 已断开时不请求、也不标记失败:重连后 UI 再次出现即可正常加载
        if disconnectedUnexpectedly { return }
        if sonyRemoteTetherActive {
            // 边拍中不后台抢命令通道(保传输速度):记入延后集,
            // 点预览短暂开内容传输时顺带补齐/关边拍后补请求
            if thumbnails[item.id] == nil, deferredThumbnails.count < 240 {
                deferredThumbnails[item.id] = item
            }
            return
        }
        if thumbnailFailed.contains(item.id) {
            // 失败可重试:间隔 8 秒、最多 3 次,超限才保持占位
            let attempts = thumbnailAttempts[item.id] ?? 0
            let last = thumbnailLastFailAt[item.id] ?? .distantPast
            guard attempts < 3,
                  Date().timeIntervalSince(last) >= 8 else { return }
            thumbnailFailed.remove(item.id)
            log?.append("[无线] 缩略图重试(第 \(attempts + 1) 次):\(item.name)")
        }
        guard thumbnails[item.id] == nil,
              !thumbnailLoading.contains(item.id) else { return }
        guard client != nil, item.handle != nil else {
            thumbnailFailed.insert(item.id)
            return
        }
        if isImporting { return }

        // 队列封顶:超限丢最旧的待处理项(它还没开始,UI 滚回来时会重新请求)
        while thumbnailQueue.count >= thumbnailQueueCap {
            let dropped = thumbnailQueue.removeFirst()
            thumbnailLoading.remove(dropped.item.id)
        }
        thumbnailQueue.append((item: item, generation: generation))
        thumbnailLoading.insert(item.id)
        processThumbnailQueue()
    }

    private func processThumbnailQueue() {
        guard !isProcessingThumbnails else { return }
        isProcessingThumbnails = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.thumbnailQueue.isEmpty {
                if self.sonyRemoteTetherActive {
                    self.clearThumbnailQueueForSonyTether()
                    break
                }
                // 导入开始后暂停缩略图:清掉待处理队列,不与下载抢命令通道;
                // 正在飞的那一张由串行门保证不交错,导入结束后补请求
                if self.isImporting {
                    // 导入期间缩略图全暂停:不与下载抢命令通道
                    // 带宽/门,导入结束后 runImport 补请求前 60 张
                    if !self.thumbnailQueue.isEmpty {
                        self.log?.append("[无线] 导入中暂停缩略图(清掉待处理 \(self.thumbnailQueue.count) 张,导入后补请求)")
                    }
                    for pending in self.thumbnailQueue {
                        self.thumbnailLoading.remove(pending.item.id)
                    }
                    self.thumbnailQueue.removeAll()
                    break
                }
                let entry = self.thumbnailQueue.removeFirst()
                let item = entry.item
                guard let client = self.client, let handle = item.handle else {
                    self.thumbnailLoading.remove(item.id)
                    if entry.generation == self.generation {
                        self.thumbnailFailed.insert(item.id)
                    }
                    continue
                }
                do {
                    self.thumbnailInFlight += 1
                    let data = try await client.getThumb(handle: handle, fileName: item.name, sizeBytes: item.sizeBytes)
                    self.thumbnailInFlight -= 1
                    // 解码/降采样移出主线程:600px 解码逐张在
                    // 主线程做会让滚动与点击发涩
                    let image = await Task.detached(priority: .utility) {
                        ImageDownscaler.image(fromData: data, maxPixel: 600)
                    }.value
                    self.thumbnailLoading.remove(item.id)
                    guard entry.generation == self.generation else { continue }
                    if let image {
                        // 缓存封顶:大卡滚动时无界累积 600px 缩略图会爆内存;
                        // 超限淘汰一半(滚回去会重新请求),上限约 240 张
                        if self.thumbnails.count >= 240 {
                            for key in Array(self.thumbnails.keys.prefix(120)) {
                                self.thumbnails[key] = nil
                            }
                        }
                        self.thumbnails[item.id] = image
                        self.thumbnailAttempts[item.id] = nil
                        self.thumbnailLastFailAt[item.id] = nil
                        self.deferredThumbnails[item.id] = nil
                    } else {
                        self.thumbnailAttempts[item.id] = (self.thumbnailAttempts[item.id] ?? 0) + 1
                        self.thumbnailLastFailAt[item.id] = Date()
                        self.thumbnailFailed.insert(item.id)
                        self.log?.append("[无线] 缩略图无法解码:\(item.name)")
                    }
                } catch {
                    self.thumbnailInFlight = max(0, self.thumbnailInFlight - 1)
                    self.thumbnailLoading.remove(item.id)
                    guard entry.generation == self.generation else { continue }
                    // 导入/边拍/断线导致的失败不计次:通道恢复后必重试
                    if !self.isImporting, !self.sonyRemoteTetherActive,
                       !self.disconnectedUnexpectedly {
                        self.thumbnailAttempts[item.id] = (self.thumbnailAttempts[item.id] ?? 0) + 1
                        self.thumbnailLastFailAt[item.id] = Date()
                    }
                    self.thumbnailFailed.insert(item.id)
                    self.log?.append("[无线] 缩略图失败 \(item.name):\(error.localizedDescription)(可重试)")
                }
            }
            self.isProcessingThumbnails = false
        }
    }

    // MARK: - 大图预览(下载原图到临时文件后降采样)

    func previewImage(for item: CameraFileItem) async -> UIImage? {
        if let cached = previewCache[item.id] { return cached }
        if let running = previewTasks[item.id] {
            return await running.value
        }
        // 非结构化任务:预览页翻走/关闭取消页面 .task 时
        // 下载不被取消(旧版取消会掐连接致协议失步),
        // 完成后缓存,回来即显示;导入仍高优先插队,
        // 预览不抢传输带宽(命令门 priority 不变)。
        let task = Task<UIImage?, Never> { [weak self] in
            guard let self else { return nil }
            let image = await self.previewImageCore(for: item)
            await MainActor.run { self.previewTasks[item.id] = nil }
            return image
        }
        previewTasks[item.id] = task
        return await task.value
    }

    private func previewImageCore(for item: CameraFileItem) async -> UIImage? {
        if let cached = previewCache[item.id] { return cached }
        if isImporting {
            log?.append("[无线] 正在导入,预览稍后再试:\(item.name)")
            return thumbnails[item.id]
        }
        // 索尼遥控边拍中卡内句柄不可用:用户显式点预览时
        // 短暂开启内容传输取图、取完恢复遥控拍摄(与边拍
        // 兜底检查同一机制)。仅显式预览触发,后台不批量
        // 抢通道;导入中上面已拦截,传输速度不受影响。
        var briefOpened = false
        if sonyRemoteTetherActive, let client {
            var waited = 0
            while sonyBriefCheckInProgress, waited < 20 {
                try? await Task.sleep(for: .seconds(0.5))
                waited += 1
            }
            if sonyBriefCheckInProgress || isImporting {
                log?.append("[索尼边拍] 边拍检查/导入进行中,预览稍后再试:\(item.name)")
                return thumbnails[item.id]
            }
            sonyBriefCheckInProgress = true
            do {
                try await client.sonyOpenContentsForBriefCheck()
                briefOpened = true
                log?.append("[索尼边拍] 显式预览短暂开启内容传输取图:\(item.name)(取完恢复遥控拍摄)")
            } catch {
                sonyBriefCheckInProgress = false
                log?.append("[索尼边拍] 预览开启内容传输失败 \(item.name):\(error.localizedDescription)")
                return thumbnails[item.id]
            }
        }
        defer {
            if briefOpened, let client {
                Task { [weak self] in
                    guard let self else { return }
                    if self.tetherEnabled, self.client === client {
                        await client.sonyCloseContentsAfterBriefCheck()
                        self.log?.append("[索尼边拍] 预览取图完成,已恢复遥控拍摄模式")
                    }
                    await MainActor.run { self.sonyBriefCheckInProgress = false }
                }
            }
        }
        // 先补这张的缩略图(网格占位同步消失),再取高清预览;
        // RAW/视频只取缩略图,不整文件下载抢通道
        if thumbnails[item.id] == nil, let client, let handle = item.handle {
            if let data = try? await client.getThumb(
                handle: handle, fileName: item.name, sizeBytes: item.sizeBytes),
               let thumb = await Task.detached(priority: .utility, operation: {
                   ImageDownscaler.image(fromData: data, maxPixel: 600)
               }).value {
                await MainActor.run {
                    self.thumbnails[item.id] = thumb
                    self.thumbnailFailed.remove(item.id)
                    self.thumbnailAttempts[item.id] = nil
                    self.deferredThumbnails[item.id] = nil
                }
            }
        }
        // 边拍短暂会话内顺带补齐网格延后缩略图(至多 24 张):
        // 导入开始/有新拍待传立即停,绝不拖慢传输
        if briefOpened, let client {
            let batch = Array(deferredThumbnails.values.prefix(24))
            for pending in batch {
                if isImporting || sonyCapturedPending > 0 { break }
                guard thumbnails[pending.id] == nil,
                      let handle = pending.handle,
                      let data = try? await client.getThumb(
                        handle: handle, fileName: pending.name,
                        sizeBytes: pending.sizeBytes),
                      let thumb = await Task.detached(priority: .utility, operation: {
                          ImageDownscaler.image(fromData: data, maxPixel: 600)
                      }).value else { continue }
                await MainActor.run {
                    self.thumbnails[pending.id] = thumb
                    self.thumbnailFailed.remove(pending.id)
                    self.deferredThumbnails[pending.id] = nil
                }
            }
            if !batch.isEmpty {
                log?.append("[索尼边拍] 预览会话顺带补齐网格缩略图(延后集剩余 \(deferredThumbnails.count) 张)")
            }
        }
        if item.isVideo || item.isRAW || item.sizeBytes > 150 * 1024 * 1024 {
            log?.append("[无线] 预览跳过整文件下载(视频/RAW 或 >150MB):\(item.name),显示缩略图")
            return thumbnails[item.id]
        }
        guard let dest = try? SaveLocation.cachedPreviewURL(for: item) else {
            return thumbnails[item.id]
        }
        if !SaveLocation.isCompleteCache(dest, for: item) {
            guard let client, let handle = item.handle else {
                return thumbnails[item.id]
            }
            var downloaded = false
            for attempt in 1...2 {
                do {
                    _ = try await client.downloadObject(
                        handle: handle, to: dest, expectedSize: item.sizeBytes,
                        resume: true) { _, _ in }
                    downloaded = true
                    break
                } catch {
                    log?.append("[无线] 预览下载失败(第 \(attempt) 次) \(item.name):\(error.localizedDescription)")
                    if attempt == 1, !isImporting {
                        try? await Task.sleep(for: .seconds(0.6))
                    }
                }
            }
            if !downloaded { return thumbnails[item.id] }
        } else {
            log?.append("[无线] 预览复用已缓存原图:\(item.name)")
        }
        let image = await Task.detached(priority: .utility) {
            ImageDownscaler.image(fromFile: dest, maxPixel: 2400)
        }.value
        if let image {
            await MainActor.run {
                if self.previewCache.count >= 30 { self.previewCache.removeAll() }
                self.previewCache[item.id] = image
                self.previewFiles[item.id] = dest
            }
        } else {
            log?.append("[无线] 预览无法解码:\(item.name)")
        }
        return image ?? thumbnails[item.id]
    }

    // MARK: - 批量导入(下载 → 校验 → 存相册)

    /// 顺序导入。扫描中也可导入:开始时暂停扫描与缩略图,结束后恢复扫描。
    /// 已导入过的文件绝不静默跳过——UI 先弹窗「已导入过,确定再次导入?」,
    /// 用户确认后以 allowReimport=true 调用;未确认时这里只计数不下载。
    /// 只在确认存入相册后才标记已导入。断线时自动重连并从断点续传队列;
    /// 重连多次失败则保留队列,下次连接成功后自动继续。
    /// keepOriginals=true 时原图留在 Documents,否则临时文件存入相册后删除。
    func importItems(_ items: [CameraFileItem], keepOriginals: Bool,
                     allowReimport: Bool = false,
                     allowDuringSonyTether: Bool = false) {
        guard !items.isEmpty else {
            importSummaryText = "没有选择文件"
            return
        }
        if sonyRemoteTetherActive, !allowDuringSonyTether {
            importSummaryText = "边拍边传进行中:新拍照片会自动传;手动导入卡内旧照片请先关闭边拍边传"
            tetherStatusText = importSummaryText
            log?.append("[索尼边拍] 拦截手动导入(遥控模式下卡内旧句柄不可用),边拍继续等待拍摄")
            return
        }
        guard client != nil || pendingImport != nil else {
            importSummaryText = "未连接相机,无法导入"
            log?.append("[无线] 导入失败:未连接相机")
            return
        }
        guard !isImporting else {
            importSummaryText = "正在导入,请稍候"
            log?.append("[无线] 正在导入,重复请求被忽略")
            return
        }

        // 暂停缩略图与扫描:清掉待处理缩略图队列,扫描循环在下一步挂起;
        // 已列出的列表与选择状态原样保留,导入后恢复扫描
        for pending in thumbnailQueue {
            thumbnailLoading.remove(pending.item.id)
        }
        thumbnailQueue.removeAll()
        if isListing {
            scanPausedForImport = true
            isScanPausedForImport = true
            scanProgressText = "扫描已暂停(导入中),导入后自动继续扫描"
            log?.append("[无线] 扫描暂停,先导入已选的 \(items.count) 个文件")
        }

        let gen = importGeneration
        isImporting = true
        isBusy = true
        stage = .transferring
        state = .transferring
        progress = 0
        progressText = "准备导入 \(items.count) 个文件…"
        importSummaryText = ""
        let tapAt = Date()
        log?.append("[计时] 无线导入点击:文件=\(items.count) 扫描中=\(isListing) 在飞缩略图=\(thumbnailInFlight) 品牌=\(brand.displayName);下载高优先插队,只等在飞操作收尾")

        Task { [self] in
            await runImport(items, keepOriginals: keepOriginals,
                            allowReimport: allowReimport, generation: gen,
                            tapAt: tapAt)
        }
    }

    // MARK: - 删除机内照片(v5.1)

    /// 删除选中的机内文件。调用前 UI 已二次确认;这里再守一道:
    /// 未连接/导入中/删除中一律拒绝。逐个串行 DeleteObject,
    /// 成功即从列表移除;失败逐个记录继续;连接类错误立即停
    /// (不自动重连重试删除,防状态不明时误删),剩余未删明确报告。
    func deleteItems(_ items: [CameraFileItem]) {
        guard !items.isEmpty else { return }
        if sonyRemoteTetherActive {
            deleteSummaryText = "边拍边传进行中:删除机内照片请先关闭边拍边传"
            log?.append("[索尼边拍] 拦截删除机内照片(遥控边拍中),边拍继续等待拍摄")
            return
        }
        guard client != nil else {
            deleteSummaryText = "未连接相机,无法删除"
            log?.append("[无线] 删除失败:未连接相机")
            return
        }
        guard !isImporting, !isDeleting else {
            deleteSummaryText = "正在导入/删除,请稍候"
            log?.append("[无线] 正在忙,删除请求被忽略")
            return
        }
        for pending in thumbnailQueue {
            thumbnailLoading.remove(pending.item.id)
        }
        thumbnailQueue.removeAll()
        if isListing {
            scanPausedForImport = true
            isScanPausedForImport = true
            scanProgressText = "扫描已暂停(删除中),删除后自动继续扫描"
            log?.append("[无线] 扫描暂停,先删除已选的 \(items.count) 个机内文件")
        }
        isDeleting = true
        isBusy = true
        stage = .transferring
        state = .transferring
        progress = 0
        progressText = "准备删除 \(items.count) 个机内文件…"
        deleteSummaryText = ""
        log?.append("[无线] 开始删除机内文件 \(items.count) 个:\(items.prefix(5).map { $0.name }.joined(separator: "、"))\(items.count > 5 ? " 等" : "")")
        Task { [self] in await runDelete(items) }
    }

    private static func formatCode(forExtension ext: String) -> UInt16 {
        switch ext {
        case "jpg", "jpeg": return 0x3801
        case "arw": return 0xB101
        case "hif", "heif", "heic": return 0xB110
        case "mp4", "mov", "m4v": return 0xB982
        case "nef", "nrw": return 0xB103
        default: return 0
        }
    }

    private func runDelete(_ items: [CameraFileItem]) async {
        // 索尼无线:厂商内容删除序列(关内容模式→映射→0x9250
        // →重开预览),尼康绝不进入此分支(品牌隔离)。
        if sessionBrand == .sony, let client {
            await MainActor.run {
                self.progressText = "正在删除 \(items.count) 个机内文件(索尼内容模式切换中)…"
            }
            let targets = items.map {
                PTPIPClient.SonyDeleteTarget(
                    name: $0.name, handle: $0.handle,
                    formatCode: Self.formatCode(forExtension: $0.fileExtension))
            }
            let outcome = await client.deleteSonyContents(targets: targets)
            var deletedCount = 0
            var failed: [String] = []
            for item in items {
                if outcome.deletedNames.contains(item.name.uppercased()) {
                    deletedCount += 1
                    log?.append("[无线] 已删除机内文件:\(item.name)")
                    await MainActor.run {
                        self.deletedIdentityKeys.insert(item.identityKey)
                        self.tetherKnownKeys.insert(item.identityKey)
                        self.tetherQueue.removeAll { $0.identityKey == item.identityKey }
                        self.files.removeAll { $0.id == item.id }
                        self.thumbnailQueue.removeAll { $0.item.id == item.id }
                        self.thumbnailLoading.remove(item.id)
                        self.thumbnails[item.id] = nil
                        self.thumbnailFailed.remove(item.id)
                        self.previewCache[item.id] = nil
                        self.previewFiles[item.id] = nil
                        self.totalObjectCount = max(0, self.totalObjectCount - 1)
                    }
                } else {
                    failed.append(item.name)
                    log?.append("[无线] 删除失败 \(item.name):\(outcome.errors[item.name.uppercased()] ?? "未知")")
                }
            }
            let summary = failed.isEmpty
                ? "删除完成:已删除 \(deletedCount) 个机内文件"
                : "删除完成:成功 \(deletedCount) 个,失败 \(failed.count) 个(\(failed.prefix(3).joined(separator: "、"))\(failed.count > 3 ? " 等" : ""))"
            await MainActor.run {
                self.isDeleting = false
                self.isBusy = false
                self.progress = 1
                self.progressText = summary
                self.deleteSummaryText = summary
                if self.isListing {
                    self.scanPausedForImport = false
                    self.isScanPausedForImport = false
                    self.stage = .listing(done: self.scannedObjectCount, total: 0)
                    self.state = .connected
                } else {
                    self.stage = .ready
                    self.state = .connected
                }
                for item in self.files.prefix(60) { self.loadThumbnail(for: item) }
            }
            log?.append("[无线] \(summary)")
            return
        }
        var deleted = 0
        var failedNames: [String] = []
        var stoppedByDisconnect = false
        for (index, item) in items.enumerated() {
            guard let handle = item.handle, let client else {
                failedNames.append(item.name)
                log?.append("[无线] 删除失败 \(item.name):无有效句柄/连接")
                continue
            }
            await MainActor.run {
                self.progress = Double(index) / Double(max(items.count, 1))
                self.progressText = "正在删除 \(index + 1)/\(items.count):\(item.name)"
            }
            do {
                try await client.deleteObject(handle: handle)
                deleted += 1
                log?.append("[无线] 已删除机内文件 \(index + 1)/\(items.count):\(item.name)")
                await MainActor.run {
                    self.deletedIdentityKeys.insert(item.identityKey)
                    self.tetherKnownKeys.insert(item.identityKey)
                    self.tetherQueue.removeAll { $0.identityKey == item.identityKey }
                    self.files.removeAll { $0.id == item.id }
                    self.thumbnailQueue.removeAll { $0.item.id == item.id }
                    self.thumbnailLoading.remove(item.id)
                    self.thumbnails[item.id] = nil
                    self.thumbnailFailed.remove(item.id)
                    self.previewCache[item.id] = nil
                    self.previewFiles[item.id] = nil
                    self.totalObjectCount = max(0, self.totalObjectCount - 1)
                }
            } catch {
                failedNames.append(item.name)
                log?.append("[无线] 删除失败 \(item.name):\(error.localizedDescription)")
                if Self.isConnectionError(error) {
                    stoppedByDisconnect = true
                    let remaining = items.count - index - 1
                    if remaining > 0 {
                        failedNames.append(contentsOf: items[(index + 1)...].map { $0.name })
                        log?.append("[无线] 删除中连接中断,剩余 \(remaining) 个未删除(不自动重试),请重新连接后确认")
                    }
                    break
                }
            }
        }
        let summary: String
        if failedNames.isEmpty {
            summary = "删除完成:已删除 \(deleted) 个机内文件"
        } else {
            summary = "删除完成:成功 \(deleted) 个,失败 \(failedNames.count) 个(\(failedNames.prefix(3).joined(separator: "、"))\(failedNames.count > 3 ? " 等" : ""))"
        }
        let stopped = stoppedByDisconnect
        await MainActor.run {
            self.isDeleting = false
            self.isBusy = false
            self.progress = 1
            self.progressText = summary
            self.deleteSummaryText = summary
            if stopped {
                self.disconnectedUnexpectedly = true
                self.generation += 1
                let message = "删除时连接已断开,已删/未删见日志。请确认相机 Wi-Fi 开启、本机加入相机热点后点「重新连接」核对列表。"
                self.sessionBrand = nil
            stage = .failed(message)
                self.state = .failed(message)
                self.isListing = false
                self.scanPausedForImport = false
                self.isScanPausedForImport = false
            } else if self.isListing {
                self.scanPausedForImport = false
                self.isScanPausedForImport = false
                self.stage = .listing(done: self.scannedObjectCount, total: 0)
                self.state = .connected
                self.scanProgressText = "删除完成,继续扫描…"
            } else {
                self.stage = .ready
                self.state = .connected
            }
            for item in self.files.prefix(60) { self.loadThumbnail(for: item) }
        }
        log?.append("[无线] \(summary)")
    }

    /// 断线自动重连:重建双通道+会话(不重新扫描列表,句柄按
    /// GetObjectInfo 校验),成功返回新 client。最多尝试 5 次退避重试。
    private func reconnectForImport(generation gen: Int) async -> PTPIPClient? {
        let delays: [Double] = [1, 2, 4, 8, 15, 30, 30]
        for (attempt, delay) in delays.enumerated() {
            guard gen == importGeneration else { return nil }
            await MainActor.run {
                self.progressText = "连接中断,正在自动重新连接(第 \(attempt + 1)/\(delays.count) 次)…请保持相机 Wi-Fi 开启、本机停留在相机热点"
            }
            log?.append("[无线] 自动重连第 \(attempt + 1) 次,\(Int(delay)) 秒后尝试 \(lastHost)…")
            try? await Task.sleep(for: .seconds(delay))
            guard gen == importGeneration else { return nil }
            let snap = await MainActor.run {
                (brand: self.sessionBrand ?? self.brand,
                 host: self.lastHost, tether: self.tetherEnabled)
            }
            let brand = snap.brand
            let lastHost = snap.host
            let newClient = makeWirelessClient(brand: brand,
                                               tetherEnabled: snap.tether)
            do {
                // 1.14:按上次成功路由重连,索尼 SSH 不再直连
                // 15740 空等超时;凭据齐全且缓存为 SSH 才走隧道。
                let cachedRoute = LastRouteCache.load(brand: brand)
                if brand == .sony, cachedRoute?.brand == .sony,
                   cachedRoute?.useSSH == true,
                   SonyCredentialStore.hasCompleteCredentials(),
                   let creds = SonyCredentialStore.profile(
                       matchingFingerprint: activeSonyFingerprint)
                       .map({ (username: $0.username, password: $0.password,
                               fingerprint: $0.fingerprint) })
                       ?? SonyCredentialStore.load() {
                    try await newClient.connectViaSSH(
                        host: lastHost, username: creds.username,
                        password: creds.password,
                        fingerprint: creds.fingerprint, timeout: 8)
                } else {
                    try await newClient.connect(
                        host: lastHost, tcpTimeout: brand == .sony ? 2.5 : 4)
                }
                // 重连同样按相机名纠正协议,尼康不发索尼 SDIO
                if let nameBrand = CameraBrand.inferred(
                    model: newClient.cameraName) {
                    newClient.sonySDIOEnabled = nameBrand == .sony
                    newClient.sonyRemoteTetherMode =
                        nameBrand == .sony && snap.tether
                }
                try await newClient.openSession()
                let info = try await newClient.getDeviceInfo(quiet: true)
                let actualBrand = CameraBrand.inferred(
                    manufacturer: info.manufacturer,
                    model: info.model) ?? brand
                guard actualBrand == brand else {
                    // 重连到另一品牌:队列句柄不属于它,绝不续传
                    newClient.disconnect()
                    log?.append("[无线] 自动重连发现实际机身为\(actualBrand.displayName),与导入队列品牌\(brand.displayName)不一致,已断开,不跨品牌续传")
                    return nil
                }
                guard gen == importGeneration else {
                    newClient.disconnect()
                    return nil
                }
                await MainActor.run {
                    self.client = newClient
                    self.connectionLost = false
                    self.disconnectedUnexpectedly = false
                    self.progressText = "已重新连接,继续导入…"
                    if self.tetherEnabled, self.sessionBrand == .sony {
                        // 新会话句柄可能变化:基线重定(靠拍摄
                        // 时间+已传记录防旧图误传),轮询绑新
                        // client 继续,不需要关开开关
                        self.sonyTetherBaselineDone = false
                        self.sonyTetherLastValue = nil
                        self.sonyCardKnownHandles = []
                        self.sonyCardBaselineDone = false
                        self.sonyCardFallbackAvailable = nil
                        self.sonyCardFallbackFailures = 0
                        self.startSonyTetherPoll(client: newClient)
                    }
                }
                log?.append("[无线] 自动重连成功,续传导入队列")
                return newClient
            } catch {
                newClient.disconnect()
                log?.append("[无线] 自动重连第 \(attempt + 1) 次失败:\(error.localizedDescription)")
            }
        }
        return nil
    }

    private static func isConnectionError(_ error: Error) -> Bool {
        guard let ptpError = error as? PTPIPError else { return false }
        switch ptpError {
        case .closed, .connectionFailed, .timeout:
            return true
        default:
            return false
        }
    }

    /// 上次自动重连失败保留的队列:连接+列表就绪后自动继续。
    /// 按文件名+大小把旧条目刷新为新会话的句柄。
    /// 导入队列持久化:App 被杀/重启后,下次连接成功仍能续传
    private static func pendingImportKey(for brand: CameraBrand) -> String {
        "pendingWirelessImport.\(brand.rawValue)"
    }

    private func persistPendingImport() {
        let key = Self.pendingImportKey(for: sessionBrand ?? brand)
        guard let pending = pendingImport else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        let dicts: [[String: Any]] = pending.items.map {
            ["name": $0.name, "size": $0.sizeBytes,
             "handle": Int($0.handle ?? 0),
             "date": $0.date?.timeIntervalSince1970 ?? 0]
        }
        let payload: [String: Any] = [
            "items": dicts, "keep": pending.keepOriginals,
            "allow": pending.allowReimport,
            "brand": (sessionBrand ?? brand).rawValue]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func restorePendingImportIfNeeded() {
        // 品牌隔离:只恢复实际会话品牌自己的待传队列;
        // 旧版无品牌标记的共用队列直接丢弃,防按句柄误传另一品牌。
        UserDefaults.standard.removeObject(forKey: "pendingWirelessImport")
        guard pendingImport == nil, let sessionBrand,
              let data = UserDefaults.standard.data(
                forKey: Self.pendingImportKey(for: sessionBrand)),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              payload["brand"] as? String == sessionBrand.rawValue,
              let dicts = payload["items"] as? [[String: Any]], !dicts.isEmpty
        else { return }
        let items = dicts.compactMap { d -> CameraFileItem? in
            guard let name = d["name"] as? String else { return nil }
            let size = (d["size"] as? NSNumber)?.int64Value ?? -1
            let handle = (d["handle"] as? NSNumber)?.uint32Value ?? 0
            let stamp = (d["date"] as? NSNumber)?.doubleValue ?? 0
            return CameraFileItem(
                id: "ptp-\(handle)", name: name, sizeBytes: size,
                date: stamp > 0 ? Date(timeIntervalSince1970: stamp) : nil,
                handle: handle > 0 ? handle : nil)
        }
        guard !items.isEmpty else { return }
        pendingImport = (items: items,
                         keepOriginals: payload["keep"] as? Bool ?? true,
                         allowReimport: payload["allow"] as? Bool ?? false)
        log?.append("[无线] 恢复上次未完成的导入队列:\(items.count) 个文件")
    }

    private func resumePendingImportIfNeeded() {
        restorePendingImportIfNeeded()
        guard let pending = pendingImport, !isImporting, client != nil else { return }
        pendingImport = nil
        persistPendingImport()
        let byKey = Dictionary(files.map { ($0.dedupeKey, $0) },
                               uniquingKeysWith: { first, _ in first })
        let refreshed = pending.items.map { byKey[$0.dedupeKey] ?? $0 }
        log?.append("[无线] 继续上次未完成的导入队列:\(refreshed.count) 个文件")
        importSummaryText = "继续上次未完成的导入…"
        importItems(refreshed, keepOriginals: pending.keepOriginals,
                    allowReimport: pending.allowReimport)
    }

    private func runImport(_ items: [CameraFileItem], keepOriginals: Bool,
                           allowReimport: Bool, generation gen: Int,
                           tapAt: Date = Date()) async {
        var imported = 0
        var skipped = 0
        var failed = 0
        var lastImported: TransferResult?
        let totalBytes = items.reduce(Int64(0)) { $0 + max($1.sizeBytes, 0) }
        var completedBytes: Int64 = 0
        var downloadedBytes: Int64 = 0
        let start = Date()
        var queueAbandoned = false

        var firstByteLogged = false
        // 1.33 卡死看门狗:记录最近一次字节进度增长时刻;
        // 20 秒无增长判定卡死,掐断连接走自动重连续传
        let stallTracker = StallTracker()
        let stallWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, gen == self.importGeneration,
                      self.isImporting else { return }
                if stallTracker.secondsSinceProgress() > 20 {
                    self.log?.append("[无线] 导入 20 秒无字节进度,判定卡死,自动掐断重连续传(不用手动重连 Wi-Fi)")
                    await MainActor.run {
                        self.progressText = "传输卡住,正在自动重新连接并续传…"
                        self.client?.forceCloseForStall()
                    }
                    stallTracker.reset()
                }
            }
        }
        defer { stallWatchdog.cancel() }
        func publishProgress(currentIndex: Int, currentName: String, currentDone: Int64) {
            stallTracker.note(bytes: completedBytes + currentDone)
            if !firstByteLogged, currentDone > 0 {
                firstByteLogged = true
                log?.append("[计时] 无线导入首字节进度:点击后 \(Int(Date().timeIntervalSince(tapAt) * 1000))ms(\(currentName) 已到 \(currentDone) 字节)")
            }
            let fraction: Double
            if totalBytes > 0 {
                fraction = min(1, Double(completedBytes + currentDone) / Double(totalBytes))
            } else {
                fraction = Double(currentIndex) / Double(max(items.count, 1))
            }
            let elapsed = Date().timeIntervalSince(start)
            let speed = elapsed > 0.2 ? Double(downloadedBytes + currentDone) / 1_000_000.0 / elapsed : 0
            let text = String(
                format: "导入 %d/%d · %@ · %.1f MB/s",
                currentIndex + 1, items.count, currentName, speed)
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.importGeneration else { return }
                self.progress = fraction
                self.progressText = text
                if self.tetherEnabled {
                    self.tetherTransferProgress = fraction
                    let queued = self.tetherQueue.count
                    self.tetherTransferText = queued > 0
                        ? "\(text) · 队列还有 \(queued) 张"
                        : text
                }
            }
        }

        for (index, item) in items.enumerated() {
            guard gen == importGeneration else { return }
            if ImportLedger.isImported(item), !allowReimport {
                // 正常路径 UI 已弹窗确认;走到这里说明未确认,明确计数不静默
                skipped += 1
                completedBytes += max(item.sizeBytes, 0)
                log?.append("[无线] \(item.name) 已导入过且未确认再次导入,未重复导入")
                publishProgress(currentIndex: index, currentName: item.name, currentDone: 0)
                continue
            }
            guard var handle = item.handle else {
                failed += 1
                completedBytes += max(item.sizeBytes, 0)
                log?.append("[无线] 导入失败 \(item.name):没有相机句柄")
                continue
            }

            var dest: URL?
            var downloadCompleted = false
            let fileStart = Date()
            do {
                let target = keepOriginals
                    ? try SaveLocation.uniqueURL(for: item.name)
                    : try SaveLocation.tempURL(for: item.name)
                dest = target
                log?.append("[无线] 导入 \(index + 1)/\(items.count):\(item.name)(\(item.sizeText))")

                // 预览过的原图直接复用缓存,不再重复下载
                var written: Int64 = 0
                let cachedURL = await MainActor.run { self.previewFiles[item.id] }
                    ?? (try? SaveLocation.cachedPreviewURL(for: item))
                if let cachedURL, SaveLocation.isCompleteCache(cachedURL, for: item) {
                    if cachedURL.path != target.path {
                        try? FileManager.default.removeItem(at: target)
                        try FileManager.default.copyItem(at: cachedURL, to: target)
                    }
                    written = item.sizeBytes > 0 ? item.sizeBytes : written
                    log?.append("[无线] 复用预览缓存导入,不重复下载:\(item.name)")
                    publishProgress(currentIndex: index, currentName: item.name,
                                    currentDone: max(item.sizeBytes, 0))
                } else {
                    // 下载:断线则自动重连,从已落盘字节断点续传同一文件
                    var attempt = 0
                    while true {
                        attempt += 1
                        guard gen == importGeneration else { return }
                        let activeClient = await MainActor.run { self.client }
                        guard let activeClient else {
                            // 连接已断:走自动重连
                            guard let reconnected = await reconnectForImport(generation: gen) else {
                                throw PTPIPError.closed
                            }
                            _ = reconnected
                            continue
                        }
                        do {
                            written = try await activeClient.downloadObject(
                                handle: handle, to: target,
                                expectedSize: item.sizeBytes, resume: attempt > 1
                            ) { done, _ in
                                publishProgress(currentIndex: index, currentName: item.name, currentDone: done)
                            }
                            break
                        } catch {
                            let lost = await MainActor.run { self.connectionLost }
                            guard Self.isConnectionError(error) || lost else { throw error }
                            log?.append("[无线] 下载 \(item.name) 时连接中断:\(error.localizedDescription),自动重连后续传")
                            guard let reconnected = await reconnectForImport(generation: gen) else {
                                throw error
                            }
                            // 校验句柄在新会话仍指向同一文件;不一致则明确失败本文件
                            if let info = try? await reconnected.getObjectInfo(handle: handle, quiet: true) {
                                if info.fileName != item.name
                                    || (item.sizeBytes > 0 && Int64(info.compressedSize) != item.sizeBytes) {
                                    throw PTPIPError.malformedData(
                                        "重连后句柄指向的文件已变化(\(info.fileName)),为避免导错文件已停止本文件,请重新扫描后再导入")
                                }
                            }
                            handle = item.handle ?? handle
                        }
                    }
                }
                downloadedBytes += written
                downloadCompleted = true

                var actual = written
                if let attrs = try? FileManager.default.attributesOfItem(atPath: target.path),
                   let size = attrs[.size] as? NSNumber {
                    actual = size.int64Value
                }
                if item.sizeBytes > 0, actual < item.sizeBytes {
                    throw PTPIPError.malformedData(
                        "落盘 \(actual) 字节,小于相机报告的 \(item.sizeBytes) 字节,文件不完整")
                }
                if item.sizeBytes > 0, actual != item.sizeBytes {
                    log?.append("[无线] 注意:\(item.name) 落盘 \(actual) 字节与相机报告 \(item.sizeBytes) 不一致(可能是大文件大小回绕),继续导入")
                }

                try await PhotoLibraryImporter.save(fileURL: target, item: item)
                // 只在确认存入相册后才标记已导入
                ImportLedger.markImported(item)
                await MainActor.run {
                    // 1.33:手动导入成功的立即登记边拍已知集,
                    // 之后开边拍/轮询都不会再传一遍
                    self.tetherKnownKeys.insert(item.identityKey)
                    self.tetherQueue.removeAll {
                        $0.identityKey == item.identityKey
                    }
                }
                TetherStore.shared.add(item: item,
                                       localPath: keepOriginals ? target.path : "",
                                       source: "无线")
                imported += 1
                lastImported = TransferResult(
                    fileName: item.name,
                    bytes: actual,
                    seconds: Date().timeIntervalSince(fileStart),
                    savedPath: keepOriginals ? target.path : "相册")
                log?.append("[无线] 已导入相册:\(item.name)")
                if !keepOriginals {
                    try? FileManager.default.removeItem(at: target)
                }
            } catch {
                if Self.isConnectionError(error) {
                    // 自动重连多次仍失败:保留剩余队列,下次连接成功自动继续
                    let remaining = Array(items[index...])
                    await MainActor.run {
                        self.pendingImport = (items: remaining,
                                              keepOriginals: keepOriginals,
                                              allowReimport: allowReimport)
                        self.persistPendingImport()
                    }
                    queueAbandoned = true
                    log?.append("[无线] 自动重连失败,已保留剩余 \(remaining.count) 个文件的导入队列;请确认相机 Wi-Fi 开启、本机加入热点后点重新连接,将自动继续")
                    break
                }
                failed += 1
                log?.append("[无线] 导入失败 \(item.name):\(error.localizedDescription),继续下一个")
                if let dest, !keepOriginals || !downloadCompleted {
                    // 分块续传的部分文件在临时目录保留无意义(目标名每次新生成),
                    // 清理避免占空间;保留原图模式下完整下载但存相册失败则保留
                    try? FileManager.default.removeItem(at: dest)
                }
            }
            completedBytes += max(item.sizeBytes, 0)
            publishProgress(currentIndex: index, currentName: item.name, currentDone: 0)
        }

        guard gen == importGeneration else { return }
        let summary = ImportSummary(imported: imported, skipped: skipped, failed: failed)
        let result = lastImported
        let abandoned = queueAbandoned
        await MainActor.run {
            guard gen == self.importGeneration else { return }
            self.isImporting = false
            self.isBusy = false
            if self.tetherQueue.isEmpty {
                self.tetherTransferProgress = nil
                self.tetherTransferText = ""
            }
            if let result { self.lastResult = result }
            if abandoned {
                self.importSummaryText = "连接中断,已保留导入队列。重新连接相机后将自动继续导入。"
                self.progressText = self.importSummaryText
                self.disconnectedUnexpectedly = true
                self.generation += 1 // 作废绑定旧连接的扫描循环
                let message = "连接已断开,导入队列已保留。请确认相机 Wi-Fi 开启、本机加入相机热点后点「重新连接」,将自动继续导入。"
                self.sessionBrand = nil
            stage = .failed(message)
                self.state = .failed(message)
                self.isListing = false
                self.scanPausedForImport = false
                self.isScanPausedForImport = false
            } else {
                self.importSummaryText = summary.text
                self.progress = 1
                self.progressText = summary.text
                // 恢复扫描:同一连接则原地继续;期间重连过则用新连接重扫;
                // 导入期间切换过日期分组同样重扫
                if self.scanNeedsRestartAfterImport || self.rescanAfterImport {
                    self.scanNeedsRestartAfterImport = false
                    self.rescanAfterImport = false
                    self.scanPausedForImport = false
                    self.isScanPausedForImport = false
                    if let client = self.client {
                        self.log?.append("[无线] 导入结束,按「\(self.dateRange.label)」重新扫描…")
                        self.rescan(client: client)
                    } else {
                        self.stage = .ready
                        self.state = .connected
                    }
                } else if self.isListing {
                    self.scanPausedForImport = false
                    self.isScanPausedForImport = false
                    self.stage = .listing(done: self.scannedObjectCount, total: 0)
                    self.state = .connected
                    self.scanProgressText = "导入完成,继续扫描…"
                    self.log?.append("[无线] 导入结束,恢复扫描")
                } else {
                    self.stage = .ready
                    self.state = .connected
                }
            }
            // 补请求导入期间暂停的缩略图(索尼遥控边拍中自动跳过)
            for item in self.files.prefix(60) { self.loadThumbnail(for: item) }
            // 1.16:导入中断线重连会换 client,旧轮询任务随之
            // 失效;导入结束确保边拍轮询绑在当前 client 上继续,
            // 不需要用户关开开关。队列里还有新图时先接着传。
            if self.tetherEnabled, self.sessionBrand == .sony,
               let client = self.client, !abandoned {
                self.ensureSonyTetherPollRunning(client: client)
                if self.tetherQueue.isEmpty {
                    self.tetherStatusText = self.sonyTetherWaitingText(client: client)
                }
            }
            // 边拍边传:导入期间排队的新照片接着自动导入
            self.drainTetherQueue()
        }
        log?.append("[无线] 导入结束:\(summary.text)")
    }


    // MARK: - 边拍边传(v5.5)

    /// 开关边拍边传:开启时先给卡内已有文件拍基线快照,只自动传之后
    /// 新拍的,绝不把整卡旧照片重新下载一遍。列表为空(未连接/扫描中)
    /// 时等首批列表发布后再定基线。
    func setTether(enabled: Bool, includeRAW: Bool,
                   brand targetBrand: CameraBrand? = nil) {
        let target = targetBrand ?? sessionBrand ?? brand
        // 品牌隔离:实际会话是另一品牌时不接受本品牌开关,
        // 不改对方会话的边拍状态/文案。
        if let sessionBrand, sessionBrand != target { return }
        tetherBrand = target
        if target == .sony { sonyTetherManuallyEnabled = enabled }
        TetherPreferences.setEnabled(enabled, for: target)
        TetherPreferences.setIncludeRAW(includeRAW, for: target)
        if enabled, tetherEnabled {
            // 已开启时重复调用(切 RAW/切页面同步/开关保持
            // 开启重连):只更新 RAW 并确保激活,不重置基线。
            // 旧版直接 return,轮询已失效时也无法恢复,必须
            // 手动关开一次——本版在这里自愈。
            tetherIncludeRAW = includeRAW
            if target == .sony, let client,
               state == .connected || state == .transferring {
                ensureSonyTetherPollRunning(client: client)
            } else if target != .sony {
                scheduleTetherPoll()
            }
            return
        }
        if !enabled, !tetherEnabled {
            // 已关闭时重复调用:不重复退出遥控/重扫列图
            tetherIncludeRAW = includeRAW
            return
        }
        tetherIncludeRAW = includeRAW
        tetherEnabled = enabled
        tetherRescanWorkItem?.cancel(); tetherRescanWorkItem = nil
        tetherPollWorkItem?.cancel(); tetherPollWorkItem = nil
        if enabled {
            sonyTetherActivatedAt = Date()
            if files.isEmpty || isListing {
                tetherBaselinePending = true
                // 1.33:基线只增不减——已列出的文件(含刚手动
                // 导入的)先全部登记,扫描补齐后再并入,绝不
                // 清空后把旧图误判新拍重传
                tetherKnownKeys.formUnion(files.map { $0.identityKey })
                tetherKnownKeys.formUnion(
                    files.filter { ImportLedger.isImported($0) }
                        .map { $0.identityKey })
                if let latest = files.compactMap({ $0.date }).max() {
                    tetherBaselineLatestDate = max(
                        tetherBaselineLatestDate ?? latest, latest)
                }
                tetherStatusText = "边拍边传已开启(已记住):连接相机后自动进入边拍,拍一张自动传到本机"
            } else {
                tetherBaselinePending = false
                tetherKnownKeys = Set(files.map { $0.identityKey })
                tetherBaselineLatestDate = files.compactMap { $0.date }.max()
                tetherStatusText = "边拍边传进行中:等待拍摄,新拍照片自动导入(已忽略卡内原有 \(tetherKnownKeys.count) 个文件)"
            }
            log?.append("[无线] 边拍边传开启(\(includeRAW ? "JPG+RAW" : "仅 JPG"),开关已记住,下次连接自动激活)")
            if target == .sony, let client,
               state == .connected || state == .transferring || isListing {
                activateSonyTether(client: client, reason: "已连接时开启")
            } else if target == .sony {
                tetherStatusText = "边拍边传已开启(已记住):连接索尼后自动进入遥控边拍。相机请确认:网络 → 连接/遥控拍摄 → 遥控拍摄设置 → 静态影像保存目的地 = 目的地+相机"
                scheduleTetherPoll()
            } else {
                scheduleTetherPoll()
            }
        } else {
            tetherQueue = []
            tetherStatusText = ""
            tetherReconnectTask?.cancel()
            tetherReconnectTask = nil
            sonyTetherPollTask?.cancel()
            sonyTetherPollTask = nil
            sonyCaptureFastPollTask?.cancel()
            sonyCaptureFastPollTask = nil
            sonyTetherPollClient = nil
            sonyTetherInFlight = []
            sonyTetherLastValue = nil
            sonyTetherBaselineDone = false
            sonyCardKnownHandles = []
            sonyCardBaselineDone = false
            sonyCardFallbackAvailable = nil
            sonyCardFallbackFailures = 0
            sonyCapturedPending = 0
            log?.append("[无线] 边拍边传关闭(开关已记住)")
            if target == .sony, let client,
               state == .connected || state == .transferring,
               client.sonyRemoteTetherMode {
                // 恢复内容传输列图(此时 tetherEnabled 已为
                // false,rescan 不会被边拍拦截)
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await client.exitSonyRemoteTether()
                        await MainActor.run {
                            self.isListing = false
                            // 关边拍恢复内容传输:清失败标记并立即
                            // 补请求延后/可见缩略图,不等格子重现
                            self.thumbnailFailed.removeAll()
                            self.thumbnailAttempts.removeAll()
                            self.thumbnailLastFailAt.removeAll()
                            let deferred = Array(self.deferredThumbnails.values)
                            self.deferredThumbnails.removeAll()
                            for pending in deferred { self.loadThumbnail(for: pending) }
                            for pending in self.files.prefix(60) {
                                self.loadThumbnail(for: pending)
                            }
                            self.rescan(client: client)
                        }
                    } catch {
                        self.log?.append("[索尼边拍] 恢复内容传输失败:\(error.localizedDescription),请重新连接")
                    }
                }
            }
        }
    }

    /// 索尼边拍等待状态文案:保存目的地不是目的地+相机时
    /// 带菜单指引,让用户一眼知道相机上要改什么。
    private func sonyTetherWaitingText(client: PTPIPClient) -> String {
        if client.sonySaveDestinationIsBoth {
            return "索尼边拍中:等待拍摄,相机可正常拍摄,新拍照片自动传到本机(保存目的地:目的地+相机)"
        }
        let dest = PTPIPClient.sonySaveDestinationLabel(client.sonySaveDestination)
        return "索尼边拍中:等待拍摄,新图靠卡内检查自动传(不锁屏)。保存目的地当前为\(dest),请在相机设置:网络 → 连接/遥控拍摄 → 遥控拍摄设置 → 静态影像保存目的地 = 目的地+相机"
    }

    /// 确保索尼边拍轮询绑在当前 client 上运行;已在跑且
    /// 遥控模式正常时什么都不做(切页面同步不打扰拍摄)。
    private func ensureSonyTetherPollRunning(client: PTPIPClient) {
        guard tetherEnabled, sessionBrand == .sony, !sonyBriefCheckInProgress else { return }
        let pollRunning = sonyTetherPollTask != nil
            && !(sonyTetherPollTask?.isCancelled ?? true)
            && sonyTetherPollClient === client
        if pollRunning, client.sonyRemoteTetherMode,
           !client.sonyContentsTransferIsEnabled {
            return
        }
        log?.append("[索尼边拍] 边拍开关为开启但轮询未运行/模式异常,自动重新激活(不需要关开开关)")
        activateSonyTether(client: client, reason: "自动重新激活")
    }

    /// 激活索尼遥控边拍:退出内容传输、设置保存目的地、
    /// 清缩略图队列、启动 0xD215+卡内句柄双路轮询。
    private func activateSonyTether(client: PTPIPClient, reason: String) {
        guard sessionBrand == .sony else { return }
        tetherStatusText = "正在切换索尼遥控边拍模式(解锁相机屏幕)…"
        Task { [weak self] in
            guard let self else { return }
            do {
                try await client.prepareSonyRemoteTether()
                await MainActor.run {
                    guard self.tetherEnabled, self.client === client else { return }
                    self.isListing = false
                    self.scanPausedForImport = false
                    self.isScanPausedForImport = false
                    if self.state != .transferring {
                        self.state = .connected
                        self.stage = .ready
                    }
                    self.sonyTetherBaselineDone = false
                    self.sonyTetherLastValue = nil
                    if self.sonyTetherActivatedAt == nil {
                        self.sonyTetherActivatedAt = Date()
                    }
                    // 已有列表时用已知句柄作卡内基线,旧图不传;
                    // 无列表时首轮快照定基线(靠拍摄时间防误传)
                    let knownFromFiles = Set(
                        self.files.compactMap { $0.handle })
                    if !knownFromFiles.isEmpty {
                        self.sonyCardKnownHandles = knownFromFiles
                        self.sonyCardBaselineDone = true
                    }
                    self.clearThumbnailQueueForSonyTether()
                    self.tetherStatusText = self.sonyTetherWaitingText(client: client)
                    self.startSonyTetherPoll(client: client)
                    self.log?.append("[索尼边拍] 遥控边拍已激活(\(reason)),等待拍摄;切到照片页也不会中断")
                }
            } catch {
                await MainActor.run {
                    self.tetherStatusText = "索尼遥控模式切换失败,请断开后重新连接(边拍开关保持开启即可)"
                }
                self.log?.append("[索尼边拍] 切换遥控模式失败:\(error.localizedDescription)")
            }
        }
    }

    /// ObjectAdded 事件(尼康):参数即新对象句柄,直接读这
    /// 一个 ObjectInfo 就排队下载——旧版防抖 1.2 秒后全量
    /// 重扫(存储卡→根→DCIM→每个文件夹→文件逐个查信息),
    /// 还与缩略图抢串行门,是边拍准备延迟主因。无句柄/直读
    /// 失败才退回短防抖重扫兜底。索尼不走此路(0xC201 内存)。
    private func tetherObjectAdded(handle: UInt32?) {
        guard tetherEnabled, sessionBrand == .nikon else { return }
        let eventAt = Date()
        guard let handle, handle != 0, let client else {
            scheduleTetherRescanFallback(delay: 0.3)
            return
        }
        guard !tetherDirectInFlight.contains(handle) else { return }
        tetherDirectInFlight.insert(handle)
        log?.append(String(format: "[边拍] ObjectAdded 句柄 0x%08X,直读信息排队下载(不重扫)", handle))
        Task { [weak self] in
            guard let self else { return }
            var item: CameraFileItem?
            for attempt in 0..<2 {
                if attempt > 0 {
                    // 文件可能还在写卡:短等一次再读,仍失败才重扫兜底
                    try? await Task.sleep(for: .seconds(0.5))
                }
                if let info = try? await client.getObjectInfo(
                    handle: handle, quiet: true, priority: 10),
                   let made = WirelessCameraManager.makeItem(from: info) {
                    item = made
                    break
                }
            }
            await MainActor.run {
                self.tetherDirectInFlight.remove(handle)
                guard self.tetherEnabled, self.client === client else { return }
                guard let item else {
                    self.log?.append(String(format: "[边拍] 句柄 0x%08X 直读失败,退回重扫兜底", handle))
                    self.scheduleTetherRescanFallback(delay: 0.3)
                    return
                }
                self.tetherSeenHandles.insert(handle)
                self.log?.append("[计时] 边拍事件→信息就绪 \(Int(Date().timeIntervalSince(eventAt) * 1000))ms:\(item.name)")
                self.enqueueTetherItem(item, source: "事件直达")
            }
        }
    }

    /// 边拍新图统一入队(事件直达/增量差分共用):过滤与
    /// checkTether 一致;身份键立即登记防重扫/轮询重复排队;
    /// 基线未定时事件图也照传(事件本身证明是新拍的)。
    private func enqueueTetherItem(_ item: CameraFileItem, source: String) {
        if !files.contains(where: { $0.id == item.id }) {
            files = WirelessCameraManager.sortedNewestFirst(files + [item])
            totalObjectCount += 1
        }
        guard !tetherKnownKeys.contains(item.identityKey) else { return }
        tetherKnownKeys.insert(item.identityKey)
        guard !deletedIdentityKeys.contains(item.identityKey),
              !item.isVideo,
              tetherIncludeRAW || !item.isRAW,
              !ImportLedger.isImported(item) else {
            log?.append("[边拍] \(item.name) 不自动传(视频/RAW未开/已导入/已删),已登记防重复")
            return
        }
        if let date = item.date, let latest = tetherBaselineLatestDate,
           date < latest.addingTimeInterval(-120) {
            log?.append("[边拍] \(item.name) 时间早于基线,不自动传")
            return
        }
        guard !tetherQueue.contains(where: { $0.identityKey == item.identityKey }) else { return }
        tetherQueue.append(item)
        tetherStatusText = "边拍边传:检测到新照片,下载中…"
        log?.append("[边拍] \(source)发现新照片:\(item.name)(\(item.sizeText)),立即下载")
        drainTetherQueue()
    }

    private func scheduleTetherRescanFallback(delay: TimeInterval) {
        tetherRescanWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.tetherEnabled, self.sessionBrand == .nikon,
                  let client = self.client,
                  !self.isListing, !self.isImporting, !self.isDeleting,
                  self.state == .connected else { return }
            self.log?.append("[边拍] 重扫兜底:扫描「\(self.dateRange.label)」找新文件…")
            self.rescan(client: client)
        }
        tetherRescanWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 兜底轮询:个别机身不发 ObjectAdded。尼康走增量句柄
    /// 差分(只列最新两个文件夹的句柄表+查未知句柄信息),
    /// 绝不再每 12 秒全量重扫堵门;索尼非遥控保持原重扫。
    private func scheduleTetherPoll() {
        tetherPollWorkItem?.cancel()
        guard tetherEnabled else { return }
        // 索尼遥控边拍走 0xD215 轮询,绝不重扫列卡(会开内容传输锁屏)
        if sessionBrand == .sony, let client, client.sonyRemoteTetherMode { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.tetherEnabled else { return }
            if let client = self.client, !self.isListing, !self.isImporting,
               !self.isDeleting, self.state == .connected {
                if self.sessionBrand == .sony {
                    self.rescan(client: client)
                } else {
                    self.tetherIncrementalPoll(client: client)
                }
            }
            self.scheduleTetherPoll()
        }
        tetherPollWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
    }

    /// 尼康增量差分:存储卡→根句柄→DCIM→最新两个文件夹,
    /// 文件夹/已知文件句柄全走缓存,只对未知句柄发
    /// GetObjectInfo。无新图时仅 3-4 次句柄表查询。
    private func tetherIncrementalPoll(client: PTPIPClient) {
        guard !tetherPollInFlight, !tetherBaselinePending else { return }
        tetherPollInFlight = true
        let pollStarted = Date()
        Task { [weak self] in
            guard let self else { return }
            var infoRequests = 0
            var fresh: [CameraFileItem] = []
            do {
                // 已知文件句柄集(列表+已见)一次快照
                let knownHandles = await MainActor.run {
                    Set(self.files.compactMap { $0.handle })
                        .union(self.tetherSeenHandles)
                }
                var seen = knownHandles
                func infoFor(_ handle: UInt32) async throws
                    -> (name: String, isFolder: Bool, item: CameraFileItem?) {
                    if let cached = await MainActor.run(body: { self.tetherInfoCache[handle] }) {
                        return (cached.name, cached.isFolder, nil)
                    }
                    infoRequests += 1
                    let info = try await client.getObjectInfo(handle: handle, quiet: true)
                    let entry = (name: info.fileName, isFolder: info.isFolder)
                    await MainActor.run { self.tetherInfoCache[handle] = entry }
                    return (entry.name, entry.isFolder,
                            WirelessCameraManager.makeItem(from: info))
                }
                let storages = try await client.getStorageIDs(quiet: true)
                for storage in storages {
                    let rootHandles = try await client.getObjectHandles(
                        storageID: storage, parent: 0xFFFF_FFFF, quiet: true)
                    var dcimHandles: [UInt32] = []
                    for handle in rootHandles {
                        let entry = try await infoFor(handle)
                        if entry.isFolder { dcimHandles.append(handle) }
                    }
                    for dcim in dcimHandles {
                        let folderHandles = try await client.getObjectHandles(
                            storageID: storage, parent: dcim, quiet: true)
                        var folders: [(handle: UInt32, name: String)] = []
                        for handle in folderHandles {
                            let entry = try await infoFor(handle)
                            if entry.isFolder {
                                folders.append((handle, entry.name))
                            } else if !seen.contains(handle), let item = entry.item {
                                // DCIM 直属文件(少见)同样差分
                                seen.insert(handle)
                                fresh.append(item)
                            }
                        }
                        // 最新两个文件夹(名字降序):新图只会落在
                        // 最新文件夹,次新覆盖文件夹切换竞态
                        for folder in folders.sorted(by: { $0.name > $1.name }).prefix(2) {
                            let handles = try await client.getObjectHandles(
                                storageID: storage, parent: folder.handle, quiet: true)
                            for handle in handles where !seen.contains(handle) {
                                seen.insert(handle)
                                let entry = try await infoFor(handle)
                                if !entry.isFolder, let item = entry.item {
                                    fresh.append(item)
                                }
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.tetherPollInFlight = false
                    self.log?.append("[边拍] 增量差分轮询失败(下轮重试):\(error.localizedDescription)")
                }
                return
            }
            let requests = infoRequests
            let found = fresh
            await MainActor.run {
                self.tetherPollInFlight = false
                guard self.tetherEnabled, self.client === client else { return }
                for item in found {
                    if let handle = item.handle {
                        self.tetherSeenHandles.insert(handle)
                    }
                }
                let ms = Int(Date().timeIntervalSince(pollStarted) * 1000)
                if !found.isEmpty {
                    self.log?.append("[计时] 边拍增量差分 \(ms)ms,信息查询 \(requests) 次,新图 \(found.count) 张")
                    for item in found.sorted(by: {
                        ($0.date ?? .distantPast) < ($1.date ?? .distantPast)
                    }) {
                        self.enqueueTetherItem(item, source: "增量差分")
                    }
                } else if ms > 1500 {
                    self.log?.append("[计时] 边拍增量差分 \(ms)ms,信息查询 \(requests) 次,无新图")
                }
            }
        }
    }

    /// 列表每次发布后调用:定基线 / 发现新文件并排队自动导入。
    private func checkTether(scanFinished: Bool = false) {
        guard tetherEnabled, !isDeleting else { return }
        // 索尼遥控边拍走内存+卡内句柄双路,不走列表差分
        if sonyRemoteTetherActive { return }
        if tetherBaselinePending {
            // 扫描未完成时不定基线:部分列表定基线会让后续扫到的
            // 旧照片被误判为新拍而整批自动导入
            guard !files.isEmpty, scanFinished || !isListing else { return }
            tetherBaselinePending = false
            tetherKnownKeys.formUnion(files.map { $0.identityKey })
            tetherBaselineLatestDate = files.compactMap { $0.date }.max()
            tetherStatusText = "边拍边传进行中:新拍照片自动导入(已忽略卡内原有 \(tetherKnownKeys.count) 个文件)"
            log?.append("[无线] 边拍边传基线已定:\(tetherKnownKeys.count) 个已有文件不传")
            return
        }
        let fresh = files.filter { item in
            guard !tetherKnownKeys.contains(item.identityKey),
                  !deletedIdentityKeys.contains(item.identityKey),
                  !item.isVideo,
                  tetherIncludeRAW || !item.isRAW,
                  !ImportLedger.isImported(item) else { return false }
            if let date = item.date, let latest = tetherBaselineLatestDate,
               date < latest.addingTimeInterval(-120) {
                return false
            }
            return true
        }
        for item in files { tetherKnownKeys.insert(item.identityKey) }
        guard !fresh.isEmpty else { return }
        let queuedKeys = Set(tetherQueue.map { $0.identityKey })
        let toQueue = fresh.filter { !queuedKeys.contains($0.identityKey) }
        guard !toQueue.isEmpty else { return }
        sonyCapturedPending = 0
        sonyCapturedPendingSince = nil
        tetherQueue.append(contentsOf: toQueue)
        tetherStatusText = "边拍边传:检测到 \(toQueue.count) 张新照片,下载中…"
        log?.append("[无线] 边拍边传发现新照片:\(toQueue.map { $0.name }.joined(separator: "、"))")
        drainTetherQueue()
    }

    private func drainTetherQueue() {
        guard tetherEnabled, !tetherQueue.isEmpty,
              !isImporting, !isDeleting, client != nil else { return }
        // 1.33:排队后又被手动导入的,出队时再按台账过滤
        let batch = tetherQueue.filter { !ImportLedger.isImported($0) }
        tetherQueue = []
        guard !batch.isEmpty else { return }
        importItems(batch, keepOriginals: true, allowReimport: false,
                    allowDuringSonyTether: true)
    }

    // MARK: - 索尼遥控边拍(1.13)

    /// 索尼边拍双路轮询(1.16):只要开关开启就持续运行,
    /// 与当前停留在哪个页面无关。0xD215 每 1.5 秒读内存
    /// 通道;卡内句柄差分约每 4 秒查一次(不锁屏),覆盖
    /// 保存目的地为仅相机、内存通道无新图的情况。事件
    /// (0xC203/0xC206/0xC202)另行即时触发。
    private func startSonyTetherPoll(client: PTPIPClient) {
        tetherPollWorkItem?.cancel()
        tetherPollWorkItem = nil
        sonyTetherPollTask?.cancel()
        sonyTetherPollClient = client
        sonyTetherLastValue = nil
        sonyCardLastCheckAt = Date.distantPast
        sonyTetherPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.tetherEnabled, self.sessionBrand == .sony,
                      self.client === client else { return }
                await self.sonyTetherPollOnce(client: client, reason: "定时")
                if Date().timeIntervalSince(self.sonyCardLastCheckAt) >= 4 {
                    await self.sonyCardFallbackCheck(
                        client: client, reason: "定时")
                }
                try? await Task.sleep(for: .seconds(0.8))
            }
        }
    }

    /// 单次 0xD215 轮询(定时/事件共用,在飞防重):
    /// 首次读数作基线(开启前内存已有的不传,基线正常为
    /// 0x0000);之后仅当值变化且 ready(0x8000)数量 >0
    /// 时按句柄 0xFFFFC001 起逐个下载。同一 ready 值持续
    /// 存在(下载未清/RAW 跳过)不重复触发;值回落到 0 后
    /// 再升起即下一张,照常触发。原始字节+解析值日志在
    /// PTPIPClient 按变化打印,这里只记基线/触发决定。
    private func sonyTetherPollOnce(client: PTPIPClient, reason: String) async {
        guard tetherEnabled, sessionBrand == .sony, self.client === client,
              !isImporting, !isDeleting, !sonyTetherPollInFlight,
              !sonyBriefCheckInProgress else { return }
        sonyTetherPollInFlight = true
        defer { sonyTetherPollInFlight = false }
        guard let value = await client.sonyPollObjectInMemory() else { return }
        guard tetherEnabled, self.client === client else { return }
        let count = Int(value & 0x7FFF)
        let ready = value & 0x8000 != 0
        if !sonyTetherBaselineDone {
            sonyTetherBaselineDone = true
            // 1.22:基线未定但已有拍摄待传且 D215 已 ready 时,
            // 这就是刚拍的新图,不能当基线吞掉,继续走下载。
            if !(sonyCapturedPending > 0 && ready && count > 0) {
                sonyTetherLastValue = value
                log?.append("[索尼边拍] 0xD215 基线:\(String(format: "0x%04X", value))(内存已有 \(count) 张不传),开始等新图")
                return
            }
            log?.append("[索尼边拍] 0xD215 首读即 ready(\(String(format: "0x%04X", value)))且有待传拍摄,直接下载不作基线")
        }
        let previous = sonyTetherLastValue
        sonyTetherLastValue = value
        if count > 0, !ready, value != previous {
            tetherStatusText = "索尼边拍:检测到新照片写入中(内存 \(count) 张),马上自动传…"
            log?.append("[索尼边拍] 0xD215 \(String(format: "0x%04X", value)):内存已有 \(count) 张但未就绪,继续等待")
        }
        // ready 值不变但仍有待传拍摄(首轮下载失败/基线即
        // ready)时,间隔 1.5 秒重试(1.22,原 5 秒),不能
        // 只认值变化。仅 ready 且 count>0 才下载,未 ready
        // 绝不触碰内存句柄。
        let retryReady = sonyCapturedPending > 0
            && sonyTetherInFlight.isEmpty
            && Date().timeIntervalSince(sonyLastMemoryAttemptAt) >= 1.5
        guard ready, count > 0, value != previous || retryReady else { return }
        sonyLastMemoryAttemptAt = Date()
        // 1.22:待传计数不在此清零——内存下载失败(仍可能
        // 0xA106)时靠快轮询重试与 2/8/20 秒兜底;下载成功
        // 由 sonyTetherNewObject/直下完成时清零。
        tetherStatusText = "索尼边拍:检测到 \(count) 张新照片,下载中…"
        log?.append("[索尼边拍] 0xD215 \(previous.map { String(format: "0x%04X", $0) } ?? "?")→\(String(format: "0x%04X", value))(\(reason)触发),内存新图 \(count) 张,开始下载")
        for i in 0..<min(count, 8) {
            sonyTetherNewObject(handle: 0xFFFFC001 &+ UInt32(clamping: i))
        }
    }


    /// 卡内句柄差分兜底(1.16):遥控模式下原始句柄表
    /// 差分找新文件,不开启内容传输、不锁屏。首轮快照
    /// 定基线(只传激活后拍摄的,靠拍摄时间判定);之后
    /// 新句柄逐个读信息、按 RAW 开关过滤、排队下载。
    /// 句柄表不可用时累计失败,连续 3 次后转入最后手段
    /// 模式:仅在拍摄事件后短暂开启内容传输检查一次。
    private func sonyCardFallbackCheck(client: PTPIPClient,
                                       reason: String) async {
        guard tetherEnabled, sessionBrand == .sony, self.client === client,
              client.sonyRemoteTetherMode,
              !isImporting, !isDeleting, !sonyCardCheckInFlight else { return }
        sonyCardCheckInFlight = true
        sonyCardLastCheckAt = Date()
        defer { sonyCardCheckInFlight = false }
        do {
            let snapshot = try await client.sonyRemoteCardSnapshot()
            guard tetherEnabled, self.client === client else { return }
            if snapshot.fileHandles.isEmpty {
                throw PTPIPError.malformedData(
                    "遥控模式下卡内文件句柄为空(存储卡 \(snapshot.storageIDs.count) 张,文件夹 \(snapshot.folderCount) 个)")
            }
            if sonyCardFallbackAvailable != true {
                sonyCardFallbackAvailable = true
                log?.append("[索尼边拍] 卡内句柄兜底可用(遥控模式不锁屏):存储卡 \(snapshot.storageIDs.count) 张,最新文件夹 \(snapshot.folderCount) 个,文件句柄 \(snapshot.fileHandles.count) 个")
            }
            sonyCardFallbackFailures = 0
            sonyCardLastError = ""
            await sonyHandleCardSnapshot(client: client,
                                         snapshot: snapshot,
                                         source: "卡内句柄差分(\(reason))")
        } catch {
            guard tetherEnabled, self.client === client else { return }
            sonyCardFallbackFailures += 1
            let message = error.localizedDescription
            if message != sonyCardLastError {
                sonyCardLastError = message
                log?.append("[索尼边拍] 卡内句柄兜底失败(第 \(sonyCardFallbackFailures) 次,不开内容传输、不锁屏,继续 0xD215/事件):\(message)")
            }
            if sonyCardFallbackFailures >= 3,
               sonyCardFallbackAvailable != false {
                sonyCardFallbackAvailable = false
                log?.append("[索尼边拍] 遥控模式下卡内句柄持续不可用,转入最后手段:拍摄后短暂开启内容传输检查存储卡(相机屏幕会短暂显示导入中,检查后自动恢复拍摄);保存目的地设为目的地+相机后可免此步骤")
                if !client.sonySaveDestinationIsBoth {
                    tetherStatusText = "索尼边拍:等待拍摄。相机请设置:网络 → 连接/遥控拍摄 → 遥控拍摄设置 → 静态影像保存目的地 = 目的地+相机,否则每拍一张需短暂检查存储卡(屏幕短暂显示导入中)"
                }
            }
            // 最后手段:拍摄后至少 2 秒(给 D215 ready 留窗口,
            // 1.22)且距上次短暂检查 3 秒以上才短暂检查;
            // 2 秒兜底主要由拍摄定时器触发,这里是补触发。
            let captureAge = sonyCapturedPendingSince
                .map { Date().timeIntervalSince($0) } ?? 0
            if sonyCardFallbackAvailable == false,
               sonyCapturedPending > 0, captureAge >= 2,
               Date().timeIntervalSince(sonyLastBriefCheckAt) >= 3 {
                await sonyBriefContentsCheck(client: client)
            }
        }
    }

    /// 处理一轮卡内句柄快照:定基线或差分出新句柄并排队。
    private func sonyHandleCardSnapshot(
        client: PTPIPClient,
        snapshot: PTPIPClient.SonyRemoteCardSnapshot,
        source: String,
        onlyRecent: Bool = false
    ) async {
        if !sonyCardBaselineDone {
            sonyCardBaselineDone = true
            sonyCardKnownHandles = snapshot.fileHandles
            log?.append("[索尼边拍] 卡内基线已定:\(snapshot.fileHandles.count) 个已有文件句柄不传(\(source))")
            // 基线前刚拍的(激活后、首轮快照前)不能漏:
            // 只核对最新几个句柄的拍摄时间
            let newest = Array(snapshot.fileHandles.sorted(by: >).prefix(12))
            await sonyQueueNewCardHandles(client: client,
                                          handles: newest,
                                          source: source,
                                          onlyAfterActivation: true)
            return
        }
        var fresh = snapshot.fileHandles.subtracting(sonyCardKnownHandles)
        sonyCardKnownHandles.formUnion(snapshot.fileHandles)
        // 1.18:内容传输句柄编号可能与遥控模式不同,差分
        // 会爆出大量旧句柄;兜底检查只核对最新 24 个并按
        // 拍摄时间过滤,绝不把旧图整卡排队下载。
        if onlyRecent, fresh.count > 24 {
            fresh = Set(fresh.sorted(by: >).prefix(24))
        }
        guard !fresh.isEmpty else {
            if sonyCapturedPending > 0 {
                log?.append("[索尼边拍] 卡内检查暂未发现新句柄(\(source),已知 \(sonyCardKnownHandles.count) 个),下一轮继续")
            }
            return
        }
        log?.append("[索尼边拍] \(source)发现 \(fresh.count) 个新句柄,读取信息并排队下载")
        tetherStatusText = "索尼边拍:检测到 \(fresh.count) 个新文件,下载中…"
        await sonyQueueNewCardHandles(client: client,
                                      handles: Array(fresh).sorted(),
                                      source: source,
                                      onlyAfterActivation: false)
    }

    /// 新句柄逐个读信息、过滤(视频/RAW 开关/已传/删除
    /// 黑名单/激活前旧图),排入边拍队列并立即下载。
    private func sonyQueueNewCardHandles(client: PTPIPClient,
                                         handles: [UInt32],
                                         source: String,
                                         onlyAfterActivation: Bool) async {
        var queued: [CameraFileItem] = []
        for handle in handles {
            guard tetherEnabled, self.client === client else { return }
            do {
                let info = try await client.getObjectInfo(
                    handle: handle, quiet: true)
                guard let item = WirelessCameraManager.makeItem(from: info)
                else { continue }
                if onlyAfterActivation {
                    guard let date = item.date,
                          let activatedAt = sonyTetherActivatedAt,
                          date >= activatedAt.addingTimeInterval(-3600)
                    else {
                        log?.append("[索尼边拍] 卡内文件时间过滤跳过:\(item.name) date=\(String(describing: item.date))")
                        continue
                    }
                }
                guard !item.isVideo,
                      tetherIncludeRAW || !item.isRAW,
                      !tetherKnownKeys.contains(item.identityKey),
                      !deletedIdentityKeys.contains(item.identityKey),
                      !ImportLedger.isImported(item),
                      !sonyTetherDoneKeys.contains(item.dedupeKey)
                else {
                    log?.append("[索尼边拍] 卡内新文件跳过:\(item.name)(\(item.isVideo ? "视频" : item.isRAW && !tetherIncludeRAW ? "RAW 未开启连 RAW" : "已传/已知"))")
                    tetherKnownKeys.insert(item.identityKey)
                    continue
                }
                tetherKnownKeys.insert(item.identityKey)
                sonyTetherDoneKeys.insert(item.dedupeKey)
                queued.append(item)
            } catch {
                log?.append("[索尼边拍] 卡内新句柄 0x\(String(format: "%08X", handle)) 读取失败(\(source),下一轮重试):\(error.localizedDescription)")
                // 读取失败的句柄移出已知集,下一轮差分再试
                sonyCardKnownHandles.remove(handle)
            }
        }
        guard !queued.isEmpty else {
            if !onlyAfterActivation {
                tetherStatusText = sonyTetherWaitingText(client: client)
            }
            return
        }
        let queuedKeys = Set(tetherQueue.map { $0.identityKey })
        let toQueue = queued.filter { !queuedKeys.contains($0.identityKey) }
        guard !toQueue.isEmpty else { return }
        tetherQueue.append(contentsOf: toQueue)
        sonyCapturedPending = 0
        sonyCapturedPendingSince = nil
        sonyBriefEscalations = 0
        // 同步进照片列表,切到照片页也能看到新图
        for item in toQueue where !files.contains(where: { $0.id == item.id }) {
            files.append(item)
        }
        files = WirelessCameraManager.sortedNewestFirst(files)
        tetherStatusText = "索尼边拍:发现 \(toQueue.count) 张新照片,下载中…"
        log?.append("[索尼边拍] 边拍边传发现新照片:\(toQueue.map { $0.name }.joined(separator: "、"))(\(source))")
        drainTetherQueue()
    }

    /// 最后手段短暂检查:开启内容传输列卡、下载新图、
    /// 关闭内容传输恢复遥控拍摄。仅在遥控句柄不可用且
    /// 保存目的地不是目的地+相机时,拍摄事件后调用;
    /// 状态文案明确告知屏幕会短暂显示导入中。
    private func sonyBriefContentsCheck(client: PTPIPClient) async {
        guard !sonyCardCheckInFlight else { return }
        // 待传批次超过 90 秒仍取不到(如纯 RAW 且未开连 RAW):
        // 收尾清零,避免周期检查无限重复跳导入画面。
        if let since = sonyCapturedPendingSince,
           Date().timeIntervalSince(since) > 90 {
            log?.append("[索尼边拍] 待传 \(sonyCapturedPending) 张超过 90 秒仍未取到,停止自动兜底(照片仍在卡内,关边拍后可手动导入)")
            sonyCapturedPending = 0
            sonyCapturedPendingSince = nil
            tetherStatusText = sonyTetherWaitingText(client: client)
            return
        }
        sonyCardCheckInFlight = true
        sonyBriefCheckInProgress = true
        defer { sonyCardCheckInFlight = false; sonyBriefCheckInProgress = false }
        sonyLastBriefCheckAt = Date()
        tetherStatusText = "索尼边拍:短暂检查存储卡中(相机屏幕短暂显示导入中,检查后自动恢复拍摄)…"
        log?.append("[索尼边拍] 最后手段:短暂开启内容传输检查存储卡(遥控句柄不可用且保存目的地非目的地+相机)")
        do {
            try await client.sonyOpenContentsForBriefCheck()
            // 1.22 批量:一次内容传输会话取完所有新图。下载
            // 期间又有拍摄(待传计数回升)时不关会话,同一
            // 会话再差分一轮接着下,全部取完才恢复遥控模式,
            // 相机只跳一次导入画面。轮数封顶防挂死。
            var rounds = 0
            while rounds < 6 {
                rounds += 1
                var snapshot: PTPIPClient.SonyRemoteCardSnapshot?
                var lastError: Error?
                for _ in 0..<6 {
                    do {
                        let candidate = try await client.sonyRemoteCardSnapshot()
                        if !candidate.fileHandles.isEmpty {
                            snapshot = candidate
                            break
                        }
                        lastError = PTPIPError.malformedData("内容传输下卡内句柄为空")
                    } catch {
                        lastError = error
                    }
                    try? await Task.sleep(for: .seconds(0.5))
                }
                guard let snapshot else {
                    if let lastError { throw lastError }
                    throw PTPIPError.malformedData("短暂检查未读到存储卡")
                }
                log?.append("[索尼边拍] 短暂检查第 \(rounds) 轮读到卡内句柄 \(snapshot.fileHandles.count) 个,差分找新图")
                await sonyHandleCardSnapshot(client: client,
                                             snapshot: snapshot,
                                             source: "短暂内容传输检查",
                                             onlyRecent: true)
                // 新图句柄只在内容传输开启时有效:等下载完成
                // 再决定关会话/下一轮(上限约 3 分钟防挂死)。
                // 进度条由导入管线实时发布(1.21,保留)。
                drainTetherQueue()
                var waited = 0
                while (isImporting || !tetherQueue.isEmpty), waited < 180 {
                    if !isImporting { drainTetherQueue() }
                    try? await Task.sleep(for: .seconds(1))
                    waited += 1
                }
                guard tetherEnabled, self.client === client,
                      sonyCapturedPending > 0 else { break }
                log?.append("[索尼边拍] 内容传输期间又有 \(sonyCapturedPending) 张待传,同一会话继续取新图(不重复跳导入画面)…")
                try? await Task.sleep(for: .seconds(0.8))
            }
        } catch {
            log?.append("[索尼边拍] 短暂检查存储卡失败:\(error.localizedDescription);请确认相机保存目的地=目的地+相机,或关闭边拍后到照片页手动导入")
        }
        await client.sonyCloseContentsAfterBriefCheck()
        if tetherEnabled, self.client === client, !isImporting {
            if sonyCapturedPending > 0 {
                tetherStatusText = "索尼边拍:已检查存储卡仍未取到新图,将自动重试;也可确认相机保存目的地=目的地+相机"
                log?.append("[索尼边拍] 短暂检查结束已恢复遥控模式,但仍有 \(sonyCapturedPending) 张待传,等待下一次自动重试")
            } else {
                tetherStatusText = sonyTetherWaitingText(client: client)
                log?.append("[索尼边拍] 短暂检查结束,已恢复遥控拍摄模式,等待下一张")
            }
        }
    }

    /// 1.22 拍摄后快轮询:0.4 秒一轮读 0xD215,至多约
    /// 6 秒(连拍延长截止);ready 且 count>0 时 pollOnce
    /// 立即下载。待传清零/关边拍/断线即停。取代旧版
    /// 0.8/2/4 秒直探内存句柄——未 ready 直探必 0xA106,
    /// 还白白占用命令通道拖慢真正就绪后的下载。
    private func startSonyCaptureFastPoll() {
        sonyCaptureFastPollDeadline = Date().addingTimeInterval(6)
        guard sonyCaptureFastPollTask == nil else { return }
        sonyCaptureFastPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.tetherEnabled,
                      self.sessionBrand == .sony, let client = self.client,
                      client.sonyRemoteTetherMode,
                      self.sonyCapturedPending > 0,
                      Date() < self.sonyCaptureFastPollDeadline else { break }
                await self.sonyTetherPollOnce(
                    client: client, reason: "拍摄后快轮询")
                try? await Task.sleep(for: .seconds(0.4))
            }
            self?.sonyCaptureFastPollTask = nil
        }
    }

    /// 内存对象事件(0xC201/带内存句柄的 0xC202):不直下,
    /// 登记待传并快轮询等 0xD215 ready 后再 GetObject。
    /// 无拍摄事件先行时同时排 2/8/20 秒兜底定时器。
    private func sonyMemoryObjectEvent(handle: UInt32, code: UInt16) {
        if sonyCapturedPending == 0 {
            sonyCapturedPendingSince = Date()
            sonyBriefEscalations = 0
            sonyCapturedPending = 1
            for delay in [2.0, 8.0, 20.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.sonyCaptureEscalation(reason: "拍摄后\(Int(delay))秒未传")
                }
            }
        }
        log?.append("[索尼边拍] 收到内存对象事件 0x\(String(format: "%04X", code))(句柄 \(String(format: "0x%08X", handle))),等 0xD215 ready 后下载,不直探")
        tetherStatusText = "索尼边拍:检测到新照片,等待写入完成…"
        startSonyCaptureFastPoll()
    }

    /// 1.22 兜底升级:拍摄后 2 秒 D215 仍未 ready/未传时
    /// 先完整复核使能序列(GetAll+D25A+D222),再短暂开
    /// 内容传输批量取卡内新图,取完恢复遥控边拍;8/20 秒
    /// 为失败重试。不再等 7/16 秒。内存下载在飞/导入中/
    /// 短暂检查进行中不重复触发。
    private func sonyCaptureEscalation(reason: String) {
        guard tetherEnabled, sessionBrand == .sony, let client,
              client.sonyRemoteTetherMode, sonyCapturedPending > 0,
              !isImporting, !isDeleting, !sonyCardCheckInFlight,
              !sonyBriefCheckInProgress,
              sonyTetherInFlight.isEmpty else { return }
        guard Date().timeIntervalSince(sonyLastBriefCheckAt) >= 3 else { return }
        sonyBriefEscalations += 1
        let attempt = sonyBriefEscalations
        tetherStatusText = "索尼边拍:新图未自动到达,正在兜底检查存储卡(第 \(attempt) 次)…"
        log?.append("[索尼边拍] \(reason),待传 \(sonyCapturedPending) 张,0xD215 当前 \(client.sonyLastD215Value.map { String(format: "0x%04X", $0) } ?? "未知"),兜底检查(第 \(attempt) 次):先复核使能序列,再短暂内容传输批量取最新文件")
        Task { [weak self] in
            guard let self, self.tetherEnabled, self.client === client,
                  self.sonyCapturedPending > 0 else { return }
            _ = await client.ensureSonySaveDestinationBoth()
            guard self.tetherEnabled, self.client === client,
                  self.sonyCapturedPending > 0, !self.isImporting,
                  self.sonyTetherInFlight.isEmpty,
                  !self.sonyBriefCheckInProgress else { return }
            // 使能复核期间 D215 已 ready 且本批还没试过内存
            // 下载:先走内存直下(不跳导入画面),失败靠后续
            // 8/20 秒定时器再兜底,不在此无限 divert。
            if let value = client.sonyLastD215Value,
               value & 0x8000 != 0, value & 0x7FFF > 0,
               let since = self.sonyCapturedPendingSince,
               self.sonyLastMemoryAttemptAt < since {
                self.log?.append("[索尼边拍] 使能复核后 0xD215 已 ready(\(String(format: "0x%04X", value))),先内存直下,不开内容传输")
                await self.sonyTetherPollOnce(
                    client: client, reason: "兜底前复核")
                return
            }
            await self.sonyBriefContentsCheck(client: client)
        }
    }

    /// 内存新图句柄到达(事件或轮询):取 ObjectInfo 定名/大小,
    /// 按 RAW 开关过滤,走既有导入管线(相册+已导入列表)。
    private func sonyTetherNewObject(handle: UInt32, attempt: Int = 1) {
        guard tetherEnabled, sessionBrand == .sony, let client,
              state == .connected || state == .transferring else { return }
        guard !sonyTetherInFlight.contains(handle) else { return }
        sonyTetherInFlight.insert(handle)
        log?.append("[索尼边拍] 新图句柄 \(String(format: "0x%08X", handle)),读取信息…")
        Task { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async { self.sonyTetherInFlight.remove(handle) }
            }
            do {
                let info = try await client.getObjectInfo(handle: handle, quiet: true)
                var name = info.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
                let ext = (name as NSString).pathExtension.lowercased()
                let isRAW = ["arw", "srf", "sr2"].contains(ext)
                if isRAW, !self.tetherIncludeRAW {
                    self.log?.append("[索尼边拍] \(name) 为 RAW 且未开「连 RAW」,跳过(相机内仍保留)")
                    // 仍须把内存对象取走相机才释放?不取走会堵后续;
                    // 索尼内存对象下载后才清,跳过 RAW 时下载丢弃太费流量,
                    // 先如实跳过,真机若堵再改。JPG 通道不受影响。
                    return
                }
                if name.isEmpty || name.lowercased().hasPrefix("capt") {
                    let fmt = DateFormatter()
                    fmt.dateFormat = "yyyyMMdd_HHmmss"
                    let stamp = fmt.string(from: info.captureDate ?? Date())
                    name = "Sony_\(stamp).\(ext.isEmpty ? "JPG" : ext.uppercased())"
                }
                let doneKey = "\(name)|\(info.compressedSize)"
                if self.sonyTetherDoneKeys.contains(doneKey) {
                    self.log?.append("[索尼边拍] \(name) 已传过,跳过重复")
                    return
                }
                self.sonyTetherDoneKeys.insert(doneKey)
                let item = CameraFileItem(
                    id: "sony-mem-\(handle)-\(name)-\(info.compressedSize)",
                    name: name,
                    sizeBytes: Int64(info.compressedSize),
                    date: info.captureDate ?? Date(),
                    handle: handle)
                self.sonyCapturedPending = 0
                self.sonyCapturedPendingSince = nil
                self.log?.append("[索尼边拍] 自动导入新图:\(name)(\(item.sizeText))")
                await MainActor.run {
                    self.tetherStatusText = "索尼边拍:检测到新照片 \(name),下载中…"
                    if self.isImporting {
                        self.tetherQueue.append(item)
                    } else {
                        self.importItems([item], keepOriginals: true,
                                         allowReimport: true,
                                         allowDuringSonyTether: true)
                    }
                }
                // 等导入完成再释放句柄,防轮询重复排队同句柄
                while await MainActor.run(body: { self.isImporting }) {
                    try? await Task.sleep(for: .seconds(1))
                }
                await MainActor.run {
                    if self.tetherEnabled, let client = self.client {
                        self.tetherStatusText = self.sonyTetherWaitingText(client: client)
                    }
                    self.drainTetherQueue()
                }
            } catch {
                if error.localizedDescription.contains("0xA106") {
                    // 1.21:信息被拒不等于对象不可下。libgphoto2
                    // 内存通道本质是 GetObject(0x1009)直下;
                    // 跳过 GetObjectInfo 直接下,下完按文件头
                    // 判 JPG/ARW。全程遥控模式,不开内容传输,
                    // 相机不跳导入画面、不影响连续拍摄。
                    self.log?.append("[索尼边拍] 内存句柄信息被拒(0xA106),改 GetObject 直下内存对象…")
                    await self.sonyMemoryDirectDownload(handle: handle, client: client)
                    return
                }
                self.log?.append("[索尼边拍] 新图读取失败(句柄 \(String(format: "0x%08X", handle)),第 \(attempt) 次):\(error.localizedDescription)")
                if attempt < 3 {
                    try? await Task.sleep(for: .seconds(Double(attempt) * 2))
                    await MainActor.run {
                        self.sonyTetherInFlight.remove(handle)
                        if self.tetherEnabled, self.sessionBrand == .sony {
                            self.log?.append("[索尼边拍] 重试内存新图句柄 \(String(format: "0x%08X", handle))(第 \(attempt + 1) 次)")
                            self.sonyTetherNewObject(handle: handle, attempt: attempt + 1)
                        }
                    }
                }
            }
        }
    }

    /// 1.21 内存对象直下:GetObject(0x1009)整文件流式下载,
    /// 不取 ObjectInfo。进度实时发布到边拍页;下完嗅探文件头
    /// 定扩展名(JPEG/ARW/HIF),存相册+已导入列表。失败只记
    /// 日志,待传计数保留,超时兜底(内容传输)仍作最后手段。
    private func sonyMemoryDirectDownload(handle: UInt32, client: PTPIPClient) async {
        let stampFmt = DateFormatter()
        stampFmt.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = stampFmt.string(from: Date())
        guard let temp = try? SaveLocation.uniqueURL(for: "Sony_\(stamp).tmp") else { return }
        let started = Date()
        await MainActor.run {
            self.tetherStatusText = "索尼边拍:内存通道下载新照片中(相机可继续拍摄)…"
            self.tetherTransferProgress = 0
            self.tetherTransferText = "下载新照片…"
        }
        do {
            let written = try await client.downloadObject(
                handle: handle, to: temp, expectedSize: -1, resume: false
            ) { [weak self] done, total in
                let elapsed = max(Date().timeIntervalSince(started), 0.001)
                let speed = Double(done) / 1_000_000.0 / elapsed
                DispatchQueue.main.async {
                    guard let self else { return }
                    if total > 0 {
                        self.tetherTransferProgress = min(1, Double(done) / Double(total))
                    }
                    self.tetherTransferText = String(
                        format: "下载新照片 %.1f/%.1f MB · %.1f MB/s",
                        Double(done) / 1_000_000.0,
                        Double(max(total, done)) / 1_000_000.0, speed)
                }
            }
            guard written > 0 else {
                throw PTPIPError.malformedData("内存对象下载为 0 字节")
            }
            // 嗅探文件头定格式
            var head = Data()
            if let reader = try? FileHandle(forReadingFrom: temp) {
                head = (try? reader.read(upToCount: 16)) ?? Data()
                try? reader.close()
            }
            let ext: String
            if head.count >= 3, head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF {
                ext = "JPG"
            } else if head.count >= 4,
                      (head[0] == 0x49 && head[1] == 0x49 && head[2] == 0x2A && head[3] == 0x00)
                        || (head[0] == 0x4D && head[1] == 0x4D && head[2] == 0x00 && head[3] == 0x2A) {
                ext = "ARW"
            } else {
                ext = "JPG"
            }
            if ext == "ARW", !tetherIncludeRAW {
                // 不清待传:RAW+JPG 时 JPG 还在卡内,靠 2 秒
                // 兜底取;纯 RAW 时兜底年龄上限会收尾(见
                // sonyBriefContentsCheck),不会无限跳导入画面。
                log?.append("[索尼边拍] 内存新图为 RAW 且未开「连 RAW」,已取走丢弃(卡内仍保留);待传保留,兜底取卡内 JPG")
                try? FileManager.default.removeItem(at: temp)
                await MainActor.run {
                    self.tetherTransferProgress = nil
                    self.tetherTransferText = ""
                    if let client = self.client {
                        self.tetherStatusText = self.sonyTetherWaitingText(client: client)
                    }
                }
                return
            }
            let name = "Sony_\(stamp).\(ext)"
            let dest = try SaveLocation.uniqueURL(for: name)
            try FileManager.default.moveItem(at: temp, to: dest)
            let item = CameraFileItem(
                id: "sony-mem-\(handle)-\(name)-\(written)",
                name: name, sizeBytes: written, date: Date(), handle: handle)
            try await PhotoLibraryImporter.save(fileURL: dest, item: item)
            ImportLedger.markImported(item)
            TetherStore.shared.add(item: item, localPath: dest.path, source: "无线")
            sonyCapturedPending = 0
            sonyCapturedPendingSince = nil
            sonyBriefEscalations = 0
            let elapsed = max(Date().timeIntervalSince(started), 0.001)
            log?.append(String(format: "[索尼边拍] 内存直下完成:%@ %.1f MB,%.1f 秒,%.1f MB/s(未开内容传输,相机未跳导入画面)",
                               name, Double(written) / 1_000_000.0, elapsed,
                               Double(written) / 1_000_000.0 / elapsed))
            await MainActor.run {
                self.tetherTransferProgress = nil
                self.tetherTransferText = ""
                if let client = self.client {
                    self.tetherStatusText = self.sonyTetherWaitingText(client: client)
                }
                self.drainTetherQueue()
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            log?.append("[索尼边拍] 内存直下失败:\(error.localizedDescription);保留待传,超时后兜底检查存储卡")
            await MainActor.run {
                self.tetherTransferProgress = nil
                self.tetherTransferText = ""
            }
        }
    }

    /// 下载原图到 App 内 Documents(不存相册),供分享到像素蛋糕/
    /// Lightroom。扫描中会暂停扫描,下载完恢复。返回成功的文件 URL。
    func downloadOriginals(_ items: [CameraFileItem]) async -> [URL] {
        if sonyRemoteTetherActive {
            log?.append("[索尼边拍] 遥控边拍中不下载卡内旧照片原图,关闭边拍后可操作")
            return []
        }
        guard let client, !isImporting, !isDeleting else { return [] }
        let wasListing = isListing
        if wasListing {
            await MainActor.run {
                self.scanPausedForImport = true
                self.isScanPausedForImport = true
            }
        }
        var urls: [URL] = []
        for item in items {
            guard let handle = item.handle,
                  let dest = try? SaveLocation.uniqueURL(for: item.name) else { continue }
            let cached = await MainActor.run { self.previewFiles[item.id] }
                ?? (try? SaveLocation.cachedPreviewURL(for: item))
            if let cached, SaveLocation.isCompleteCache(cached, for: item) {
                if (try? FileManager.default.copyItem(at: cached, to: dest)) != nil {
                    urls.append(dest); continue
                }
            }
            do {
                _ = try await client.downloadObject(
                    handle: handle, to: dest, expectedSize: item.sizeBytes,
                    resume: false) { _, _ in }
                urls.append(dest)
                TetherStore.shared.add(item: item, localPath: dest.path, source: "无线")
            } catch {
                log?.append("[无线] 下载原图失败 \(item.name):\(error.localizedDescription)")
                try? FileManager.default.removeItem(at: dest)
            }
        }
        if wasListing {
            await MainActor.run {
                self.scanPausedForImport = false
                self.isScanPausedForImport = false
            }
        }
        return urls
    }

    // MARK: - 辅助

    /// 相机型号显示名:尼康 "Z 6_2" → "Nikon Z6 II";
    /// 索尼 ILCE 代码 → α 型号(ILCE-6700 是 a6700,不是 a6600)。
    static func displayModelName(_ rawModel: String,
                                 manufacturer: String = "",
                                 brand: CameraBrand = .persisted) -> String {
        let raw = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        // 实际品牌以厂家名/型号代码为准,所选品牌只作兜底:
        // 「Z 6_2」永远是 Nikon Z6 II,绝不拼成 Sony Z_6_2。
        let actual = CameraBrand.inferred(
            manufacturer: manufacturer, model: raw) ?? brand
        // 剥掉已有品牌词(含拼错的对方品牌),再按实际品牌拼名
        var core = raw
        for prefix in ["Sony ", "SONY ", "Nikon ", "NIKON "] {
            if core.hasPrefix(prefix) {
                core = String(core.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespaces)
                break
            }
        }
        if actual == .sony {
            let sonyKnown: [String: String] = [
                "ILCE-1": "Sony a1", "ILCE-1M2": "Sony a1 II",
                "ILCE-9M2": "Sony a9 II", "ILCE-9M3": "Sony a9 III",
                "ILCE-7M3": "Sony a7 III", "ILCE-7M4": "Sony a7 IV",
                "ILCE-7M5": "Sony a7 V",
                "ILCE-7RM3": "Sony a7R III", "ILCE-7RM4": "Sony a7R IV",
                "ILCE-7RM4A": "Sony a7R IVA", "ILCE-7RM5": "Sony a7R V",
                "ILCE-7SM3": "Sony a7S III",
                "ILCE-7C": "Sony a7C", "ILCE-7CM2": "Sony a7C II",
                "ILCE-7CR": "Sony a7CR",
                "ILCE-6100": "Sony a6100", "ILCE-6400": "Sony a6400",
                "ILCE-6600": "Sony a6600", "ILCE-6700": "Sony a6700",
                "ZV-E10": "Sony ZV-E10", "ZV-E10M2": "Sony ZV-E10 II",
                "ZV-E1": "Sony ZV-E1", "ZV-1": "Sony ZV-1",
                "ILME-FX2": "Sony FX2", "ILME-FX3": "Sony FX3",
                "ILME-FX30": "Sony FX30", "ILX-LR1": "Sony ILX-LR1",
                "DSC-RX100M7": "Sony RX100 VII", "DSC-RX0M2": "Sony RX0 II"
            ]
            if let mapped = sonyKnown[core.uppercased()] { return mapped }
            return "Sony \(core)"
        }
        let known: [String: String] = [
            "Z 6_2": "Nikon Z6 II", "Z_6_2": "Nikon Z6 II",
            "Z 7_2": "Nikon Z7 II", "Z_7_2": "Nikon Z7 II",
            "Z 6_3": "Nikon Z6 III", "Z_6_3": "Nikon Z6 III",
            "Z 5_2": "Nikon Z5 II", "Z_5_2": "Nikon Z5 II",
            "Z 50_2": "Nikon Z50 II", "Z_50_2": "Nikon Z50 II"
        ]
        if let mapped = known[core] { return mapped }
        let cleaned = core.replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "Nikon \(cleaned)"
    }

    /// 每张卡取最新 perStorageLimit 个,按各卡最新优先轮流合并,总数封顶 totalLimit
    static func candidateHandles(perStorage: [[UInt32]], perStorageLimit: Int, totalLimit: Int) -> [UInt32] {
        let queues: [[UInt32]] = perStorage.map { Array($0.suffix(perStorageLimit).reversed()) }
        var result: [UInt32] = []
        var index = 0
        while result.count < totalLimit {
            var added = false
            for queue in queues where index < queue.count {
                result.append(queue[index])
                added = true
                if result.count >= totalLimit { break }
            }
            if !added { break }
            index += 1
        }
        return result
    }

    /// ObjectInfo → 列表项;文件夹 / 无文件名返回 nil。
    /// 分类顺序:先看扩展名,再看 PTP 格式码;两者都不认识但大小 > 0 的文件也保留
    /// (角标显示扩展名),绝不因格式码未知把照片过滤掉。
    /// 只有大小为 0 且分类不明的对象才跳过(多半是系统占位对象)。
    static func makeItem(from info: PTPObjectInfo) -> CameraFileItem? {
        if info.isFolder { return nil }
        let name = info.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let ext = (name as NSString).pathExtension.lowercased()
        let mediaExtensions: Set<String> = [
            "jpg", "jpeg", "nef", "nrw", "arw", "srf", "sr2", "hif", "mov", "mp4", "m4v", "heif", "heic",
            "tif", "tiff", "png", "dng", "avi", "mkv"
        ]
        // PTP 格式码兜底:JPEG / TIFF-EP / BMP / GIF / JFIF / PNG / TIFF / JP2 / 尼康 RAW 系
        let mediaFormats: Set<UInt16> = [
            0x3801, 0x3802, 0x3804, 0x3807, 0x3808, 0x380B, 0x380D, 0x380E, 0x380F,
            0xB101, 0xB102, 0xB103
        ]
        guard mediaExtensions.contains(ext)
                || mediaFormats.contains(info.formatCode)
                || info.compressedSize > 0 else { return nil }
        return CameraFileItem(
            id: "ptp-\(info.handle)",
            name: name,
            sizeBytes: Int64(info.compressedSize),
            date: info.captureDate,
            handle: info.handle)
    }

    /// 最新在前:按拍摄日期降序,无日期的排后面;同日 / 无日期按 handle 降序
    static func sortedNewestFirst(_ items: [CameraFileItem]) -> [CameraFileItem] {
        items.sorted { a, b in
            if let dateA = a.date, let dateB = b.date, dateA != dateB {
                return dateA > dateB
            }
            if a.date != nil, b.date == nil { return true }
            if a.date == nil, b.date != nil { return false }
            if (a.handle ?? 0) != (b.handle ?? 0) { return (a.handle ?? 0) > (b.handle ?? 0) }
            return a.id < b.id // 确定性次序:重排时已有格子不互相换位
        }
    }
}
