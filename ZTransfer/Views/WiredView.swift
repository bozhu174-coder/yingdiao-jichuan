import SwiftUI
import UIKit
import Combine

/// 照片页:有线/无线双来源,按拍摄日分组的缩略图网格 + 预览 + 批量导入。
/// v5:日期只有「最近 / 其次 / 全部」三组;扫描/枚举中即可选择导入;
/// 单击选择、双击大图;底部导入栏常驻;已导入过的再次导入先弹窗确认。
struct PhotosView: View {
    /// 边拍边传独立页(v5.6):入口在侧栏「连接/照片/云创」下方,
    /// 开关集成到顶部紧凑栏;普通照片页不再被边拍边传栏占空间。
    var isTetherPage: Bool = false
    @EnvironmentObject private var wired: WiredCameraManager
    @EnvironmentObject private var wireless: WirelessCameraManager
    @EnvironmentObject private var tetherStore: TetherStore
    @EnvironmentObject private var logStore: LogStore
    /// FTP 边拍边传服务端(单例:切页不中断监听)
    @ObservedObject private var ftpServer = FTPTetherServer.shared
    @State private var ftpGuideExpanded = false
    @State private var ftpCopied = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// 手机判定:竖屏横向 compact;横屏纵向 compact(Plus/Max 横屏
    /// 横向是 regular,只看横向会把横屏手机当 iPad)。iPad 全屏
    /// 双 regular,以下手机分支一律不触发,平板布局不变。
    private var isPhone: Bool {
        sizeClass == .compact || verticalSizeClass == .compact
    }
    private var isPhoneLandscape: Bool { verticalSizeClass == .compact }
    private var isPhonePortrait: Bool {
        sizeClass == .compact && verticalSizeClass != .compact
    }
    @State private var brand: CameraBrand = .persisted
    @AppStorage("dateRangeFilter") private var dateRangeRaw: String = DateRangeFilter.recent.rawValue
    @AppStorage("cameraHostNikon") private var nikonHost: String = "192.168.1.1"
    @AppStorage("cameraHostSony") private var sonyHost: String = "192.168.122.1"
    @State private var source: String = "有线"
    @State private var wiredSelection: Set<String> = []
    @State private var wirelessSelection: Set<String> = []
    @State private var keepOriginals = true
    @State private var pendingReimport: ReimportRequest?
    @State private var pendingDelete: DeleteRequest?
    @State private var pendingDeleteFinal: DeleteRequest?
    // 1.16:开关持久化,页面重建/重启后保持上次状态,
    // 与有线/无线管理器共用同一份,不用每次关开一次
    @State private var tetherOn: Bool =
        TetherPreferences.initialEnabled(for: .persisted)
    @State private var tetherRAW: Bool =
        TetherPreferences.includeRAW(for: .persisted)
    @State private var sharePayload: SharePayload?
    /// 已导入大图预览(1.14):打开时快照记录列表,预览期间
    /// 新导入插入列表头部不会让当前页错位
    @State private var importedPreviewRecords: [ImportedRecord] = []
    @State private var importedPreviewIndex: Int?
    @State private var shareBusy: Bool = false
    /// 1.5(build 60)选择模式:滚动永远正常(不禁用原生滚动)。
    /// 点第一张设起点、正常滚动、点最后一张整段连选(主路径);
    /// 横滑/斜滑拖动连选,竖滑滚动,拖到边缘自动滚动续选。
    /// 粘性底部栏常驻「关闭选择」,滚到哪都能关。
    @State private var slideSelect = false
    /// 点选连选的起点照片 id(粘性栏提示与格子橙圈共用)
    @State private var rangeAnchorID: String? = nil
    /// 照片页外层 ScrollView 的弱引用盒(滑动选择边缘自动滚动用)
    @State private var photoScrollBox = PhotoScrollBox()
    @State private var shareMessage: String = ""

    private struct SharePayload: Identifiable {
        let id = UUID()
        let urls: [URL]
        let title: String
        var editor: ExternalEditor = .share
    }

    private struct ReimportRequest: Identifiable {
        let id = UUID()
        let items: [CameraFileItem]
        let source: String
        var alreadyImported: [CameraFileItem] { items.filter { ImportLedger.isImported($0) } }
    }

    private struct DeleteRequest: Identifiable {
        let id = UUID()
        let items: [CameraFileItem]
        let source: String
    }

    private var host: String { brand == .nikon ? nikonHost : sonyHost }
    private var dateRange: DateRangeFilter {
        DateRangeFilter(rawValue: dateRangeRaw) ?? .recent
    }
    private var currentItems: [CameraFileItem] {
        source == "有线" ? wired.files : wireless.files
    }
    private var currentSelection: Set<String> {
        source == "有线" ? wiredSelection : wirelessSelection
    }
    private var selectedItems: [CameraFileItem] {
        currentItems.filter { currentSelection.contains($0.id) }
    }
    private var currentImporting: Bool {
        source == "有线" ? wired.isImporting : wireless.isImporting
    }
    private var currentBusy: Bool {
        // 有线 isBusy 含预览下载;无线 isBusy 含连接/导入。扫描/枚举不算 busy。
        source == "有线" ? wired.isBusy : wireless.isBusy
    }
    private var currentProgress: Double {
        source == "有线" ? wired.progress : wireless.progress
    }
    private var currentProgressText: String {
        source == "有线" ? wired.progressText : wireless.progressText
    }
    private var currentDeleting: Bool {
        source == "有线" ? wired.isDeleting : wireless.isDeleting
    }
    /// 所选文件的 RAW/JPG 配对伙伴(同名不同扩展名、尚未选中)
    private func pairPartners(of items: [CameraFileItem]) -> [CameraFileItem] {
        let selectedIDs = Set(items.map { $0.id })
        var partners: [CameraFileItem] = []
        for item in items {
            let base = (item.name as NSString).deletingPathExtension.lowercased()
            for other in currentItems where !selectedIDs.contains(other.id)
                && (other.name as NSString).deletingPathExtension.lowercased() == base
                && other.fileExtension != item.fileExtension
                && (item.isRAW || other.isRAW)
                && !partners.contains(where: { $0.id == other.id }) {
                partners.append(other)
            }
        }
        return partners
    }

    var body: some View {
        Group {
            if isTetherPage {
                // v5.8 边拍边传页:只有开关+连接确认+已导入列表,
                // 日期/格式/网格/导入删除栏等照片页功能一律不出现
                tetherPage
            } else {
                ScrollView {
                    VStack(spacing: isPhone ? 10 : 12) {
                        sourcePicker
                        Card(padding: 12) { dateGroupSelector }
                        if source == "有线" {
                            wiredSection
                        } else {
                            wirelessSection
                        }
                    }
                    .padding(isPhone ? 10 : 16)
                    .frame(maxWidth: 1100)
                    .frame(maxWidth: .infinity)
                    // 找外层 ScrollView 供边缘自动滚动程序化滚动;
                    // 不拦截触摸、不绘制任何内容
                    .background(PhotoScrollFinder(box: photoScrollBox))
                }
                // 滚动永远正常:选择模式不禁用原生滚动,
                // 靠手势轴向判定区分竖滑滚动与横滑连选
                // 粘性底部栏:选择栏(开启时)+ 导入栏始终可见,
                // 不随网格滚动消失,滚到哪都能关闭选择
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 0) {
                        if slideSelect { slideSelectBar }
                        importBar
                    }
                }
            }
        }
        .background(Theme.background)
        .navigationTitle(isTetherPage ? "边拍边传" : "照片")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $sharePayload) { payload in
            // 只有用户明确点的「分享…」才弹系统分享面板;
            // 「导入像素蛋糕/Lightroom」走 DirectEditorLauncher 直达,
            // 永不进分享面板(用户实测两家 App 都不出现在面板里)。
            ShareSheet(items: payload.urls)
        }
        .fullScreenCover(isPresented: Binding(
            get: { importedPreviewIndex != nil },
            set: { if !$0 { importedPreviewIndex = nil } })) {
            if let importedPreviewIndex, !importedPreviewRecords.isEmpty {
                ImportedPreviewSheet(
                    records: importedPreviewRecords,
                    startIndex: min(importedPreviewIndex,
                                    importedPreviewRecords.count - 1))
            }
        }
        .alert("提示", isPresented: Binding(
            get: { !shareMessage.isEmpty },
            set: { if !$0 { shareMessage = "" } })) {
            Button("好", role: .cancel) { shareMessage = "" }
        } message: {
            Text(shareMessage)
        }
        .confirmationDialog(
            "已导入过,确定再次导入?",
            isPresented: Binding(
                get: { pendingReimport != nil },
                set: { if !$0 { pendingReimport = nil } }),
            titleVisibility: .visible
        ) {
            Button("确定再次导入") {
                if let request = pendingReimport {
                    doImport(request.items, source: request.source, allowReimport: true)
                }
                pendingReimport = nil
            }
            Button("取消", role: .cancel) { pendingReimport = nil }
        } message: {
            if let request = pendingReimport {
                let names = request.alreadyImported.prefix(3).map { $0.name }.joined(separator: "、")
                Text("所选 \(request.items.count) 个文件中有 \(request.alreadyImported.count) 个已导入过(\(names)\(request.alreadyImported.count > 3 ? " 等" : ""))。再次导入会在相册里产生副本。")
            }
        }
        .confirmationDialog(
            "删除机内照片?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            if let request = pendingDelete {
                let partners = pairPartners(of: request.items)
                if !partners.isEmpty {
                    Button("连同配对文件一起删除(共 \(request.items.count + partners.count) 个)",
                           role: .destructive) {
                        proceedDelete(request.items + partners, source: request.source)
                        pendingDelete = nil
                    }
                }
                Button("只删除所选 \(request.items.count) 个", role: .destructive) {
                    proceedDelete(request.items, source: request.source)
                    pendingDelete = nil
                }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            if let request = pendingDelete {
                let names = request.items.prefix(3).map { $0.name }.joined(separator: "、")
                let partners = pairPartners(of: request.items)
                Text("将从相机存储卡删除 \(request.items.count) 个文件(\(names)\(request.items.count > 3 ? " 等" : ""))。删除不可恢复,相册里已导入的副本不受影响。\(partners.isEmpty ? "" : "其中有 RAW/JPG 配对文件,另有 \(partners.count) 个配对文件未选中。")")
            }
        }
        .confirmationDialog(
            "再次确认删除?",
            isPresented: Binding(
                get: { pendingDeleteFinal != nil },
                set: { if !$0 { pendingDeleteFinal = nil } }),
            titleVisibility: .visible
        ) {
            Button("确定删除,不可恢复", role: .destructive) {
                if let request = pendingDeleteFinal {
                    doDelete(request.items, source: request.source)
                }
                pendingDeleteFinal = nil
            }
            Button("取消", role: .cancel) { pendingDeleteFinal = nil }
        } message: {
            if let request = pendingDeleteFinal {
                Text("即将删除 \(request.items.count) 个机内文件,删除后无法找回。确定继续吗?")
            }
        }
        .onAppear {
            brand = .persisted
            if isTetherPage {
                let store = logStore
                ftpServer.logHandler = { message in store.append(message) }
                ftpServer.refreshLocalIP()
                // FTP 开关记住上次状态:进边拍边传页自动恢复监听
                // 1.23:FTP 边拍默认关,只有用户手动打开才监听

            }
            syncTetherState()
            // 哪条通道已连上就默认看哪条(枚举/扫描中且已有照片也算可用)
            let wiredUsable = wired.stage == .ready || wired.stage == .transferring
                || (wired.isEnumerating && wired.enumeratedCount > 0)
            let wirelessUsable = wireless.stage == .ready || wireless.stage == .transferring
                || wireless.isListing
            if wirelessUsable && !wiredUsable { source = "无线" }
            if wiredUsable { source = "有线" }
            // 同步当前分组到两个管理器(持久化值可能来自连接页)
            wired.setDateRange(dateRange)
            wireless.setDateRange(dateRange)
        }
        .onChange(of: source) { _, _ in rangeAnchorID = nil }
        .onChange(of: dateRangeRaw) { _, _ in
            wired.setDateRange(dateRange)
            wireless.setDateRange(dateRange)
        }
        .onChange(of: wireless.tetherEnabled) { _, _ in syncTetherState() }
        .onChange(of: wired.tetherEnabled) { _, _ in syncTetherState() }
        .onChange(of: wireless.sessionBrand) { _, _ in syncTetherState() }
        .onChange(of: wired.sessionBrand) { _, _ in syncTetherState() }
        .onChange(of: wired.importSummaryText) { _, text in
            if text.hasPrefix("导入完成") { wiredSelection = [] }
        }
        .onChange(of: wireless.importSummaryText) { _, text in
            if text.hasPrefix("导入完成") { wirelessSelection = [] }
        }
        .onChange(of: wired.deleteSummaryText) { _, text in
            if text.hasPrefix("删除完成") { wiredSelection = [] }
        }
        .onChange(of: wireless.deleteSummaryText) { _, text in
            if text.hasPrefix("删除完成") { wirelessSelection = [] }
        }
    }


    // MARK: - 边拍边传栏 + 已导入列表 + 长按菜单(v5.5)

    /// 边拍边传页(v5.8):顶部开关+连接确认,其余全部给已导入列表
    @ViewBuilder
    private var tetherPage: some View {
        // 手机:整页滚动。旧版固定 VStack 在竖屏展开 FTP 步骤后、
        // 横屏(高约 390)时,顶部三张卡就占满整屏,已导入网格
        // 被压成一条甚至挤出屏幕且无处可滚。手机改为顶部卡片
        // 随页滚动、已导入网格接在下方同页滚动;iPad 原样。
        if isPhone {
            ScrollView {
                VStack(spacing: 10) {
                    tetherTopBar
                    ftpTetherCard
                    connectionStatusBar
                    importedPhoneGrid
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        } else {
            VStack(spacing: 12) {
                tetherTopBar
                ftpTetherCard
                connectionStatusBar
                importedFullGrid
            }
            .padding(16)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    /// 手机已导入网格:嵌在边拍页整页 ScrollView 里(不套内层
    /// 滚动,避免同轴嵌套抢手势);竖屏 3 列、横屏自适应列宽。
    private var importedPhoneGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("已导入").font(.headline).foregroundColor(Theme.ink)
                Text("\(tetherStore.records.count) 张")
                    .font(.caption).foregroundColor(Theme.textSecondary)
                Spacer()
            }
            Text("双击放大 · 长按直达像素蛋糕 / Lightroom")
                .font(.caption).foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if tetherStore.records.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.largeTitle)
                        .foregroundColor(Theme.textTertiary)
                    Text("打开开关、连接相机后,新拍的照片会自动传到这里")
                        .font(.subheadline).foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                LazyVGrid(
                    columns: isPhoneLandscape
                        ? [GridItem(.adaptive(minimum: 128), spacing: 10)]
                        : Array(repeating: GridItem(.flexible(minimum: 0),
                                                    spacing: 8), count: 3),
                    spacing: 12
                ) {
                    ForEach(tetherStore.records) { record in
                        importedCell(record, compact: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func isConnected(_ stage: ConnectionStage) -> Bool {
        switch stage {
        case .listing, .ready, .transferring: return true
        default: return false
        }
    }

    /// 实际会话品牌(未连上不算):边拍文案/逻辑只认它,
    /// 无会话时才退回所选品牌作设置指引。
    private var wiredSessionBrand: CameraBrand? {
        isConnected(wired.stage) ? wired.sessionBrand : nil
    }
    private var wirelessSessionBrand: CameraBrand? {
        isConnected(wireless.stage) ? wireless.sessionBrand : nil
    }
    private var tetherBrand: CameraBrand {
        wiredSessionBrand ?? wirelessSessionBrand ?? brand
    }

    /// 开关状态只汇总本品牌:另一品牌打开的边拍不显示为开。
    private func syncTetherState() {
        let target = tetherBrand
        tetherOn = (wired.tetherBrand == target && wired.tetherEnabled
                    && (wired.sessionBrand == nil
                        || wired.sessionBrand == target))
            || (wireless.tetherBrand == target && wireless.tetherEnabled
                && (wireless.sessionBrand == nil
                    || wireless.sessionBrand == target))
        tetherRAW = TetherPreferences.includeRAW(for: target)
    }

    /// 连接标签按实际品牌重算显示名,纠正旧状态里的错拼标签
    private func correctedModelText(_ text: String,
                                    sessionBrand: CameraBrand?) -> String {
        guard !text.isEmpty else { return text }
        return WirelessCameraManager.displayModelName(
            text, brand: sessionBrand ?? brand)
    }

    /// 相机连接确认:有线/无线哪条连着、什么型号,一眼确认
    private var connectionStatusBar: some View {
        Card(padding: 12) {
            // 手机竖屏:两芯片+提示一行塞不下(型号被截断),改纵向堆叠
            if isPhonePortrait {
                VStack(alignment: .leading, spacing: 8) {
                    connectionChip(
                        title: "有线", connected: isConnected(wired.stage),
                        detail: correctedModelText(
                            wired.cameraModelText.isEmpty
                                ? wired.cameraName : wired.cameraModelText,
                            sessionBrand: wiredSessionBrand))
                    connectionChip(
                        title: "无线", connected: isConnected(wireless.stage),
                        detail: correctedModelText(
                            wireless.cameraModelText.isEmpty
                                ? wireless.cameraName : wireless.cameraModelText,
                            sessionBrand: wirelessSessionBrand))
                    if !isConnected(wired.stage), !isConnected(wireless.stage) {
                        Text("未连接相机:插线或连相机 Wi-Fi 后,拍一张自动传")
                            .font(.caption).foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
            HStack(spacing: 18) {
                connectionChip(
                    title: "有线", connected: isConnected(wired.stage),
                    detail: correctedModelText(
                        wired.cameraModelText.isEmpty
                            ? wired.cameraName : wired.cameraModelText,
                        sessionBrand: wiredSessionBrand))
                connectionChip(
                    title: "无线", connected: isConnected(wireless.stage),
                    detail: correctedModelText(
                        wireless.cameraModelText.isEmpty
                            ? wireless.cameraName : wireless.cameraModelText,
                        sessionBrand: wirelessSessionBrand))
                Spacer()
                if !isConnected(wired.stage), !isConnected(wireless.stage) {
                    Text("未连接相机:插线或连相机 Wi-Fi 后,拍一张自动传")
                        .font(.caption).foregroundColor(Theme.textSecondary)
                }
            }
            }
        }
    }

    private func connectionChip(title: String, connected: Bool, detail: String) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(connected ? Theme.success : Theme.textTertiary.opacity(0.45))
                .frame(width: 9, height: 9)
            Text(title).font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
            Text(connected ? (detail.isEmpty ? "已连接" : detail) : "未连接")
                .font(.caption)
                .foregroundColor(connected ? Theme.success : Theme.textSecondary)
                .lineLimit(isPhone ? 2 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
        .allowsHitTesting(false)
    }

    /// FTP 边拍边传卡:本机开 FTP 服务器,相机自带 FTP传输推图。
    /// 不依赖 PTP/IP 与访问认证,索尼/尼康带 FTP 的机型都能用。
    private var ftpTetherCard: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.title3).foregroundColor(Theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("FTP 边拍边传").font(.headline).foregroundColor(Theme.ink)
                        if !isPhonePortrait {
                            Text("相机用自带 FTP传输 把照片推到本机,不走遥控拍摄,不锁相机屏幕")
                                .font(.caption).foregroundColor(Theme.textSecondary)
                        }
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { ftpServer.isRunning },
                        set: { on in
                            if on {
                                ftpGuideExpanded = true
                                ftpServer.start()
                            } else {
                                ftpServer.stop()
                            }
                        }))
                        .labelsHidden().tint(Theme.accent)
                }
                if isPhonePortrait {
                    Text("相机用自带 FTP传输 把照片推到本机,不走遥控拍摄,不锁相机屏幕")
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 7) {
                    Circle()
                        .fill(ftpServer.clientAddress != nil
                              ? Theme.success
                              : (ftpServer.isRunning
                                 ? Theme.accent
                                 : Theme.textTertiary.opacity(0.45)))
                        .frame(width: 9, height: 9)
                    Text(ftpServer.statusText)
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .lineLimit(isPhone ? 3 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    if ftpServer.receivedCount > 0 {
                        Text("本次已收 \(ftpServer.receivedCount) 个")
                            .font(.caption).foregroundColor(Theme.textTertiary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                if ftpServer.isRunning {
                    // 相机服务器设置要填的六项,照抄即可;点 IP 复制
                    LazyVGrid(
                        columns: isPhone
                            ? Array(repeating: GridItem(.flexible(minimum: 0), spacing: 8),
                                    count: isPhoneLandscape ? 3 : 2)
                            : [GridItem(.adaptive(minimum: 118), spacing: 8)],
                        spacing: 8
                    ) {
                        ftpInfoChip(label: "主机名(IP)",
                                    value: ftpServer.localIP ?? "未连 Wi-Fi",
                                    copyable: ftpServer.localIP != nil)
                        ftpInfoChip(label: "端口号",
                                    value: "\(FTPTetherServer.port)",
                                    copyable: false)
                        ftpInfoChip(label: "用户",
                                    value: FTPTetherServer.suggestedUser,
                                    copyable: false)
                        ftpInfoChip(label: "密码",
                                    value: FTPTetherServer.suggestedPassword,
                                    copyable: false)
                        ftpInfoChip(label: "目录", value: "/", copyable: false)
                        ftpInfoChip(label: "被动模式", value: "开", copyable: false)
                    }
                    if ftpCopied {
                        Text("IP 已复制").font(.caption2).foregroundColor(Theme.success)
                    }
                    if ftpServer.localIP == nil {
                        Text("本机还没连上 Wi-Fi:先让 iPad/iPhone 与相机连同一个 Wi-Fi,这里会显示要填的主机名 IP。")
                            .font(.caption).foregroundColor(Theme.danger)
                    }
                }
                if let receiving = ftpServer.receivingName {
                    VStack(alignment: .leading, spacing: 4) {
                        // 1.33:FTP 进度只走全局进度条
                    Text("正在接收 \(receiving) · "
                            + ByteCountFormatter.string(
                                fromByteCount: ftpServer.receivingBytes,
                                countStyle: .file)
                            + (ftpServer.receivingTotal > 0
                               ? " / " + ByteCountFormatter.string(
                                   fromByteCount: ftpServer.receivingTotal,
                                   countStyle: .file)
                               : "")
                            + String(format: " · %.1f MB/s",
                                     ftpServer.receivingSpeedMBps))
                            .font(.caption).foregroundColor(Theme.textSecondary)
                            .lineLimit(isPhone ? 2 : 1)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if !ftpServer.lastReceivedText.isEmpty {
                    Text("最近接收:\(ftpServer.lastReceivedText)")
                        .font(.caption).foregroundColor(Theme.textTertiary)
                        .lineLimit(2)
                }
                Button {
                    withAnimation { ftpGuideExpanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Text(tetherBrand == .sony ? "相机 FTP 设置步骤(索尼)" : "相机 FTP 设置步骤(尼康)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Theme.accent)
                        Image(systemName: ftpGuideExpanded
                              ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(Theme.accent)
                    }
                    .frame(minHeight: isPhone ? 44 : 0)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if ftpGuideExpanded {
                    VStack(alignment: .leading, spacing: 5) {
                        ftpGuideStep(1, "iPad/iPhone 与相机连同一个 Wi-Fi(同一个路由器或热点),本页保持前台。开启 FTP 后屏幕不会自动熄灭;切到后台或锁屏会中断接收。")
                        if tetherBrand == .sony {
                            ftpGuideStep(2, "相机 MENU → 网络 → Wi-Fi → Wi-Fi连接 开,在「接入点设置」里连上同一个 Wi-Fi。")
                            ftpGuideStep(3, "MENU → 网络 → FTP传输 → FTP传输功能 开。")
                            ftpGuideStep(4, "FTP传输 → 服务器设置 → 目的地1:主机名填上方 IP,安全协议 关,目录填 /,用户填 \(FTPTetherServer.suggestedUser),密码填 \(FTPTetherServer.suggestedPassword),被动模式 开,端口号填 \(FTPTetherServer.port),保存(保存时相机会测试连接,本页状态变「相机已连接」即成功)。")
                            ftpGuideStep(5, "FTP传输 → 自动FTP传输 开;传输目标按需选「RAW和JPEG」或「JPEG」;FTP省电 关(传得快)。之后拍一张自动传一张,进下方已导入列表并存入系统相册,RAW/视频也可以。")
                        } else {
                            ftpGuideStep(2, "尼康带 FTP 功能的机型(如 Z 8/Z 9):相机网络菜单 → 连接至 FTP 服务器,新建/选择网络配置文件,连上同一个 Wi-Fi。")
                            ftpGuideStep(3, "服务器设置:主机填上方 IP,端口 \(FTPTetherServer.port),用户填 \(FTPTetherServer.suggestedUser),密码填 \(FTPTetherServer.suggestedPassword),被动模式开,目录填 /。")
                            ftpGuideStep(4, "开启自动上传/拍摄后上传后,拍一张自动传一张,进下方已导入列表并存入系统相册。")
                            ftpGuideStep(5, "Z 6 II 等无 FTP 功能的尼康机型不用这里:用上方「边拍边传」开关(有线或无线连接)即可。")
                        }
                        Text("换了 Wi-Fi 或路由器重启后本机 IP 可能变化,回相机服务器设置改主机名即可。")
                            .font(.caption).foregroundColor(Theme.textTertiary)
                    }
                }
            }
        }
    }

    private func ftpInfoChip(label: String, value: String, copyable: Bool) -> some View {
        Button {
            guard copyable else { return }
            UIPasteboard.general.string = value
            ftpCopied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                ftpCopied = false
            }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(label).font(.caption2).foregroundColor(Theme.textTertiary)
                HStack(spacing: 4) {
                    Text(value)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundColor(Theme.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if copyable {
                        Image(systemName: "doc.on.doc")
                            .font(.caption2).foregroundColor(Theme.accent)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: isPhone ? 36 : 0,
                   alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, isPhone ? 9 : 7)
            .background(Theme.chip)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!copyable)
    }

    private func ftpGuideStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text("\(number)")
                .font(.caption2.weight(.bold))
                .foregroundColor(.white)
                .frame(width: 16, height: 16)
                .background(Theme.accent)
                .clipShape(Circle())
                .padding(.top, 1)
            Text(text)
                .font(.caption).foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 已导入全幅网格:边拍边传页主体,长按直达像素蛋糕/Lightroom
    private var importedFullGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已导入").font(.headline).foregroundColor(Theme.ink)
                Text("\(tetherStore.records.count) 张 · 双击放大 · 长按直达像素蛋糕 / Lightroom")
                    .font(.caption).foregroundColor(Theme.textSecondary)
                Spacer()
            }
            if tetherStore.records.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.largeTitle)
                        .foregroundColor(Theme.textTertiary)
                    Text("打开开关、连接相机后,新拍的照片会自动传到这里")
                        .font(.subheadline).foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: sizeClass == .regular ? 190 : 150),
                                           spacing: 12)],
                        spacing: 14
                    ) {
                        ForEach(tetherStore.records) { record in
                            importedCell(record, compact: false)
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 边拍边传顶部紧凑栏:开关+RAW+状态一行集成,下面空间全给已导入
    private var tetherTopBar: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "bolt.horizontal.circle.fill")
                        .font(.title3).foregroundColor(Theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("边拍边传").font(.headline).foregroundColor(Theme.ink)
                        if !isPhonePortrait {
                            Text(tetherBrand == .sony
                                 ? "新拍照片自动传到本机,进已导入列表;索尼走遥控拍摄模式,不锁相机屏幕"
                                 : "尼康新拍照片自动传到本机,进已导入列表;保持有线或无线连接即可")
                                .font(.caption).foregroundColor(Theme.textSecondary)
                        }
                    }
                    Spacer(minLength: 6)
                    Toggle(isOn: $tetherRAW) {
                        Text("连 RAW").font(.caption).foregroundColor(Theme.textSecondary)
                    }
                    .toggleStyle(.switch).tint(Theme.accent).fixedSize()
                    .disabled(!tetherOn)
                    .onChange(of: tetherRAW) { _, raw in
                        guard tetherOn else { return }
                        wired.setTether(enabled: true, includeRAW: raw,
                                        brand: tetherBrand)
                        wireless.setTether(enabled: true, includeRAW: raw,
                                           brand: tetherBrand)
                    }
                    Toggle("", isOn: $tetherOn)
                        .labelsHidden().tint(Theme.accent)
                        .onChange(of: tetherOn) { _, on in
                            // 只作用于本品牌;管理器还会再守实际会话
                            wired.setTether(enabled: on, includeRAW: tetherRAW,
                                            brand: tetherBrand)
                            wireless.setTether(enabled: on, includeRAW: tetherRAW,
                                               brand: tetherBrand)
                        }
                }
                if isPhonePortrait {
                    Text(tetherBrand == .sony
                         ? "新拍照片自动传到本机,进已导入列表;索尼走遥控拍摄模式,不锁相机屏幕"
                         : "尼康新拍照片自动传到本机,进已导入列表;保持有线或无线连接即可")
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if tetherOn {
                    // 状态只取本品牌已连通道,且文案品牌不符时不显示
                    let candidates: [(CameraBrand?, String)] = [
                        (wiredSessionBrand, wired.tetherStatusText),
                        (wirelessSessionBrand, wireless.tetherStatusText)]
                    let status = candidates.first {
                        $0.0 == tetherBrand && !$0.1.isEmpty
                            && !(tetherBrand == .nikon
                                 && ($0.1.contains("索尼") || $0.1.contains("Sony")))
                            && !(tetherBrand == .sony
                                 && ($0.1.contains("尼康") || $0.1.contains("Nikon")))
                    }?.1 ?? ""
                    if !status.isEmpty {
                        Text(status).font(.caption).foregroundColor(Theme.accent)
                            .lineLimit(isPhone ? 5 : 3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if tetherBrand == .sony {
                        Text("索尼有线边拍:相机 USB 连接模式选「PC远程/远程拍摄」插线;此模式不列卡内旧照片(远程等待是正常状态),浏览旧照片请改「影像传输/MTP」重插。另请设置:MENU → 网络 → 连接/遥控拍摄 → 遥控拍摄设置 → 静态影像保存目的地 = 目的地+相机(保存影像尺寸 = 原始;开「连 RAW」时 RAW+J 保存影像 = RAW和JPEG)。App 会尝试自动设置并回读确认。索尼边拍默认关,只有手动打开才激活。")
                            .font(.caption).foregroundColor(Theme.textSecondary)
                            .lineLimit(isPhone ? 8 : 4)
                    } else {
                        Text("尼康边拍:保持数据线连接或连上相机 Wi-Fi,新拍照片自动导入已导入列表;卡内原有照片不会重复传。浏览/导入旧照片到「照片」页选择即可。")
                            .font(.caption).foregroundColor(Theme.textSecondary)
                            .lineLimit(isPhone ? 8 : 4)
                    }
                }
            }
        }
    }

    /// iPad 左侧已导入列
    private var importedColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已导入").font(.headline).foregroundColor(Theme.ink)
                Spacer()
                Text("\(tetherStore.records.count) 张")
                    .font(.caption).foregroundColor(Theme.textSecondary)
            }
            Text("双击放大 · 长按直达像素蛋糕 / Lightroom")
                .font(.caption2).foregroundColor(Theme.textTertiary)
            if tetherStore.records.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.title2)
                        .foregroundColor(Theme.textTertiary)
                    Text("导入的照片会出现在这里")
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(.top, 40)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(tetherStore.records) { record in
                            importedCell(record, compact: false)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 218)
        .background(Theme.card.opacity(0.55))
    }

    /// iPhone 已导入横条
    private var importedStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已导入").font(.headline).foregroundColor(Theme.ink)
                Text("\(tetherStore.records.count) 张 · 双击放大 · 长按直达像素蛋糕/Lightroom")
                    .font(.caption).foregroundColor(Theme.textSecondary)
                Spacer()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(tetherStore.records) { record in
                        importedCell(record, compact: true)
                            .frame(width: 104)
                    }
                }
            }
        }
    }

    private func importedCell(_ record: ImportedRecord, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Group {
                if let thumb = tetherStore.thumbnail(for: record) {
                    AspectFillImage(image: Image(uiImage: thumb))
                } else {
                    ZStack {
                        Theme.chip
                        Image(systemName: record.isVideo ? "film" : "photo")
                            .foregroundColor(Theme.textSecondary)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(4.0 / 3.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .topLeading) {
                Text(record.badge)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Theme.ink.opacity(0.60)).foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .padding(5).allowsHitTesting(false)
            }
            Text(record.name).font(.caption2.weight(.medium))
                .foregroundColor(Theme.ink).lineLimit(1)
            Text("\(record.source) · \(record.importedTimeText)")
                .font(.caption2).foregroundColor(Theme.textSecondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        // 双击放大预览(与照片网格一致,左右滑动切换);
        // 长按菜单保留(像素蛋糕/Lightroom/分享/移除)
        .onTapGesture(count: 2) {
            importedPreviewRecords = tetherStore.records
            importedPreviewIndex = tetherStore.records
                .firstIndex { $0.id == record.id }
        }
        .contextMenu {
            Button { shareRecord(record, editor: .pixCake) } label: {
                Label(ExternalEditor.pixCake.menuTitle, systemImage: ExternalEditor.pixCake.icon)
            }
            Button { shareRecord(record, editor: .lightroom) } label: {
                Label(ExternalEditor.lightroom.menuTitle, systemImage: ExternalEditor.lightroom.icon)
            }
            Button { shareRecord(record, editor: .share) } label: {
                Label(ExternalEditor.share.menuTitle, systemImage: ExternalEditor.share.icon)
            }
            Divider()
            Button(role: .destructive) { tetherStore.remove(record) } label: {
                Label("从已导入列表移除", systemImage: "trash")
            }
        }
    }

    private func shareRecord(_ record: ImportedRecord, editor: ExternalEditor) {
        guard let url = record.localURL else {
            shareMessage = "这张照片没有保留本地原图副本(导入时未勾选保留原文件),请在相机照片里长按重新发送,或重新导入。"
            return
        }
        if editor == .share {
            sharePayload = SharePayload(urls: [url], title: editor.menuTitle, editor: editor)
            return
        }
        guard !shareBusy else { return }
        shareBusy = true
        shareMessage = ""
        Task {
            let message = await DirectEditorLauncher
                .prepareAndOpen(editor: editor, fileURLs: [url])
            await MainActor.run {
                shareBusy = false
                if let message { shareMessage = message }
            }
        }
    }

    /// 网格长按菜单动作:items 为已选集合(或长按的单张)
    private func handleContextAction(_ action: PhotoContextAction,
                                     items: [CameraFileItem], source actionSource: String) {
        switch action {
        case .delete:
            requestDelete(items, source: actionSource)
        case .editor(let editor):
            guard !shareBusy else { return }
            shareBusy = true
            shareMessage = ""
            Task {
                let urls: [URL]
                if actionSource == "有线" {
                    urls = await wired.downloadOriginals(items)
                } else {
                    urls = await wireless.downloadOriginals(items)
                }
                if urls.isEmpty {
                    await MainActor.run {
                        shareBusy = false
                        shareMessage = "原图下载失败:请确认相机仍连接、没有正在导入,再重试。"
                    }
                } else if editor == .share {
                    await MainActor.run {
                        shareBusy = false
                        sharePayload = SharePayload(urls: urls, title: editor.menuTitle, editor: editor)
                    }
                } else {
                    // 直达:存专属相册后直接打开目标 App,无分享面板
                    let message = await DirectEditorLauncher
                        .prepareAndOpen(editor: editor, fileURLs: urls)
                    await MainActor.run {
                        shareBusy = false
                        if let message { shareMessage = message }
                    }
                }
            }
        }
    }

    // MARK: - 导入入口(重复导入先确认,绝不静默跳过)

    private func requestImport(_ items: [CameraFileItem], source importSource: String) {
        guard !items.isEmpty else { return }
        if items.contains(where: { ImportLedger.isImported($0) }) {
            pendingReimport = ReimportRequest(items: items, source: importSource)
        } else {
            doImport(items, source: importSource, allowReimport: false)
        }
    }

    private func doImport(_ items: [CameraFileItem], source importSource: String, allowReimport: Bool) {
        if importSource == "有线" {
            wired.importItems(items, keepOriginals: keepOriginals, allowReimport: allowReimport)
        } else {
            wireless.importItems(items, keepOriginals: keepOriginals, allowReimport: allowReimport)
        }
    }

    // MARK: - 删除机内照片入口(双重确认,绝不误删)

    private func requestDelete(_ items: [CameraFileItem], source deleteSource: String) {
        guard !items.isEmpty, !currentBusy else { return }
        pendingDelete = DeleteRequest(items: items, source: deleteSource)
    }

    /// 批量(>1)再弹一次确认;单个已在第一弹窗明确确认,直接执行。
    private func proceedDelete(_ items: [CameraFileItem], source deleteSource: String) {
        if items.count > 1 {
            // 延迟呈现:在第一个 dialog 消失动画期间同步设置第二个
            // 会被 SwiftUI 丢弃(批量删除点了没反应),等 0.4 秒再弹
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                pendingDeleteFinal = DeleteRequest(items: items, source: deleteSource)
            }
        } else {
            doDelete(items, source: deleteSource)
        }
    }

    private func doDelete(_ items: [CameraFileItem], source deleteSource: String) {
        if deleteSource == "有线" {
            wired.deleteItems(items)
        } else {
            wireless.deleteItems(items)
        }
    }

    // MARK: - 粘性选择栏(选择模式常驻,导入栏上方)

    /// 已选数 + 操作提示 + 大「关闭选择」按钮。safeAreaInset
    /// 粘在底部,不随网格滚动,任何滚动位置都能一键退出选择。
    private var slideSelectBar: some View {
        HStack(spacing: isPhoneLandscape ? 8 : 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("已选 \(currentSelection.count) 张")
                    .font(.headline).foregroundColor(Theme.ink)
                    .lineLimit(1)
                Text(rangeAnchorID != nil
                     ? "已选起点,滚动到最后一张点它整段连选;再点起点取消"
                     : "点第一张 · 滚动 · 点最后一张连选;横滑连选 · 竖滑滚动 · 停边缘自动滚")
                    .font(.caption).foregroundColor(Theme.textSecondary)
                    .lineLimit(isPhoneLandscape ? 1 : 2)
                    .minimumScaleFactor(isPhoneLandscape ? 0.85 : 1)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            Button {
                slideSelect = false
                rangeAnchorID = nil
            } label: {
                Text("关闭选择")
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, isPhoneLandscape ? 16 : 22)
                    .frame(minHeight: isPhoneLandscape ? 44 : 52)
                    .background(Theme.accent)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭选择模式")
        }
        .padding(.horizontal, isPhone ? 12 : 18)
        .padding(.vertical, isPhoneLandscape ? 6 : 10)
        .frame(maxWidth: 980)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
                .allowsHitTesting(false)
        }
    }

    // MARK: - 粘性底部导入栏

    /// 粘性底部导入栏。手机(compact)改为两行:第一行已选数+
    /// 保留原文件开关,第二行删除/导入两个等宽大按钮——旧版单行
    /// 把开关与按钮文字压成竖排。regular(iPad)保持原单行不变。
    private var importBar: some View {
        VStack(spacing: isPhone ? 6 : 8) {
            // 1.33:进度只保留 ContentView 全局一条,导入栏不再重复显示
            if shareBusy {
                HStack(spacing: 8) {
                    ProgressView().tint(Theme.accent)
                    Text("正在准备原图…")
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                    Spacer()
                }
            }
            if !isPhone || isPhoneLandscape {
                // iPad 与手机横屏:单行(横屏高只有约 390,两行栏
                // 会吃掉近三成屏高;横屏宽度足够单行排开)
                HStack(spacing: isPhoneLandscape ? 10 : 12) {
                    importBarStatus
                    Spacer(minLength: 6)
                    keepOriginalsToggle
                    deleteSelectedButton(expands: false)
                    importSelectedButton(expands: false)
                }
            } else {
                HStack(spacing: 12) {
                    importBarStatus
                    Spacer(minLength: 8)
                    keepOriginalsToggle
                }
                HStack(spacing: 10) {
                    deleteSelectedButton(expands: true)
                    importSelectedButton(expands: true)
                }
            }
        }
        .padding(.horizontal, isPhone ? 12 : 18)
        .padding(.top, isPhone ? 8 : 12)
        .padding(.bottom, isPhone ? 6 : 10)
        .frame(maxWidth: 980)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
                .allowsHitTesting(false)
        }
    }

    private var importBarStatus: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(selectedItems.isEmpty ? "未选择照片" : "已选 \(selectedItems.count) 张")
                .font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            if !isPhoneLandscape {
                Text("导入到系统相册;删除机内照片需二次确认")
                    .font(.caption2).foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .layoutPriority(1)
    }

    private var keepOriginalsToggle: some View {
        Toggle(isOn: $keepOriginals) {
            Text("保留原文件").font(.caption).foregroundColor(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .toggleStyle(.switch).tint(Theme.accent).fixedSize()
    }

    private func deleteSelectedButton(expands: Bool) -> some View {
        Button {
            requestDelete(selectedItems, source: source)
        } label: {
            HStack(spacing: 5) {
                if currentDeleting { ProgressView().tint(.red) }
                Image(systemName: "trash")
                Text(currentDeleting ? "删除中…" : "删除机内")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: expands ? .infinity : nil,
                       minHeight: isPhone ? 48 : 44)
            .padding(.horizontal, expands ? 8 : 14)
            .background(selectedItems.isEmpty || currentBusy
                        ? Theme.textTertiary.opacity(0.15) : Color.red.opacity(0.10))
            .foregroundColor(selectedItems.isEmpty || currentBusy
                             ? Theme.textTertiary : .red)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(selectedItems.isEmpty || currentBusy
                        ? Color.clear : Color.red.opacity(0.45), lineWidth: 1)
                .allowsHitTesting(false))
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(selectedItems.isEmpty || currentBusy)
    }

    private func importSelectedButton(expands: Bool) -> some View {
        Button {
            requestImport(selectedItems, source: source)
        } label: {
            HStack(spacing: 6) {
                if currentImporting { ProgressView().tint(.white) }
                Image(systemName: "square.and.arrow.down.on.square")
                Text(currentImporting ? "导入中…" : "导入")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: expands ? .infinity : nil,
                       minHeight: isPhone ? 48 : 44)
            .padding(.horizontal, expands ? 8 : 20)
            .background(selectedItems.isEmpty || currentBusy
                        ? Theme.textTertiary.opacity(0.35) : Theme.accent)
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(selectedItems.isEmpty || currentBusy)
    }

    // MARK: - 日期分组三按钮

    private var dateGroupSelector: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "calendar").foregroundColor(Theme.accent)
                Text("照片日期").font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
                Spacer(minLength: 6)
                if !isPhonePortrait {
                    Text(dateRange == .all ? "全卡扫描,可能较慢" : "按拍摄日分组,只扫需要的")
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            // 手机竖屏只在「全部」时提示慢,其余不占一行高度
            if isPhonePortrait && dateRange == .all {
                Text("全卡扫描,可能较慢")
                    .font(.caption).foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                ForEach(DateRangeFilter.allCases) { item in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            dateRangeRaw = item.rawValue
                        }
                    } label: {
                        VStack(spacing: 1) {
                            Text(item.label)
                                .font(.subheadline.weight(dateRange == item ? .semibold : .regular))
                                .lineLimit(1)
                            Text(item.subtitle).font(.caption2).lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth: .infinity,
                               minHeight: isPhone ? 52 : 0)
                        .padding(.vertical, isPhone ? 0 : 9)
                        .contentShape(Rectangle())
                        .background(dateRange == item ? Theme.accent : Theme.chip)
                        .foregroundColor(dateRange == item ? .white : Theme.ink)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var sourcePicker: some View {
        HStack(spacing: 0) {
            ForEach(["有线", "无线"], id: \.self) { name in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { source = name }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: name == "有线" ? "cable.connector" : "wifi")
                        Text(name).fontWeight(.semibold)
                        StatusDot(stage: name == "有线" ? wired.stage : wireless.stage)
                    }
                    .frame(maxWidth: .infinity,
                           minHeight: isPhone ? 48 : 0)
                    .padding(.vertical, isPhone ? 0 : 11)
                    .contentShape(Rectangle())
                    .background(source == name ? Theme.accent : Color.clear)
                    .foregroundColor(source == name ? .white : Theme.ink)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Theme.chip)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private var wiredFailed: Bool {
        if case .failed = wired.stage { return true }
        return false
    }

    private var wiredSection: some View {
        VStack(spacing: isPhone ? 10 : 14) {
            connectionBar(
                stage: wired.stage,
                detail: wired.cameraModelText.isEmpty ? "USB-C 数据线直连" : correctedModelText(wired.cameraModelText, sessionBrand: wired.sessionBrand),
                actionTitle: wiredFailed ? "重新搜索" : (wired.isBrowsing ? "停止" : "搜索相机"),
                action: {
                    if wiredFailed { wired.restartBrowsing() }
                    else if wired.isBrowsing { wired.stopBrowsing() }
                    else { wired.startBrowsing() }
                })
            if wired.isEnumerating || !wired.enumerationText.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    if wired.isEnumerating && !wired.isImporting { ProgressView().tint(Theme.accent) }
                    Text(wired.isImporting && wired.isEnumerating
                         ? "枚举已暂停(导入中),导入后自动继续;已读取 \(wired.enumeratedCount) 张"
                         : (wired.enumerationText.isEmpty
                            ? "已读取 \(wired.enumeratedCount) 张…"
                            : wired.enumerationText))
                        .font(.caption).foregroundColor(Theme.ink).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Theme.accentSoft.opacity(0.55))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            TransferPhotoGrid(
                items: wired.files,
                thumbnails: wired.thumbnails,
                thumbnailLoading: wired.thumbnailLoading,
                thumbnailFailed: wired.thumbnailFailed,
                isImporting: wired.isImporting,
                summaryText: wired.importSummaryText,
                emptyHint: (wired.sessionBrand ?? brand) == .sony
                    ? "还没有照片。\n索尼:USB 连接模式选 PC远程/远程拍摄(读不到再试影像传输/MTP),数据线连上后点上方「搜索相机」。"
                    : "还没有照片。\n相机开机,用数据线连接后点上方「搜索相机」。照片按拍摄日分组,「最近」是最新拍摄的那一天。",
                selection: $wiredSelection,
                slideSelect: $slideSelect,
                rangeAnchorID: $rangeAnchorID,
                scrollBox: photoScrollBox,
                onLoadThumbnail: { wired.loadThumbnail(for: $0) },
                onPreview: { await wired.previewImage(for: $0) },
                onRequestImport: { requestImport($0, source: "有线") },
                onContextAction: { action, items in
                    handleContextAction(action, items: items, source: "有线")
                },
                resetID: "有线|\(dateRange.rawValue)|\(wired.cameraName)|\(wired.sessionBrand?.rawValue ?? "")")
        }
    }

    private var wirelessSection: some View {
        VStack(spacing: isPhone ? 10 : 14) {
            connectionBar(
                stage: wireless.stage,
                detail: wireless.deviceInfoText.isEmpty
                    ? "先加入相机 Wi-Fi 热点,再点连接"
                    : wireless.deviceInfoText,
                actionTitle: (wireless.stage == .ready || wireless.stage == .transferring
                              || wireless.isListing || wireless.isBusy) ? "断开" : "连接相机",
                action: {
                    if wireless.stage == .ready || wireless.stage == .transferring
                        || wireless.isListing || wireless.isBusy {
                        wireless.disconnect()
                    } else {
                        wireless.connectAndList(host: host.trimmingCharacters(in: .whitespaces), brand: brand)
                    }
                })
            if wireless.isListing || !wireless.scanProgressText.isEmpty {
                HStack(spacing: 8) {
                    if wireless.isListing && !wireless.isScanPausedForImport {
                        ProgressView().tint(Theme.accent)
                    }
                    Text(wireless.scanProgressText.isEmpty
                         ? wireless.stage.text : wireless.scanProgressText)
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
            if wireless.totalObjectCount > 0 {
                Text("「\(wireless.dateRange.label)」共 \(wireless.totalObjectCount) 张,按拍摄日分组显示。")
                    .font(.caption).foregroundColor(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            TransferPhotoGrid(
                items: wireless.files,
                thumbnails: wireless.thumbnails,
                thumbnailLoading: wireless.thumbnailLoading,
                thumbnailFailed: wireless.thumbnailFailed,
                isImporting: wireless.isImporting,
                summaryText: wireless.importSummaryText,
                emptyHint: (wireless.sessionBrand ?? brand) == .sony
                    ? "还没有照片。\n索尼:开启 PC远程 Wi-Fi Direct 并加入相机热点后点上方「连接相机」。"
                    : "还没有照片。\n相机开 Wi-Fi,本机加入相机热点后点上方「连接相机」。照片按拍摄日分组,「最近」是最新拍摄的那一天。",
                selection: $wirelessSelection,
                slideSelect: $slideSelect,
                rangeAnchorID: $rangeAnchorID,
                scrollBox: photoScrollBox,
                onLoadThumbnail: { wireless.loadThumbnail(for: $0) },
                onPreview: { await wireless.previewImage(for: $0) },
                onRequestImport: { requestImport($0, source: "无线") },
                onContextAction: { action, items in
                    handleContextAction(action, items: items, source: "无线")
                },
                resetID: "无线|\(dateRange.rawValue)|\(wireless.cameraName)|\(wireless.sessionBrand?.rawValue ?? "")")
        }
    }

    private func connectionBar(stage: ConnectionStage, detail: String,
                               actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            StatusDot(stage: stage)
            VStack(alignment: .leading, spacing: 1) {
                Text(stage.text).font(.subheadline.weight(.semibold))
                    .foregroundColor(Theme.ink).lineLimit(1)
                Text(detail).font(.caption).foregroundColor(Theme.textSecondary)
                    .lineLimit(isPhone ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 16)
                .frame(minHeight: isPhone ? 44 : 0)
                .padding(.vertical, isPhone ? 0 : 9)
                .contentShape(Capsule())
                .background(Theme.accentSoft)
                .foregroundColor(Theme.accent)
                .clipShape(Capsule())
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
            .stroke(Theme.hairline, lineWidth: 1)
            .allowsHitTesting(false))
    }
}

// MARK: - 分组网格(单击选择 / 双击预览 / 分页)

/// 网格长按菜单动作
enum PhotoContextAction {
    case editor(ExternalEditor)
    case delete
}

/// 滑动选择用:收集每格在网格坐标系中的帧
struct CellFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect],
                       nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct TransferPhotoGrid: View {
    let items: [CameraFileItem]
    let thumbnails: [String: UIImage]
    let thumbnailLoading: Set<String>
    let thumbnailFailed: Set<String>
    let isImporting: Bool
    let summaryText: String
    let emptyHint: String
    @Binding var selection: Set<String>
    /// 选择模式开关(照片页持有;开启时滚动仍正常)
    @Binding var slideSelect: Bool
    /// 点选连选起点(照片页持有,粘性栏提示共用)
    @Binding var rangeAnchorID: String?
    /// 外层 ScrollView 弱引用盒:边缘自动滚动时程序化改 offset
    let scrollBox: PhotoScrollBox
    let onLoadThumbnail: (CameraFileItem) -> Void
    let onPreview: (CameraFileItem) async -> UIImage?
    let onRequestImport: ([CameraFileItem]) -> Void
    var onContextAction: ((PhotoContextAction, [CameraFileItem]) -> Void)? = nil
    /// 数据源标识(来源+日期分组):变化时才重置显示快照
    var resetID: String = ""

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// 手机判定同 PhotosView:横屏纵向 compact 也算手机
    /// (Plus/Max 横屏横向 regular,不能当 iPad 排工具栏/网格)。
    private var isPhone: Bool {
        sizeClass == .compact || verticalSizeClass == .compact
    }
    private var isPhoneLandscape: Bool { verticalSizeClass == .compact }
    private var isPhonePortrait: Bool {
        sizeClass == .compact && verticalSizeClass != .compact
    }
    @State private var filter: String = "全部"
    @State private var visibleLimit: Int = 120
    @State private var previewIndex: Int?
    /// 滚动稳定性(v5.6 根治):显示快照只追加、不重排、不删除。
    /// 旧版扫描增量按「最新在前」整表重发,新批次插到列表上方,
    /// 内容高度在视口上方增长 → 正在下滑的网格被顶走/跳回中间,
    /// 永远滑不到底。现在:首批定序后,后续新文件一律追加到末尾
    /// (扫描本身从新到旧,追加的正是更旧的照片,顺序依然合理);
    /// 真正的新照片攒成「N 张新照片」按钮,用户点按才整表刷新。
    /// 仅数据源(来源/日期分组)切换时重置快照。
    @State private var displayItems: [CameraFileItem] = []
    @State private var displayResetID: String = "\u{0}uninitialized"
    @State private var pendingRefreshCount: Int = 0
    /// 滑动选择:格子帧(全局坐标系,仅开启滑动选择时收集,
    /// 平时不收集免得正常滚动时每帧刷新状态)+ 本次滑动是选还是取消
    /// 格子帧存引用盒,不进 @State(build 61 根治):旧版
    /// @State cellFrames 在滚动时逐帧被 Preference 改写,
    /// 每帧触发整网格重渲染,滚动被自己的状态更新拖死。
    @State private var cellFrameBox = CellFrameBox()
    /// 是否正处于 UIKit 拖动连选中(方向判定在识别器里完成,
    /// 竖滑时识别器直接 failed,根本不进这里)
    @State private var isSlideDragging = false
    /// 拖动连选(仿系统相册):起点格在 filtered 中的下标 +
    /// 拖动开始时的选择快照 + 目标方向(起点未选=整段选,
    /// 起点已选=整段取消)。每帧按快照重算起点→手指格的
    /// 连续区间,拖回去区间自然缩小,不只选手指碰过的格子。
    @State private var dragAnchorIndex: Int? = nil
    @State private var dragBaseSelection: Set<String> = []
    @State private var dragTargetSelecting: Bool = true
    @State private var lastDragRange: ClosedRange<Int>? = nil
    /// 拖动刚结束的时间:抑制松手误触发的格子单击
    @State private var lastDragEndDate: Date? = nil
    @State private var lastHapticDate: Date? = nil
    /// 边缘自动滚动:当前手指全局位置 + 滚动速度(pt/秒,带符号,
    /// 负=向上滚、正=向下滚、0=不在边缘区)
    @State private var slideFingerLocation: CGPoint? = nil
    @State private var autoScrollSpeed: CGFloat = 0

    private let pageSize = 120

    private var effectiveItems: [CameraFileItem] { displayItems }
    private var pendingNewCount: Int { pendingRefreshCount }

    /// 把最新 items 合并进显示快照:已有格子位置永不动,新文件追加末尾。
    /// 若新文件日期比快照首张更新(边拍边传新拍/重扫),不插入上方,
    /// 只计数提示刷新,避免视口上方高度变化。
    private func mergeIntoDisplay(_ newItems: [CameraFileItem]) {
        if displayResetID != resetID {
            displayResetID = resetID
            displayItems = newItems
            pendingRefreshCount = 0
            visibleLimit = pageSize
            return
        }
        if displayItems.isEmpty {
            displayItems = newItems
            return
        }
        // v5.8 分组增量正确:已不在数据源里的格子(被删/被日期组
        // 裁剪)立即移除;发现更新的拍摄日(最近组换日)立即整表
        // 刷新——旧版只追加不删除,「最近」要等全读完才准。
        // 纯追加(同组/更旧)仍只往末尾加,不顶走滚动位置。
        // 1.29:同 id 不同身份(换相机句柄撞号)整表替换,
        // 防拔尼康插索尼后预览混入上一台照片
        let displayByID = Dictionary(displayItems.map { ($0.id, $0.identityKey) },
                                     uniquingKeysWith: { first, _ in first })
        if newItems.contains(where: { item in
            if let old = displayByID[item.id] { return old != item.identityKey }
            return false
        }) {
            displayItems = newItems
            pendingRefreshCount = 0
            return
        }
        if newItems.isEmpty, !displayItems.isEmpty {
            displayItems = []
            pendingRefreshCount = 0
            return
        }
        let newIDs = Set(newItems.map { $0.id })
        let removedCount = displayItems.filter { !newIDs.contains($0.id) }.count
        let known = Set(displayItems.map { $0.id })
        let fresh = newItems.filter { !known.contains($0.id) }
        let headDay = CameraDateGrouping.dayKey(for: displayItems.first?.date)
        let hasNewerDay = fresh.contains { item in
            guard let day = CameraDateGrouping.dayKey(for: item.date),
                  let headDay else { return false }
            return day > headDay
        }
        // 1.30:扫描/补扫期间 newItems 可能暂时是子集,整表替换会让
        // 内容高度骤缩、滚动位置被顶回上方,滑不到底无限循环。
        // 删除只原地移除对应格子(其余位置不动);更新的拍摄日只
        // 计数提示刷新,不插入视口上方。
        // 1.31:重扫/补扫中途 newItems 暂时是子集时,大比例
        // 缺失不是删除而是还没读回来——整表删格会让内容高度
        // 骤缩、滚动被顶回上方(模拟验证:4800→12)。只有
        // 小比例缺失(真删除/日期组裁剪)才原地移除。
        let subsetRescan = removedCount > max(50, displayItems.count / 4)
        if removedCount > 0, !subsetRescan {
            displayItems.removeAll { !newIDs.contains($0.id) }
        }
        _ = hasNewerDay
        guard !fresh.isEmpty else { return }
        let headDate = displayItems.first?.date ?? .distantPast
        let newer = fresh.filter { ($0.date ?? .distantPast) > headDate }
        displayItems.append(contentsOf: fresh)
        pendingRefreshCount = max(pendingRefreshCount, newer.count)
    }
    private var filtered: [CameraFileItem] {
        switch filter {
        case "RAW": return effectiveItems.filter { $0.isRAW }
        case "JPG": return effectiveItems.filter { !$0.isRAW && !$0.isVideo }
        case "视频": return effectiveItems.filter { $0.isVideo }
        default: return effectiveItems
        }
    }
    /// 分页后的可见项(虚拟化:LazyVGrid 只渲染屏幕内格子,
    /// 分页再封顶已构建的格子数,数千张也不卡)
    private var visible: [CameraFileItem] { Array(filtered.prefix(visibleLimit)) }
    private var groups: [CameraDateGrouping.Group] { CameraDateGrouping.groups(from: visible) }
    private var allFilteredSelected: Bool {
        !filtered.isEmpty && filtered.allSatisfy { selection.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: isPhone ? 10 : 14) {
            toolbar
            if pendingNewCount > 0 {
                Button {
                    displayItems = items
                    pendingRefreshCount = 0
                } label: {
                    Label("有 \(pendingNewCount) 张新照片,点此刷新列表",
                          systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold)).foregroundColor(.white)
                        .lineLimit(isPhone ? 2 : 1)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .frame(minHeight: isPhone ? 44 : 0)
                        .padding(.vertical, isPhone ? 0 : 8)
                        .contentShape(Capsule())
                        .background(Theme.accent).clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
            if !summaryText.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.success)
                    Text(summaryText).font(.subheadline).foregroundColor(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Theme.success.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if filtered.isEmpty {
                emptyState
            } else {
                groupedGrid
                // 滑到底部自动加载下一页(固定高度页脚,不改变已有内容高度)
                HStack {
                    Spacer()
                    if filtered.count > visibleLimit {
                        ProgressView().tint(Theme.accent)
                        Text("正在加载更多(已显示 \(visible.count)/\(filtered.count) 张)")
                            .font(.caption).foregroundColor(Theme.textSecondary)
                    } else {
                        Text("共 \(filtered.count) 张")
                            .font(.caption).foregroundColor(Theme.textSecondary)
                    }
                    Spacer()
                }
                .frame(height: 36)
                .onAppear {
                    if filtered.count > visibleLimit {
                        visibleLimit += pageSize
                    }
                }
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { previewIndex != nil },
            set: { if !$0 { previewIndex = nil } })
        ) {
            if let previewIndex {
                TransferPreviewSheet(
                    items: visible, startIndex: min(previewIndex, max(visible.count - 1, 0)),
                    thumbnails: thumbnails, selection: $selection,
                    onPreview: onPreview,
                    onImportOne: { item in onRequestImport([item]) })
            }
        }
        .onChange(of: filter) { _, _ in
            visibleLimit = pageSize
            rangeAnchorID = nil
        }
        .onAppear { mergeIntoDisplay(items) }
        .onChange(of: items) { _, newItems in mergeIntoDisplay(newItems) }
        .onChange(of: resetID) { _, _ in mergeIntoDisplay(items) }
        .onChange(of: isImporting) { _, importing in
            // 导入结束补请求可见区缩略图(导入期间暂停,格子不会再触发 onAppear)
            if !importing {
                for item in visible.prefix(24) { onLoadThumbnail(item) }
            }
        }
        // 注意:不因 items 变化清空选择——扫描/枚举增量发布时选择必须保留
    }

    /// 筛选/操作栏。手机竖屏:两行全露出——第一行四个格式
    /// 筛选等宽,第二行张数+选择/全部导入/全选等宽。旧版单行
    /// 横向滚动把「全部导入/全选」藏到屏外,无指示不易发现。
    /// 手机横屏宽度足够,单行排开省高度。iPad 原单行不变。
    /// 只改排布,筛选/选择/导入动作与手势逻辑一字不动。
    @ViewBuilder
    private var toolbar: some View {
        if !isPhone {
            HStack(spacing: 12) {
                filterChips
                Spacer()
                Text("\(filtered.count) 张").font(.subheadline).foregroundColor(Theme.textSecondary)
                slideSelectButton
                importAllButton
                selectAllButton
            }
        } else if isPhoneLandscape {
            HStack(spacing: 8) {
                filterChips
                Spacer(minLength: 4)
                Text("\(filtered.count) 张")
                    .font(.subheadline).foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                slideSelectButton
                importAllButton
                selectAllButton
            }
        } else {
            VStack(spacing: 8) {
                filterChips
                HStack(spacing: 8) {
                    Text("\(filtered.count) 张")
                        .font(.subheadline).foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    slideSelectButton
                    importAllButton
                    selectAllButton
                }
            }
        }
    }

    private var filterChips: some View {
        HStack(spacing: isPhone ? 8 : 10) {
            ForEach(["全部", "RAW", "JPG", "视频"], id: \.self) { name in
                Button {
                    filter = name
                } label: {
                    Text(name)
                        .font(.body.weight(filter == name ? .semibold : .regular))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, isPhone ? 6 : 18)
                        .frame(minWidth: isPhone ? 0 : 72,
                               maxWidth: isPhonePortrait ? .infinity : nil,
                               minHeight: isPhone ? 44 : 52)
                        .background(filter == name ? Theme.accent : Theme.chip)
                        .foregroundColor(filter == name ? .white : Theme.ink)
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var slideSelectButton: some View {
        Button {
            slideSelect.toggle()
            rangeAnchorID = nil
            resetSlideDrag()
        } label: {
            Label(slideSelect ? "选择中" : "选择",
                  systemImage: slideSelect
                    ? "checkmark.circle.fill" : "hand.draw")
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(slideSelect ? .white : Theme.accent)
                .padding(.horizontal, isPhone ? 6 : 18)
                .frame(minWidth: isPhone ? 0 : 96,
                       maxWidth: isPhonePortrait ? .infinity : nil,
                       minHeight: isPhone ? 44 : 52)
                .background(slideSelect ? Theme.accent : Theme.chip)
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(slideSelect ? "关闭滑动选择" : "开启滑动选择")
    }

    private var importAllButton: some View {
        Button {
            onRequestImport(filtered)
        } label: {
            Text("全部导入")
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, isPhone ? 6 : 18)
                .frame(minWidth: isPhone ? 0 : 104,
                       maxWidth: isPhonePortrait ? .infinity : nil,
                       minHeight: isPhone ? 44 : 52)
                .background(filtered.isEmpty || isImporting ? Theme.textTertiary.opacity(0.35) : Theme.accent)
                .foregroundColor(.white)
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(filtered.isEmpty || isImporting)
    }

    private var selectAllButton: some View {
        Button {
            if allFilteredSelected {
                selection.subtract(filtered.map { $0.id })
            } else {
                selection.formUnion(filtered.map { $0.id })
            }
        } label: {
            Text(allFilteredSelected ? "取消全选" : "全选")
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(Theme.accent)
                .padding(.horizontal, isPhone ? 6 : 18)
                .frame(minWidth: isPhone ? 0 : 88,
                       maxWidth: isPhonePortrait ? .infinity : nil,
                       minHeight: isPhone ? 44 : 52)
                .background(Theme.chip)
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(filtered.isEmpty)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 42, weight: .light)).foregroundColor(Theme.textTertiary)
            Text(emptyHint).font(.subheadline).foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center).lineSpacing(4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, isPhoneLandscape ? 24 : (isPhone ? 36 : 54))
        .padding(.horizontal, isPhone ? 12 : 0)
    }

    private var groupedGrid: some View {
        // 无 count 动画:增量发布时格子不跳动(旧版跑马灯之一)
        LazyVStack(alignment: .leading, spacing: isPhone ? 14 : 18) {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: isPhone ? 6 : 10) {
                    HStack(spacing: 8) {
                        Text(group.title)
                            .font(.headline).foregroundColor(Theme.ink)
                        Text("\(group.items.count) 张")
                            .font(.caption).foregroundColor(Theme.textSecondary)
                        Spacer()
                        Button(group.items.allSatisfy { selection.contains($0.id) } ? "取消本组" : "全选本组") {
                            if group.items.allSatisfy({ selection.contains($0.id) }) {
                                selection.subtract(group.items.map { $0.id })
                            } else {
                                selection.formUnion(group.items.map { $0.id })
                            }
                        }
                        .font(.caption.weight(.medium)).foregroundColor(Theme.accent)
                        .padding(.horizontal, isPhone ? 10 : 0)
                        .frame(minHeight: isPhone ? 44 : 0)
                        .contentShape(Rectangle())
                    }
                    LazyVGrid(
                        columns: !isPhone
                            ? [GridItem(.adaptive(minimum: 168), spacing: 12)]
                            : (isPhoneLandscape
                                ? [GridItem(.adaptive(minimum: 118), spacing: 10)]
                                : Array(repeating: GridItem(.flexible(minimum: 0),
                                                            spacing: 8), count: 3)),
                        spacing: isPhone ? 10 : 14
                    ) {
                        ForEach(group.items) { item in
                            TransferPhotoCell(
                                item: item, thumbnail: thumbnails[item.id],
                                isLoading: thumbnailLoading.contains(item.id),
                                isFailed: thumbnailFailed.contains(item.id),
                                isSelected: selection.contains(item.id),
                                isImported: ImportLedger.isImported(item),
                                isAnchor: slideSelect && rangeAnchorID == item.id,
                                slideSelect: slideSelect,
                                onToggleSelect: { handleCellTap(item) },
                                onPreview: {
                                    guard !slideSelect else { return }
                                    previewIndex = visible.firstIndex { $0.id == item.id }
                                })
                            .equatable()
                            .background(GeometryReader { geo in
                                Color.clear.preference(
                                    key: CellFramePreferenceKey.self,
                                    // 全局坐标与手指全局位置直接比对;
                                    // 未开滑动选择时不收集,正常滚动
                                    // 不触发逐帧状态刷新
                                    value: slideSelect
                                        ? [item.id: geo.frame(in: .global)]
                                        : [:])
                            })
                            .contextMenu {
                                let targets = selection.contains(item.id)
                                    ? effectiveItems.filter { selection.contains($0.id) }
                                    : [item]
                                Button {
                                    onContextAction?(.editor(.pixCake), targets)
                                } label: {
                                    Label("导入像素蛋糕(\(targets.count) 张)",
                                          systemImage: ExternalEditor.pixCake.icon)
                                }
                                Button {
                                    onContextAction?(.editor(.lightroom), targets)
                                } label: {
                                    Label("导入 Lightroom(\(targets.count) 张)",
                                          systemImage: ExternalEditor.lightroom.icon)
                                }
                                Button {
                                    onContextAction?(.editor(.share), targets)
                                } label: {
                                    Label("分享…", systemImage: ExternalEditor.share.icon)
                                }
                                Divider()
                                Button(role: .destructive) {
                                    onContextAction?(.delete, targets)
                                } label: {
                                    Label("删除机内照片", systemImage: "trash")
                                }
                            }
                            .onAppear {
                                onLoadThumbnail(item)
                                // 1.30:接近已显示末尾就预加载下一页,
                                // 不只靠页脚 onAppear(页脚被新内容
                                // 顶出视口后不再触发,滑不到底)
                                if filtered.count > visibleLimit,
                                   let idx = visible.firstIndex(where: { $0.id == item.id }),
                                   idx >= visible.count - 24 {
                                    visibleLimit += pageSize
                                }
                            }
                        }
                    }
                }
            }
        }
        .onPreferenceChange(CellFramePreferenceKey.self) { frames in
            // 只写引用盒,不触发视图更新(见 cellFrameBox 注释)
            cellFrameBox.frames = frames
            // 自动滚动把新格子送到静止的手指下时,帧一更新就
            // 立即按新帧重算连选区间,不等手指再动
            if isSlideDragging, let finger = slideFingerLocation {
                applyDragRange(at: finger, frames: frames)
            }
        }
        // 选择模式拖动连选(build 61 重做,仿系统相册):
        // 不再用 SwiftUI DragGesture——minimumDistance 0 的
        // DragGesture 挂在 ScrollView 内容上会赢下手势仲裁,
        // simultaneousGesture 也救不回滚动(实机:开选择就
        // 滑不动)。改 UIKit 自定义识别器挂在 ScrollView
        // 本体上,与滚动 pan 同时识别:竖滑识别器 failed
        // 滚动无缝继续;横滑/斜滑识别器 began 并冻结滚动
        // (恢复起手 offset 防跳),边缘靠程序化自动滚动。
        .background(SlideSelectGestureInstaller(
            enabled: slideSelect,
            box: scrollBox,
            onBegan: { start, current in
                handleSlideBegan(start: start, current: current)
            },
            onChanged: { point in handleSlideChanged(point) },
            onEnded: { handleSlideEnded() },
            canBeginAt: { point in
                // 只能从照片格起手连选,工具栏/日期区横滑不触发
                cellFrameBox.frames.values.contains { $0.contains(point) }
            }))
        // 边缘自动滚动节拍:30ms 一步,手指静止停在边缘也持续滚
        .onReceive(Timer.publish(every: 0.03, on: .main, in: .common)
            .autoconnect()) { _ in
            autoScrollTick()
        }
        .onChange(of: slideSelect) { _, enabled in
            if !enabled {
                rangeAnchorID = nil
                resetSlideDrag()
            }
        }
        .onDisappear { resetSlideDrag() }
    }

    /// 格子单击:普通模式切换选中;选择模式走点选连选——
    /// 第一下设起点(橙圈+粘性栏提示,不改选择),正常滚动后
    /// 点最后一张整段连选并清起点;再点起点取消起点。
    /// 拖动刚结束 0.35 秒内的单击视为松手误触,忽略。
    private func handleCellTap(_ item: CameraFileItem) {
        guard slideSelect else {
            if selection.contains(item.id) { selection.remove(item.id) }
            else { selection.insert(item.id) }
            return
        }
        if let ended = lastDragEndDate,
           Date().timeIntervalSince(ended) < 0.35 { return }
        if rangeAnchorID == item.id {
            rangeAnchorID = nil
            return
        }
        if let anchorID = rangeAnchorID,
           let anchorIndex = filtered.firstIndex(where: { $0.id == anchorID }),
           let itemIndex = filtered.firstIndex(where: { $0.id == item.id }) {
            let range = min(anchorIndex, itemIndex)...max(anchorIndex, itemIndex)
            let before = selection.count
            selection.formUnion(filtered[range].map { $0.id })
            rangeAnchorID = nil
            if selection.count != before { hapticTick() }
        } else {
            rangeAnchorID = item.id
            hapticTick()
        }
    }

    /// 轻触感反馈,节流避免连选时震个不停
    private func hapticTick() {
        if let last = lastHapticDate,
           Date().timeIntervalSince(last) < 0.06 { return }
        lastHapticDate = Date()
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func resetSlideDrag() {
        isSlideDragging = false
        dragAnchorIndex = nil
        dragBaseSelection = []
        lastDragRange = nil
        slideFingerLocation = nil
        autoScrollSpeed = 0
    }

    /// UIKit 识别器已判定为连选(横滑/斜滑)才回调到这里;
    /// 竖滑识别器 failed,滚动从未被打断。起点格按起手点
    /// 命中,目标方向由起点格当前选中态决定(仿系统相册)。
    private func handleSlideBegan(start: CGPoint, current: CGPoint) {
        isSlideDragging = true
        dragBaseSelection = selection
        lastDragRange = nil
        rangeAnchorID = nil
        if let hit = cellFrameBox.frames.first(where: {
            $0.value.contains(start)
        })?.key {
            dragAnchorIndex = filtered.firstIndex(where: { $0.id == hit })
            dragTargetSelecting = !selection.contains(hit)
        } else if let hit = cellFrameBox.frames.first(where: {
            $0.value.contains(current)
        })?.key {
            dragAnchorIndex = filtered.firstIndex(where: { $0.id == hit })
            dragTargetSelecting = !selection.contains(hit)
        } else {
            dragAnchorIndex = nil
        }
        slideFingerLocation = current
        autoScrollSpeed = edgeScrollSpeed(for: current)
        applyDragRange(at: current, frames: cellFrameBox.frames)
    }

    private func handleSlideChanged(_ point: CGPoint) {
        guard isSlideDragging else { return }
        slideFingerLocation = point
        autoScrollSpeed = edgeScrollSpeed(for: point)
        applyDragRange(at: point, frames: cellFrameBox.frames)
    }

    private func handleSlideEnded() {
        // 只有真正连选过的拖动才抑制随后的松手单击
        if isSlideDragging { lastDragEndDate = Date() }
        resetSlideDrag()
    }

    /// 按拖动起点快照重算「起点格→手指格」连续区间
    /// (filtered 顺序,含两端):目标方向整段选/整段取消,
    /// 区间外恢复快照——拖回去区间缩小、已选的自动退回。
    /// 区间没变不更新选择状态,避免无谓重绘。
    private func applyDragRange(at point: CGPoint,
                                frames: [String: CGRect]) {
        guard isSlideDragging,
              let anchorIndex = dragAnchorIndex,
              filtered.indices.contains(anchorIndex),
              let hit = frames.first(where: {
                  $0.value.contains(point)
              })?.key,
              let hitIndex = filtered.firstIndex(where: { $0.id == hit })
        else { return }
        let range = min(anchorIndex, hitIndex)...max(anchorIndex, hitIndex)
        guard range != lastDragRange else { return }
        lastDragRange = range
        var next = dragBaseSelection
        let ids = filtered[range].map { $0.id }
        if dragTargetSelecting {
            next.formUnion(ids)
        } else {
            next.subtract(ids)
        }
        guard next != selection else { return }
        let before = selection.count
        selection = next
        if selection.count != before { hapticTick() }
    }

    /// 手指离视口上/下边缘越近滚得越快;不在边缘区返回 0。
    /// 视口取外层 ScrollView 在窗口中的帧(扣掉上下安全区
    /// 内缩,底部导入栏不算边缘);找不到 ScrollView 时视口
    /// 退回窗口边界(但程序化滚动仍需 ScrollView 本体,
    /// 找不到时 autoScrollTick 直接跳过,不误滚)。
    private func edgeScrollSpeed(for location: CGPoint) -> CGFloat {
        var viewportTop: CGFloat = 0
        var viewportBottom: CGFloat = 0
        if let scrollView = scrollBox.scrollView, scrollView.window != nil {
            let frame = scrollView.convert(scrollView.bounds, to: nil)
            viewportTop = frame.minY + scrollView.adjustedContentInset.top
            viewportBottom = frame.maxY - scrollView.adjustedContentInset.bottom
        } else if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            viewportTop = window.safeAreaInsets.top
            viewportBottom = window.bounds.height - window.safeAreaInsets.bottom
        } else {
            return 0
        }
        // 边缘区 120pt;矮视口(横屏手机/分屏)按视口高缩放,
        // 保证中间始终留有不滚动的安全带
        let viewportHeight = viewportBottom - viewportTop
        guard viewportHeight > 160 else { return 0 }
        let edgeZone = min(120, viewportHeight / 3)
        let topDistance = location.y - viewportTop
        let bottomDistance = viewportBottom - location.y
        if topDistance < edgeZone {
            let depth = min(max((edgeZone - topDistance) / edgeZone, 0), 1)
            return -(100 + 660 * depth * depth)
        }
        if bottomDistance < edgeZone {
            let depth = min(max((edgeZone - bottomDistance) / edgeZone, 0), 1)
            return 100 + 660 * depth * depth
        }
        return 0
    }

    /// 自动滚动一步(仅水平锁定连选中,30ms 一拍):程序化
    /// 改外层 ScrollView 的 offset,速度随手指压入边缘区
    /// 深度二次方爬升、上限约 760pt/秒;手指静止停在边缘
    /// 也持续滚,新格子帧更新后由 onPreferenceChange 续选
    /// 延长区间。到顶/到底停在边界,分页出新内容后继续。
    private func autoScrollTick() {
        guard slideSelect, isSlideDragging, autoScrollSpeed != 0,
              let finger = slideFingerLocation,
              let scrollView = scrollBox.scrollView else { return }
        let minOffsetY = -scrollView.adjustedContentInset.top
        let maxOffsetY = max(minOffsetY,
                             scrollView.contentSize.height
                                 + scrollView.adjustedContentInset.bottom
                                 - scrollView.bounds.height)
        let targetY = min(max(scrollView.contentOffset.y
                                  + autoScrollSpeed * 0.03,
                              minOffsetY),
                          maxOffsetY)
        if targetY != scrollView.contentOffset.y {
            scrollView.setContentOffset(
                CGPoint(x: scrollView.contentOffset.x, y: targetY),
                animated: false)
        }
        applyDragRange(at: finger, frames: cellFrameBox.frames)
    }
}

/// 照片页外层 ScrollView 的弱引用盒:滑动选择边缘自动滚动
/// 需要程序化滚动,而 SwiftUI ScrollView 无增量 offset API
/// (部署目标 iOS 17,scrollPosition 只有 id 定位)。
final class PhotoScrollBox {
    weak var scrollView: UIScrollView?
}

/// 挂在滚动内容背景里,沿 superview 链找到外层 ScrollView
/// 存入弱引用盒;不绘制、不拦截触摸。
struct PhotoScrollFinder: UIViewRepresentable {
    let box: PhotoScrollBox

    func makeUIView(context: Context) -> FinderView {
        let view = FinderView()
        view.box = box
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: FinderView, context: Context) {
        uiView.box = box
        uiView.findScrollView()
    }

    final class FinderView: UIView {
        var box: PhotoScrollBox?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            findScrollView()
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            findScrollView()
        }

        func findScrollView() {
            // 不做 nil-only 守卫:旧引用可能已失效/指错层级
            // (页面重建、横竖屏),每次都重新沿祖先链找,
            // 优先内容高过视口、真正可滚的那个,没有就取
            // 第一个;一个都找不到则清掉,免得滚错对象。
            var candidates: [UIScrollView] = []
            var current: UIView? = superview
            while let view = current {
                if let scrollView = view as? UIScrollView {
                    candidates.append(scrollView)
                }
                current = view.superview
            }
            box?.scrollView = candidates.first(where: {
                $0.contentSize.height > $0.bounds.height
            }) ?? candidates.first
        }
    }
}


/// 格子帧引用盒:Preference 回调只写这里,不触发 SwiftUI
/// 更新。滚动时格子全局帧逐帧变化,若进 @State 会逐帧
/// 重渲染整网格,把滚动拖死(build 60 实机滑不动主因之一)。
final class CellFrameBox {
    var frames: [String: CGRect] = [:]
}

/// 方向判定拖动识别器(仿系统相册连选):
/// - 与 ScrollView 的 pan 同时识别(delegate 放行);
/// - 移动未超 12pt 保持 possible,滚动照常跟手;
/// - 竖直占优(|dy| > |dx| × 1.19,约偏离横向 50° 以外)
///   立即 failed——滚动 pan 已在同时识别中,无缝接管,
///   列表从头到尾没被打断;
/// - 横滑/斜滑进入 began:协调器冻结滚动并恢复起手
///   offset(消除判定前 12pt 的滚动位移),之后手指
///   拖到边缘靠程序化自动滚动续选。
final class DirectionalSlideRecognizer: UIGestureRecognizer {
    private(set) var startPoint: CGPoint = .zero
    private(set) var currentPoint: CGPoint = .zero
    private(set) var startContentOffset: CGPoint = .zero
    private var trackedTouch: UITouch?
    /// 起手点是否允许连选(须落在照片格上);判定在识别器
    /// 内部做,不用 delegate shouldBegin——它可能在起手点
    /// 记录前就被咨询,会误杀全部连选。
    var canBeginAt: ((CGPoint) -> Bool)?

    override func touchesBegan(_ touches: Set<UITouch>,
                               with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard trackedTouch == nil, touches.count == 1,
              let touch = touches.first else {
            state = .failed
            return
        }
        trackedTouch = touch
        startPoint = touch.location(in: nil)
        currentPoint = startPoint
        if let scrollView = view as? UIScrollView {
            startContentOffset = scrollView.contentOffset
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>,
                               with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let touch = trackedTouch, touches.contains(touch) else {
            return
        }
        currentPoint = touch.location(in: nil)
        switch state {
        case .possible:
            let dx = currentPoint.x - startPoint.x
            let dy = currentPoint.y - startPoint.y
            guard max(abs(dx), abs(dy)) > 12 else { return }
            // 右侧滚动条带起手直接判滚动,留一条纯滚动通道
            let viewportWidth = view?.window?.bounds.width
                ?? UIScreen.main.bounds.width
            if startPoint.x >= viewportWidth - 28 {
                state = .failed
            } else if abs(dy) > abs(dx) * 1.19 {
                state = .failed
            } else if canBeginAt?(startPoint) == false {
                state = .failed
            } else {
                state = .began
            }
        case .began, .changed:
            state = .changed
        default:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>,
                               with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let touch = trackedTouch, touches.contains(touch) else {
            return
        }
        currentPoint = touch.location(in: nil)
        state = (state == .began || state == .changed) ? .ended : .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>,
                                   with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        state = (state == .began || state == .changed)
            ? .cancelled : .failed
    }

    override func reset() {
        super.reset()
        trackedTouch = nil
    }
}

/// 把 DirectionalSlideRecognizer 装到外层 ScrollView 本体上。
/// 协调器负责:与滚动 pan 同时识别、连选开始冻结滚动并
/// 恢复起手 offset、结束恢复滚动。enabled=false 时识别器
/// 禁用,滚动/单击/双击/长按与普通模式完全一致。
struct SlideSelectGestureInstaller: UIViewRepresentable {
    let enabled: Bool
    let box: PhotoScrollBox
    var onBegan: (CGPoint, CGPoint) -> Void
    var onChanged: (CGPoint) -> Void
    var onEnded: () -> Void
    var canBeginAt: (CGPoint) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleUIView(_ uiView: InstallerView,
                                coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.coordinator = context.coordinator
        view.box = box
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onBegan = onBegan
        coordinator.onChanged = onChanged
        coordinator.onEnded = onEnded
        coordinator.canBeginAt = canBeginAt
        coordinator.enabled = enabled
        coordinator.syncCanBegin()
        uiView.coordinator = coordinator
        uiView.box = box
        uiView.install()
    }

    final class InstallerView: UIView {
        var coordinator: Coordinator?
        var box: PhotoScrollBox?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            install()
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            install()
        }

        func install() {
            guard window != nil, let coordinator else { return }
            var candidates: [UIScrollView] = []
            var current: UIView? = superview
            while let view = current {
                if let scrollView = view as? UIScrollView {
                    candidates.append(scrollView)
                }
                current = view.superview
            }
            let scrollView = candidates.first(where: {
                $0.contentSize.height > $0.bounds.height
            }) ?? candidates.first
            box?.scrollView = scrollView
            coordinator.attach(to: scrollView)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onBegan: ((CGPoint, CGPoint) -> Void)?
        var onChanged: ((CGPoint) -> Void)?
        var onEnded: (() -> Void)?
        var canBeginAt: ((CGPoint) -> Bool)?
        var enabled = false {
            didSet {
                recognizer?.isEnabled = enabled
                if !enabled { endSelecting() }
            }
        }
        private var recognizer: DirectionalSlideRecognizer?
        private weak var attachedScrollView: UIScrollView?
        private var selecting = false

        func syncCanBegin() {
            recognizer?.canBeginAt = canBeginAt
        }

        func detach() {
            endSelecting()
            if let recognizer {
                attachedScrollView?.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            attachedScrollView = nil
        }

        private func endSelecting() {
            guard selecting else { return }
            selecting = false
            attachedScrollView?.isScrollEnabled = true
            onEnded?()
        }

        func attach(to scrollView: UIScrollView?) {
            guard let scrollView else { return }
            if attachedScrollView === scrollView, recognizer != nil {
                recognizer?.isEnabled = enabled
                return
            }
            if let recognizer {
                attachedScrollView?.removeGestureRecognizer(recognizer)
            }
            let recognizer = DirectionalSlideRecognizer(
                target: self, action: #selector(handle(_:)))
            recognizer.delegate = self
            recognizer.cancelsTouchesInView = true
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.isEnabled = enabled
            recognizer.canBeginAt = canBeginAt
            scrollView.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
            attachedScrollView = scrollView
        }

        @objc private func handle(_ recognizer: DirectionalSlideRecognizer) {
            switch recognizer.state {
            case .began:
                selecting = true
                // 冻结原生滚动并消除方向判定前滚动已走的位移,
                // 画面回到起手位置,连选区间从起点格算起;
                // 边缘续选走程序化 offset,不受 isScrollEnabled
                // 影响(setContentOffset 始终可用)。
                if let scrollView = attachedScrollView {
                    scrollView.isScrollEnabled = false
                    scrollView.setContentOffset(
                        recognizer.startContentOffset, animated: false)
                }
                onBegan?(recognizer.startPoint, recognizer.currentPoint)
            case .changed:
                onChanged?(recognizer.currentPoint)
            case .ended, .cancelled:
                endSelecting()
            default:
                break
            }
        }

        /// 只与 ScrollView 自己的 pan 同时识别;其余手势
        /// (格子长按菜单等)不放行,避免互相打架。
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            other === attachedScrollView?.panGestureRecognizer
        }
    }
}

/// 格子点按手势:选择模式只单击(无双击等待延迟),
/// 普通模式单击选择 + 双击预览。
private struct CellTapGestures: ViewModifier {
    let slideSelect: Bool
    let onTap: () -> Void
    let onDoubleTap: () -> Void

    func body(content: Content) -> some View {
        if slideSelect {
            content.onTapGesture(count: 1) { onTap() }
        } else {
            content
                .onTapGesture(count: 2) { onDoubleTap() }
                .onTapGesture(count: 1) { onTap() }
        }
    }
}

struct TransferPhotoCell: View, Equatable {
    // 缩略图字典高频更新时,未变化的格子不重绘,网格不跳
    static func == (lhs: TransferPhotoCell, rhs: TransferPhotoCell) -> Bool {
        lhs.item == rhs.item
            && lhs.thumbnail === rhs.thumbnail
            && lhs.isLoading == rhs.isLoading
            && lhs.isFailed == rhs.isFailed
            && lhs.isSelected == rhs.isSelected
            && lhs.isImported == rhs.isImported
            && lhs.isAnchor == rhs.isAnchor
            && lhs.slideSelect == rhs.slideSelect
    }

    let item: CameraFileItem
    let thumbnail: UIImage?
    let isLoading: Bool
    let isFailed: Bool
    let isSelected: Bool
    let isImported: Bool
    /// 点选连选起点:橙圈 + 「起点」徽标
    var isAnchor: Bool = false
    /// 选择模式下只挂单击手势(无双击预览等待,点选即时响应)
    var slideSelect: Bool = false
    let onToggleSelect: () -> Void
    let onPreview: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumbnail {
                        AspectFillImage(image: Image(uiImage: thumbnail))
                    } else {
                        ZStack {
                            LinearGradient(
                                colors: [Color(red: 0.902, green: 0.941, blue: 1.000),
                                         Color(red: 0.800, green: 0.871, blue: 0.969)],
                                startPoint: .topLeading, endPoint: .bottomTrailing)
                            VStack(spacing: 6) {
                                if isLoading {
                                    ProgressView().tint(Theme.accent)
                                } else {
                                    Image(systemName: item.isVideo ? "film" : "camera.aperture")
                                        .font(.title2).foregroundColor(Theme.textSecondary)
                                }
                                Text(isFailed ? "预览加载失败" : item.badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(Theme.textSecondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(4.0 / 3.0, contentMode: .fit)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isAnchor ? Color.orange
                            : (isSelected ? Theme.accent : Theme.hairline),
                            lineWidth: isAnchor || isSelected ? 3 : 1)
                    .allowsHitTesting(false))
                .overlay(alignment: .bottomLeading) {
                    if isAnchor {
                        Text("起点")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.orange).foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(8).allowsHitTesting(false)
                    }
                }

                ZStack {
                    Circle().fill(isSelected ? Theme.accent : Theme.ink.opacity(0.40))
                        .frame(width: 28, height: 28)
                    Image(systemName: isSelected ? "checkmark" : "plus")
                        .font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                }
                .shadow(color: Theme.ink.opacity(0.28), radius: 4, y: 2)
                .padding(8)
                .allowsHitTesting(false)

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.badge)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.ink.opacity(0.60)).foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        if isImported {
                            Text("已导入")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Theme.success.opacity(0.9)).foregroundColor(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    Spacer()
                }
                .padding(8).allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).font(.caption.weight(.medium))
                    .foregroundColor(Theme.ink).lineLimit(1)
                Text("\(item.sizeText)\(item.dateText.isEmpty ? "" : " · \(item.dateText)")")
                    .font(.caption2).foregroundColor(Theme.textSecondary).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        // 普通模式:双击大图预览,单击选择/取消(单击略有延迟属正常)
        // 选择模式:只有单击(点选连选),不挂双击,点选即时响应
        .modifier(CellTapGestures(slideSelect: slideSelect,
                                  onTap: onToggleSelect,
                                  onDoubleTap: onPreview))
    }
}

// MARK: - 大图预览(左右滑动)

struct TransferPreviewSheet: View {
    let items: [CameraFileItem]
    let startIndex: Int
    let thumbnails: [String: UIImage]
    @Binding var selection: Set<String>
    let onPreview: (CameraFileItem) async -> UIImage?
    let onImportOne: (CameraFileItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var isPhone: Bool {
        sizeClass == .compact || verticalSizeClass == .compact
    }
    @State private var index: Int = 0

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.027, green: 0.051, blue: 0.102).ignoresSafeArea()
                TabView(selection: $index) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        TransferPreviewPage(item: item, thumbnail: thumbnails[item.id],
                                            onPreview: onPreview)
                            .tag(i)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            }
            .navigationTitle(items.indices.contains(index) ? items[index].name : "预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if items.indices.contains(index) {
                        let item = items[index]
                        HStack(spacing: 14) {
                            Button {
                                if selection.contains(item.id) { selection.remove(item.id) }
                                else { selection.insert(item.id) }
                            } label: {
                                Image(systemName: selection.contains(item.id)
                                      ? "checkmark.circle.fill" : "circle")
                                    .frame(width: isPhone ? 44 : nil,
                                           height: isPhone ? 44 : nil)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(selection.contains(item.id) ? "取消选择" : "选择")
                            Button("导入这张") {
                                // 先关预览,再走统一导入入口(已导入会弹窗确认)
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                    onImportOne(item)
                                }
                            }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if items.indices.contains(index) {
                    let item = items[index]
                    HStack(spacing: isPhone ? 8 : 12) {
                        Text("\(index + 1) / \(items.count)")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        if ImportLedger.isImported(item) {
                            Text("已导入过").foregroundColor(Theme.success)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        Text("\(item.badge) · \(item.sizeText)\(item.dateText.isEmpty ? "" : " · \(item.dateText)")")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .font(.caption).foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, isPhone ? 12 : 18)
                    .padding(.vertical, 10)
                    .background(Theme.ink.opacity(0.60))
                }
            }
        }
        .onAppear { index = startIndex }
    }
}

struct TransferPreviewPage: View {
    let item: CameraFileItem
    let thumbnail: UIImage?
    let onPreview: (CameraFileItem) async -> UIImage?
    @State private var image: UIImage?
    @State private var loading = false

    var body: some View {
        ZStack {
            if let shown = image ?? thumbnail {
                AspectFitImageView(image: shown)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "photo").font(.largeTitle).foregroundColor(.white.opacity(0.5))
                    Text(item.name).font(.caption).foregroundColor(.white.opacity(0.7))
                }
            }
            if loading {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("正在加载高清预览…").font(.caption).foregroundColor(.white)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Theme.ink.opacity(0.60)).clipShape(Capsule())
                    .padding(.bottom, 18)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: item.id) {
            guard image == nil else { return }
            loading = true
            image = await onPreview(item)
            loading = false
        }
    }
}

// MARK: - 已导入大图预览(双击放大,左右滑动)

/// 与照片网格 TransferPreviewSheet 同样式:深色底、分页
/// 左右滑动、底部序号+信息。图片从本地原图副本降采样
/// 加载(RAW 取内嵌预览);无本地副本时显示占位说明。
struct ImportedPreviewSheet: View {
    let records: [ImportedRecord]
    let startIndex: Int
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var isPhone: Bool {
        sizeClass == .compact || verticalSizeClass == .compact
    }
    @State private var index: Int = 0

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.027, green: 0.051, blue: 0.102).ignoresSafeArea()
                TabView(selection: $index) {
                    ForEach(Array(records.enumerated()), id: \.element.id) { i, record in
                        ImportedPreviewPage(record: record)
                            .tag(i)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            }
            .navigationTitle(records.indices.contains(index) ? records[index].name : "预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if records.indices.contains(index) {
                    let record = records[index]
                    HStack(spacing: isPhone ? 8 : 12) {
                        Text("\(index + 1) / \(records.count)")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        Text("\(record.badge) · \(record.source) · \(record.importedTimeText)")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .font(.caption).foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, isPhone ? 12 : 18)
                    .padding(.vertical, 10)
                    .background(Theme.ink.opacity(0.60))
                }
            }
        }
        .onAppear { index = startIndex }
    }
}

struct ImportedPreviewPage: View {
    let record: ImportedRecord
    @State private var image: UIImage?
    @State private var loading = false
    @State private var loadFailed = false

    var body: some View {
        ZStack {
            if let image {
                AspectFitImageView(image: image)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: record.isVideo ? "film" : "photo")
                        .font(.largeTitle).foregroundColor(.white.opacity(0.5))
                    Text(record.name).font(.caption)
                        .foregroundColor(.white.opacity(0.7))
                    if loadFailed {
                        Text(record.localURL == nil
                             ? "没有保留本地原图副本,无法放大预览(照片已在系统相册)"
                             : "预览加载失败")
                            .font(.caption2).foregroundColor(.white.opacity(0.6))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                }
            }
            if loading {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("正在加载高清预览…").font(.caption).foregroundColor(.white)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Theme.ink.opacity(0.60)).clipShape(Capsule())
                    .padding(.bottom, 18)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: record.id) {
            guard image == nil, !record.isVideo,
                  let url = record.localURL else {
                if record.localURL == nil || record.isVideo { loadFailed = true }
                return
            }
            loading = true
            let loaded = await Task.detached(priority: .userInitiated) {
                ImageDownscaler.image(fromFile: url, maxPixel: 2048)
            }.value
            image = loaded
            loadFailed = loaded == nil
            loading = false
        }
    }
}
