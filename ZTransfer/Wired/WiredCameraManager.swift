import Foundation
import Combine
import ImageCaptureCore
import UIKit

/// 有线传输:USB-C 直连相机,走 iOS 官方 ImageCaptureCore(底层 PTP)。
///
/// 流程:ICDeviceBrowser 发现相机 → requestOpenSession → 增量枚举
///       (didAdd 回调 + 每秒轮询 mediaFiles/contents,不等完整目录)
///       → 缩略图懒加载 → 批量下载并存入系统相册。
/// v4:v3 在卡内照片很多时卡在完整目录枚举(20 秒超时整表丢弃)。
/// ImageCaptureCore 的完整目录回调只代表「枚举结束」,didAdd 与
/// mediaFiles 在枚举过程中就逐步填充,contentCatalogPercentCompleted
/// 给出进度——故 v4 边枚举边合并展示,读到 >0 即可用,180 秒窗口
/// 到期也保留已读到的部分列表,绝不因超时清空。
/// 导入只下载;删除接口仅在用户二次确认后调用。
final class WiredCameraManager: NSObject, ObservableObject {

    // MARK: - 对外状态(UI 绑定)
    @Published var state: LinkState = .idle
    @Published var stage: ConnectionStage = .idle
    @Published var cameraName: String = ""
    @Published var cameraModelText: String = ""
    @Published var files: [CameraFileItem] = []
    @Published var thumbnails: [String: UIImage] = [:]
    @Published var thumbnailLoading: Set<String> = []
    @Published var thumbnailFailed: Set<String> = []
    @Published var progress: Double = 0          // 0...1
    @Published var progressText: String = ""
    @Published var lastResult: TransferResult?
    @Published var isBrowsing = false
    @Published var isBusy = false                // 批量导入/预览下载占用中
    @Published var isImporting = false           // 批量导入进行中(枚举中也可导入)
    @Published var importSummaryText: String = ""
    /// 删除机内照片进行中(v5.1;与导入互斥,枚举合并自动暂停)
    @Published var isDeleting = false
    /// 删除结果摘要,照片页据此清选择
    @Published var deleteSummaryText: String = ""
    /// 日期范围(与无线共用选择器;有线按它过滤显示,枚举本身不受影响)
    @Published var dateRange: DateRangeFilter = .persisted
    /// 品牌:连接前=所选,设备出现后=实际;会话期间不串品牌。
    @Published var brand: CameraBrand = .persisted {
        didSet {
            if let sessionBrand, brand != sessionBrand {
                brand = sessionBrand
            }
        }
    }
    /// 1.17:实际有线会话品牌(由设备名识别,拆除时清除)
    @Published var sessionBrand: CameraBrand? = nil
    /// 目录枚举进行中(已读到的照片可先看先导入)
    @Published var isEnumerating = false
    /// 已枚举到的文件总数(日期过滤前)
    @Published var enumeratedCount = 0
    /// 日期范围内匹配数
    @Published var matchedCount = 0
    /// 系统报告的目录枚举百分比 0...100(-1 未知)
    @Published var catalogPercent = -1
    /// 枚举进度文案,如「已读取 128 张…(目录枚举 45%)」
    @Published var enumerationText = ""
    /// 边拍边传(v5.5);1.16 开关持久化,与无线共用状态,
    /// 重启/重连后保持开启并自动激活,不用关开一次
    @Published var tetherEnabled: Bool =
        TetherPreferences.initialEnabled(for: .persisted)
    /// 边拍开关所属品牌:与实际会话不一致时绝不激活。
    @Published private(set) var tetherBrand: CameraBrand = .persisted
    @Published var tetherIncludeRAW: Bool =
        TetherPreferences.includeRAW(for: .persisted)
    @Published var tetherStatusText: String = ""

    weak var log: LogStore?

    // MARK: - 内部
    /// ICDeviceBrowser 懒创建:此前在 init 里创建,而本管理器在
    /// App @StateObject 初始化时就构造——ImageCaptureCore 首次
    /// 拉起守护进程/相机仍插着且上一进程被杀时,创建可能慢,
    /// 直接堵在首帧之前。首次真正搜索时才创建;停止路径用
    /// browserStorage?.stop(),不为停止而创建。
    private var browserStorage: ICDeviceBrowser?
    private var browser: ICDeviceBrowser {
        if let browserStorage { return browserStorage }
        let created = ICDeviceBrowser()
        created.delegate = self
        // 只找本地连接的相机(USB);不找网络共享设备
        created.browsedDeviceTypeMask = ICDeviceTypeMask(
            rawValue: ICDeviceTypeMask.camera.rawValue
                | ICDeviceLocationTypeMask.local.rawValue)!
        browserStorage = created
        return created
    }
    private var didActivateAfterLaunch = false
    private var camera: ICCameraDevice?
    /// 文件名+大小 → ICCameraFile,下载/缩略图时按展示模型找回原始对象
    private var fileObjects: [String: ICCameraFile] = [:]
    /// 大图预览缓存(item.id → 图片)
    private var previewImages: [String: UIImage] = [:]
    /// 预览原图缓存文件(item.id → 本地完整文件),导入直接复用不重下
    private var previewFiles: [String: URL] = [:]
    /// 缩略图失败重试(build 62):间隔 8 秒最多 3 次,不永久占位
    private var thumbnailAttempts: [String: Int] = [:]
    private var thumbnailLastFailAt: [String: Date] = [:]
    /// didAdd 合并缓冲:枚举时回调可达近两千条,先攒批再合并发布,
    /// 不再每条回调全量扫描 mediaFiles+重排网格(跑马灯/日志洪水的根源)
    private var pendingAddedFiles: [ICCameraFile] = []
    private var pendingFlushWorkItem: DispatchWorkItem?
    private var lastPublishAt = Date.distantPast
    private var publishWorkItem: DispatchWorkItem?
    private var lastMergedMediaCount = -1
    /// 设备代次:断开重连后,旧的缩略图回调直接丢弃
    private var sessionGeneration = 0

    // MARK: - 连接状态机(全部只在主线程访问)
    //
    // 打开会话 15 秒超时(无响应才判失败并自动恢复);
    // 目录枚举不再设「判死」超时:给 180 秒窗口增量读取,
    // 窗口到期保留已读到的部分列表继续可用(见 handleEnumerationWindowExpiry)。
    private let openSessionTimeout: TimeInterval = 15
    private let enumerationWindow: TimeInterval = 90

    /// 连接代次:每次打开会话/拆除连接都 +1,过期超时回调凭此丢弃
    private var connectionGeneration = 0
    /// 浏览代次:授权回调凭此判断自己是否已被 stop/restart 作废
    private var browsingGeneration = 0
    /// 延迟重启代次:stop/手动搜索凭此取消待执行的自动恢复
    private var restartGeneration = 0
    private var sessionIsOpen = false
    private var catalogReady = false
    /// browser.start() 是否已调用且未 stop(框架不暴露此状态,自己记)
    private var browserIsRunning = false
    /// 用户在 ready 时点了「停止」:下一次 startBrowsing 应真正重搜,
    /// 而不是被 ready 早返回吞掉(旧版 stop+start 无效的根源之一)
    private var stoppedWhileReady = false
    private var sessionTimeoutWorkItem: DispatchWorkItem?
    private var restartWorkItem: DispatchWorkItem?
    private var reopenWorkItem: DispatchWorkItem?
    /// 枚举轮询(每秒合并 mediaFiles/contents)+ 180 秒窗口到期处理
    private var enumerationPollWorkItem: DispatchWorkItem?
    private var enumerationDeadlineWorkItem: DispatchWorkItem?
    private var enumerationStartedAt: Date?
    private var lastLoggedEnumeratedCount = -1
    /// 已发现的全部文件(日期过滤/截断前),id → 展示模型
    private var discoveredItems: [String: CameraFileItem] = [:]

    private enum SessionPhase {
        case opening   // requestOpenSession → didOpenSessionWithError
    }

    // 缩略图并发控制(只在主线程访问队列与计数)
    private var thumbnailQueue: [CameraFileItem] = []
    private var thumbnailInFlight = 0
    private let maxThumbnailConcurrency = 6

    // 单文件下载(continuation 桥接 delegate 回调,同一时刻只允许一个)
    private var downloadContinuation: CheckedContinuation<URL, Error>?
    private var downloadingItem: CameraFileItem?
    private var expectedURL: URL?
    private var downloadStart: Date?
    // 批量导入上下文(进度回调算总进度用)
    private var batchIndex: Int?
    private var batchCount: Int?
    /// 删除上下文:待删条目 + 超时兜底(主线程访问)
    private var pendingDeleteItems: [CameraFileItem] = []
    // 边拍边传状态 + 零文件看门狗
    private var tetherBaselinePending = false
    /// 已知文件身份键(name|size|date),不用句柄判定新旧(v5.8)
    private var tetherKnownKeys: Set<String> = []
    private var tetherQueue: [CameraFileItem] = []
    private var tetherEnabledAt: Date?
    /// 基线时最新拍摄时刻:早于它 2 分钟以上的文件一律视为旧照片,
    /// 即使基线不完整/句柄变化也不会误导入(v5.8)
    private var tetherBaselineLatestDate: Date?
    /// 已删除文件黑名单:身份键+句柄,删除绝不触发导入/预览(v5.8)
    private var deletedIdentityKeys: Set<String> = []
    /// PTP 扫描是否读完全卡(false=日期组早停,切「全部」需补扫)
    private var ptpScanComplete = true
    private var ptpScannedGroupLimit: Int? = nil
    private var zeroFileWatchdogWorkItem: DispatchWorkItem?
    private var zeroFileReopenAttempted = false
    /// PTP 直通模式(v5.6):系统目录枚举 10 秒零文件时自动切换,
    /// 尼康/索尼共用同一标准 PTP 路径,无品牌分支
    @Published var ptpMode: Bool = false
    /// 1.26 索尼 PC远程存储列表不可用时的远程等待状态:
    /// 已连接(非失败),边拍开则 D215/事件自动传,关则只
    /// 探测存储并指引改 MTP 浏览旧照片。
    @Published var sonyRemoteWaiting: Bool = false
    private var ptpClient: WiredPTPClient?
    private var sonyWiredLoopTask: Task<Void, Never>?
    private var sonyWiredBaselineDone = false
    private var sonyWiredLastD215: UInt16?
    private var sonyWiredInFlight: Set<UInt32> = []
    private var sonyWiredDoneKeys: Set<String> = []
    private var sonyCapturedPending = 0
    private var sonyCapturedPendingSince: Date?
    private var sonyLastMemoryAttemptAt = Date.distantPast
    private var sonyLastContentsCheckAt = Date.distantPast
    private var eventLogLastKey = ""
    private var eventLogLastAt = Date.distantPast
    private var eventLogSuppressed = 0
    private var ptpScanTask: Task<Void, Never>?
    private var ptpTetherPollWorkItem: DispatchWorkItem?
    /// 1.25:非 PTP 有线边拍持续轮询(mediaFiles 差分),不只靠 didAdd
    private var wiredTetherPollWorkItem: DispatchWorkItem?
    private var zeroCatalogRecoveryAttempts = 0
    private var lastZeroFileLogAt = Date.distantPast
    private var deleteTimeoutWorkItem: DispatchWorkItem?
    /// 1.27 自动连接:App 启动即启动浏览器等插线(didAdd 自动开
    /// 会话,尼康/索尼同路);用户手动点「停止」后不再自动启动,
    /// 手动点搜索/重新搜索恢复。浏览器常开时拔插靠 didAdd/didRemove。
    private var userStoppedBrowsing = false
    /// 打开会话失败自动重试一次(每台新设备重置),防死循环
    private var autoOpenRetryAttempted = false
    /// PTP 边拍扫描在飞标志:防轮询与上一轮扫描重叠抢 gate
    private var ptpTetherScanInFlight = false
    /// 尼康边拍事件直达在飞句柄(防同句柄重复直读)
    private var tetherDirectInFlight: Set<UInt32> = []
    /// 导入点击时刻/首进度日志(准备延迟计时,主线程)
    private var importTapAt: Date?
    private var importFirstProgressLogged = false
    private var ptpTetherFailures = 0
    /// 边拍待传队列持久化(身份键):App 被杀/重启后,重连枚举到
    /// 同一文件仍自动补传,不被基线吞掉。队列入队即落盘,
    /// 真正开始导入/删除/关边拍时清除。
    private var pendingTetherKeys: Set<String> = []
    private static func pendingTetherDefaultsKey(
        for brand: CameraBrand) -> String {
        "wiredTetherPendingKeys.\(brand.rawValue)"
    }
    private var pendingTetherBrand: CameraBrand = .persisted
    /// contents 树上次合并的根条目数:根数未变且已有文件时
    /// 轮询不再整树递归(didAdd 仍即时合并新文件)
    private var lastMergedContentsCount = -1
    /// 非 PTP 下载停滞看门狗:90 秒无进度回调判失败释放忙碌态
    private var downloadLastProgressAt: Date?
    private var downloadWatchdogWorkItem: DispatchWorkItem?
    private var lastProgressPublishAt = Date.distantPast
    private var lastProgressStampAt = Date.distantPast
    private let progressPublishLock = NSLock()

    override init() {
        super.init()
        // init 保持廉价:只读一小份待传队列键。浏览器创建、
        // 授权、自动搜索全部延后到首帧之后的
        // activateAfterLaunch()(App 闪屏阶段调用)。
        pendingTetherKeys = Set(UserDefaults.standard.stringArray(
            forKey: Self.pendingTetherDefaultsKey(for: .persisted)) ?? [])
    }

    /// 首帧+主界面上屏后由 App 调用一次:启动插线自动连接。
    /// 1.27 语义不变:相机插入/开机被 didAdd 报告后自动打开
    /// 会话,无需先手动点搜索;手动停止后不自动恢复。
    /// 若用户已先手动搜索/已连接,这里不重复启动。
    func activateAfterLaunch() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.activateAfterLaunch()
            }
            return
        }
        guard !didActivateAfterLaunch else { return }
        didActivateAfterLaunch = true
        guard !userStoppedBrowsing, !isBrowsing, camera == nil else {
            return
        }
        if !pendingTetherKeys.isEmpty {
            wiredLog("边拍待传队列恢复:\(pendingTetherKeys.count) 张待补传,连接相机后自动导入")
        }
        wiredLog("自动连接已启用:等待 USB 相机插入(插线即自动打开会话)")
        startBrowsingInternal(preserveFailure: false)
    }

    private func persistPendingTetherKeys() {
        UserDefaults.standard.set(
            Array(pendingTetherKeys),
            forKey: Self.pendingTetherDefaultsKey(for: pendingTetherBrand))
    }

    /// 待传队列按品牌隔离:换品牌机身只恢复本品牌队列。
    private func loadPendingTetherKeys(for brand: CameraBrand) {
        guard pendingTetherBrand != brand else { return }
        persistPendingTetherKeys()
        pendingTetherBrand = brand
        pendingTetherKeys = Set(UserDefaults.standard.stringArray(
            forKey: Self.pendingTetherDefaultsKey(for: brand)) ?? [])
        if !pendingTetherKeys.isEmpty {
            wiredLog("边拍待传队列恢复(\(brand.displayName)):\(pendingTetherKeys.count) 张待补传")
        }
    }

    // MARK: - 日志

    /// 有线日志:时间戳由 LogStore 统一添加,这里只加通道前缀,
    /// 每行只有一个时间戳(旧版双时间戳)。
    private func wiredLog(_ message: String) {
        log?.append("[有线] \(message)")
    }

    private var isFailedStage: Bool {
        if case .failed = stage { return true }
        return false
    }

    // MARK: - 搜索/停止/重新搜索

    func startBrowsing() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.startBrowsing() }
            return
        }
        userStoppedBrowsing = false
        startBrowsingInternal(preserveFailure: false)
    }

    /// 真正的重新搜索:停浏览器、关旧会话、清相机与列表,0.5 秒后全新开始。
    /// 旧版 stop+start 在 ready 时会被 startBrowsing 早返回吞掉,等于没搜;
    /// 本方法绕开早返回(传输中除外),保证浏览器被重启、已连接设备被重新报告。
    func restartBrowsing() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.restartBrowsing() }
            return
        }
        if isBusy || stage == .transferring {
            wiredLog("传输中,忽略重新搜索")
            return
        }
        wiredLog("重新搜索:拆除旧连接并重启浏览器…")
        userStoppedBrowsing = false
        autoOpenRetryAttempted = false
        zeroFileReopenAttempted = false
        stoppedWhileReady = false
        teardownCamera(closeSession: true, clearName: true)
        stage = .searching
        state = .searching
        progress = 0
        progressText = ""
        scheduleBrowsingRestart(delay: 0.5, preserveFailure: false, reason: "重新搜索")
    }

    func stopBrowsing() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.stopBrowsing() }
            return
        }
        // 手动停止:之后插线不再自动连接,直到手动搜索/重新搜索
        userStoppedBrowsing = true
        restartWorkItem?.cancel()
        restartWorkItem = nil
        reopenWorkItem?.cancel()
        reopenWorkItem = nil
        restartGeneration += 1
        browsingGeneration += 1
        browserStorage?.stop()
        browserIsRunning = false
        isBrowsing = false
        if stage == .ready || stage == .transferring || isEnumerating {
            // 保持会话与文件列表(枚举轮询继续);记住停过,下次搜索真正重搜
            stoppedWhileReady = (stage == .ready || isEnumerating)
            wiredLog("停止搜索(保持当前会话与文件列表;下次搜索将真正重新搜索)")
            return
        }
        cancelSessionTimeout()
        connectionGeneration += 1
        if stage == .openingSession {
            teardownCamera(closeSession: true, clearName: false)
            stage = .idle
            state = .idle
            wiredLog("停止搜索:已取消打开会话并关闭旧会话")
        } else if isFailedStage {
            wiredLog("停止搜索:保留失败提示,已取消自动恢复")
        } else {
            stage = .idle
            state = .idle
            wiredLog("停止搜索")
        }
    }

    /// preserveFailure=true 时保留 .failed 提示(超时自动恢复在后台重搜,
    /// 用户仍能看到可操作的失败原因,直到相机重新出现)
    private func startBrowsingInternal(preserveFailure: Bool) {
        if isBusy || stage == .transferring {
            wiredLog("传输中,忽略搜索请求")
            return
        }
        if stage == .ready, sessionIsOpen, camera != nil,
           catalogReady || enumeratedCount > 0 {
            if stoppedWhileReady {
                wiredLog("此前已停止浏览,按重新搜索处理")
                restartBrowsing()
            } else {
                wiredLog("相机已就绪(已读取 \(enumeratedCount) 张),无需重新搜索")
            }
            return
        }
        if let camera {
            if sessionIsOpen, isEnumerating {
                wiredLog("会话已打开,目录增量枚举中(已读取 \(enumeratedCount) 张,\(catalogPercent >= 0 ? "进度 \(catalogPercent)%" : "进度未知")),不打断")
                return
            }
            // 相机对象还在但会话没打开/已卡死:先关旧会话再重开
            reopenSession(on: camera, reason: preserveFailure ? "自动恢复" : "手动重试")
            return
        }
        // 无相机对象
        let wasFailedOrIdle = isFailedStage || stage == .idle
        restartWorkItem?.cancel()
        restartWorkItem = nil
        if !preserveFailure {
            stage = .searching
            state = .searching
            progress = 0
            progressText = ""
        }
        if isBrowsing, browserIsRunning {
            if wasFailedOrIdle {
                // 浏览器在跑却没有相机:已连接设备可能不会被再次报告,
                // 必须重启浏览器,而不是只打一句「已在搜索中」
                wiredLog("浏览器已在运行但无相机,重启浏览器以重新报告已连接设备…")
                scheduleBrowsingRestart(delay: 0.5, preserveFailure: preserveFailure,
                                        reason: "浏览器已运行但无相机")
            } else {
                wiredLog("已在搜索中…")
            }
            return
        }
        if isBrowsing, !browserIsRunning {
            wiredLog("搜索启动中(等待授权/延迟重启)…")
            return
        }
        beginBrowsing(preserveFailure: preserveFailure)
    }

    private func beginBrowsing(preserveFailure: Bool) {
        isBrowsing = true
        browsingGeneration += 1
        let generation = browsingGeneration
        if !preserveFailure {
            stage = .searching
            state = .searching
        }
        wiredLog("开始搜索 USB 相机…(请确认相机已开机并用数据线连接)")
        wiredLog("内容授权状态:\(Self.authorizationName(browser.contentsAuthorizationStatus))(raw=\(browser.contentsAuthorizationStatus.rawValue)),控制授权状态:\(Self.authorizationName(browser.controlAuthorizationStatus))(raw=\(browser.controlAuthorizationStatus.rawValue))")
        // iOS 上必须先拿到内容访问授权,浏览器才会报告 USB 相机
        browser.requestContentsAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                self.wiredLog("内容授权结果:\(Self.authorizationName(status))(raw=\(status.rawValue))\(status == .authorized ? "" : " ⚠️ 未授权时浏览器可能不报告 USB 相机;请在系统设置里允许相机访问")")
                guard generation == self.browsingGeneration, self.isBrowsing else {
                    self.wiredLog("内容授权回调已过期(搜索已停止/重启),不启动浏览器")
                    return
                }
                self.browser.requestControlAuthorization { [weak self] controlStatus in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.wiredLog("控制授权结果:\(Self.authorizationName(controlStatus))(raw=\(controlStatus.rawValue))")
                        guard generation == self.browsingGeneration, self.isBrowsing else {
                            self.wiredLog("控制授权回调已过期(搜索已停止/重启),不启动浏览器")
                            return
                        }
                        guard !self.browserIsRunning else { return }
                        self.browser.start()
                        self.browserIsRunning = true
                        self.wiredLog("浏览器已启动(browser.start),等待发现设备(didAdd)…")
                    }
                }
            }
        }
        // 授权回调看门狗:此前无限等回调——上一进程被杀/相机
        // 仍占用时 ImageCaptureCore 守护进程可能迟迟不回,
        // 界面永久停在「搜索中」像冻死。10 秒未启动则先
        // browser.start() 兜底(授权稍后到达时回调有
        // browserIsRunning 守卫,不会重复 start)。
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, generation == self.browsingGeneration,
                  self.isBrowsing, !self.browserIsRunning else { return }
            self.wiredLog("⚠️ 授权回调 10 秒未返回,先启动浏览器兜底等待设备报告;若仍无设备,请拔插数据线或点重新搜索")
            self.browser.start()
            self.browserIsRunning = true
        }
    }

    /// 停浏览器 → 等一小会儿让系统收尾 → 全新开始搜索(重新走授权+start)
    private func scheduleBrowsingRestart(delay: TimeInterval, preserveFailure: Bool, reason: String) {
        restartWorkItem?.cancel()
        reopenWorkItem?.cancel()
        reopenWorkItem = nil
        browserStorage?.stop()
        browserIsRunning = false
        isBrowsing = false
        browsingGeneration += 1
        restartGeneration += 1
        let generation = restartGeneration
        wiredLog("\(reason):已停止浏览器,\(String(format: "%.1f", delay)) 秒后重新搜索…")
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, generation == self.restartGeneration else { return }
            self.restartWorkItem = nil
            self.startBrowsingInternal(preserveFailure: preserveFailure)
        }
        restartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    // MARK: - 会话打开/重开/超时恢复(主线程)

    private func beginOpenSession(on cam: ICCameraDevice, reason: String) {
        // 防重复会话:同一相机已在打开(超时计时中)或会话已开,
        // 重复 didAdd/自动恢复/手动搜索一律忽略,不重开不打断枚举
        if camera === cam,
           sessionIsOpen || (stage == .openingSession
                             && sessionTimeoutWorkItem != nil) {
            wiredLog("忽略重复打开会话请求(\(reason)):会话\(sessionIsOpen ? "已打开" : "正在打开中")")
            return
        }
        if camera == nil { camera = cam }
        cancelSessionTimeout()
        connectionGeneration += 1
        sessionGeneration += 1
        let generation = connectionGeneration
        sessionIsOpen = false
        catalogReady = false
        // 状态自愈:上一轮导入/删除若异常中断,忙碌标志可能残留为 true,
        // 会让枚举合并被永久暂停(会话开了却一个文件都读不到)。
        // 打开新会话前一律清零——此刻不可能有正在进行的传输。
        if isBusy || isImporting || isDeleting {
            wiredLog("⚠️ 检测到残留忙碌标志(isBusy=\(isBusy) isImporting=\(isImporting) isDeleting=\(isDeleting)),打开会话前已清零")
        }
        isBusy = false
        isImporting = false
        isDeleting = false
        cam.delegate = self
        stage = .openingSession
        state = .connecting
        wiredLog("\(reason):正在打开会话(requestOpenSession),\(Int(openSessionTimeout)) 秒超时…capabilities=\(cam.capabilities)")
        // 先布防超时再发请求:回调即使同步到达,也能正确取消计时
        armSessionTimeout(phase: .opening, generation: generation, camera: cam)
        cam.requestOpenSession()
    }

    /// 相机对象还在但会话没打开:先关旧会话,0.5 秒后重开(不拔线)
    private func reopenSession(on cam: ICCameraDevice, reason: String) {
        restartWorkItem?.cancel()
        restartWorkItem = nil
        reopenWorkItem?.cancel()
        cancelSessionTimeout()
        connectionGeneration += 1
        let generation = connectionGeneration
        sessionIsOpen = false
        catalogReady = false
        stoppedWhileReady = false
        clearCameraLists()
        stage = .openingSession
        state = .connecting
        progress = 0
        progressText = ""
        // 先摘掉引用再关会话:随后的 didClose 回调凭 identity 判定为旧设备而忽略
        if camera === cam { camera = nil }
        wiredLog("\(reason):先关闭旧会话(requestCloseSession),0.5 秒后重新打开…")
        cam.requestCloseSession()
        let workItem = DispatchWorkItem { [weak self, weak cam] in
            guard let self, let cam, generation == self.connectionGeneration else { return }
            self.reopenWorkItem = nil
            guard self.camera == nil else {
                self.wiredLog("重开会话已取消:期间已发现新设备")
                return
            }
            self.camera = cam
            cam.delegate = self
            self.beginOpenSession(on: cam, reason: reason)
        }
        reopenWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    private func armSessionTimeout(phase: SessionPhase, generation: Int, camera cam: ICCameraDevice) {
        cancelSessionTimeout()
        let timeout = openSessionTimeout
        let workItem = DispatchWorkItem { [weak self, weak cam] in
            guard let self, let cam else { return }
            self.handleSessionTimeout(phase: phase, generation: generation, camera: cam)
        }
        sessionTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)
    }

    private func cancelSessionTimeout() {
        sessionTimeoutWorkItem?.cancel()
        sessionTimeoutWorkItem = nil
    }

    /// 打开会话超时:明确报错 + 不拔线自动恢复
    /// (关会话 → 停浏览器 → 清状态 → 重新走授权并重启浏览器)。
    /// 目录枚举不再走这里:枚举慢只会增量出图,180 秒窗口到期保留部分列表。
    private func handleSessionTimeout(phase: SessionPhase, generation: Int, camera cam: ICCameraDevice) {
        guard generation == connectionGeneration,
              camera === cam,
              !sessionIsOpen
        else {
            wiredLog("忽略过期会话超时回调(打开会话阶段)")
            return
        }
        sessionTimeoutWorkItem = nil
        let brandTip = (sessionBrand ?? brand) == .sony
            ? "索尼请确认 USB 连接模式为 PC远程/远程拍摄(或影像传输/MTP),并关闭 Wi-Fi 与智能手机连接占用;"
            : "请关闭相机 Wi-Fi/断开无线连接后再试有线;"
        let message = "打开会话超时(\(Int(openSessionTimeout)) 秒无响应)。\(brandTip)相机保持开机;仍不行请换线/拔插数据线。"
        wiredLog("⚠️ \(message) 正在自动恢复:关闭会话→停止浏览器→重新搜索(无需拔线)…")
        teardownCamera(closeSession: true, clearName: false)
        stage = .failed(message)
        state = .failed(message)
        progress = 0
        progressText = ""
        scheduleBrowsingRestart(delay: 1.0, preserveFailure: true, reason: "会话超时自动恢复")
    }

    /// 授权状态可读名(日志诊断用)
    private static func authorizationName(_ status: ICAuthorizationStatus) -> String {
        // ICAuthorizationStatus 是 NSString 型 typed enum(struct),用等值比较而非 switch
        if status == .authorized { return "已授权(authorized)" }
        if status == .denied { return "已拒绝(denied)" }
        if status == .restricted { return "受限制(restricted)" }
        if status == .notDetermined { return "未决定(notDetermined)" }
        return "未知状态"
    }

    /// 日期范围变更:只重新过滤已枚举列表,不重新枚举、不打断会话
    func setDateRange(_ range: DateRangeFilter) {
        // 1.29:同组重选也要走补扫判定(扫描中切「全部」旧版被
        // isEnumerating 挡掉且不再补扫,全部列表永远不全)
        dateRange = range
        UserDefaults.standard.set(range.rawValue, forKey: "dateRangeFilter")
        wiredLog("日期分组切换为「\(range.label)」,重新过滤已读取的 \(enumeratedCount) 张")
        schedulePublish(immediate: true)
        updateEnumerationUI()
        // 上次 PTP 扫描日期组早停、现在要看更多组:补扫(缓存命中快)
        if ptpMode, !ptpScanComplete, sessionIsOpen,
           let client = ptpClient {
            let needed = range.groupLimit
            let scanned = ptpScannedGroupLimit
            if needed == nil || (scanned != nil && needed! > scanned!) {
                wiredLog("日期组扩大,补扫更旧照片(对象信息缓存命中,只查未读部分)…")
                runPTPScan(client: client)
            }
        }
    }

    /// 通用型号识别(1.28):覆盖尼康 Z 全系与索尼微单全系的
    /// USB 设备名形态,不只 Z6II/A7M5。索尼:ILCE/ILME/ILX/ZV/DSC-RX
    /// 与 a1/a9/a7/a6xxx 显示名;尼康:NIKON、Z 9/8/7/6/5/f/fc/30/50/R
    /// 及 Z_6_2 类下划线形态。识别不出返回 nil,走通用 PTP 兜底+
    /// 按型号路线缓存,不靠品牌页猜。
    static func inferredBrand(from name: String) -> CameraBrand? {
        CameraBrand.inferred(model: name)
    }

    // MARK: - 有线路线缓存(1.28)
    // 尼康有线系统目录枚举真机从未成功,每次白等到看门狗才切
    // PTP。1.28 起尼康插线开会话后直走 PTP 直通;其余品牌记住
    // 上次成功路线(按品牌+型号),下次同机直达,不再试错等待。
    private static let wiredRouteCacheKey = "wiredRouteCache.v1"

    private func wiredRouteModelKey(for cam: ICCameraDevice) -> String {
        let name = (cam.name ?? cameraName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let b = (Self.inferredBrand(from: name) ?? sessionBrand ?? brand).rawValue
        return "\(b)|\(name.isEmpty ? "unknown" : name)"
    }

    private func cachedWiredRoute(for cam: ICCameraDevice) -> String? {
        let dict = UserDefaults.standard
            .dictionary(forKey: Self.wiredRouteCacheKey) as? [String: String]
        return dict?[wiredRouteModelKey(for: cam)]
    }

    private func rememberWiredRoute(_ route: String, for cam: ICCameraDevice) {
        var dict = UserDefaults.standard
            .dictionary(forKey: Self.wiredRouteCacheKey) as? [String: String] ?? [:]
        let key = wiredRouteModelKey(for: cam)
        guard dict[key] != route else { return }
        dict[key] = route
        UserDefaults.standard.set(dict, forKey: Self.wiredRouteCacheKey)
        wiredLog("有线路线已缓存:\(key) → \(route)(下次同机直达)")
    }

    /// 是否尼康有线(设备名优先,索尼名绝不误判;无名时看会话品牌)
    private func isNikonWired(_ cam: ICCameraDevice) -> Bool {
        if let inferred = Self.inferredBrand(from: cam.name ?? "") {
            return inferred == .nikon
        }
        return sessionBrand == .nikon
    }

    /// 开会话后是否跳过系统枚举直走 PTP:
    /// 尼康恒直走;其他品牌上次 PTP 成功也直走(索尼 PC远程即此路,
    /// 不改其 SDIO/远程等待语义,只是省掉 3 秒看门狗)。
    private func shouldGoPTPDirectly(on cam: ICCameraDevice) -> Bool {
        if isNikonWired(cam) { return true }
        // 索尼只在 PC远程(非大容量)时凭缓存直达 PTP;切回
        // MTP/大容量仍走系统枚举,防缓存路线与 USB 模式不匹配
        return cachedWiredRoute(for: cam) == "ptp"
            && isSonyUSBRemote(cam)
    }

    func setBrand(_ newBrand: CameraBrand) {
        // 实际会话存续时不改品牌;切品牌页只隔离显示。
        if let sessionBrand, sessionBrand != newBrand { return }
        if brand != newBrand, isFailedStage {
            // 旧品牌失败文案不带到新品牌页
            stage = .idle
            state = .idle
            enumerationText = ""
            lastResult = nil
        }
        brand = newBrand
        if tetherBrand != newBrand {
            tetherIncludeRAW = TetherPreferences.includeRAW(for: newBrand)
        }
    }

    /// 拆除当前相机连接:作废旧回调、清列表、可选关会话。
    /// 先摘引用再关会话,旧设备的 didClose/didRemove 回调会被 identity 守卫忽略。
    @discardableResult
    private func teardownCamera(closeSession: Bool, clearName: Bool,
                                downloadFailureMessage: String = "相机连接已重置") -> ICCameraDevice? {
        cancelSessionTimeout()
        cancelEnumeration()
        reopenWorkItem?.cancel()
        reopenWorkItem = nil
        connectionGeneration += 1
        sessionGeneration += 1
        let cam = camera
        camera = nil
        sessionIsOpen = false
        catalogReady = false
        clearCameraLists()
        if clearName {
            cameraName = ""
            cameraModelText = ""
            sessionBrand = nil
        }
        failPendingDownload(message: downloadFailureMessage)
        if closeSession, let cam {
            wiredLog("关闭旧会话(requestCloseSession):\(cam.name ?? "未知相机")")
            cam.requestCloseSession()
        }
        return cam
    }

    private func clearCameraLists() {
        ptpMode = false
        sonyRemoteWaiting = false
        sonyWiredLoopTask?.cancel()
        sonyWiredLoopTask = nil
        sonyWiredBaselineDone = false
        sonyWiredLastD215 = nil
        sonyWiredInFlight = []
        sonyWiredDoneKeys = []
        sonyCapturedPending = 0
        sonyCapturedPendingSince = nil
        sonyLastContentsCheckAt = Date.distantPast
        ptpClient = nil
        ptpScanTask?.cancel()
        ptpScanTask = nil
        ptpTetherPollWorkItem?.cancel()
        ptpTetherPollWorkItem = nil
        wiredTetherPollWorkItem?.cancel()
        wiredTetherPollWorkItem = nil
        files = []
        discoveredItems = [:]
        enumeratedCount = 0
        matchedCount = 0
        catalogPercent = -1
        enumerationText = ""
        lastLoggedEnumeratedCount = -1
        fileObjects = [:]
        previewFiles = [:]
        pendingAddedFiles = []
        pendingFlushWorkItem?.cancel()
        pendingFlushWorkItem = nil
        publishWorkItem?.cancel()
        publishWorkItem = nil
        lastPublishAt = .distantPast
        lastMergedMediaCount = -1
        lastMergedContentsCount = -1
        ptpTetherScanInFlight = false
        ptpTetherFailures = 0
        thumbnails = [:]
        thumbnailLoading = []
        thumbnailFailed = []
        thumbnailQueue = []
        previewImages = [:]
    }

    /// 让等待中的下载以失败收尾,避免 continuation 挂死(只 resume 一次)
    private func failPendingDownload(message: String) {
        downloadWatchdogWorkItem?.cancel()
        downloadWatchdogWorkItem = nil
        downloadLastProgressAt = nil
        guard let continuation = takeDownloadContinuation() else { return }
        if let url = expectedURL {
            try? FileManager.default.removeItem(at: url)
        }
        downloadingItem = nil
        expectedURL = nil
        downloadStart = nil
        continuation.resume(throwing: Self.makeError(message, code: 34))
    }

    /// 传输结束后的静止阶段:只有目录真的就绪才报 ready
    private func restingStage() -> ConnectionStage {
        if camera != nil, sessionIsOpen {
            if sonyRemoteWaiting { return .ready }
            if isEnumerating {
                return .listing(done: enumeratedCount, total: 0)
            }
            if catalogReady || enumeratedCount > 0 { return .ready }
        }
        return isBrowsing ? .searching : .idle
    }

    private func restingState() -> LinkState {
        if camera != nil, sessionIsOpen,
           sonyRemoteWaiting || catalogReady
            || enumeratedCount > 0 || isEnumerating {
            return .connected
        }
        return isBrowsing ? .searching : .idle
    }

    // MARK: - 缩略图(懒加载,最多 4 并发)

    /// 懒加载缩略图:去重、缓存、失败只记一次;不阻塞调用方
    func loadThumbnail(for item: CameraFileItem) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.thumbnailFailed.contains(item.id) {
                let attempts = self.thumbnailAttempts[item.id] ?? 0
                let last = self.thumbnailLastFailAt[item.id] ?? .distantPast
                guard attempts < 3,
                      Date().timeIntervalSince(last) >= 8 else { return }
                self.thumbnailFailed.remove(item.id)
            }
            if self.thumbnails[item.id] != nil
                || self.thumbnailLoading.contains(item.id) {
                return
            }
            if self.deletedIdentityKeys.contains(item.identityKey) { return }
            guard self.fileObjects[item.id] != nil || (self.ptpMode && item.handle != nil) else { return }
            // 导入/预览/删除期间暂停缩略图,不与下载抢 PTP gate
            // (1.27:尼康分片流水线需要独占通道);结束后补请求
            if self.isImporting || self.isBusy || self.isDeleting { return }
            // 可见优先(v5.8):新请求插队首,正在看的格子先出图;
            // 队列封顶 60,超限丢队尾最旧待处理项(滚回来会重新请求)
            while self.thumbnailQueue.count >= 120 {
                let dropped = self.thumbnailQueue.removeLast()
                self.thumbnailLoading.remove(dropped.id)
            }
            self.thumbnailLoading.insert(item.id)
            // 1.29:FIFO(旧版插队首,预取 60 张时最后请求的先出,
            // 正在看的格子反而排最后转圈)
            self.thumbnailQueue.append(item)
            self.pumpThumbnailQueue()
        }
    }

    /// 主线程调用:在并发上限内启动排队的缩略图请求
    private func pumpThumbnailQueue() {
        // 批量导入/预览下载期间不抢通道;导入结束会补泵队列
        if stage == .transferring || isBusy || isImporting { return }
        // PTP 枚举扫描期间缩略图与 GetObjectInfo 共用串行 gate,
        // 并发降到 2 让扫描优先出图;枚举完恢复 4
        let limit = (ptpMode && isEnumerating) ? 2 : maxThumbnailConcurrency
        while thumbnailInFlight < limit, !thumbnailQueue.isEmpty {
            let item = thumbnailQueue.removeFirst()
            let file = fileObjects[item.id]
            if file == nil, !(ptpMode && item.handle != nil) {
                thumbnailLoading.remove(item.id)
                continue
            }
            thumbnailInFlight += 1
            let generation = sessionGeneration
            Task { [weak self] in
                var image: UIImage?
                var failure: Error?
                do {
                    let data: Data
                    if let file {
                        data = try await file.requestThumbnailData(options: nil)
                    } else if let client = self?.ptpClient, let handle = item.handle {
                        data = try await client.thumbnail(handle: handle, fileName: item.name, sizeBytes: item.sizeBytes)
                    } else {
                        throw Self.makeError("缩略图来源不可用", code: 11)
                    }
                    image = ImageDownscaler.image(fromData: data, maxPixel: 600)
                    if image == nil {
                        failure = Self.makeError("缩略图数据无法解码", code: 10)
                    }
                } catch {
                    failure = error
                }
                DispatchQueue.main.async { [weak self] in
                    self?.finishThumbnail(item: item, image: image,
                                          failure: failure, generation: generation)
                }
            }
        }
    }

    /// 缩略图缓存封顶 160 张(600px 解码约 1MB/张,旧 240 张
    /// 上限内存偏高);超限淘汰一半,系统推送与懒加载共用此入口。
    private func storeThumbnail(_ image: UIImage, for id: String) {
        if thumbnails[id] == nil, thumbnails.count >= 160 {
            for key in Array(thumbnails.keys.prefix(80)) {
                thumbnails[key] = nil
            }
        }
        thumbnails[id] = image
    }

    /// 主线程调用:收尾一个缩略图请求并继续泵队列
    private func finishThumbnail(item: CameraFileItem, image: UIImage?,
                                 failure: Error?, generation: Int) {
        thumbnailInFlight = max(0, thumbnailInFlight - 1)
        thumbnailLoading.remove(item.id)
        if generation == sessionGeneration,
           !deletedIdentityKeys.contains(item.identityKey),
           discoveredItems[item.id] != nil {
            if let image {
                storeThumbnail(image, for: item.id)
                thumbnailFailed.remove(item.id)
                thumbnailAttempts[item.id] = nil
                thumbnailLastFailAt[item.id] = nil
            } else if !thumbnailFailed.contains(item.id) {
                thumbnailAttempts[item.id] = (thumbnailAttempts[item.id] ?? 0) + 1
                thumbnailLastFailAt[item.id] = Date()
                // 失败集封顶:超限清一半(滚回可重试),防无界增长
                if thumbnailFailed.count >= 600 {
                    for key in Array(thumbnailFailed.prefix(300)) {
                        thumbnailFailed.remove(key)
                    }
                }
                thumbnailFailed.insert(item.id)
                wiredLog("缩略图加载失败 \(item.name):\(failure?.localizedDescription ?? "未知错误")")
            }
        }
        pumpThumbnailQueue()
    }

    // MARK: - 大图预览

    /// 大图预览:下载原图到临时目录后降采样到 2400px 并缓存;
    /// 批量导入占用中或下载失败时退回缩略图,绝不与导入抢下载通道
    func previewImage(for item: CameraFileItem) async -> UIImage? {
        if let cached = previewImages[item.id] { return cached }
        if item.isVideo || item.sizeBytes > 150 * 1024 * 1024 {
            wiredLog("预览跳过整文件下载(视频或 >150MB):\(item.name),显示缩略图")
            return thumbnails[item.id]
        }
        // 预览原图落固定缓存文件:之后导入直接复用,不再重复下载
        guard let dest = try? SaveLocation.cachedPreviewURL(for: item) else {
            return thumbnails[item.id]
        }
        if SaveLocation.isCompleteCache(dest, for: item) {
            wiredLog("预览复用已缓存原图:\(item.name)")
            let image = ImageDownscaler.image(fromFile: dest, maxPixel: 2400)
            if let image {
                if previewImages.count >= 12 { previewImages.removeAll() } // 2400px 约 20MB/张,封顶防爆内存
                previewImages[item.id] = image
                previewFiles[item.id] = dest
                return image
            }
            return thumbnails[item.id]
        }
        if isBusy { return thumbnails[item.id] }
        guard fileObjects[item.id] != nil || (ptpMode && item.handle != nil) else { return thumbnails[item.id] }

        isBusy = true
        stage = .transferring
        state = .transferring
        progress = 0
        progressText = "正在加载预览 \(item.name)…"
        defer {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.stage = self.restingStage()
                self.state = self.restingState()
                self.progress = 0
                self.progressText = ""
                self.pumpThumbnailQueue()
            }
        }

        do {
            // 缓存文件可能已有同名残留:ImageCaptureCore 不覆盖,先清掉再下载
            try? FileManager.default.removeItem(at: dest)
            let url = try await downloadFile(
                item, to: dest, progressLabel: "正在加载预览 \(item.name)")
            let image = ImageDownscaler.image(fromFile: url, maxPixel: 2400)
            guard let image else {
                wiredLog("预览解码失败 \(item.name),显示缩略图")
                return thumbnails[item.id]
            }
            if previewImages.count >= 12 { previewImages.removeAll() } // 2400px 约 20MB/张,封顶防爆内存
            previewImages[item.id] = image
            previewFiles[item.id] = url // 保留原图文件供导入复用,不删除
            return image
        } catch {
            wiredLog("预览下载失败 \(item.name):\(error.localizedDescription),显示缩略图")
            return thumbnails[item.id]
        }
    }

    // MARK: - 批量导入

    /// 顺序批量导入:跳过已导入的,逐个下载→校验大小→存相册→记台账。
    /// keepOriginals=true 时原图留在 Documents/ZTransfer,否则存相册后删本地副本。
    /// 单个失败只计数并继续;导入绝不删相机里的文件。
    func importItems(_ items: [CameraFileItem], keepOriginals: Bool, allowReimport: Bool = false) {
        guard !items.isEmpty else {
            importSummaryText = "没有选择文件"
            wiredLog("导入取消:没有选择文件")
            return
        }
        guard !isBusy else {
            importSummaryText = "正在忙(预览/传输中),请稍候再导入"
            wiredLog("正在传输中,请稍候再导入")
            return
        }
        for pending in thumbnailQueue { thumbnailLoading.remove(pending.id) }
        thumbnailQueue = []
        // 枚举中也可导入:枚举合并/发布在导入期间暂停(回调只攒批),
        // 导入结束后一次性合并恢复,不丢已枚举结果
        isBusy = true
        isImporting = true
        stage = .transferring
        state = .transferring
        progress = 0
        progressText = "准备导入 \(items.count) 个文件…"
        importSummaryText = ""
        lastResult = nil
        importTapAt = Date()
        importFirstProgressLogged = false
        wiredLog("[计时] 有线导入点击:文件=\(items.count) PTP模式=\(ptpMode) 枚举中=\(isEnumerating) 在飞缩略图=\(thumbnailInFlight);下载高优先插队,不再等缩略图收尾")
        wiredLog("开始批量导入 \(items.count) 个文件(保留原图:\(keepOriginals ? "是" : "否"))")
        Task { [weak self] in
            await self?.runImport(items, keepOriginals: keepOriginals,
                                  allowReimport: allowReimport)
        }
    }

    private func runImport(_ items: [CameraFileItem], keepOriginals: Bool, allowReimport: Bool) async {
        var summary = ImportSummary()
        let total = items.count

        for (index, item) in items.enumerated() {
            batchIndex = index
            batchCount = total

            if ImportLedger.isImported(item), !allowReimport {
                // 正常路径 UI 已弹窗「已导入过,确定再次导入?」确认;
                // 未确认时明确计数,绝不静默跳过
                summary.skipped += 1
                wiredLog("\(item.name) 已导入过且未确认再次导入,未重复导入")
                updateImportProgress(index: index, total: total,
                                     text: "已跳过已导入的 \(item.name)(\(index + 1)/\(total))")
                continue
            }

            var destURL: URL?
            do {
                let dest = keepOriginals
                    ? try SaveLocation.uniqueURL(for: item.name)
                    : try SaveLocation.tempURL(for: item.name)
                destURL = dest
                updateImportProgress(index: index, total: total, fraction: 0,
                                     text: "正在导入 \(index + 1)/\(total):\(item.name)")

                let start = Date()
                let url: URL
                // 预览过的原图直接复用缓存文件,不再重复下载
                let cachedURL = previewFiles[item.id]
                    ?? (try? SaveLocation.cachedPreviewURL(for: item))
                if let cachedURL, SaveLocation.isCompleteCache(cachedURL, for: item) {
                    if cachedURL.path != dest.path {
                        try? FileManager.default.removeItem(at: dest)
                        try FileManager.default.copyItem(at: cachedURL, to: dest)
                    }
                    url = dest
                    wiredLog("复用预览缓存导入,不重复下载:\(item.name)")
                } else {
                    url = try await downloadFile(item, to: dest)
                }
                let downloadSeconds = Date().timeIntervalSince(start)

                // 校验落盘文件真实大小,不轻信回调;小于报告=不完整判失败,
                // 大于报告多半是 >4GB 视频大小回绕,只警告(与无线一致)
                let actualBytes = Self.fileSize(at: url)
                if item.sizeBytes > 0, actualBytes < item.sizeBytes {
                    try? FileManager.default.removeItem(at: url)
                    throw Self.makeError(
                        "文件不完整:落盘 \(actualBytes) 字节,小于相机报告 \(item.sizeBytes) 字节",
                        code: 20)
                }
                if item.sizeBytes > 0, actualBytes != item.sizeBytes {
                    wiredLog("注意:\(item.name) 落盘 \(actualBytes) 与相机报告 \(item.sizeBytes) 不一致(可能是大文件回绕),继续导入")
                }

                try await PhotoLibraryImporter.save(fileURL: url, item: item)
                // 只在确认存入相册后才标记已导入
                ImportLedger.markImported(item)
                DispatchQueue.main.async { [weak self] in
                    // 1.33:手动导入成功立即登记边拍已知集防重传
                    self?.tetherKnownKeys.insert(item.identityKey)
                    self?.tetherQueue.removeAll {
                        $0.identityKey == item.identityKey
                    }
                }
                TetherStore.shared.add(item: item,
                                       localPath: keepOriginals ? url.path : "",
                                       source: "有线")
                if !keepOriginals {
                    try? FileManager.default.removeItem(at: url)
                }
                summary.imported += 1
                let result = TransferResult(
                    fileName: item.name,
                    bytes: actualBytes >= 0 ? actualBytes : item.sizeBytes,
                    seconds: downloadSeconds,
                    savedPath: keepOriginals ? url.path : "已保存到相册")
                DispatchQueue.main.async { [weak self] in
                    self?.lastResult = result
                }
                wiredLog("导入成功 \(index + 1)/\(total):\(result.summary)")
                if actualBytes > 0, downloadSeconds > 0.05 {
                    wiredLog(String(format: "导入速度 %@ %.1f MB / %.1f 秒 = %.1f MB/s(\(self.ptpMode ? "PTP直通" : "系统下载"))",
                                    item.name, Double(actualBytes) / 1_048_576,
                                    downloadSeconds,
                                    Double(actualBytes) / downloadSeconds / 1_048_576))
                }
            } catch {
                summary.failed += 1
                wiredLog("导入失败 \(index + 1)/\(total) \(item.name):\(error.localizedDescription)")
                // 不保留原图时清掉中转副本;保留时文件留在 Documents 供手动处理
                if !keepOriginals, let destURL {
                    try? FileManager.default.removeItem(at: destURL)
                }
            }
            updateImportProgress(index: index, total: total,
                                 text: "正在导入 \(index + 1)/\(total):\(item.name)")
        }

        batchIndex = nil
        batchCount = nil
        let finalSummary = summary
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isBusy = false
            self.isImporting = false
            self.progress = 1
            self.progressText = finalSummary.text
            self.importSummaryText = finalSummary.text
            self.stage = self.restingStage()
            self.state = self.restingState()
            // 导入期间攒批的枚举结果一次性合并,恢复枚举发布
            self.flushPendingAddedFiles()
            if let cam = self.camera, self.isEnumerating {
                self.mergeFromDevice(cam, source: "导入结束恢复枚举")
            }
            // 补请求导入期间被清掉的缩略图(已出现的格子不会再触发 onAppear)
            for item in self.files.prefix(60) { self.loadThumbnail(for: item) }
            self.pumpThumbnailQueue()
            self.scheduleWiredTetherPoll(delay: 0.5)
            self.drainTetherQueue()
        }
        wiredLog("\(finalSummary.text)")
    }


    // MARK: - 边拍边传(v5.5,有线)

    func setTether(enabled: Bool, includeRAW: Bool,
                   brand targetBrand: CameraBrand? = nil) {
        let target = targetBrand ?? sessionBrand ?? brand
        if let sessionBrand, sessionBrand != target { return }
        tetherBrand = target
        TetherPreferences.setEnabled(enabled, for: target)
        TetherPreferences.setIncludeRAW(includeRAW, for: target)
        // 已开启时重复调用(切 RAW/页面同步/保持开启重连)
        // 只更新 RAW 并确保轮询在跑,绝不重置基线——重置
        // 会让已见文件被重新判定(v5.8)。旧版直接 return,
        // 轮询失效时必须手动关开一次,本版自愈。
        if enabled, tetherEnabled {
            tetherIncludeRAW = includeRAW
            if tetherStatusText.isEmpty {
                tetherStatusText = "边拍边传进行中:等待拍摄,新拍照片自动导入"
            }
            schedulePTPTetherPoll()
            scheduleWiredTetherPoll()
            startSonyWiredLoopIfNeeded()
            checkTether()
            return
        }
        if !enabled, !tetherEnabled {
            tetherIncludeRAW = includeRAW
            return
        }
        tetherIncludeRAW = includeRAW
        tetherEnabled = enabled
        if enabled {
            tetherEnabledAt = Date()
            if (files.isEmpty && enumeratedCount == 0) || isEnumerating {
                tetherBaselinePending = true
                // 1.33:基线只增不减,已发现文件先登记防重传
                tetherKnownKeys.formUnion(
                    discoveredItems.values.map { $0.identityKey })
                if let latest = discoveredItems.values
                    .compactMap({ $0.date }).max() {
                    tetherBaselineLatestDate = max(
                        tetherBaselineLatestDate ?? latest, latest)
                }
                tetherStatusText = "边拍边传已开启:连接相机后进入边拍,等待拍摄"
            } else {
                tetherBaselinePending = false
                tetherKnownKeys = Set(discoveredItems.values.map { $0.identityKey })
                tetherBaselineLatestDate = discoveredItems.values.compactMap { $0.date }.max()
                tetherStatusText = "边拍边传进行中:新拍照片自动导入(已忽略卡内原有 \(tetherKnownKeys.count) 个文件)"
            }
            wiredLog("边拍边传开启(\(includeRAW ? "JPG+RAW" : "仅 JPG"),本次手动开启,下次默认关)")
            // 1.26 索尼有线:已连 PTP 时立即切远程模式
            // (关内容传输+D25A/D222 使能+D215 轮询);
            // 未连时 startPTPFallback 按开关建 client。
            sonyWiredBaselineDone = false
            sonyWiredLastD215 = nil
            if let client = ptpClient, client.sonySDIOEnabled {
                client.sonyRemoteTetherMode = true
                client.sonyTetherActive = true
                tetherStatusText = sonyRemoteWaiting
                    ? "索尼有线边拍:PC远程远程等待中,拍一张自动传(浏览旧照片请改 MTP)"
                    : "索尼有线边拍:远程模式准备中,等待拍摄"
                Task { [weak self] in
                    do { try await client.prepareSonyRemoteTether() } catch {
                        self?.wiredLog("索尼远程准备失败(轮询将重试):\(error.localizedDescription)")
                    }
                    await MainActor.run { self?.startSonyWiredLoopIfNeeded() }
                }
            }
            schedulePTPTetherPoll()
            scheduleWiredTetherPoll()
        } else {
            tetherQueue = []
            pendingTetherKeys = []
            persistPendingTetherKeys()
            wiredTetherPollWorkItem?.cancel()
            wiredTetherPollWorkItem = nil
            ptpTetherPollWorkItem?.cancel()
            ptpTetherPollWorkItem = nil
            tetherEnabledAt = nil
            tetherStatusText = ""
            sonyCapturedPending = 0
            sonyCapturedPendingSince = nil
            wiredLog("边拍边传关闭")
            // 索尼:存储可用时退出远程恢复内容列图;仍在
            // PC远程等待(存储不可用)则保持等待+探测,不
            // 重跑 12 秒存储轮询,界面指引改 MTP 浏览。
            if let client = ptpClient, client.sonySDIOEnabled {
                client.sonyTetherActive = false
                if sonyRemoteWaiting {
                    enumerationText = "索尼 PC远程已连接,但此模式不开放存储卡列表。要浏览/导入旧照片:相机 USB 模式改「影像传输/MTP」后重插;要边拍边传:保持 PC远程并打开边拍边传开关。"
                } else if ptpMode {
                    Task { [weak self] in
                        do { try await client.exitSonyRemoteTether() } catch {
                            self?.wiredLog("退出索尼远程模式失败:\(error.localizedDescription)")
                        }
                        await MainActor.run {
                            guard let self, !self.tetherEnabled,
                                  self.ptpMode, self.sessionIsOpen else { return }
                            self.runPTPScan(client: client)
                        }
                    }
                }
            }
        }
    }

    /// 枚举发布后调用:定基线 / 发现新文件排队自动导入。
    /// 有线新照片经 didAdd 增量枚举自然出现,不需要额外轮询。
    private func checkTether() {
        guard tetherEnabled, !isDeleting else { return }
        let all = Array(discoveredItems.values)
        if tetherBaselinePending {
            guard !all.isEmpty, !isEnumerating else { return }
            tetherBaselinePending = false
            tetherKnownKeys.formUnion(all.map { $0.identityKey })
            tetherBaselineLatestDate = all.compactMap { $0.date }.max()
            // 持久化待传队列不被基线吞掉:从已知集剔除后
            // 落到下方新图判定,重连即补传上次没传完的
            let pendingHere = pendingTetherKeys.intersection(tetherKnownKeys)
            if pendingHere.isEmpty {
                tetherStatusText = "边拍边传进行中:新拍照片自动导入(已忽略卡内原有 \(tetherKnownKeys.count) 个文件)"
                wiredLog("边拍边传基线已定:\(tetherKnownKeys.count) 个已有文件不传")
                return
            }
            tetherKnownKeys.subtract(pendingHere)
            wiredLog("边拍边传基线已定:\(tetherKnownKeys.count) 个已有文件不传,另有持久化待传 \(pendingHere.count) 张补传")
        }
        // 新拍判定三重保险(v5.8):身份键未见 + 不在删除黑名单 +
        // 拍摄时间不早于基线最新时刻 2 分钟(删图后句柄重排出现的
        // 旧照片身份键已见/时间更旧,绝不误导入)
        let fresh = all.filter { item in
            let isPending = pendingTetherKeys.contains(item.identityKey)
            guard isPending || !tetherKnownKeys.contains(item.identityKey),
                  !deletedIdentityKeys.contains(item.identityKey),
                  !item.isVideo,
                  tetherIncludeRAW || !item.isRAW,
                  !ImportLedger.isImported(item) else { return false }
            // 持久化待传绕过时间保险(它本就是上次确认的新图)
            if !isPending, let date = item.date,
               let latest = tetherBaselineLatestDate,
               date < latest.addingTimeInterval(-120) {
                return false
            }
            return true
        }
        for item in all { tetherKnownKeys.insert(item.identityKey) }
        guard !fresh.isEmpty else { return }
        let queuedKeys = Set(tetherQueue.map { $0.identityKey })
        let toQueue = fresh.filter { !queuedKeys.contains($0.identityKey) }
            .sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        guard !toQueue.isEmpty else { return }
        tetherQueue.append(contentsOf: toQueue)
        // 队列封顶 200:超限丢最旧并同步持久化,防异常刷屏爆内存
        if tetherQueue.count > 200 {
            let dropped = tetherQueue.count - 200
            tetherQueue.removeFirst(dropped)
            wiredLog("⚠️ 边拍队列超 200 张,丢弃最旧 \(dropped) 张(卡内原图仍在,可手动导入)")
        }
        for item in tetherQueue { pendingTetherKeys.insert(item.identityKey) }
        persistPendingTetherKeys()
        tetherStatusText = "边拍边传:检测到 \(toQueue.count) 张新照片,下载中…"
        wiredLog("边拍边传发现新照片:\(toQueue.map { $0.name }.joined(separator: "、"))")
        drainTetherQueue()
    }

    /// 1.25:有线边拍持续轮询(尼康/索尼共用)。旧版只靠 didAdd,
    /// 索尼遥控模式拍后不发 didAdd、只发 PTP 事件,新图永不出现。
    /// 每 2 秒强制合并 mediaFiles/contents 并差分基线;导入/删除中跳过本轮。
    private func scheduleWiredTetherPoll(delay: TimeInterval = 2.0) {
        wiredTetherPollWorkItem?.cancel()
        guard tetherEnabled, !ptpMode else { return }
        let generation = connectionGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, generation == self.connectionGeneration,
                  self.tetherEnabled, !self.ptpMode else { return }
            if self.sessionIsOpen, let cam = self.camera,
               !self.isImporting, !self.isDeleting {
                // 无变化不重排发布(大卡每 2 秒全量排序是纯浪费);
                // 有持久化待传时仍发布触发 checkTether 补传
                let before = self.enumeratedCount
                self.mergeFromDevice(cam, source: "边拍轮询")
                if self.enumeratedCount != before
                    || !self.pendingTetherKeys.isEmpty {
                    self.publishDiscoveredFiles()
                } else {
                    self.checkTether()
                }
            }
            self.scheduleWiredTetherPoll()
        }
        wiredTetherPollWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func drainTetherQueue() {
        guard tetherEnabled, !tetherQueue.isEmpty,
              !isBusy, !isDeleting, camera != nil, sessionIsOpen else { return }
        // 1.33:出队时按台账再过滤,手动导入过的绝不重传
        let batch = tetherQueue.filter { !ImportLedger.isImported($0) }
        tetherQueue = []
        for item in batch { pendingTetherKeys.remove(item.identityKey) }
        guard !batch.isEmpty else {
            persistPendingTetherKeys()
            return
        }
        persistPendingTetherKeys()
        importItems(batch, keepOriginals: true, allowReimport: false)
    }

    /// 下载原图到 App 内 Documents(不存相册),供分享到像素蛋糕/Lightroom。
    func downloadOriginals(_ items: [CameraFileItem]) async -> [URL] {
        guard !isBusy, !isDeleting, camera != nil else { return [] }
        await MainActor.run {
            self.isBusy = true
            self.stage = .transferring
            self.progressText = "正在下载原图…"
        }
        var urls: [URL] = []
        for (index, item) in items.enumerated() {
            await MainActor.run {
                self.progress = items.isEmpty ? 0
                    : Double(index) / Double(items.count)
                self.progressText = "正在下载原图 \(index + 1)/\(items.count):\(item.name)"
            }
            guard let dest = try? SaveLocation.uniqueURL(for: item.name) else { continue }
            let cached = previewFiles[item.id]
                ?? (try? SaveLocation.cachedPreviewURL(for: item))
            if let cached, SaveLocation.isCompleteCache(cached, for: item),
               (try? FileManager.default.copyItem(at: cached, to: dest)) != nil {
                urls.append(dest)
                continue
            }
            do {
                let dlStart = Date()
                let url = try await downloadFile(
                    item, to: dest,
                    progressLabel: "正在下载原图 \(index + 1)/\(items.count):\(item.name)")
                let dlSeconds = max(Date().timeIntervalSince(dlStart), 0.001)
                wiredLog(String(format: "下载原图完成 %@ %.1f MB,%.1f 秒,%.1f MB/s",
                                item.name, Double(item.sizeBytes) / 1_048_576,
                                dlSeconds,
                                Double(item.sizeBytes) / dlSeconds / 1_048_576))
                urls.append(url)
                TetherStore.shared.add(item: item, localPath: url.path, source: "有线")
            } catch {
                wiredLog("下载原图失败 \(item.name):\(error.localizedDescription)")
                try? FileManager.default.removeItem(at: dest)
            }
        }
        await MainActor.run {
            self.isBusy = false
            self.stage = self.restingStage()
            self.state = self.restingState()
            self.flushPendingAddedFiles()
            self.drainTetherQueue()
        }
        return urls
    }

    // MARK: - 删除机内照片(v5.1)

    /// 删除选中的机内文件。UI 已二次确认;这里再守一道:无相机/
    /// 导入中/删除中一律拒绝。requestDeleteFiles 整批请求,
    /// 成功条目经 didRemove 从列表移除;完成回调时仍在列表里的
    /// 即失败,逐个报告。60 秒无回调按超时收尾并提示核对。
    func deleteItems(_ items: [CameraFileItem]) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.deleteItems(items) }
            return
        }
        guard !items.isEmpty else { return }
        guard let cam = camera, sessionIsOpen else {
            deleteSummaryText = "未连接相机,无法删除"
            wiredLog("删除失败:未连接相机/会话未打开")
            return
        }
        guard !isBusy, !isDeleting else {
            deleteSummaryText = "正在导入/删除,请稍候"
            wiredLog("正在忙,删除请求被忽略")
            return
        }
        if ptpMode {
            deleteItemsViaPTP(items)
            return
        }
        let objects = items.compactMap { fileObjects[$0.id] }
        guard objects.count == items.count else {
            deleteSummaryText = "有文件已不在列表中,请重新选择后再删"
            wiredLog("删除取消:\(items.count) 个所选中有 \(items.count - objects.count) 个找不到相机文件对象")
            return
        }
        for pending in thumbnailQueue { thumbnailLoading.remove(pending.id) }
        thumbnailQueue = []
        isBusy = true
        isDeleting = true
        stage = .transferring
        state = .transferring
        progress = 0
        progressText = "正在删除 \(items.count) 个机内文件…"
        deleteSummaryText = ""
        pendingDeleteItems = items
        wiredLog("开始删除机内文件 \(items.count) 个:\(items.prefix(5).map { $0.name }.joined(separator: "、"))\(items.count > 5 ? " 等" : "")")
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isDeleting else { return }
            self.wiredLog("删除 60 秒无完成回调,按当前列表状态收尾,请核对相机内文件")
            self.finishDelete(errorText: "相机 60 秒未回报删除结果")
        }
        deleteTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: workItem)
        cam.requestDeleteFiles(objects)
    }

    /// 删除成功登记(v5.8):黑名单+立即移出网格+取消其缩略图/预览
    /// 加载并释放缓存+移出边拍边传队列,删除绝不触发导入。
    private func registerDeleted(_ item: CameraFileItem) {
        deletedIdentityKeys.insert(item.identityKey)
        tetherKnownKeys.insert(item.identityKey)
        pendingTetherKeys.remove(item.identityKey)
        persistPendingTetherKeys()
        tetherQueue.removeAll { $0.identityKey == item.identityKey }
        discoveredItems.removeValue(forKey: item.id)
        fileObjects.removeValue(forKey: item.id)
        thumbnailQueue.removeAll { $0.id == item.id }
        thumbnailLoading.remove(item.id)
        thumbnailFailed.remove(item.id)
        thumbnails[item.id] = nil
        previewImages[item.id] = nil
        previewFiles[item.id] = nil
        enumeratedCount = discoveredItems.count
        publishDiscoveredFiles()
    }

    /// PTP 模式删除:逐个 DeleteObject,成功即移出列表;失败逐个点名,
    /// 绝不自动重试删除。收尾复用 finishDelete 的成败判定。
    private func deleteItemsViaPTP(_ items: [CameraFileItem]) {
        guard let client = ptpClient else {
            deleteSummaryText = "PTP 通道不可用,无法删除"
            return
        }
        for pending in thumbnailQueue { thumbnailLoading.remove(pending.id) }
        thumbnailQueue = []
        isBusy = true
        isDeleting = true
        stage = .transferring
        state = .transferring
        progress = 0
        progressText = "正在删除 \(items.count) 个机内文件(PTP)…"
        deleteSummaryText = ""
        pendingDeleteItems = items
        wiredLog("PTP 模式删除机内文件 \(items.count) 个:\(items.prefix(5).map { $0.name }.joined(separator: "、"))")
        Task { [weak self] in
            var firstError: String?
            for item in items {
                guard let handle = item.handle else {
                    if firstError == nil { firstError = "\(item.name) 无 PTP 句柄" }
                    continue
                }
                do {
                    try await client.deleteObject(handle: handle)
                    await MainActor.run {
                        self?.registerDeleted(item)
                    }
                } catch {
                    if firstError == nil {
                        firstError = "\(item.name):\(error.localizedDescription)"
                    }
                    self?.wiredLog("PTP 删除失败 \(item.name):\(error.localizedDescription)(不自动重试)")
                }
            }
            await MainActor.run {
                self?.publishDiscoveredFiles()
                self?.finishDelete(errorText: firstError)
            }
        }
    }

    /// 切换到 PTP 直通模式并全卡扫描(边扫边发布,日期分组照常过滤)。
    /// 触发:会话已打开但系统枚举 10 秒零文件。尼康/索尼同一路径。
    private func startPTPFallback(on cam: ICCameraDevice, reason: String) {
        guard !ptpMode else { return }
        ptpMode = true
        enumerationPollWorkItem?.cancel()
        enumerationPollWorkItem = nil
        enumerationDeadlineWorkItem?.cancel()
        enumerationDeadlineWorkItem = nil
        zeroFileWatchdogWorkItem?.cancel()
        zeroFileWatchdogWorkItem = nil
        isEnumerating = true
        enumerationStartedAt = Date()
        let client = WiredPTPClient(camera: cam)
        // 索尼品牌走 SDIO 认证+内容传输模式(跳过 SDIO_OpenSession,
        // 会话已由框架打开);尼康标准 PTP 不变。
        // 只认实际会话品牌:所选索尼+实际尼康绝不启用 SDIO
        client.sonySDIOEnabled = sessionBrand == .sony
        client.cacheNamespace = "\(sessionBrand?.rawValue ?? brand.rawValue)|\(cameraName.lowercased())"
        // 1.26:边拍开关开着连索尼→远程模式(默认关,
        // 只有用户手动打开才激活);关着→内容模式列图,
        // 存储不可用再转远程等待。厂家名校正防误发尼康。
        client.sonyRemoteTetherMode = tetherEnabled && sessionBrand == .sony
        client.sonyTetherActive = tetherEnabled && sessionBrand == .sony
        client.log = { [weak self] message in
            DispatchQueue.main.async { self?.log?.append(message) }
        }
        ptpClient = client
        enumerationText = "PTP 直通模式读取中…"
        stage = .listing(done: 0, total: 0)
        state = .connected
        wiredLog("\(reason):有线 PTP 直通模式(requestSendPTPCommand,绕开系统目录枚举;尼康/索尼共用)")
        runPTPScan(client: client)
    }

    /// PTP 扫描(v5.8):最新文件夹/句柄优先,按当前日期组早停,
    /// 边扫边发布——「最近」从最新文件夹立即成组可用,不等全卡。
    /// 切到更大分组且上次早停时补扫(缓存命中,只查未读部分)。
    private func runPTPScan(client: WiredPTPClient) {
        let generation = connectionGeneration
        let groupLimit = dateRange.groupLimit
        isEnumerating = true
        ptpScanTask?.cancel()
        ptpScanTask = Task { [weak self] in
            do {
                let result = try await client.scanFiles(maxDateGroups: groupLimit) { [weak self] batch in
                    DispatchQueue.main.async {
                        guard let self, generation == self.connectionGeneration,
                              self.ptpMode else { return }
                        self.mergePTPItems(batch)
                        self.schedulePublish(immediate: true)
                        self.updateEnumerationUI()
                    }
                }
                await MainActor.run {
                    guard let self, generation == self.connectionGeneration,
                          self.ptpMode else { return }
                    if let cam = self.camera {
                        self.rememberWiredRoute("ptp", for: cam)
                    }
                    if result.storageUnavailable {
                        if self.sessionBrand == .sony {
                            self.enterSonyRemoteWaiting(client: client)
                        } else {
                            // 非索尼无存储列表:通用文案,绝不套索尼等待
                            self.isEnumerating = false
                            self.enumerationText = "未读到存储卡列表:请确认相机已插卡、保持开机,拔插数据线后重新搜索。"
                            self.stage = .ready
                            self.state = .connected
                        }
                        return
                    }
                    self.sonyRemoteWaiting = false
                    self.mergePTPItems(result.items)
                    self.isEnumerating = false
                    self.catalogReady = true
                    self.ptpScanComplete = result.complete
                    self.ptpScannedGroupLimit = groupLimit
                    self.publishDiscoveredFiles()
                    self.enumerationText = result.complete
                        ? "PTP 直通模式:已读取 \(self.enumeratedCount) 张,「\(self.dateRange.label)」匹配 \(self.matchedCount) 张"
                        : "已读取最近 \(self.matchedCount) 张(早停,切「全部」补读更旧照片)"
                    if !self.isBusy {
                        self.stage = .ready
                        self.state = .connected
                    }
                    self.wiredLog("PTP 直通扫描完成:共 \(self.enumeratedCount) 张,「\(self.dateRange.label)」匹配 \(self.matchedCount) 张\(result.complete ? "" : "(日期组早停)")")
                    self.checkTether()
                    self.schedulePTPTetherPoll()
                    // 1.29:扫描期间用户切到更大日期组(尤其全部),
                    // 本次早停结果不够,立即补扫未读部分
                    if !result.complete, let needed = self.dateRange.groupLimit {
                        if needed > (groupLimit ?? Int.max) {
                            self.runPTPScan(client: client)
                        }
                    } else if !result.complete, self.dateRange.groupLimit == nil,
                              groupLimit != nil {
                        self.runPTPScan(client: client)
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self, generation == self.connectionGeneration,
                          self.ptpMode else { return }
                    self.isEnumerating = false
                    let message = "PTP 直通读取失败:\(error.localizedDescription)。请确认相机开机、换数据线后重新搜索。"
                    self.enumerationText = message
                    self.wiredLog("⚠️ \(message)")
                    if self.enumeratedCount == 0, !self.isBusy {
                        self.stage = .failed(message)
                        self.state = .failed(message)
                    }
                }
            }
        }
    }

    /// 合并 PTP 扫描结果:按身份键去重——删图后句柄重排出现的旧
    /// 照片只更新句柄,不产生重复格子;已删除黑名单直接跳过。
    private func mergePTPItems(_ items: [CameraFileItem]) {
        var byIdentity: [String: CameraFileItem] = [:]
        for item in discoveredItems.values { byIdentity[item.identityKey] = item }
        for item in items {
            if deletedIdentityKeys.contains(item.identityKey) { continue }
            if let existing = byIdentity[item.identityKey] {
                if existing.handle != item.handle {
                    discoveredItems[existing.id] = CameraFileItem(
                        id: existing.id, name: existing.name,
                        sizeBytes: existing.sizeBytes, date: existing.date,
                        handle: item.handle)
                }
            } else {
                discoveredItems[item.id] = item
                byIdentity[item.identityKey] = item
            }
        }
        enumeratedCount = discoveredItems.count
    }

    /// 尼康边拍事件直达:直读新句柄 ObjectInfo(高优先插队
    /// 缩略图/扫描),合并发布后走 checkTether 统一过滤入队;
    /// 基线未定时事件图手动入队(事件证明是新拍,防基线吞图)。
    /// 直读失败退回立即差分轮询。
    private func tetherDirectObject(handle: UInt32, client: WiredPTPClient) {
        guard !tetherDirectInFlight.contains(handle) else { return }
        tetherDirectInFlight.insert(handle)
        let eventAt = Date()
        let generation = connectionGeneration
        Task { [weak self] in
            var item: CameraFileItem?
            for attempt in 0..<2 {
                if attempt > 0 {
                    try? await Task.sleep(for: .seconds(0.5))
                }
                if let info = try? await client.objectInfo(
                    handle: handle, timeout: 8, priority: 10),
                   !info.isFolder, !info.fileName.isEmpty,
                   info.compressedSize > 0 {
                    item = CameraFileItem(
                        id: "ptp-direct-\(handle)",
                        name: info.fileName,
                        sizeBytes: Int64(info.compressedSize),
                        date: info.captureDate,
                        handle: handle)
                    break
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.tetherDirectInFlight.remove(handle)
                guard generation == self.connectionGeneration,
                      self.tetherEnabled, self.ptpClient === client
                else { return }
                guard let item else {
                    self.wiredLog(String(format: "[边拍] 句柄 0x%08X 直读失败,退回差分轮询", handle))
                    self.schedulePTPTetherPoll(delay: 0.05)
                    return
                }
                self.wiredLog("[计时] 有线边拍事件→信息就绪 \(Int(Date().timeIntervalSince(eventAt) * 1000))ms:\(item.name)")
                let wasBaselinePending = self.tetherBaselinePending
                self.mergePTPItems([item])
                // publish 内含 checkTether:基线未定且枚举已完时
                // 它会把本图吞进基线,故先记状态、事后剔除登记
                self.publishDiscoveredFiles()
                if wasBaselinePending {
                    self.tetherKnownKeys.remove(item.identityKey)
                    self.tetherKnownKeys.insert(item.identityKey)
                    guard !item.isVideo,
                          self.tetherIncludeRAW || !item.isRAW,
                          !ImportLedger.isImported(item),
                          !self.deletedIdentityKeys.contains(item.identityKey),
                          !self.tetherQueue.contains(where: {
                              $0.identityKey == item.identityKey
                          }) else { return }
                    self.tetherQueue.append(item)
                    self.tetherStatusText = "边拍边传:检测到新照片,下载中…"
                    self.drainTetherQueue()
                } else {
                    self.checkTether()
                }
            }
        }
    }

    /// PTP 模式边拍边传轮询:每 1.5 秒只查新句柄(已知文件跳过
    /// GetObjectInfo),新照片经 checkTether 自动排队导入。
    private func schedulePTPTetherPoll(delay: TimeInterval = 1.5) {
        ptpTetherPollWorkItem?.cancel()
        guard ptpMode, tetherEnabled, let client = ptpClient else { return }
        // 索尼走 D215+存储差分专用循环,不走通用扫描轮询
        if sessionBrand == .sony, client.sonySDIOEnabled {
            startSonyWiredLoopIfNeeded()
            return
        }
        let generation = connectionGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, generation == self.connectionGeneration,
                  self.ptpMode, self.tetherEnabled, self.sessionIsOpen else { return }
            if self.isBusy || self.isDeleting || self.ptpTetherScanInFlight {
                self.schedulePTPTetherPoll(delay: 1.0)
                return
            }
            self.ptpTetherScanInFlight = true
            let known = Set(self.discoveredItems.values.compactMap { $0.handle })
            Task { [weak self] in
                let result = try? await client.scanFiles(
                    knownHandles: known, maxDateGroups: 1) { _ in }
                await MainActor.run {
                    guard let self, generation == self.connectionGeneration,
                          self.ptpMode else { return }
                    self.ptpTetherScanInFlight = false
                    if result == nil {
                        // 扫描失败退避(1.5→3→6→12 秒封顶),成功即恢复;
                        // 连续失败多半是相机忙/线松,不高频撞 gate
                        self.ptpTetherFailures += 1
                        let backoff = min(1.5 * pow(2.0, Double(self.ptpTetherFailures - 1)), 12)
                        if self.ptpTetherFailures == 1 || self.ptpTetherFailures % 5 == 0 {
                            self.wiredLog("PTP 边拍轮询扫描失败(连续 \(self.ptpTetherFailures) 次),\(String(format: "%.1f", backoff)) 秒后重试")
                        }
                        self.schedulePTPTetherPoll(delay: backoff)
                        return
                    }
                    self.ptpTetherFailures = 0
                    let fresh = result?.items ?? []
                    if !fresh.isEmpty {
                        let before = self.discoveredItems.count
                        self.mergePTPItems(fresh)
                        self.publishDiscoveredFiles()
                        self.checkTether()
                        let added = self.discoveredItems.count - before
                        if added > 0 {
                            self.wiredLog("PTP 边拍边传轮询发现 \(added) 张新照片")
                        }
                    } else if !self.pendingTetherKeys.isEmpty {
                        self.checkTether()
                    }
                    self.schedulePTPTetherPoll()
                }
            }
        }
        ptpTetherPollWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    // MARK: - 索尼有线远程等待/边拍(1.26)
    //
    // A7M5 PC远程真机结论:ImageCapture 枚举 0、SDIO 认证+
    // 内容传输全 OK,但 GetStorageIDs 恒 0x2013、事件
    // 0xC20D/0xC203 正常;影像传输/MTP 下枚举 179 张。
    // 即 PC远程不开放存储列表,不是卡/线问题。旧版等满
    // 30 秒判失败;1.26 转远程等待:已连接非失败,边拍开
    // 则 D215 轮询+内存下载+存储差分,关则只探测存储并
    // 指引改 MTP。存储一旦可用(模式切换/机型差异)差分
    // 自动恢复列图。

    private func enterSonyRemoteWaiting(client: WiredPTPClient) {
        guard sessionBrand == .sony else { return }
        sonyRemoteWaiting = true
        isEnumerating = false
        catalogReady = false
        stage = .ready
        state = .connected
        client.sonyRemoteTetherMode = true
        client.sonyTetherActive = tetherEnabled
        if tetherEnabled {
            enumerationText = "索尼 PC远程已连接:存储卡列表不可用(此模式正常),已进入远程边拍等待——拍一张自动传。要浏览/导入卡内旧照片,请把相机 USB 模式改「影像传输/MTP」后重插。"
            tetherStatusText = "索尼有线边拍:远程等待中,拍一张自动传(浏览旧照片请改 MTP)"
        } else {
            enumerationText = "索尼 PC远程已连接,但此模式不开放存储卡列表。要浏览/导入旧照片:相机 USB 模式改「影像传输/MTP」后重插;要边拍边传:保持 PC远程并打开边拍边传开关。"
        }
        wiredLog("索尼存储列表不可用,进入远程等待(非失败):边拍\(tetherEnabled ? "开,D215/事件自动传" : "关,仅探测存储;浏览请改 MTP")")
        Task { [weak self] in
            if self?.tetherEnabled == true {
                do { try await client.prepareSonyRemoteTether() } catch {
                    self?.wiredLog("索尼远程准备失败(轮询将重试):\(error.localizedDescription)")
                }
            } else {
                await client.closeSonyContentsTransfer()
            }
            await MainActor.run { self?.startSonyWiredLoopIfNeeded() }
        }
    }

    /// 索尼有线循环:边拍开时 0.8 秒 D215 轮询(拍后
    /// 0.4 秒快轮询),约 4 秒一次存储差分;边拍关且在
    /// 远程等待时约 6 秒探测一次存储。导入/删除中暂停
    /// 发命令,不与传输抢通道。
    private func startSonyWiredLoopIfNeeded() {
        guard ptpMode, sessionIsOpen, let client = ptpClient,
              sessionBrand == .sony, client.sonySDIOEnabled,
              tetherEnabled || sonyRemoteWaiting else { return }
        if sonyWiredLoopTask != nil { return }
        let generation = connectionGeneration
        sonyWiredLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, generation == self.connectionGeneration,
                      self.ptpMode, self.sessionIsOpen,
                      self.ptpClient === client,
                      self.tetherEnabled || self.sonyRemoteWaiting
                else { break }
                if !self.isBusy, !self.isDeleting {
                    if self.tetherEnabled {
                        await self.sonyWiredPollOnce(client: client)
                    }
                    let interval: TimeInterval = self.tetherEnabled ? 4 : 6
                    if Date().timeIntervalSince(self.sonyLastContentsCheckAt) >= interval,
                       !self.isBusy, !self.isDeleting {
                        self.sonyLastContentsCheckAt = Date()
                        await self.sonyWiredContentsDiff(client: client)
                    }
                }
                let delay = self.sonyCapturedPending > 0 ? 0.4 : 0.8
                try? await Task.sleep(for: .seconds(delay))
            }
            await MainActor.run {
                if generation == self?.connectionGeneration {
                    self?.sonyWiredLoopTask = nil
                }
            }
        }
    }

    /// 单次 D215 轮询:首次作基线(待传且已 ready 除外),
    /// ready 且 count>0 才下载内存对象,未 ready 绝不直探
    /// 句柄(A7M5 无线实测回 0xA106)。
    private func sonyWiredPollOnce(client: WiredPTPClient) async {
        guard tetherEnabled, ptpClient === client,
              !isImporting, !isDeleting else { return }
        guard let value = await client.sonyPollObjectInMemory() else { return }
        guard tetherEnabled, ptpClient === client else { return }
        let count = Int(value & 0x7FFF)
        let ready = value & 0x8000 != 0
        if !sonyWiredBaselineDone {
            sonyWiredBaselineDone = true
            if !(sonyCapturedPending > 0 && ready && count > 0) {
                sonyWiredLastD215 = value
                wiredLog("[索尼有线边拍] 0xD215 基线:\(String(format: "0x%04X", value))(内存已有 \(count) 张不传),开始等新图")
                return
            }
            wiredLog("[索尼有线边拍] 0xD215 首读即 ready 且有待传,直接下载不作基线")
        }
        let previous = sonyWiredLastD215
        sonyWiredLastD215 = value
        if count > 0, !ready, value != previous {
            tetherStatusText = "索尼有线边拍:检测到新照片写入中(内存 \(count) 张),马上自动传…"
        }
        let retryReady = sonyCapturedPending > 0
            && sonyWiredInFlight.isEmpty
            && Date().timeIntervalSince(sonyLastMemoryAttemptAt) >= 1.5
        guard ready, count > 0, value != previous || retryReady else { return }
        sonyLastMemoryAttemptAt = Date()
        tetherStatusText = "索尼有线边拍:检测到 \(count) 张新照片,下载中…"
        wiredLog("[索尼有线边拍] 0xD215 ready(\(String(format: "0x%04X", value))),内存新图 \(count) 张,开始下载")
        for i in 0..<min(count, 8) {
            await sonyWiredMemoryDownload(
                handle: 0xFFFFC001 &+ UInt32(clamping: i), client: client)
            guard tetherEnabled, ptpClient === client else { return }
        }
    }

    /// 存储差分:存储可用时只查新句柄并排队;不可用只
    /// 保持等待状态。基线未定且有待传时,只把拍摄时刻
    /// 附近的最新文件当新图,其余定基线,绝不整卡误传。
    private func sonyWiredContentsDiff(client: WiredPTPClient) async {
        guard ptpClient === client, !isBusy, !isDeleting else { return }
        let known = Set(discoveredItems.values.compactMap { $0.handle })
        guard let result = try? await client.scanFiles(
            knownHandles: known, maxDateGroups: 1, onBatch: { _ in })
        else { return }
        guard ptpClient === client else { return }
        if result.storageUnavailable {
            if !sonyRemoteWaiting {
                enterSonyRemoteWaiting(client: client)
            }
            return
        }
        let wasWaiting = sonyRemoteWaiting
        sonyRemoteWaiting = false
        if wasWaiting {
            wiredLog("索尼存储已可用,退出远程等待,恢复列图/差分")
            enumerationText = "索尼存储已可用,正在读取照片…"
            stage = .ready
            state = .connected
        }
        let fresh = result.items
        guard !fresh.isEmpty else { return }
        if tetherEnabled, tetherBaselinePending, sonyCapturedPending > 0 {
            let since = sonyCapturedPendingSince ?? Date()
            let candidates = fresh.filter { item in
                guard let date = item.date else { return false }
                return date >= since.addingTimeInterval(-3600)
            }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            let toQueue = Array(candidates.prefix(max(sonyCapturedPending, 1) * 2))
            mergePTPItems(fresh)
            publishDiscoveredFiles()
            tetherBaselinePending = false
            tetherKnownKeys = Set(discoveredItems.values.map { $0.identityKey })
            tetherBaselineLatestDate = discoveredItems.values.compactMap { $0.date }.max()
            for item in toQueue {
                tetherKnownKeys.remove(item.identityKey)
            }
            wiredLog("[索尼有线边拍] 存储差分:基线 \(tetherKnownKeys.count) 个旧文件不传,待传候选 \(toQueue.map { $0.name }.joined(separator: "、"))")
            checkTether()
            return
        }
        mergePTPItems(fresh)
        publishDiscoveredFiles()
        if tetherEnabled {
            checkTether()
        } else if wasWaiting {
            enumerationText = "索尼存储已可用:已读取 \(enumeratedCount) 张,「\(dateRange.label)」匹配 \(matchedCount) 张"
        }
    }

    /// 内存对象下载:先 GetObjectInfo 定名/大小走导入
    /// 管线;信息被拒(0xA106 等)改 GetObject 直下并嗅探
    /// 文件头定格式。RAW 未开连 RAW 时跳过/丢弃并保留
    /// 待传,等 JPG 经存储差分到达。
    private func sonyWiredMemoryDownload(handle: UInt32,
                                         client: WiredPTPClient) async {
        guard tetherEnabled, ptpClient === client,
              !sonyWiredInFlight.contains(handle) else { return }
        sonyWiredInFlight.insert(handle)
        defer { sonyWiredInFlight.remove(handle) }
        wiredLog("[索尼有线边拍] 内存新图句柄 \(String(format: "0x%08X", handle)),读取信息…")
        do {
            let info = try await client.objectInfo(handle: handle)
            var name = info.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let ext = (name as NSString).pathExtension.lowercased()
            if ["arw", "srf", "sr2"].contains(ext), !tetherIncludeRAW {
                wiredLog("[索尼有线边拍] \(name) 为 RAW 且未开「连 RAW」,跳过(卡内仍保留)")
                return
            }
            if name.isEmpty || name.lowercased().hasPrefix("capt") {
                let fmt = DateFormatter()
                fmt.dateFormat = "yyyyMMdd_HHmmss"
                let stamp = fmt.string(from: info.captureDate ?? Date())
                name = "Sony_\(stamp).\(ext.isEmpty ? "JPG" : ext.uppercased())"
            }
            let doneKey = "\(name)|\(info.compressedSize)"
            if sonyWiredDoneKeys.contains(doneKey) {
                wiredLog("[索尼有线边拍] \(name) 已传过,跳过重复")
                sonyCapturedPending = 0
                sonyCapturedPendingSince = nil
                return
            }
            sonyWiredDoneKeys.insert(doneKey)
            let item = CameraFileItem(
                id: "sony-wired-mem-\(handle)-\(name)-\(info.compressedSize)",
                name: name, sizeBytes: Int64(info.compressedSize),
                date: info.captureDate ?? Date(), handle: handle)
            sonyCapturedPending = 0
            sonyCapturedPendingSince = nil
            tetherStatusText = "索尼有线边拍:下载新照片 \(name)…"
            wiredLog("[索尼有线边拍] 自动导入新图:\(name)(\(item.sizeText))")
            importItems([item], keepOriginals: true, allowReimport: true)
            while isImporting {
                try? await Task.sleep(for: .seconds(0.5))
                guard ptpClient === client else { return }
            }
            if tetherEnabled {
                tetherStatusText = "索尼有线边拍:远程等待中,拍一张自动传"
            }
            drainTetherQueue()
        } catch {
            wiredLog("[索尼有线边拍] 内存句柄信息读取失败(\(error.localizedDescription)),改 GetObject 直下…")
            await sonyWiredMemoryDirectDownload(handle: handle, client: client)
        }
    }

    private func sonyWiredMemoryDirectDownload(handle: UInt32,
                                               client: WiredPTPClient) async {
        let stampFmt = DateFormatter()
        stampFmt.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = stampFmt.string(from: Date())
        guard let temp = try? SaveLocation.uniqueURL(for: "Sony_\(stamp).tmp")
        else { return }
        progress = 0
        progressText = "索尼有线边拍:下载新照片…"
        do {
            _ = try await client.download(
                handle: handle, to: temp, expectedSize: -1) { [weak self] fraction in
                DispatchQueue.main.async {
                    self?.progress = fraction
                    self?.progressText = "索尼有线边拍:下载新照片 \(Int(fraction * 100))%"
                }
            }
            progress = 1
            let written = Self.fileSize(at: temp)
            guard written > 0 else {
                throw Self.makeError("内存对象下载为 0 字节", code: 41)
            }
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
                wiredLog("[索尼有线边拍] 内存新图为 RAW 且未开「连 RAW」,已取走丢弃(卡内仍保留);待传保留,等 JPG 差分")
                try? FileManager.default.removeItem(at: temp)
                return
            }
            let name = "Sony_\(stamp).\(ext)"
            let doneKey = "\(name)|\(written)"
            if sonyWiredDoneKeys.contains(doneKey) {
                try? FileManager.default.removeItem(at: temp)
                sonyCapturedPending = 0
                sonyCapturedPendingSince = nil
                return
            }
            sonyWiredDoneKeys.insert(doneKey)
            let dest = try SaveLocation.uniqueURL(for: name)
            try FileManager.default.moveItem(at: temp, to: dest)
            let item = CameraFileItem(
                id: "sony-wired-mem-\(handle)-\(name)-\(written)",
                name: name, sizeBytes: written, date: Date(), handle: handle)
            try await PhotoLibraryImporter.save(fileURL: dest, item: item)
            ImportLedger.markImported(item)
            TetherStore.shared.add(item: item, localPath: dest.path, source: "有线")
            sonyCapturedPending = 0
            sonyCapturedPendingSince = nil
            tetherStatusText = "索尼有线边拍:远程等待中,拍一张自动传"
            wiredLog("[索尼有线边拍] 内存直下完成:\(name) \(item.sizeText)(未开内容传输,相机未跳导入画面)")
        } catch {
            try? FileManager.default.removeItem(at: temp)
            wiredLog("[索尼有线边拍] 内存直下失败:\(error.localizedDescription);保留待传,靠 D215 重试+存储差分")
        }
    }

    /// 拍摄/内存事件登记待传并唤醒循环(存储差分提前)。
    private func sonyWiredCaptureEvent(code: UInt16, handle: UInt32?) {
        guard tetherEnabled else { return }
        if sonyCapturedPending == 0 {
            sonyCapturedPendingSince = Date()
        }
        sonyCapturedPending += 1
        sonyLastContentsCheckAt = Date().addingTimeInterval(-3)
        tetherStatusText = "索尼有线边拍:检测到拍摄,等待新照片写入…"
        wiredLog("[索尼有线边拍] 检测到拍摄事件 0x\(String(format: "%04X", code))\(handle.map { String(format: "(句柄 0x%08X)", $0) } ?? ""),待传 \(sonyCapturedPending) 张,等 0xD215 ready 后下载")
        startSonyWiredLoopIfNeeded()
    }

    /// 删除收尾(主线程):以 discoveredItems 为准判定成败——
    /// didRemove 已移除的为成功,仍在的为失败,逐个点名。
    fileprivate func finishDelete(errorText: String?) {
        guard isDeleting else { return }
        deleteTimeoutWorkItem?.cancel()
        deleteTimeoutWorkItem = nil
        let requested = pendingDeleteItems
        pendingDeleteItems = []
        let failed = requested.filter { discoveredItems[$0.id] != nil }
        let deletedCount = requested.count - failed.count
        for item in requested where discoveredItems[item.id] == nil {
            deletedIdentityKeys.insert(item.identityKey)
            tetherKnownKeys.insert(item.identityKey)
            tetherQueue.removeAll { $0.identityKey == item.identityKey }
            thumbnailQueue.removeAll { $0.id == item.id }
            thumbnailLoading.remove(item.id)
            thumbnails[item.id] = nil
            thumbnailFailed.remove(item.id)
            previewImages[item.id] = nil
            previewFiles[item.id] = nil
            wiredLog("已删除机内文件:\(item.name)")
        }
        // 删除后重定已知集:当前全部已见文件都不许被边拍边传误判
        for item in discoveredItems.values {
            tetherKnownKeys.insert(item.identityKey)
        }
        for item in failed {
            wiredLog("删除失败:\(item.name)\(errorText.map { "(\($0))" } ?? "")")
        }
        let summary: String
        if failed.isEmpty {
            summary = "删除完成:已删除 \(deletedCount) 个机内文件"
        } else {
            summary = "删除完成:成功 \(deletedCount) 个,失败 \(failed.count) 个(\(failed.prefix(3).map { $0.name }.joined(separator: "、"))\(failed.count > 3 ? " 等" : ""))"
        }
        isBusy = false
        isDeleting = false
        progress = 1
        progressText = summary
        deleteSummaryText = summary
        stage = restingStage()
        state = restingState()
        flushPendingAddedFiles()
        if let cam = camera, isEnumerating {
            mergeFromDevice(cam, source: "删除结束恢复枚举")
        }
        for item in files.prefix(60) { loadThumbnail(for: item) }
        pumpThumbnailQueue()
        wiredLog(summary)
    }

    private func updateImportProgress(index: Int, total: Int,
                                      fraction: Double = 1, text: String) {
        let overall = total > 0
            ? (Double(index) + min(max(fraction, 0), 1)) / Double(total)
            : 0
        DispatchQueue.main.async { [weak self] in
            self?.progress = overall
            self?.progressText = text
        }
    }

    // MARK: - 单文件下载(continuation 桥接)

    /// 下载一个文件到指定位置;delegate 回调时 resume,且只 resume 一次
    private func downloadFile(_ item: CameraFileItem, to dest: URL,
                              progressLabel: String? = nil) async throws -> URL {
        if ptpMode, let client = ptpClient, let handle = item.handle {
            wiredLog("PTP 下载 \(item.name)(\(item.sizeText))→ \(dest.lastPathComponent)")
            let index = batchIndex ?? 0
            let total = batchCount ?? 1
            // 不再等缩略图收尾(旧版最多干等 3 秒):首片串行
            // 高优先插队,只等正在飞的那一个命令;导入已暂停
            // 新缩略图,首片期间在飞缩略图自然排空,流水线随后
            // 独占通道。索尼原本就不等,行为不变。
            if thumbnailInFlight > 0 {
                wiredLog("[计时] 下载不等待缩略图(在飞 \(thumbnailInFlight) 张,高优先插队)")
            }
            let started = Date()
            let url = try await client.download(
                handle: handle, to: dest, expectedSize: item.sizeBytes) { [weak self] fraction in
                if fraction > 0 {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.importFirstProgressLogged else { return }
                        self.importFirstProgressLogged = true
                        let ms = self.importTapAt.map {
                            Int(Date().timeIntervalSince($0) * 1000)
                        } ?? -1
                        self.wiredLog("[计时] 有线导入首进度:点击后 \(ms)ms(\(item.name))")
                    }
                }
                let percent = Int(min(max(fraction, 0), 1) * 100)
                let elapsed = Date().timeIntervalSince(started)
                let speedText = elapsed > 0.5 && item.sizeBytes > 0
                    ? String(format: " · %.1f MB/s",
                             Double(item.sizeBytes) * fraction / elapsed / 1_048_576)
                    : ""
                if let progressLabel {
                    DispatchQueue.main.async { [weak self] in
                        self?.progress = min(max(fraction, 0), 1)
                        self?.progressText = "\(progressLabel) \(percent)%\(speedText)"
                    }
                } else {
                    self?.updateImportProgress(
                        index: index, total: total, fraction: fraction,
                        text: "正在导入 \(index + 1)/\(total):\(item.name) \(percent)%\(speedText)")
                }
            }
            return url
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: Self.makeError("传输已取消", code: 30))
                    return
                }
                self.beginDownload(item: item, dest: dest, continuation: continuation)
            }
        }
    }

    /// 主线程调用:真正发起 requestDownloadFile
    private func beginDownload(item: CameraFileItem, dest: URL,
                               continuation: CheckedContinuation<URL, Error>) {
        guard downloadContinuation == nil else {
            continuation.resume(throwing: Self.makeError("已有下载进行中,请稍候", code: 31))
            return
        }
        guard let camera else {
            continuation.resume(throwing: Self.makeError("相机未连接", code: 32))
            return
        }
        guard let file = fileObjects[item.id] else {
            continuation.resume(throwing: Self.makeError("找不到文件对象 \(item.name)", code: 33))
            return
        }
        downloadContinuation = continuation
        downloadingItem = item
        expectedURL = dest
        downloadStart = Date()
        downloadLastProgressAt = Date()
        armDownloadWatchdog()
        wiredLog("开始下载 \(item.name)(\(item.sizeText))→ \(dest.lastPathComponent)")

        // 注意:不设置 deleteAfterSuccessfulDownload —— 绝不删相机里的文件
        let options: [ICDownloadOption: Any] = [
            .downloadsDirectoryURL: dest.deletingLastPathComponent(),
            .saveAsFilename: dest.lastPathComponent,
            .overwrite: false
        ]
        camera.requestDownloadFile(
            file,
            options: options,
            downloadDelegate: self,
            didDownloadSelector: #selector(didDownloadFile(_:error:options:contextInfo:)),
            contextInfo: nil
        )
    }

    /// 下载停滞看门狗(主线程):每 15 秒检查,90 秒无任何
    /// 进度回调判失败释放导入队列,防 delegate 永不回调时
    /// isBusy 永久卡死。迟到的完成回调按文件名守卫丢弃。
    private func armDownloadWatchdog() {
        downloadWatchdogWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.downloadingItem != nil else { return }
            let idle = Date().timeIntervalSince(
                self.downloadLastProgressAt ?? Date())
            if idle > 90 {
                self.wiredLog("⚠️ 下载 90 秒无进度(\(self.downloadingItem?.name ?? "")),判失败释放队列,请检查数据线后重试")
                self.failPendingDownload(message: "下载停滞 90 秒无进度,已取消")
            } else {
                self.armDownloadWatchdog()
            }
        }
        downloadWatchdogWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: workItem)
    }

    /// 取出并清空当前下载的 continuation(保证只 resume 一次)
    private func takeDownloadContinuation() -> CheckedContinuation<URL, Error>? {
        let continuation = downloadContinuation
        downloadContinuation = nil
        return continuation
    }

    // MARK: - 内部辅助

    // MARK: - 增量枚举(v4 核心修复)
    //
    // 假设与依据:完整目录回调(deviceDidBecomeReady withCompleteContentCatalog)
    // 只在整卡枚举结束后才来,卡内文件多时可远超 20 秒;但枚举过程中
    // cameraDevice(didAdd:) 会逐批报告新条目,device.mediaFiles/contents
    // 也逐步填充,contentCatalogPercentCompleted 报告进度。
    // 因此:会话一打开就开始每秒轮询合并 + didAdd 即时合并,读到多少
    // 展示多少(>0 即可预览/导入);180 秒窗口到期仍未完整枚举时,
    // 保留已读到的部分列表并转为可用状态,绝不清空、绝不断开会话。

    /// 会话打开后启动增量枚举:立即合并一次,之后每秒轮询,
    /// 180 秒窗口到期走 handleEnumerationWindowExpiry(保留部分列表)。
    private func startEnumeration(on cam: ICCameraDevice) {
        // PTP 直通已接管(尼康直走/缓存直达):系统枚举回调再来
        // 也不重启枚举,防两条路线抢同一会话
        guard !ptpMode else { return }
        cancelEnumeration()
        isEnumerating = true
        enumerationStartedAt = Date()
        let generation = connectionGeneration
        wiredLog("开始增量枚举:didAdd 即时合并 + 每秒轮询 mediaFiles/contents,窗口 \(Int(enumerationWindow)) 秒,读到即可用")
        mergeFromDevice(cam, source: "会话打开后首次合并")
        armZeroFileWatchdog(generation: generation, camera: cam)
        scheduleWiredTetherPoll(delay: 1.0)
        scheduleEnumerationPoll(generation: generation)
        let deadline = DispatchWorkItem { [weak self, weak cam] in
            guard let self, let cam else { return }
            self.handleEnumerationWindowExpiry(generation: generation, camera: cam)
        }
        enumerationDeadlineWorkItem = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + enumerationWindow, execute: deadline)
    }

    private func scheduleEnumerationPoll(generation: Int) {
        enumerationPollWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  generation == self.connectionGeneration,
                  self.isEnumerating, self.sessionIsOpen,
                  let cam = self.camera
            else { return }
            // 导入期间暂停枚举合并,不与下载抢通道;导入结束一次性恢复
            if !self.isImporting {
                self.mergeFromDevice(cam, source: "轮询")
            }
            if self.isEnumerating {
                self.scheduleEnumerationPoll(generation: generation)
            }
        }
        enumerationPollWorkItem = workItem
        // 零文件阶段 0.5 秒快轮询(首批照片尽早出现);
        // 已有文件后 didAdd 为主通道,1 秒轮询足够
        let delay: TimeInterval = enumeratedCount == 0 ? 0.5 : 1.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    /// 零文件看门狗:会话已打开但 10 秒一个文件都没枚举到
    /// (mediaFiles/contents 全空、无 didAdd),说明系统目录枚举没有
    /// 真正启动——自动关会话重开一次(不拔线);重开后仍为零则由
    /// 90 秒窗口到期判失败并给明确指引,不再干等 180 秒。
    /// 索尼 PC远程 USB(非大容量/MTP):系统枚举恒 0 是
    /// 已知常态,快速切 PTP 直通做 SDIO 初始化,不等 10 秒。
    private func isSonyUSBRemote(_ cam: ICCameraDevice) -> Bool {
        let transport = cam.transportType ?? ""
        let inferred = Self.inferredBrand(from: cam.name ?? "")
        let isSony = inferred == .sony
            || (inferred == nil && sessionBrand == .sony)
        return isSony && transport.contains("USB")
            && !transport.contains("MassStorage")
    }

    private func armZeroFileWatchdog(generation: Int, camera cam: ICCameraDevice) {
        zeroFileWatchdogWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self, weak cam] in
            guard let self, let cam,
                  generation == self.connectionGeneration,
                  self.camera === cam, self.sessionIsOpen,
                  self.isEnumerating, self.enumeratedCount == 0,
                  !self.catalogReady else { return }
            self.zeroFileReopenAttempted = true
            let seconds = self.isSonyUSBRemote(cam) ? 3 : 6
            self.wiredLog("⚠️ 会话已打开 \(seconds) 秒仍未枚举到任何文件(mediaFiles/contents=0,目录进度 \(self.catalogPercent >= 0 ? "\(self.catalogPercent)%" : "未知"),capabilities=\(cam.capabilities))")
            self.startPTPFallback(on: cam, reason: "系统目录枚举 \(seconds) 秒零文件")
        }
        zeroFileWatchdogWorkItem = work
        let delay: TimeInterval = isSonyUSBRemote(cam) ? 3 : 6
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelEnumeration() {
        zeroFileWatchdogWorkItem?.cancel()
        zeroFileWatchdogWorkItem = nil
        enumerationPollWorkItem?.cancel()
        enumerationPollWorkItem = nil
        enumerationDeadlineWorkItem?.cancel()
        enumerationDeadlineWorkItem = nil
        isEnumerating = false
        enumerationStartedAt = nil
    }

    /// 180 秒窗口到期仍未收到完整目录回调:
    /// 有已读到的文件 → 保留部分列表,转为就绪可用(不关会话、不清空);
    /// 一个都没读到 → 才按失败处理并走不拔线自动恢复。
    private func handleEnumerationWindowExpiry(generation: Int, camera cam: ICCameraDevice) {
        guard generation == connectionGeneration, camera === cam, isEnumerating else { return }
        enumerationDeadlineWorkItem = nil
        enumerationPollWorkItem?.cancel()
        enumerationPollWorkItem = nil
        isEnumerating = false
        let elapsed = enumerationStartedAt.map { Int(Date().timeIntervalSince($0)) } ?? Int(enumerationWindow)
        if enumeratedCount > 0 {
            enumerationText = "目录枚举未在 \(elapsed) 秒内完成,已保留先读取的 \(enumeratedCount) 张,可正常预览/导入;其余照片可切换日期分组或重新搜索。"
            wiredLog("⚠️ 枚举窗口到期(\(elapsed) 秒,进度 \(catalogPercent >= 0 ? "\(catalogPercent)%" : "未知")):保留已读取 \(enumeratedCount) 张,不清空不断开")
            if !isBusy {
                stage = .ready
                state = .connected
            }
        } else {
            let brandTip = (sessionBrand ?? brand) == .sony
                ? "索尼请确认 USB 连接模式为 PC远程/远程拍摄(或影像传输/MTP);" 
                : "请确认相机 USB 连接模式、换一根数据线或重启相机;"
            let message = "会话已打开,但 \(elapsed) 秒内没有读到任何文件。\(brandTip)相机保持开机、确认卡内有照片;仍不行请换线/拔插数据线。"
            wiredLog("⚠️ \(message) 正在自动恢复(无需拔线)…")
            teardownCamera(closeSession: true, clearName: false)
            stage = .failed(message)
            state = .failed(message)
            scheduleBrowsingRestart(delay: 1.0, preserveFailure: true, reason: "枚举无结果自动恢复")
        }
    }

    /// 从 device.mediaFiles(扁平)与 device.contents(文件夹树)合并新文件。
    /// 主线程调用。只增不减(删除走 didRemove),重复合并靠 id 去重。
    private func mergeFromDevice(_ device: ICCameraDevice, source: String) {
        if ptpMode { return }
        let media = device.mediaFiles ?? []
        // mediaFiles 数量没变就不全量重扫(旧版每条 didAdd 都扫一遍
        // 数千文件并重排发布,是网格跑马灯与卡顿的根源)
        if !media.isEmpty, media.count == lastMergedMediaCount,
           source == "轮询" || source == "didAdd" {
            updateEnumerationUI()
            return
        }
        if !media.isEmpty { lastMergedMediaCount = media.count }
        var found: [ICCameraFile] = []
        for case let file as ICCameraFile in media {
            found.append(file)
        }
        var contentsCount = 0
        if found.isEmpty, let contents = device.contents {
            contentsCount = contents.count
            // 根条目数未变且已有文件:整树递归纯浪费,跳过
            // (新文件经 didAdd 即时合并,不靠轮询扫树)
            let skipTree = enumeratedCount > 0
                && contentsCount == lastMergedContentsCount
                && (source == "轮询" || source == "边拍轮询")
            if !skipTree {
                lastMergedContentsCount = contentsCount
                collectFiles(from: contents, into: &found, depth: 0)
            }
        }
        let percent = device.contentCatalogPercentCompleted
        if percent >= 0 { catalogPercent = min(percent, 100) }
        if enumeratedCount == 0, media.isEmpty,
           Date().timeIntervalSince(lastZeroFileLogAt) > 10 {
            lastZeroFileLogAt = Date()
            let elapsed = enumerationStartedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
            wiredLog("枚举等待中:\(elapsed) 秒,mediaFiles=0 contents根=\(contentsCount) 目录进度=\(catalogPercent >= 0 ? "\(catalogPercent)%" : "未知") isBusy=\(isBusy) isImporting=\(isImporting) isDeleting=\(isDeleting)")
        }
        let added = mergeFiles(found)
        // 首批立即发布(早出图),后续走 0.6 秒去抖防网格跳动
        if added > 0 { schedulePublish(immediate: lastPublishAt == .distantPast) }
        if added > 0 || enumeratedCount != lastLoggedEnumeratedCount {
            lastLoggedEnumeratedCount = enumeratedCount
            let elapsed = enumerationStartedAt.map { String(format: "%.1f", Date().timeIntervalSince($0)) } ?? "-"
            wiredLog("枚举合并(\(source)):mediaFiles=\(media.count) contents根=\(contentsCount) 新增=\(added) 累计已读取=\(enumeratedCount) 分组匹配=\(matchedCount) 目录进度=\(catalogPercent >= 0 ? "\(catalogPercent)%" : "未知") 已用时=\(elapsed)秒")
        }
        updateEnumerationUI()
    }

    /// 递归展开文件夹树(contents 兜底,mediaFiles 为空时用)
    private func collectFiles(from items: [ICCameraItem], into found: inout [ICCameraFile], depth: Int) {
        guard depth <= 6 else { return }
        for item in items {
            if let file = item as? ICCameraFile {
                found.append(file)
            } else if let folder = item as? ICCameraFolder, let children = folder.contents {
                collectFiles(from: children, into: &found, depth: depth + 1)
            }
        }
    }

    /// 合并一批 ICCameraFile 到已发现集合,返回新增数。主线程调用。
    @discardableResult
    private func mergeFiles(_ newFiles: [ICCameraFile]) -> Int {
        var added = 0
        for file in newFiles {
            let id = Self.fileID(for: file)
            // 增量快路径:已发现且对象未变直接跳过,不重建模型
            if discoveredItems[id] != nil, fileObjects[id] === file {
                continue
            }
            if discoveredItems[id] == nil {
                discoveredItems[id] = CameraFileItem(
                    id: id,
                    name: file.name ?? "未知文件",
                    sizeBytes: Int64(file.fileSize),
                    date: file.creationDate ?? file.modificationDate,
                    handle: nil)
                added += 1
            }
            fileObjects[id] = file
        }
        if added > 0 {
            enumeratedCount = discoveredItems.count
            schedulePublish()
        }
        return added
    }

    /// 发布去抖:枚举高频合并时最多每 0.6 秒发布一次到 UI,
    /// 网格不逐批重排跳动;枚举完成/切换分组时立即发布。
    private func schedulePublish(immediate: Bool = false) {
        publishWorkItem?.cancel()
        publishWorkItem = nil
        let elapsed = Date().timeIntervalSince(lastPublishAt)
        if immediate || elapsed > 0.6 {
            publishDiscoveredFiles()
            return
        }
        let workItem = DispatchWorkItem { [weak self] in
            self?.publishWorkItem = nil
            self?.publishDiscoveredFiles()
        }
        publishWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + (0.6 - elapsed), execute: workItem)
    }

    /// 按日期分组(最近/其次/全部)过滤 + 最新在前发布到 UI。主线程调用。
    /// 排序键确定性(日期→文件名→id):已有格子相对次序永不互换,
    /// 新文件只插入其应有位置;不截断(网格分页渲染)。
    /// 枚举中即按分组过滤:「最近」一组先出现,不必等全卡枚举完。
    private func publishDiscoveredFiles() {
        lastPublishAt = Date()
        let sorted = discoveredItems.values.sorted { a, b in
            let dateA = a.date ?? .distantPast
            let dateB = b.date ?? .distantPast
            if dateA != dateB { return dateA > dateB }
            if a.name != b.name { return a.name > b.name }
            return a.id < b.id
        }
        let matched = CameraDateGrouping.filtered(sorted, range: dateRange)
        matchedCount = matched.count
        files = matched
        checkTether()
    }

    /// didAdd 攒批:回调只入缓冲,0.4 秒后一次性合并+发布+打一条汇总日志。
    private func bufferAddedFiles(_ newFiles: [ICCameraFile]) {
        if ptpMode { return }
        pendingAddedFiles.append(contentsOf: newFiles)
        guard pendingFlushWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.pendingFlushWorkItem = nil
            self?.flushPendingAddedFiles()
        }
        pendingFlushWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: workItem)
    }

    private func flushPendingAddedFiles() {
        guard !pendingAddedFiles.isEmpty else { return }
        // 导入/删除中继续攒批;必须重新排队而不是直接返回——
        // 旧写法返回后 pendingFlushWorkItem 已置空,再没人触发 flush,
        // didAdd 攒批的文件会永远躺在缓冲里不发布。
        if isImporting || isDeleting {
            if pendingFlushWorkItem == nil {
                let workItem = DispatchWorkItem { [weak self] in
                    self?.pendingFlushWorkItem = nil
                    self?.flushPendingAddedFiles()
                }
                pendingFlushWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
            }
            return
        }
        let batch = pendingAddedFiles
        pendingAddedFiles = []
        let added = mergeFiles(batch)
        if added > 0 { schedulePublish(immediate: lastPublishAt == .distantPast) }
        if added > 0 {
            wiredLog("didAdd 合并新增 \(added) 张,累计已读取 \(enumeratedCount) 张,「\(dateRange.label)」匹配 \(matchedCount) 张")
        }
        updateEnumerationUI()
    }

    /// 枚举中的阶段/进度文案:已读取计数持续增长,>0 即可用
    private func updateEnumerationUI() {
        guard sessionIsOpen, !isBusy else { return }
        if isEnumerating {
            stage = .listing(done: enumeratedCount, total: 0)
            state = .connected
            let percentText = catalogPercent >= 0 ? "(目录枚举 \(catalogPercent)%)" : ""
            enumerationText = enumeratedCount > 0
                ? "已读取 \(enumeratedCount) 张…\(percentText)「\(dateRange.label)」匹配 \(matchedCount) 张,可先预览/导入\(ptpMode ? "(PTP 直通模式)" : "")"
                : (ptpMode ? "PTP 直通模式读取中…" : "正在读取文件列表…\(percentText)")
        } else if catalogReady || enumeratedCount > 0 {
            stage = .ready
            state = .connected
        }
    }

    /// didRemove:从已发现集合移除(相机端文件被删/卡被拔时),不清空其余
    private func removeDiscovered(items: [ICCameraItem]) {
        var removed = 0
        for case let file as ICCameraFile in items {
            let id = Self.fileID(for: file)
            if discoveredItems.removeValue(forKey: id) != nil { removed += 1 }
            fileObjects.removeValue(forKey: id)
        }
        if removed > 0 {
            enumeratedCount = discoveredItems.count
            publishDiscoveredFiles()
            wiredLog("didRemove 移除 \(removed) 个,剩余已读取 \(enumeratedCount) 张")
        }
    }

    /// 展示 id:文件名+大小+拍摄时间,避免双卡/多文件夹同名同大小文件互相覆盖
    /// (去重台账仍用 CameraFileItem.dedupeKey 的文件名+大小,不受影响)
    private static func fileID(for file: ICCameraFile) -> String {
        let date = file.creationDate ?? file.modificationDate
        let stamp = date.map { Int($0.timeIntervalSince1970) } ?? 0
        return "\(file.name ?? "未知文件")|\(Int64(file.fileSize))|\(stamp)"
    }

    private static func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber
        else { return -1 }
        return size.int64Value
    }

    private static func makeError(_ message: String, code: Int) -> NSError {
        NSError(domain: "ZTransfer.Wired", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}

// MARK: - ICDeviceBrowserDelegate(发现/移除设备)

extension WiredCameraManager: ICDeviceBrowserDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        wiredLog("didAdd 发现设备:\(device.name ?? "未知") 类型=\(device.type) 传输=\(device.transportType ?? "?") moreComing=\(moreComing)")
        guard let cam = device as? ICCameraDevice else {
            wiredLog("该设备不是相机,忽略")
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if cam === self.camera {
                if self.sessionIsOpen, self.catalogReady || self.isEnumerating || self.enumeratedCount > 0 {
                    self.wiredLog("didAdd 重复报告当前相机(已读取 \(self.enumeratedCount) 张),忽略,不打断枚举/已读列表")
                } else if self.stage == .openingSession, self.sessionTimeoutWorkItem != nil {
                    self.wiredLog("didAdd 重复报告正在打开会话的相机,忽略(超时计时中)")
                } else {
                    self.reopenSession(on: cam, reason: "didAdd 重新报告相机")
                }
                return
            }
            if self.camera != nil {
                if self.isBusy || self.stage == .transferring {
                    // 传输中绝不拆除当前会话接新设备(防导入中断);
                    // 传完后手动重新搜索即可切换
                    self.wiredLog("didAdd 发现另一台相机,但传输进行中,忽略(传完后点重新搜索切换)")
                    return
                }
                self.wiredLog("didAdd 发现新相机,先拆除旧相机连接")
                self.teardownCamera(closeSession: true, clearName: true)
            }
            self.autoOpenRetryAttempted = false
            // 自动恢复的延迟重启若还在排队,相机已出现就取消它
            self.restartWorkItem?.cancel()
            self.restartWorkItem = nil
            self.restartGeneration += 1
            self.camera = cam
            cam.delegate = self
            self.zeroFileReopenAttempted = false
            self.sessionGeneration += 1
            self.stoppedWhileReady = false
            self.clearCameraLists()
            let name = cam.name ?? "相机"
            self.cameraName = name
            let actual = Self.inferredBrand(from: name) ?? self.brand
            self.sessionBrand = actual
            self.brand = actual
            self.loadPendingTetherKeys(for: actual)
            if self.tetherEnabled, self.tetherBrand != actual {
                self.tetherEnabled = false
                self.tetherStatusText = ""
                self.wiredLog("边拍开关属于\(self.tetherBrand.displayName),实际机身\(actual.displayName),已关闭边拍,不跨品牌激活")
            }
            self.cameraModelText = WirelessCameraManager.displayModelName(name, brand: actual)
            self.progress = 0
            self.progressText = ""
            self.beginOpenSession(on: cam, reason: "didAdd")
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        wiredLog("didRemove 设备移除:\(device.name ?? "未知") moreGoing=\(moreGoing)")
        handleDeviceRemoved(device, source: "浏览器 didRemove")
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, deviceDidChangeName device: ICDevice) {
        wiredLog("deviceDidChangeName 设备改名:\(device.name ?? "未知")")
        DispatchQueue.main.async { [weak self] in
            guard let self, device === self.camera, let name = device.name else { return }
            self.cameraName = name
            if let actual = Self.inferredBrand(from: name) {
                self.sessionBrand = actual
                self.brand = actual
            }
            self.cameraModelText = WirelessCameraManager.displayModelName(
                name, brand: self.sessionBrand ?? self.brand)
        }
    }

    /// 设备移除统一处理(浏览器 didRemove 与 ICDeviceDelegate didRemove 共用,幂等):
    /// 清干净所有状态,下一次搜索从零开始;浏览器还在跑则回到「搜索中」等重插。
    private func handleDeviceRemoved(_ device: ICDevice, source: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard device === self.camera else {
                self.wiredLog("\(source):不是当前相机(或已拆除),忽略")
                return
            }
            self.wiredLog("\(source):当前相机已移除,清除全部连接状态")
            self.teardownCamera(closeSession: false, clearName: true,
                                downloadFailureMessage: "相机已断开连接")
            self.stoppedWhileReady = false
            self.progress = 0
            self.progressText = ""
            if self.isBrowsing {
                self.stage = .searching
                self.state = .searching
            } else if !self.userStoppedBrowsing {
                // 浏览器不在跑(异常停止)但用户没手动停:自动
                // 恢复浏览,保证下次插线仍能自动连接
                self.wiredLog("相机移除后自动恢复浏览,等待下次插线自动连接")
                self.startBrowsingInternal(preserveFailure: false)
            } else {
                self.stage = .idle
                self.state = .idle
            }
        }
    }
}

// MARK: - ICCameraDeviceDelegate(会话/内容枚举)

extension WiredCameraManager: ICCameraDeviceDelegate {

    // ICDeviceDelegate 必需方法
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        wiredLog("didOpenSessionWithError:\(error?.localizedDescription ?? "成功")")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard device === self.camera else {
                self.wiredLog("打开会话回调来自旧设备,忽略")
                return
            }
            if let error {
                self.cancelSessionTimeout()
                self.cancelEnumeration()
                self.sessionGeneration += 1
                self.sessionIsOpen = false
                self.catalogReady = false
                self.clearCameraLists()
                let message = "打开会话失败:\(error.localizedDescription)。请关闭相机 Wi-Fi/断开无线连接后再试有线;相机保持开机;仍不行请换线/拔插数据线,或点重新搜索。"
                self.stage = .failed(message)
                self.state = .failed(message)
                self.wiredLog("⚠️ \(message)(保留相机对象,点搜索/重新搜索可重试)")
                // 自动重试一次(插线瞬间相机未就绪常见);仍失败
                // 保留失败提示等手动,不死循环撞相机
                if !self.autoOpenRetryAttempted, self.isBrowsing,
                   !self.userStoppedBrowsing, let cam = self.camera {
                    self.autoOpenRetryAttempted = true
                    self.wiredLog("2 秒后自动重试打开会话一次…")
                    let generation = self.connectionGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak cam] in
                        guard let self, let cam,
                              generation == self.connectionGeneration,
                              self.camera === cam, !self.sessionIsOpen,
                              !self.userStoppedBrowsing else { return }
                        self.reopenSession(on: cam, reason: "打开会话失败自动重试")
                    }
                }
            } else if self.catalogReady {
                self.wiredLog("会话打开回调重复到达且目录已就绪,忽略")
            } else {
                // v4:会话一打开就开始增量枚举,不等完整目录回调;
                // 取消打开会话超时,枚举走 180 秒窗口(到期保留部分列表)
                self.cancelSessionTimeout()
                self.sessionIsOpen = true
                self.state = .connected
                self.stage = .listing(done: self.enumeratedCount, total: 0)
                if let cam = self.camera, self.shouldGoPTPDirectly(on: cam) {
                    let why = self.isNikonWired(cam)
                        ? "尼康有线直走 PTP(跳过从未成功的系统目录枚举)"
                        : "上次 PTP 路线成功,直达 PTP(路线缓存)"
                    self.wiredLog("会话已打开,\(why)…")
                    self.startPTPFallback(on: cam, reason: why)
                } else {
                    self.wiredLog("会话已打开,开始增量读取文件列表(不等完整目录)…")
                    if let cam = self.camera {
                        self.startEnumeration(on: cam)
                    }
                }
            }
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        wiredLog("didCloseSessionWithError:\(error?.localizedDescription ?? "无错误")")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard device === self.camera else {
                // 我们主动拆除/重开时先摘了引用,这类回调到这里被忽略
                self.wiredLog("关闭会话回调来自旧设备(主动拆除/重开),忽略")
                return
            }
            let wasOpen = self.sessionIsOpen || self.catalogReady
            self.cancelSessionTimeout()
            self.cancelEnumeration()
            self.sessionGeneration += 1
            self.sessionIsOpen = false
            self.catalogReady = false
            self.clearCameraLists()
            self.progress = 0
            self.progressText = ""
            if self.isBusy {
                self.failPendingDownload(message: "相机连接已断开")
                self.camera = nil
                self.stage = self.isBrowsing ? .searching : .idle
                self.state = self.isBrowsing ? .searching : .idle
                self.wiredLog("⚠️ 传输中会话意外关闭,已清状态")
            } else if wasOpen, self.isBrowsing, let cam = self.camera {
                // 就绪后会话意外关闭:回到搜索中并自动重开,不卡在 ready
                self.stage = .searching
                self.state = .searching
                self.wiredLog("⚠️ 会话意外关闭,回到搜索中,1 秒后尝试重新打开会话…")
                self.connectionGeneration += 1
                let generation = self.connectionGeneration
                self.reopenWorkItem?.cancel()
                let workItem = DispatchWorkItem { [weak self, weak cam] in
                    guard let self, let cam,
                          generation == self.connectionGeneration,
                          self.camera === cam
                    else { return }
                    self.reopenWorkItem = nil
                    self.beginOpenSession(on: cam, reason: "会话意外关闭后自动重开")
                }
                self.reopenWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
            } else if self.stage == .openingSession {
                let message = "会话在打开过程中被关闭。请关闭相机 Wi-Fi/断开无线连接后再试有线;相机保持开机;仍不行请换线/拔插数据线,或点重新搜索。"
                self.stage = .failed(message)
                self.state = .failed(message)
                self.wiredLog("⚠️ \(message)(保留相机对象供重试)")
            } else if self.isFailedStage {
                self.wiredLog("会话关闭(当前为失败状态,保留失败提示;保留相机对象供重试)")
            } else {
                self.stage = self.isBrowsing ? .searching : .idle
                self.state = self.isBrowsing ? .searching : .idle
                self.wiredLog("会话已关闭,状态回到\(self.isBrowsing ? "搜索中" : "未连接")")
            }
        }
    }

    func didRemove(_ device: ICDevice) {
        wiredLog("didRemove(ICDeviceDelegate):\(device.name ?? "未知")")
        handleDeviceRemoved(device, source: "ICDeviceDelegate didRemove")
    }

    func deviceDidBecomeReady(_ device: ICDevice) {
        wiredLog("deviceDidBecomeReady:\(device.name ?? "未知")(设备就绪,增量合并中)")
        DispatchQueue.main.async { [weak self] in
            guard let self, device === self.camera,
                  let cam = device as? ICCameraDevice else { return }
            if self.sessionIsOpen, !self.catalogReady, !self.isEnumerating {
                self.startEnumeration(on: cam)
            } else {
                self.mergeFromDevice(cam, source: "deviceDidBecomeReady")
            }
        }
    }

    func device(_ device: ICDevice, didEncounterError error: Error?) {
        wiredLog("didEncounterError:\(error?.localizedDescription ?? "未知错误")")
    }

    // ICCameraDeviceDelegate 必需方法
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        wiredLog("deviceDidBecomeReady(withCompleteContentCatalog):内容目录枚举完成,相机就绪")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard device === self.camera else {
                self.wiredLog("内容目录回调来自旧设备,忽略")
                return
            }
            // PTP 直通已接管:系统目录回调(迟到/零文件)一律忽略,
            // 不覆盖 PTP 列表与状态
            if self.ptpMode {
                self.wiredLog("PTP 直通模式中,忽略系统完整目录回调")
                return
            }
            // 尼康目录回调先于开会话回调到达时同样直走 PTP,
            // 不进零文件重枚举循环
            if self.isNikonWired(device) {
                self.cancelSessionTimeout()
                self.sessionIsOpen = true
                self.state = .connected
                self.startPTPFallback(
                    on: device,
                    reason: "尼康有线直走 PTP(跳过从未成功的系统目录枚举)")
                return
            }
            self.cancelSessionTimeout()
            self.cancelEnumeration()
            self.sessionIsOpen = true
            self.catalogReady = true
            self.catalogPercent = 100
            self.stoppedWhileReady = false
            if let name = device.name {
                self.cameraName = name
                if let actual = Self.inferredBrand(from: name) {
                    self.sessionBrand = actual
                    self.brand = actual
                }
                self.cameraModelText = WirelessCameraManager.displayModelName(
                    name, brand: self.sessionBrand ?? self.brand)
            }
            self.mergeFromDevice(device, source: "完整目录回调")
            // 1.25:重连时完整目录回调可能先于会话/枚举到达且 mediaFiles=0,
            // 旧版直接报完成 0 张且不再恢复。零文件不算就绪:重新枚举,
            // 两次仍零则切 PTP 直通读卡。
            if self.enumeratedCount == 0, !self.ptpMode {
                self.zeroCatalogRecoveryAttempts += 1
                self.catalogReady = false
                // 索尼 PC远程完整目录 0 文件是常态,立即切
                // PTP 直通做 SDIO 初始化,不再重新枚举干等
                if self.isSonyUSBRemote(device) {
                    self.zeroCatalogRecoveryAttempts = 0
                    self.wiredLog("索尼 PC远程系统枚举 0 文件(常态),立即切 PTP 直通 SDIO 初始化")
                    self.startPTPFallback(on: device, reason: "索尼 PC远程枚举零文件")
                    return
                }
                // 通用兜底(1.28):完整目录已结束却 0 文件,再枚举
                // 只是重复等待;任何品牌/型号立即切 PTP 直通确认
                // (空卡 PTP 扫描同样报 0,不误判)
                self.zeroCatalogRecoveryAttempts = 0
                self.wiredLog("完整目录回调 0 文件,立即切 PTP 直通(通用兜底)")
                self.startPTPFallback(on: device, reason: "完整目录回调零文件")
                return
            }
            self.zeroCatalogRecoveryAttempts = 0
            self.rememberWiredRoute("system", for: device)
            self.schedulePublish(immediate: true)
            self.scheduleWiredTetherPoll(delay: 0.5)
            self.schedulePTPTetherPoll()
            self.enumerationText = "目录枚举完成:共读取 \(self.enumeratedCount) 张,「\(self.dateRange.label)」匹配 \(self.matchedCount) 张"
            self.wiredLog(self.enumerationText)
            if let first = self.files.first {
                self.wiredLog("最新文件:\(first.name) \(first.sizeText) \(first.dateText)")
            }
            if !self.isBusy {
                self.state = .connected
                self.stage = .ready
            }
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        // 不逐条打日志(一次枚举可达近两千条,会刷满日志并拖慢主线程);
        // 只攒批,flush 时打一条汇总
        DispatchQueue.main.async { [weak self] in
            guard let self, camera === self.camera else { return }
            var found: [ICCameraFile] = []
            self.collectFiles(from: items, into: &found, depth: 0)
            self.bufferAddedFiles(found)
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd item: ICCameraItem) {
        DispatchQueue.main.async { [weak self] in
            guard let self, camera === self.camera else { return }
            var found: [ICCameraFile] = []
            self.collectFiles(from: [item], into: &found, depth: 0)
            self.bufferAddedFiles(found)
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didRemove item: ICCameraItem) {
        wiredLog("cameraDevice didRemove item:\(item.name ?? "未知")")
        DispatchQueue.main.async { [weak self] in
            guard let self, camera === self.camera else { return }
            self.removeDiscovered(items: [item])
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        wiredLog("cameraDevice didRemove items:\(items.count) 个条目")
        DispatchQueue.main.async { [weak self] in
            guard let self, camera === self.camera else { return }
            self.removeDiscovered(items: items)
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didCompleteDeleteFilesWithError error: Error?) {
        wiredLog("didCompleteDeleteFilesWithError:\(error?.localizedDescription ?? "无错误")")
        DispatchQueue.main.async { [weak self] in
            guard let self, camera === self.camera else { return }
            // didRemove 可能稍晚于完成回调:短暂等待再按列表判定成败
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.finishDelete(errorText: error?.localizedDescription)
            }
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {
        wiredLog("didRenameItems:\(items.count) 个条目被重命名")
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {
        wiredLog("didReceiveMetadata:\(item.name ?? "未知")\(error.map { " 错误:\($0.localizedDescription)" } ?? "")(本 App 不请求元数据)")
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {
        // 若系统主动推送缩略图,按 文件名|大小 匹配缓存。
        // 成功推送可能很多,不逐条打日志免得刷屏;失败才记录。
        if let error {
            wiredLog("didReceiveThumbnail 失败:\(item.name ?? "未知"):\(error.localizedDescription)")
        }
        guard let thumbnail, error == nil,
              let file = item as? ICCameraFile,
              let name = file.name
        else { return }
        let id = Self.fileID(for: file)
        DispatchQueue.main.async { [weak self] in
            guard let self, camera === self.camera,
                  self.fileObjects[id] != nil, self.thumbnails[id] == nil
            else { return }
            self.storeThumbnail(UIImage(cgImage: thumbnail), for: id)
            self.thumbnailLoading.remove(id)
            self.thumbnailFailed.remove(id)
        }
    }

    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {
        wiredLog("cameraDeviceDidChangeCapability:capabilities=\(camera.capabilities)")
    }

    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        wiredLog("cameraDeviceDidEnableAccessRestriction:访问受限(设备锁定?)请解锁 iPhone/iPad 后重试")
    }

    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        wiredLog("cameraDeviceDidRemoveAccessRestriction:访问限制已解除")
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
        // PTP 事件容器:长度(4)+类型(2)+事件码(2)+事务(4)+参数…
        // 1.26 索尼事件:0xC206 CapturedEvent/0xC201 ObjectAdded/
        // 带内存句柄的 0xC202 登记待传;0xC203 DevicePropChanged
        // 与 0xC20D ContentsTransferEvent 高频,只唤醒轮询并
        // 节流日志(旧版逐条打日志且完全忽略索尼事件码,拍后
        // 无任何下载尝试)。标准 0x4002/0x400D/0x4006 不变。
        guard eventData.count >= 8 else { return }
        let code = UInt16(eventData[6]) | (UInt16(eventData[7]) << 8)
        var param: UInt32?
        if eventData.count >= 16 {
            param = UInt32(eventData[12])
                | (UInt32(eventData[13]) << 8)
                | (UInt32(eventData[14]) << 16)
                | (UInt32(eventData[15]) << 24)
        }
        let hex = eventData.map { String(format: "%02X", $0) }.joined(separator: " ")
        DispatchQueue.main.async { [weak self] in
            guard let self, camera === self.camera else { return }
            // 同码同参数 10 秒节流汇总,防 0xC203 刷满日志
            let key = "\(code)|\(param ?? 0)"
            if key == self.eventLogLastKey,
               Date().timeIntervalSince(self.eventLogLastAt) < 10 {
                self.eventLogSuppressed += 1
            } else {
                if self.eventLogSuppressed > 0 {
                    self.wiredLog("didReceivePTPEvent 同类事件此前已节流 \(self.eventLogSuppressed) 条")
                    self.eventLogSuppressed = 0
                }
                self.eventLogLastKey = key
                self.eventLogLastAt = Date()
                self.wiredLog("didReceivePTPEvent:\(hex)")
            }
            let isSony = self.sessionBrand == .sony
                && (self.ptpClient?.sonySDIOEnabled ?? false)
            if isSony, self.ptpMode {
                switch code {
                case 0xC206:
                    self.sonyWiredCaptureEvent(code: code, handle: nil)
                case 0xC201:
                    self.sonyWiredCaptureEvent(
                        code: code, handle: param ?? 0xFFFFC001)
                case 0xC202:
                    if let param, param >= 0xFFFFC000 {
                        self.sonyWiredCaptureEvent(code: code, handle: param)
                    } else {
                        self.startSonyWiredLoopIfNeeded()
                    }
                case 0xC203, 0xC20D, 0x4006:
                    // 属性/内容传输变化:提前存储差分,循环内
                    // D215 轮询自然跟上,不登记待传防误判拍摄
                    if self.tetherEnabled, self.sonyCapturedPending > 0 {
                        self.sonyLastContentsCheckAt = Date().addingTimeInterval(-3)
                    }
                    self.startSonyWiredLoopIfNeeded()
                default:
                    break
                }
                return
            }
            guard code == 0x4002 || code == 0x400D || code == 0x4006,
                  self.tetherEnabled else { return }
            self.wiredLog("PTP 事件 0x\(String(format: "%04X", code)):触发边拍差分检查")
            if self.ptpMode {
                // 尼康 ObjectAdded 参数即新句柄:直读信息入队,
                // 不再等 1.5 秒轮询+差分扫描。无句柄/直读失败
                // 才立即差分轮询兜底。
                if code == 0x4002, let param, param != 0,
                   let client = self.ptpClient,
                   !client.sonySDIOEnabled {
                    self.tetherDirectObject(handle: param, client: client)
                } else {
                    self.schedulePTPTetherPoll(delay: 0.05)
                }
            } else {
                self.scheduleWiredTetherPoll(delay: 0.3)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self, self.tetherEnabled, !self.ptpMode,
                          self.sessionIsOpen, let cam = self.camera else { return }
                    self.mergeFromDevice(cam, source: "边拍事件复查")
                    self.publishDiscoveredFiles()
                }
            }
        }
    }
}

// MARK: - ICCameraDeviceDownloadDelegate(下载进度/完成)

extension WiredCameraManager: ICCameraDeviceDownloadDelegate {

    func didReceiveDownloadProgress(for file: ICCameraFile, downloadedBytes: off_t, maxBytes: off_t) {
        if downloadedBytes > 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.importFirstProgressLogged else { return }
                self.importFirstProgressLogged = true
                let ms = self.importTapAt.map {
                    Int(Date().timeIntervalSince($0) * 1000)
                } ?? -1
                self.wiredLog("[计时] 有线导入首进度(系统下载):点击后 \(ms)ms")
            }
        }
        // 节流发布:回调可高频到达,最多每 0.15 秒刷一次 UI;
        // 停滞看门狗时间戳每次都更新
        progressPublishLock.lock()
        let now = Date()
        let shouldPublish = now.timeIntervalSince(lastProgressPublishAt) >= 0.15
            || (maxBytes > 0 && downloadedBytes >= maxBytes)
        if shouldPublish { lastProgressPublishAt = now }
        let stampDue = now.timeIntervalSince(lastProgressStampAt) >= 5
        if stampDue { lastProgressStampAt = now }
        progressPublishLock.unlock()
        if stampDue {
            DispatchQueue.main.async { [weak self] in
                self?.downloadLastProgressAt = Date()
            }
        }
        guard shouldPublish else { return }
        let fraction = maxBytes > 0 ? Double(downloadedBytes) / Double(maxBytes) : 0
        let elapsed = downloadStart.map { Date().timeIntervalSince($0) } ?? 0
        let speed = elapsed > 0.2 ? Double(downloadedBytes) / 1_000_000.0 / elapsed : 0
        let itemName = downloadingItem?.name ?? file.name ?? ""
        let batchIndex = self.batchIndex
        let batchCount = self.batchCount
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let sizeText = String(
                format: "%.1f / %.1f MB · %.1f MB/s",
                Double(downloadedBytes) / 1_000_000.0,
                Double(maxBytes) / 1_000_000.0,
                speed)
            if let batchIndex, let batchCount, batchCount > 0 {
                self.progress = (Double(batchIndex) + min(max(fraction, 0), 1)) / Double(batchCount)
                self.progressText = "正在导入 \(batchIndex + 1)/\(batchCount):\(itemName) · \(sizeText)"
            } else {
                self.progress = fraction
                self.progressText = "已下载 \(itemName) \(sizeText)"
            }
        }
    }

    @objc func didDownloadFile(_ file: ICCameraFile, error: Error?, options: [String: Any], contextInfo: UnsafeMutableRawPointer?) {
        // delegate 线程不确定:整体跳主线程再取 continuation,
        // 与 failPendingDownload(主线程)串行,防 double-resume 崩溃
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.didDownloadFile(file, error: error, options: options,
                                      contextInfo: contextInfo)
            }
            return
        }
        // 迟到回调守卫:文件名与当前下载不符(看门狗已判失败后
        // 相机才回报)直接丢弃,绝不 resume 下一个文件的等待者
        if let current = downloadingItem, let name = file.name,
           name.lowercased() != current.name.lowercased() {
            wiredLog("忽略迟到/不匹配的下载完成回调:\(name)(当前 \(current.name))")
            return
        }
        downloadWatchdogWorkItem?.cancel()
        downloadWatchdogWorkItem = nil
        downloadLastProgressAt = nil
        let continuation = takeDownloadContinuation()
        let dest = expectedURL
        let item = downloadingItem
        downloadingItem = nil
        expectedURL = nil
        downloadStart = nil

        if let error {
            wiredLog("下载失败 \(item?.name ?? file.name ?? "未知"):\(error.localizedDescription)")
            if let dest {
                try? FileManager.default.removeItem(at: dest)
            }
            continuation?.resume(throwing: error)
            return
        }
        guard let dest, FileManager.default.fileExists(atPath: dest.path) else {
            let failure = Self.makeError("下载完成但找不到落盘文件", code: 35)
            wiredLog("\(failure.localizedDescription):\(item?.name ?? file.name ?? "未知")")
            continuation?.resume(throwing: failure)
            return
        }
        wiredLog("下载完成:\(item?.name ?? file.name ?? "未知") → \(dest.path)")
        continuation?.resume(returning: dest)
    }
}
