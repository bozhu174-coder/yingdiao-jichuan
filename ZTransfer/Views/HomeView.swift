import SwiftUI
import UIKit
import PhotosUI
import Vision
import AVFoundation

/// 连接页:相机卡(型号+机身实拍图)+ 有线/无线两张连接卡,带阶段步骤条。
struct HomeView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    /// 手机布局:H 或 V 任一 compact(iPhone 横屏 V=compact,
    /// Max/Plus 横屏 H=regular 不能当 iPad);平板 regular 原样。
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    @EnvironmentObject private var wired: WiredCameraManager
    @EnvironmentObject private var wireless: WirelessCameraManager
    @EnvironmentObject private var log: LogStore
    /// 品牌(v5.3):最简单的 @State,启动时从 UserDefaults 读,点击直接改+写回。
    /// 不再用 @AppStorage + 自定义 Binding 间接层(真机出现过点了不切换)。
    @State private var brand: CameraBrand = .persisted
    @AppStorage("dateRangeFilter") private var dateRangeRaw: String = DateRangeFilter.lastDay.rawValue
    @AppStorage("cameraHostNikon") private var nikonHost: String = "192.168.1.1"
    @AppStorage("cameraHostSony") private var sonyHost: String = "192.168.122.1"
    /// 索尼访问认证凭据(1.4 起,1.5 加指纹):只存钥匙串,不存
    /// UserDefaults,密码/指纹不写日志。1.5 起 SSH 隧道已实现,
    /// 用户名/密码/指纹三项齐全才能走隧道连接。
    @State private var sonyAuthUsername: String = ""
    @State private var sonyAuthPassword: String = ""
    @State private var sonyAuthFingerprint: String = ""
    @State private var sonyAuthStatus: String = ""
    /// 凭据易填(1.5):照片识别 / 扫码先出核对表,确认才填入
    /// 输入框,绝不自动保存到钥匙串;识别内容不写日志。
    @State private var credentialPhotoItem: PhotosPickerItem?
    @State private var isRecognizingCredentialPhoto = false
    @State private var pendingCredentialDraft: SonyCredentialDraft?
    @State private var showQRScanner = false
    @State private var showCredentialCamera = false
    @State private var credentialNotice: String?
    @State private var sonyProfiles: [SonyCredentialStore.Profile] = []
    @State private var sonyAuthExpanded = false
    private func reloadSonyProfiles() {
        Task { let all = await SonyCredentialStore.loadAllAsync()
            await MainActor.run { sonyProfiles = all } }
    }

    /// 指纹格式警告(nil=空或格式正常):SHA256 指纹 Base64 无填充
    /// 应为 43 位。只警告不拦截保存——相机显示格式若有出入,
    /// 连接时以与相机实际指纹核对为准。
    private var sonyFingerprintWarning: String? {
        let normalized = SonyCredentialStore.normalizeFingerprint(sonyAuthFingerprint)
        guard !normalized.isEmpty,
              !SonyCredentialStore.isValidFingerprint(sonyAuthFingerprint) else {
            return nil
        }
        return "指纹格式看起来不对:规范化后应为 43 位 Base64 字符"
            + "(当前 \(normalized.count) 位,可带 SHA256: 前缀)。"
            + "请对照相机 访问身份验证信息 完整抄录,少一位或抄错一位都会连不上。"
    }
    var onGoPhotos: () -> Void = {}

    /// 点击品牌:界面状态永远立刻切换(忙碌/已连接也不例外),
    /// 管理器只在空闲时同步,避免重连用新品牌配旧连接。
    private func selectBrand(_ newBrand: CameraBrand) {
        guard newBrand != brand else { return }
        brand = newBrand
        UserDefaults.standard.set(newBrand.rawValue, forKey: "cameraBrand")
        log.append("[连接] 品牌切换为 \(newBrand.displayName)(默认 IP \(newBrand.defaultHost))")
        wireless.applySelectedBrand(newBrand)
        wired.setBrand(newBrand)
    }
    private var dateRangeBinding: Binding<DateRangeFilter> {
        Binding(
            get: { DateRangeFilter(rawValue: dateRangeRaw) ?? .lastDay },
            set: { dateRangeRaw = $0.rawValue })
    }
    /// IP 按品牌分别记住,切换品牌自动换默认 IP
    private var hostBinding: Binding<String> {
        brand == .nikon ? $nikonHost : $sonyHost
    }
    private var host: String { brand == .nikon ? nikonHost : sonyHost }

    /// IP/主机名基本校验:纯数字点分必须是合法 IPv4,其余允许主机名
    static func isValidHost(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, host.count <= 253 else { return false }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count == 4 && parts.allSatisfy {
                !$0.isEmpty && $0.count <= 3 && (Int($0).map { $0 <= 255 } ?? false)
            }
        }
        return host.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
    }

    // 1.17 品牌隔离:只认与当前品牌页一致的实际会话,
    // 索尼连着时切到尼康页绝不显示已连接/固件/Wi-Fi。
    private var wiredUsable: Bool {
        wired.sessionBrand == brand
            && (wired.stage == .ready || wired.stage == .transferring
                || (wired.isEnumerating && wired.enumeratedCount > 0))
    }
    private var wirelessUsable: Bool {
        wireless.sessionBrand == brand
            && (wireless.stage == .ready || wireless.stage == .transferring)
    }
    private var anyConnected: Bool { wiredUsable || wirelessUsable }
    private var wiredDisplayStage: ConnectionStage {
        wired.sessionBrand == nil || wired.sessionBrand == brand ? wired.stage : .idle
    }
    private var wirelessDisplayStage: ConnectionStage {
        wireless.sessionBrand == nil || wireless.sessionBrand == brand ? wireless.stage : .idle
    }
    /// 本品牌页是否该显示该通道状态:实际会话或最近尝试品牌
    /// 与所选一致才显示,另一品牌状态/文案一律不串页。
    private var wiredRelevant: Bool {
        (wired.sessionBrand ?? wired.brand) == brand
    }
    private var wirelessRelevant: Bool {
        (wireless.sessionBrand ?? wireless.brand) == brand
    }
    private var wiredActive: Bool { wiredUsable }
    private var wirelessActive: Bool {
        wirelessRelevant
            && (wireless.stage == .ready || wireless.stage == .transferring
                || wireless.isListing)
    }
    private var modelText: String {
        // 只显示与当前品牌一致的已连接型号,切换品牌后不残留旧品牌型号
        let candidates = [wireless.sessionBrand == brand ? wireless.cameraModelText : "",
                          wired.sessionBrand == brand ? wired.cameraModelText : ""]
        for text in candidates where !text.isEmpty {
            if brand == .sony, text.hasPrefix("Sony") { return text }
            if brand == .nikon, text.hasPrefix("Nikon") { return text }
        }
        return brand.defaultModelText
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(spacing: isPhoneLayout ? 12 : 16) {
                SectionHeader(
                    title: "连接相机",
                    subtitle: "有线最快最稳;无线适合临时挑几张。连上后到「照片」页预览、选择、导入相册。")
                // 指纹不一致对比卡置顶(1.11):失败后不用下滑找,
                // 出现时自动滚到顶部。注意指纹大小写敏感,OCR
                // 易把末位小写 s 认成大写 S 之类。
                if brand == .sony, let mismatch = wireless.fingerprintMismatch {
                    fingerprintMismatchCard(mismatch)
                        .id("fingerprintMismatchCard")
                }
                BrandSelector(brand: brand, onSelect: selectBrand)
                cameraCard
                Card { DateRangeSelector(range: dateRangeBinding) }
                wiredCard
                wirelessCard
                tipsCard
            }
            .padding(.horizontal, isPhoneLayout ? 14 : 20)
            .padding(.vertical, isPhoneLandscape ? 10 : isPhoneLayout ? 14 : 20)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: wireless.fingerprintMismatch) { _, mismatch in
            guard mismatch != nil else { return }
            withAnimation {
                proxy.scrollTo("fingerprintMismatchCard", anchor: .top)
            }
        }
        }
        .background(Theme.background)
        .navigationTitle("影调即传")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // 迁移 v3 的单一 IP 到尼康品牌下
            if let legacy = UserDefaults.standard.string(forKey: "cameraHost"),
               !legacy.isEmpty,
               UserDefaults.standard.string(forKey: "cameraHostNikon") == nil {
                nikonHost = legacy
            }
            // 钥匙串同步 IPC 不上主线程:此前 onAppear 里同步
            // SecItemCopyMatching,冷启动/系统繁忙时堵首帧。
            // 异步读回后只填空字段,不覆盖用户已输入的内容。
            Task {
                guard let saved = await SonyCredentialStore.loadAsync()
                else { return }
                await MainActor.run {
                    if sonyAuthUsername.isEmpty {
                        sonyAuthUsername = saved.username
                    }
                    if sonyAuthPassword.isEmpty {
                        sonyAuthPassword = saved.password
                    }
                    if sonyAuthFingerprint.isEmpty {
                        sonyAuthFingerprint = saved.fingerprint
                    }
                    if sonyAuthStatus.isEmpty {
                        sonyAuthStatus = saved.fingerprint.isEmpty
                            ? "已保存用户名/密码,还缺指纹:请补填相机 访问身份验证信息 里的指纹再保存,三项齐全才能走 SSH 隧道连接"
                            : "用户名/密码/指纹已保存到钥匙串,连接时将走 SSH 隧道(指纹与相机核对一致才放行)"
                    }
                }
            }
            reloadSonyProfiles()
            brand = .persisted
            wired.setBrand(brand)
            wireless.applySelectedBrand(brand)
        }
        .onChange(of: dateRangeRaw) { _, _ in
            let range = DateRangeFilter(rawValue: dateRangeRaw) ?? .lastDay
            wired.setDateRange(range)
            wireless.setDateRange(range)
        }
    }

    private var cameraCard: some View {
        Card(padding: 14) {
            VStack(spacing: 12) {
                CameraPhotoCard(modelText: modelText, connected: anyConnected, brand: brand)
                // 手机:型号+固件+连接方式 4 个芯片同行必然挤压
                // 截断,改横向滚动芯片行(每个芯片完整显示);
                // 平板 regular 保持原 HStack。
                if isPhoneLayout {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) { infoChips }
                            .padding(.vertical, 2)
                    }
                } else {
                    HStack(spacing: 10) {
                        infoChips
                        Spacer()
                    }
                }
                if anyConnected {
                    PrimaryButton(title: "去看照片", systemImage: "photo.stack.fill") { onGoPhotos() }
                }
            }
        }
    }

    private func infoChip(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.caption)
            Text(text).font(.caption.weight(.medium)).lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.chip).foregroundColor(Theme.ink)
        .clipShape(Capsule())
    }

    @ViewBuilder
    private var infoChips: some View {
        infoChip(icon: "camera.fill", text: modelText)
        if !wireless.firmwareText.isEmpty, wirelessUsable {
            infoChip(icon: "cpu", text: "固件 \(wireless.firmwareText)")
        }
        if wiredUsable {
            infoChip(icon: "cable.connector", text: "USB 有线")
        }
        if wirelessUsable {
            infoChip(icon: "wifi", text: "Wi-Fi 无线")
        }
    }

    /// 连接卡标题行:手机上图标+标题/副标题+状态同行会互相
    /// 挤压截断,改标题行(图标+标题+状态)+副标题独占一行;
    /// 平板 regular 保持原同行布局。
    @ViewBuilder
    private func connectionCardHeader(icon: String, title: String,
                                      subtitle: String,
                                      stage: ConnectionStage) -> some View {
        if isPhoneLayout {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    iconBadge(icon)
                    Text(title).font(.headline).foregroundColor(Theme.ink)
                        .lineLimit(1).minimumScaleFactor(0.85)
                    Spacer(minLength: 8)
                    StatusDot(stage: stage)
                    Text(stage.text).font(.subheadline.weight(.medium))
                        .foregroundColor(Theme.ink).lineLimit(1)
                        .minimumScaleFactor(0.85).layoutPriority(1)
                }
                Text(subtitle)
                    .font(.caption).foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 50)
            }
        } else {
            HStack(spacing: 10) {
                iconBadge(icon)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline).foregroundColor(Theme.ink)
                    Text(subtitle)
                        .font(.caption).foregroundColor(Theme.textSecondary)
                }
                Spacer()
                StatusDot(stage: stage)
                Text(stage.text).font(.subheadline.weight(.medium))
                    .foregroundColor(Theme.ink).lineLimit(1)
            }
        }
    }

    /// 次+主双按钮:手机竖屏半宽(~160pt)放不下「查看 N 张
    /// 照片」等长标题,改上下堆叠全宽(主按钮在上,拇指好够);
    /// 手机横屏宽度充足与平板一样左右并排。
    @ViewBuilder
    private func pairedButtons(secondaryTitle: String, secondaryIcon: String,
                               secondaryEnabled: Bool = true,
                               secondaryAction: @escaping () -> Void,
                               primaryTitle: String, primaryIcon: String,
                               primaryEnabled: Bool = true,
                               primaryAction: @escaping () -> Void) -> some View {
        if isPhoneLayout && !isPhoneLandscape {
            VStack(spacing: 10) {
                PrimaryButton(title: primaryTitle, systemImage: primaryIcon,
                              enabled: primaryEnabled, action: primaryAction)
                SecondaryButton(title: secondaryTitle, systemImage: secondaryIcon,
                                enabled: secondaryEnabled, action: secondaryAction)
            }
        } else {
            HStack(spacing: 10) {
                SecondaryButton(title: secondaryTitle, systemImage: secondaryIcon,
                                enabled: secondaryEnabled, action: secondaryAction)
                PrimaryButton(title: primaryTitle, systemImage: primaryIcon,
                              enabled: primaryEnabled, action: primaryAction)
            }
        }
    }

    /// 通用双按钮自适应容器:手机竖屏上下堆叠全宽,
    /// 横屏/平板左右并排(保存/清除等同级按钮用)。
    @ViewBuilder
    private func adaptiveButtonPair<First: View, Second: View>(
        @ViewBuilder first: () -> First,
        @ViewBuilder second: () -> Second) -> some View {
        if isPhoneLayout && !isPhoneLandscape {
            VStack(spacing: 10) { first(); second() }
        } else {
            HStack(spacing: 10) { first(); second() }
        }
    }

    private var wiredCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                connectionCardHeader(icon: "cable.connector", title: "有线连接",
                                     subtitle: "USB-C 数据线直连 · 批量导入首选",
                                     stage: wiredDisplayStage)
                StageStepsView(stage: wiredDisplayStage, wireless: false)
                if wiredRelevant,
                   wired.isEnumerating || !wired.enumerationText.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        if wired.isEnumerating {
                            ProgressView().tint(Theme.accent)
                        } else {
                            Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.success)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(wired.enumerationText.isEmpty
                                 ? "已读取 \(wired.enumeratedCount) 张…"
                                 : wired.enumerationText)
                                .font(.caption).foregroundColor(Theme.ink).lineSpacing(3)
                            if wired.isEnumerating, wired.catalogPercent >= 0 {
                                ProgressView(value: Double(wired.catalogPercent), total: 100)
                                    .tint(Theme.accent)
                            }
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Theme.accentSoft.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if wirelessActive {
                    mutualExclusionBanner("无线正在连接中。有线/无线互斥:用有线前先关相机 Wi-Fi 并断开无线连接。")
                }
                if wiredRelevant, case .failed(let message) = wired.stage {
                    failureBanner(message)
                    PrimaryButton(title: "重新搜索", systemImage: "arrow.clockwise") {
                        wired.restartBrowsing()
                    }
                } else if wiredUsable {
                    pairedButtons(secondaryTitle: "重新搜索",
                                  secondaryIcon: "arrow.clockwise",
                                  secondaryAction: { wired.restartBrowsing() },
                                  primaryTitle: "查看 \(wired.files.count) 张照片",
                                  primaryIcon: "photo.stack",
                                  primaryAction: { onGoPhotos() })
                } else if wiredRelevant, wired.isBrowsing && wired.stage != .ready {
                    SecondaryButton(title: "停止搜索", systemImage: "stop.circle") { wired.stopBrowsing() }
                } else if wiredRelevant,
                          wired.stage == .ready || wired.stage == .transferring {
                    pairedButtons(secondaryTitle: "重新搜索",
                                  secondaryIcon: "arrow.clockwise",
                                  secondaryAction: { wired.restartBrowsing() },
                                  primaryTitle: "查看 \(wired.files.count) 张照片",
                                  primaryIcon: "photo.stack",
                                  primaryAction: { onGoPhotos() })
                } else {
                    PrimaryButton(title: "开始搜索相机", systemImage: "magnifyingglass") {
                        wired.startBrowsing()
                    }
                }
                if wiredRelevant, let result = wired.lastResult {
                    Label("最近传输:\(result.summary)", systemImage: "bolt.fill")
                        .font(.caption).foregroundColor(Theme.success)
                }
                Text(brand == .sony
                     ? "索尼有线两种模式:\n· 边拍边传:USB 连接模式选「PC远程/远程拍摄」,打开边拍边传开关,拍一张自动传;此模式不开放卡内旧照片列表,显示远程等待是正常状态。\n· 浏览/导入旧照片:USB 连接模式改「影像传输/MTP」后重插数据线,照片列表才会出现。\n关闭 Wi-Fi 与智能手机连接占用。"
                     : "相机开机后用数据线连接 iPad/iPhone。传输速度取决于设备 USB 规格:支持 USB 10Gb/s 的 iPad 可跑满相机读卡速度;USB 2.0 的 iPhone 有硬件上限。")
                    .font(.caption).foregroundColor(Theme.textTertiary).lineSpacing(3)
            }
        }
    }

    private var wirelessCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                connectionCardHeader(icon: "wifi", title: "无线连接",
                                     subtitle: "相机 Wi-Fi 热点 · 免线挑图",
                                     stage: wirelessDisplayStage)
                StageStepsView(stage: wirelessDisplayStage, wireless: true)
                if wiredActive {
                    mutualExclusionBanner("有线正在连接中。有线/无线互斥:用无线前先拔掉数据线并停止有线搜索。")
                }
                if wirelessRelevant, wireless.disconnectedUnexpectedly {
                    disconnectedBanner
                } else if wirelessRelevant,
                          case .failed(let message) = wireless.stage {
                    failureBanner(message)
                }
                if wirelessRelevant,
                   wireless.isListing || !wireless.scanProgressText.isEmpty {
                    HStack(spacing: 8) {
                        if wireless.isListing { ProgressView().tint(Theme.accent) }
                        Text(wireless.scanProgressText.isEmpty
                             ? wireless.stage.text : wireless.scanProgressText)
                            .font(.caption).foregroundColor(Theme.textSecondary)
                        Spacer()
                    }
                }
                HStack(spacing: 10) {
                    Text("相机 IP").font(.subheadline).foregroundColor(Theme.textSecondary)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    TextField(brand.defaultHost, text: hostBinding)
                        .keyboardType(.decimalPad)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        // 手机输入框高度 ≥44pt(原约 38)
                        .padding(.horizontal, 12)
                        .padding(.vertical, isPhoneLayout ? 12 : 9)
                        .background(Theme.chip)
                        .foregroundColor(Theme.ink)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if brand == .sony {
                    sonyAuthSection
                }
                if wirelessUsable || (wireless.sessionBrand == brand && wireless.isListing) {
                    // 扫描/传输中也允许断开取消,不能把用户锁死在长扫描里
                    pairedButtons(secondaryTitle: "断开",
                                  secondaryIcon: "wifi.slash",
                                  secondaryAction: { wireless.disconnect() },
                                  primaryTitle: "查看 \(wireless.files.count) 张照片",
                                  primaryIcon: "photo.stack",
                                  primaryAction: { onGoPhotos() })
                } else if !(wirelessRelevant && wireless.disconnectedUnexpectedly) {
                    PrimaryButton(
                        title: wireless.isBusy ? "连接中…" : "连接相机",
                        systemImage: "wifi",
                        enabled: !wireless.isBusy && Self.isValidHost(host)
                    ) {
                        wireless.connectAndList(host: host.trimmingCharacters(in: .whitespaces), brand: brand)
                    }
                }
                if wirelessRelevant, let result = wireless.lastResult {
                    Label("最近传输:\(result.summary)", systemImage: "bolt.fill")
                        .font(.caption).foregroundColor(Theme.success)
                }
                connectionInstructions
            }
        }
    }

    /// 连接说明(1.14):按机型分三组,当前品牌排前面。
    /// 索尼旧机型关访问认证直连、不用凭据;索尼新机型
    /// (A7M5 等)认证固定开启,填三项走 SSH;尼康直连。
    private var connectionInstructions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Label("连接说明", systemImage: "list.number")
                .font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
            // 严格隔离:只显示所选品牌说明,不混排另一品牌
            if brand == .sony {
                sonyOldModelInstructions
                sonyNewModelInstructions
            } else {
                nikonInstructions
            }
        }
    }

    private func instructionBlock(title: String, icon: String,
                                  steps: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold)).foregroundColor(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 7) {
                    Text("\(index + 1)")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 16, height: 16)
                        .background(Theme.accent)
                        .clipShape(Circle())
                    Text(step)
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.chip)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var sonyOldModelInstructions: some View {
        instructionBlock(
            title: "索尼旧机型(a7M4 / a7M3 / a7R 系 / a7C 系 / a6700 等):关访问认证直连,不用填凭据",
            icon: "camera.fill",
            steps: [
                "相机:网络 → 连接/遥控拍摄 → 遥控拍摄功能 → 开启;断开与智能手机的连接(连着手机时不能遥控)。",
                "相机:网络 → 网络选项 → 访问认证设置 → 关闭「访问认证」(或开启「不配对连接」)。关掉后上方凭据区不用填。",
                "选「Wi-Fi Direct 信息」,在 iPhone/iPad 设置里加入相机 DIRECT 热点。",
                "回本页点「连接相机」(默认 IP 192.168.122.1,连不上会自动发现)。相机屏显「正在从遥控连接的设备导入…」时请勿退出,等列表出现。",
                "注:「智能手机连接」是另一套协议,本 App 连不上;早期机型(a9/a7SII/a7RII/a6300/a6500)没有访问认证开关,不用找,读不到卡优先用有线。"
            ])
    }

    private var sonyNewModelInstructions: some View {
        instructionBlock(
            title: "索尼新机型(A7M5 等):访问认证固定开启,填三项凭据",
            icon: "lock.shield.fill",
            steps: [
                "相机:网络 → 连接/遥控拍摄 → 遥控拍摄功能 → 开启,选「Wi-Fi Direct 信息」;断开与智能手机的连接。",
                "相机:网络 → 网络选项 → 访问身份验证信息,屏幕会显示用户名 / 密码 / 指纹三项(认证无法关闭,直连会被挡住,属正常)。",
                "在本页上方凭据区点「拍照识别」,直接拍下那一屏;核对识别结果(指纹大小写敏感,逐字对一遍),无误后点「保存凭据到钥匙串」。也可从相册识别、扫码或手动填写。",
                "在 iPhone/iPad 设置里加入相机 DIRECT 热点,回本页点「连接相机」——凭据齐全时 App 直接走 SSH 隧道连接,不用再等直连超时。",
                "指纹与相机不一致会中止并在页顶标出不同位置:对照相机屏幕核对后再采用,不要盲目点采用。"
            ])
    }

    private var nikonInstructions: some View {
        instructionBlock(
            title: "尼康 Z 系列:热点直连,不用凭据",
            icon: "camera.fill",
            steps: [
                "相机:设定菜单 → 连接至智能设备 → 建立 Wi-Fi 连接,停留在 Wi-Fi 连接界面。",
                "在 iPhone/iPad 设置里加入相机热点,回本页点「连接相机」(默认 IP 192.168.1.1)。",
                "防息屏断 Wi-Fi:相机 自定义设定 c3「电源关闭延迟」→「待机定时器」设为「无限」或更长。",
                "亚洲版 Z 系列多为 2.4GHz,无线速度有硬件上限;批量导入建议用有线。"
            ])
    }

    /// 指纹不一致对比(1.9):相机实际指纹 vs 填写指纹逐字
    /// 并排,不同位置红字高亮。用户先对照相机屏幕确认相机
    /// 那串无误,再一键采用并保存——不自动采用,防连错机。
    private func fingerprintMismatchCard(
        _ mismatch: WirelessCameraManager.FingerprintMismatch) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("指纹不一致:请对照相机屏幕核对", systemImage: "exclamationmark.shield.fill")
                .font(.subheadline.weight(.semibold)).foregroundColor(Theme.danger)
            Text("红色标出的是两串不同的位置,多为识别/抄录错字。先看相机 网络 > 网络选项 > 访问身份验证信息 屏幕:若下方「相机指纹」与屏幕完全一致,点按钮采用它;若不一致,说明连的可能不是这台相机,请勿采用。")
                .font(.caption).foregroundColor(Theme.textSecondary).lineSpacing(3)
            fingerprintRow(title: "相机指纹", value: mismatch.actual,
                           other: mismatch.entered)
            fingerprintRow(title: "填写指纹", value: mismatch.entered,
                           other: mismatch.actual)
            Button {
                sonyAuthFingerprint = mismatch.actual
                let user = sonyAuthUsername.trimmingCharacters(in: .whitespaces)
                let saved = SonyCredentialStore.load()
                let finalUser = user.isEmpty ? (saved?.username ?? "") : user
                let finalPassword = sonyAuthPassword.isEmpty
                    ? (saved?.password ?? "") : sonyAuthPassword
                if SonyCredentialStore.save(username: finalUser,
                                            password: finalPassword,
                                            fingerprint: mismatch.actual) {
                    sonyAuthUsername = finalUser
                    sonyAuthPassword = finalPassword
                    wireless.fingerprintMismatch = nil
                    sonyAuthStatus = "已采用相机指纹并保存到钥匙串,点「连接相机」重新连接"
                    log.append("[无线] 用户对照相机屏幕后采用相机指纹并保存(完整指纹不记日志)")
                } else {
                    sonyAuthStatus = "保存失败:用户名/密码为空,请补齐三项后点「保存凭据到钥匙串」"
                }
            } label: {
                Label("使用相机指纹并保存", systemImage: "checkmark.shield.fill")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .padding(.vertical, isPhoneLayout ? 8 : 11)
                    .frame(maxWidth: .infinity,
                           minHeight: isPhoneLayout ? 48 : nil)
                    .contentShape(Rectangle())
                    .background(Theme.accent).foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(Theme.danger.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// 一串指纹的逐字渲染:与另一串不同的位置红字+浅红底。
    private func fingerprintRow(title: String, value: String,
                                other: String) -> some View {
        let chars = Array(value)
        let otherChars = Array(other)
        var attributed = AttributedString()
        for index in chars.indices {
            var piece = AttributedString(String(chars[index]))
            let differs = index >= otherChars.count || otherChars[index] != chars[index]
            if differs {
                piece.foregroundColor = Theme.danger
                piece.backgroundColor = Theme.danger.opacity(0.18)
                piece.font = .system(.caption, design: .monospaced).weight(.bold)
            }
            attributed += piece
        }
        if chars.count < otherChars.count {
            var tail = AttributedString(String(repeating: "·",
                                               count: otherChars.count - chars.count))
            tail.foregroundColor = Theme.danger
            attributed += tail
        }
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(title)(\(chars.count) 位)")
                .font(.caption.weight(.semibold)).foregroundColor(Theme.textSecondary)
            Text(attributed)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(Theme.ink)
                .textSelection(.enabled)
                .lineSpacing(4)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.card)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    /// 索尼访问认证凭据输入(A7M5 等固定开启机型)。
    /// 发现确诊 SSH 开放时 wireless.sonyAuthHost 非空,顶部
    /// 横幅直接告诉用户去相机哪看用户名/密码。
    @ViewBuilder
    private var sonyAuthSection: some View {
        // 自动识别:不需要钥匙的机器(直连通/旧机型关认证)
        // 默认隐藏输入框,只留一行已保存机器摘要;确诊需要
        // 钥匙或用户点「添加/管理」才展开。
        if !wireless.sonyNeedsCredentials && !sonyAuthExpanded
            && wireless.sonyAuthHost.isEmpty {
            HStack(spacing: 8) {
                Label(sonyProfiles.isEmpty
                      ? "索尼访问认证:旧机型关认证不用填;A7M5 等新机型连接时会自动提示填钥匙"
                      : "已保存 \(sonyProfiles.count) 台机器的钥匙:\(sonyProfiles.map { $0.label }.joined(separator: "、"))。换机器连接自动识别,不用重输",
                      systemImage: "key.fill")
                    .font(.caption).foregroundColor(Theme.textSecondary)
                    .lineSpacing(3)
                Spacer(minLength: 0)
                Button(sonyProfiles.isEmpty ? "添加钥匙" : "管理") {
                    sonyAuthExpanded = true
                }
                .font(.caption.weight(.semibold))
                // 手机:纯文字钮触控区 ≥64×44(原约 48×16,难按)
                .frame(minWidth: isPhoneLayout ? 64 : nil,
                       minHeight: isPhoneLayout ? 44 : nil)
                .contentShape(Rectangle())
            }
            .padding(12)
            .background(Theme.accentSoft.opacity(0.45))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Label("索尼访问认证钥匙(每台机器一份,自动识别)", systemImage: "lock.shield.fill")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("收起") { sonyAuthExpanded = false }
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: isPhoneLayout ? 52 : nil,
                           minHeight: isPhoneLayout ? 44 : nil)
                    .contentShape(Rectangle())
            }
            if !sonyProfiles.isEmpty {
                ForEach(sonyProfiles) { profile in
                    HStack(spacing: 8) {
                        Label(profile.label, systemImage: "camera.fill")
                            .font(.caption).foregroundColor(Theme.ink)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Button("删除这台") {
                            SonyCredentialStore.deleteProfile(
                                fingerprint: profile.fingerprint)
                            reloadSonyProfiles()
                            sonyAuthStatus = "已删除 \(profile.label) 的钥匙,其它机器不受影响"
                        }
                        .font(.caption).foregroundColor(Theme.danger)
                        .frame(minWidth: isPhoneLayout ? 64 : nil,
                               minHeight: isPhoneLayout ? 44 : nil)
                        .contentShape(Rectangle())
                    }
                }
                Text("添加另一台:把下方三项换成新机器的再保存,不会覆盖已保存的机器。")
                    .font(.caption).foregroundColor(Theme.textTertiary)
            }
            if !wireless.sonyAuthHost.isEmpty {
                Text("已检测到 \(wireless.sonyAuthHost):22 SSH 开放,访问认证开启。\(CameraDiscovery.sonyAuthGuide)。填好三项保存后重新点「连接相机」,将自动走 SSH 隧道。")
                    .font(.caption).foregroundColor(Theme.danger).lineSpacing(3)
            } else {
                Text("\(CameraDiscovery.sonyAuthGuide)。A7M5 等机型认证固定开启、无法关闭,无线直连会被挡住;SSH 隧道已实现,用户名/密码/指纹三项都填好保存后即可无线连接,指纹必须与相机显示的完全一致。")
                    .font(.caption).foregroundColor(Theme.textSecondary).lineSpacing(3)
            }
            // 易填入口:智能粘贴直接填;照片识别/扫码先核对再填。
            // 手机竖屏 4 个并排每格仅约 68pt,「从相册识别」
            // 截断且难按,改 2×2;横屏/平板保持 4 并排。
            if isPhoneLayout && !isPhoneLandscape {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        smartPasteEntry
                        credentialCameraEntry
                    }
                    HStack(spacing: 10) {
                        credentialPhotoEntry
                        qrScanEntry
                    }
                }
            } else {
                HStack(spacing: 10) {
                    smartPasteEntry
                    credentialCameraEntry
                    credentialPhotoEntry
                    qrScanEntry
                }
            }
            Text("省事填法:复制包含用户名/密码/指纹的文字点「智能粘贴」(三项每行一项也可以);点「拍照识别」直接拍相机「访问身份验证信息」整屏,或从相册选已拍好的照片;相机若显示凭据二维码可「扫码」。拍照/相册/扫码结果会先让你核对,只填输入框、不自动保存,核对无误后再点下方「保存凭据到钥匙串」。")
                .font(.caption).foregroundColor(Theme.textTertiary).lineSpacing(3)
            credentialRow(title: "用户名", field: .username) {
                    TextField("相机访问身份验证信息里的用户名", text: $sonyAuthUsername)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12)
                        .padding(.vertical, isPhoneLayout ? 12 : 9)
                        .background(Theme.chip)
                        .foregroundColor(Theme.ink)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            credentialRow(title: "密码", field: .password) {
                    SecureField("相机访问身份验证信息里的密码", text: $sonyAuthPassword)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12)
                        .padding(.vertical, isPhoneLayout ? 12 : 9)
                        .background(Theme.chip)
                        .foregroundColor(Theme.ink)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            credentialRow(title: "指纹", field: .fingerprint) {
                    TextField("相机访问身份验证信息里的指纹", text: $sonyAuthFingerprint)
                        .font(.system(.caption, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12)
                        .padding(.vertical, isPhoneLayout ? 12 : 9)
                        .background(Theme.chip)
                        .foregroundColor(Theme.ink)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if let warning = sonyFingerprintWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundColor(Theme.danger).lineSpacing(3)
            }
            adaptiveButtonPair {
                SecondaryButton(title: "保存凭据到钥匙串", systemImage: "key.fill",
                                enabled: !sonyAuthUsername.trimmingCharacters(in: .whitespaces).isEmpty
                                    && !sonyAuthPassword.isEmpty
                                    && !SonyCredentialStore.normalizeFingerprint(sonyAuthFingerprint).isEmpty) {
                    if SonyCredentialStore.save(username: sonyAuthUsername,
                                                password: sonyAuthPassword,
                                                fingerprint: sonyAuthFingerprint) {
                        sonyAuthStatus = sonyFingerprintWarning == nil
                            ? "用户名/密码/指纹已保存到钥匙串,点「连接相机」将走 SSH 隧道(指纹与相机核对一致才放行)"
                            : "已保存到钥匙串,但指纹格式看起来不对(见上方提醒),连接前请对照相机再核对一遍"
                        reloadSonyProfiles()
                        log.append("[无线] 已保存这台机器的钥匙档案(不记日志),已保存机器互不覆盖")
                    } else {
                        sonyAuthStatus = "保存失败:请确认用户名、密码、指纹三项都已填写"
                        log.append("[无线] 索尼访问认证凭据保存失败(钥匙串写入未成功)")
                    }
                }
            } second: {
                SecondaryButton(title: "清除全部机器", systemImage: "trash") {
                    SonyCredentialStore.delete()
                    sonyAuthUsername = ""
                    sonyAuthPassword = ""
                    sonyAuthFingerprint = ""
                    reloadSonyProfiles()
                    sonyAuthStatus = "已清除全部机器的钥匙"
                    log.append("[无线] 已清除索尼访问认证凭据")
                }
            }
            if !sonyAuthStatus.isEmpty {
                Text(sonyAuthStatus)
                    .font(.caption).foregroundColor(Theme.textTertiary).lineSpacing(3)
            }
        }
        .padding(12)
        .background(Theme.accentSoft.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onChange(of: credentialPhotoItem) { _, item in
            guard let item else { return }
            Task {
                await recognizeCredentialPhoto(item)
                credentialPhotoItem = nil
            }
        }
        .sheet(item: $pendingCredentialDraft) { draft in
            SonyCredentialConfirmSheet(draft: draft) { confirmed in
                applyCredentialDraft(confirmed)
            }
            // 手机横屏 medium 仅约半屏高,核对表挤不下,直接 large
            .presentationDetents(isPhoneLandscape ? [.large] : [.medium, .large])
        }
        .sheet(isPresented: $showQRScanner) {
            SonyQRScannerSheet(
                onCode: { code in
                    showQRScanner = false
                    // 等扫码 sheet 收起再弹核对表/提示,避免 sheet 冲突
                    Task {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        handleScannedCode(code)
                    }
                },
                onCancel: { showQRScanner = false })
        }
        .fullScreenCover(isPresented: $showCredentialCamera) {
            SonyCredentialCameraPicker(
                onImage: { image in
                    showCredentialCamera = false
                    Task {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        await recognizeCredentialCameraImage(image)
                    }
                },
                onCancel: { showCredentialCamera = false })
            .ignoresSafeArea()
        }
        .alert("扫码提示", isPresented: Binding(
            get: { credentialNotice != nil },
            set: { if !$0 { credentialNotice = nil } })) {
            Button("知道了", role: .cancel) { credentialNotice = nil }
        } message: {
            Text(credentialNotice ?? "")
        }
        }
    }

    // MARK: - 索尼凭据易填(智能粘贴 / 照片识别 / 扫码)

private var smartPasteEntry: some View {
    Button { smartPasteCredentials() } label: {
        easyEntryLabel("智能粘贴", systemImage: "doc.on.clipboard.fill")
    }
    .buttonStyle(.plain)
}

private var credentialCameraEntry: some View {
    Button {
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            showCredentialCamera = true
        } else {
            sonyAuthStatus = "这台设备没有可用相机,请用「从相册识别」或手动填写。"
        }
    } label: {
        easyEntryLabel("拍照识别", systemImage: "camera.fill")
    }
    .buttonStyle(.plain)
    .disabled(isRecognizingCredentialPhoto)
}

private var credentialPhotoEntry: some View {
    PhotosPicker(selection: $credentialPhotoItem, matching: .images) {
        if isRecognizingCredentialPhoto {
            VStack(spacing: 5) {
                ProgressView().tint(Theme.accent)
                Text("识别中…").font(.caption.weight(.semibold)).lineLimit(1)
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: isPhoneLayout ? 56 : nil)
            .background(Theme.card.opacity(0.9)).foregroundColor(Theme.accent)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        } else {
            easyEntryLabel("从相册识别", systemImage: "photo.on.rectangle")
        }
    }
    .buttonStyle(.plain)
    .disabled(isRecognizingCredentialPhoto)
}

private var qrScanEntry: some View {
    Button { showQRScanner = true } label: {
        easyEntryLabel("扫码", systemImage: "qrcode.viewfinder")
    }
    .buttonStyle(.plain)
}

/// 凭据输入行:手机竖屏标签(用户名/密码/指纹宽度不一)+输入框
/// +粘贴钮同行会挤压输入框且三行不对齐,改标签在上、
/// 输入框+粘贴钮在下;平板 regular 保持同行原样。
@ViewBuilder
private func credentialRow<Content: View>(
    title: String, field: SonyCredentialField,
    @ViewBuilder content: () -> Content) -> some View {
    if isPhoneLayout && !isPhoneLandscape {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.medium))
                .foregroundColor(Theme.textSecondary)
            HStack(spacing: 8) {
                content()
                pasteButton(field)
            }
        }
    } else {
        HStack(spacing: 10) {
            Text(title).font(.subheadline).foregroundColor(Theme.textSecondary)
            content()
            pasteButton(field)
        }
    }
}

private func easyEntryLabel(_ title: String, systemImage: String) -> some View {
    VStack(spacing: 5) {
        Image(systemName: systemImage).font(.system(size: 17, weight: .semibold))
        Text(title).font(.caption.weight(.semibold)).lineLimit(1)
            .minimumScaleFactor(0.85)
    }
    .padding(.vertical, 10).padding(.horizontal, 4)
    // 手机触控高度 ≥56pt 且整格可按;平板原样
    .frame(maxWidth: .infinity, minHeight: isPhoneLayout ? 56 : nil)
    .contentShape(Rectangle())
    .background(Theme.card.opacity(0.9))
    .foregroundColor(Theme.accent)
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
}

private func pasteButton(_ field: SonyCredentialField) -> some View {
    Button { pasteCredentialField(field) } label: {
        HStack(spacing: 3) {
            Image(systemName: "doc.on.clipboard")
            Text("粘贴")
        }
        .font(.caption.weight(.medium)).lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, isPhoneLayout ? 12 : 9)
        // 手机触控高度 ≥44pt(原约 32)
        .frame(minHeight: isPhoneLayout ? 44 : nil)
        .padding(.vertical, isPhoneLayout ? 0 : 8)
        .background(Theme.card.opacity(0.9))
        .foregroundColor(Theme.accent)
        .clipShape(Capsule())
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("粘贴到此栏")
}

/// 单栏粘贴:剪贴板是整段带标签文字时只取对应项,
/// 否则取第一行原文(指纹自动去空白/SHA256: 前缀)。
private func pasteCredentialField(_ field: SonyCredentialField) {
    guard let raw = UIPasteboard.general.string,
    !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        sonyAuthStatus = "剪贴板是空的:先复制相机访问身份验证信息里的对应项,再点粘贴。"
        return
    }
    if let parsed = SonyCredentialTextParser.parse(raw) {
        switch field {
            case .username where !parsed.username.isEmpty:
            sonyAuthUsername = parsed.username
            sonyAuthStatus = "已粘贴用户名,请核对后保存。"
            return
            case .password where !parsed.password.isEmpty:
            sonyAuthPassword = parsed.password
            sonyAuthStatus = "已粘贴密码,请核对后保存。"
            return
            case .fingerprint where !parsed.fingerprint.isEmpty:
            sonyAuthFingerprint = parsed.fingerprint
            sonyAuthStatus = "已粘贴指纹,请核对后保存。"
            return
            default:
            break
        }
    }
    let firstLine = raw
    .components(separatedBy: .newlines)
    .map { $0.trimmingCharacters(in: .whitespaces) }
    .first { !$0.isEmpty } ?? ""
    switch field {
        case .username:
        sonyAuthUsername = firstLine
        sonyAuthStatus = "已粘贴用户名,请核对后保存。"
        case .password:
        sonyAuthPassword = firstLine
        sonyAuthStatus = "已粘贴密码,请核对后保存。"
        case .fingerprint:
        // 指纹可能被复制成多行,直接全段规范化拼接
        sonyAuthFingerprint = SonyCredentialStore.normalizeFingerprint(raw)
        sonyAuthStatus = "已粘贴指纹,请核对后保存。"
    }
}

/// 智能粘贴:解析剪贴板整段文字(带 用户/密码/指纹 标签,
/// 或恰好三项),认出的项直接填入输入框,不自动保存。
private func smartPasteCredentials() {
    guard let raw = UIPasteboard.general.string,
    !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        sonyAuthStatus = "剪贴板是空的:先复制包含用户名/密码/指纹的文字,再点「智能粘贴」。"
        return
    }
    if let wifi = SonyCredentialTextParser.parseWiFi(raw),
    SonyCredentialTextParser.parse(raw) == nil {
        sonyAuthStatus = Self.wifiQRExplanation(ssid: wifi.ssid)
        return
    }
    guard let parsed = SonyCredentialTextParser.parse(raw) else {
        sonyAuthStatus = "剪贴板里没认出凭据:请复制带「用户名/密码/指纹」标签的文字,或只复制三项(每项一行,顺序:用户名、密码、指纹)再试;也可以逐栏点「粘贴」。"
        return
    }
    applyCredentialDraft(SonyCredentialDraft(
    username: parsed.username, password: parsed.password,
    fingerprint: parsed.fingerprint, source: "智能粘贴"))
}

/// 把核对/解析结果填入输入框(只填非空项,不自动保存)。
private func applyCredentialDraft(_ draft: SonyCredentialDraft) {
    var filled: [String] = []
    let username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
    if !username.isEmpty {
        sonyAuthUsername = username
        filled.append("用户名")
    }
    if !draft.password.isEmpty {
        sonyAuthPassword = draft.password
        filled.append("密码")
    }
    let fingerprint = SonyCredentialStore.normalizeFingerprint(draft.fingerprint)
    if !fingerprint.isEmpty {
        sonyAuthFingerprint = fingerprint
        filled.append("指纹")
    }
    guard !filled.isEmpty else {
        sonyAuthStatus = "没有可填入的内容,请手动填写三项。"
        return
    }
    sonyAuthStatus = "已从\(draft.source)填入\(filled.joined(separator: "/"))"
    + (filled.count < 3 ? "(其余项没认出,请手动补齐)" : "")
    + ",请对照相机屏幕核对无误后,点「保存凭据到钥匙串」(尚未保存)。"
    log.append("[无线] 已从\(draft.source)填入索尼凭据输入框(未自动保存,内容不记日志)")
}

/// 照片识别:选相机「访问身份验证信息」屏的照片 -> 本机 OCR
/// -> 解析 -> 核对表。OCR 原文与凭据都不写日志。
@MainActor
private func recognizeCredentialPhoto(_ item: PhotosPickerItem) async {
    isRecognizingCredentialPhoto = true
    defer { isRecognizingCredentialPhoto = false }
    guard let data = try? await item.loadTransferable(type: Data.self),
    let image = UIImage(data: data) else {
        sonyAuthStatus = "这张照片读不出来,换一张相机「访问身份验证信息」整屏的照片试试。"
        return
    }
    guard let text = await SonyCredentialOCR.recognizeText(in: image),
    let parsed = SonyCredentialTextParser.parse(text) else {
        sonyAuthStatus = "照片里没认出用户名/密码/指纹:请拍清相机 网络 > 网络选项 > 访问身份验证信息 整屏(标签和三项都要在画面里、别反光),再选这张照片识别;也可以手动填写。"
        return
    }
    pendingCredentialDraft = SonyCredentialDraft(
    username: parsed.username, password: parsed.password,
    fingerprint: parsed.fingerprint, source: "相册识别")
}

/// 拍照识别:相机拍下「访问身份验证信息」整屏 -> 同一 OCR 核对流程。
@MainActor
private func recognizeCredentialCameraImage(_ image: UIImage) async {
    isRecognizingCredentialPhoto = true
    defer { isRecognizingCredentialPhoto = false }
    guard let text = await SonyCredentialOCR.recognizeText(in: image),
    let parsed = SonyCredentialTextParser.parse(text) else {
        sonyAuthStatus = "照片里没认出用户名/密码/指纹:请对准相机 网络 > 网络选项 > 访问身份验证信息 整屏重拍(标签和三项都要在画面里、别反光、别太斜),或手动填写。"
        return
    }
    pendingCredentialDraft = SonyCredentialDraft(
    username: parsed.username, password: parsed.password,
    fingerprint: parsed.fingerprint, source: "拍照识别")
}

/// 扫码结果:凭据二维码 -> 核对表;纯 Wi-Fi 热点二维码 ->
/// 说明那只是加入热点,不是访问认证凭据。
private func handleScannedCode(_ code: String) {
    let parsed = SonyCredentialTextParser.parse(code)
    if let parsed, !parsed.fingerprint.isEmpty
    || (!parsed.username.isEmpty && !parsed.password.isEmpty) {
        pendingCredentialDraft = SonyCredentialDraft(
        username: parsed.username, password: parsed.password,
        fingerprint: parsed.fingerprint, source: "扫码")
        return
    }
    if let wifi = SonyCredentialTextParser.parseWiFi(code) {
        credentialNotice = Self.wifiQRExplanation(ssid: wifi.ssid)
        return
    }
    if let parsed {
        pendingCredentialDraft = SonyCredentialDraft(
        username: parsed.username, password: parsed.password,
        fingerprint: parsed.fingerprint, source: "扫码")
        return
    }
    credentialNotice = "这个二维码里没认出访问认证凭据。请确认扫的是相机「访问身份验证信息」相关的码;如果相机只显示 Wi-Fi 热点二维码,那只能用来加入热点,用户名/密码/指纹请到相机 网络 > 网络选项 > 访问身份验证信息 查看,或拍下那一屏用「从照片识别」。"
}

private static func wifiQRExplanation(ssid: String) -> String {
    let name = ssid.isEmpty ? "" : "(热点名 \(ssid))"
    return "这是相机 Wi-Fi 热点的加入二维码\(name),里面的密码只是热点密码,不是访问认证的用户名/密码/指纹,不能填到这里。先用它(或在系统设置里)加入相机热点;访问认证三项请到相机 网络 > 网络选项 > 访问身份验证信息 查看,拍下那一屏用「从照片识别」最省事。"
}

private func iconBadge(_ name: String) -> some View {
    Image(systemName: name)
    .font(.system(size: 17, weight: .semibold))
    .foregroundColor(Theme.accent)
    .frame(width: 40, height: 40)
    .background(Theme.accentSoft.opacity(0.7))
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
}

/// 无线意外断开(多半是相机息屏关了 Wi-Fi):醒目横幅 + 一键重连
private var disconnectedBanner: some View {
    VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wifi.exclamationmark").foregroundColor(Theme.danger)
            VStack(alignment: .leading, spacing: 3) {
                Text("连接已断开（相机 Wi-Fi 可能已随息屏关闭）")
                .font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink).lineSpacing(3)
                Text(wireless.lastHost.isEmpty
                ? "唤醒相机、确认 Wi-Fi 热点已开启且本机已加入热点后,点下方重新连接。"
                : "唤醒相机、确认 Wi-Fi 热点已开启且本机已加入热点后,点下方重新连接（上次连接 \(wireless.lastHost)）。")
                .font(.caption).foregroundColor(Theme.textSecondary).lineSpacing(3)
            }
            Spacer()
        }
        PrimaryButton(title: "重新连接", systemImage: "arrow.clockwise",
        enabled: !wireless.isBusy) { wireless.reconnect() }
    }
    .padding(12)
    .background(Theme.danger.opacity(0.09))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
    .stroke(Theme.danger.opacity(0.35), lineWidth: 1)
    .allowsHitTesting(false))
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
}

/// 有线/无线互斥提醒(蓝白主题:天蓝底 + 宝蓝图标,不用黄色警告色)
private func mutualExclusionBanner(_ message: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
        Image(systemName: "exclamationmark.circle.fill").foregroundColor(Theme.accent)
        Text(message).font(.caption).foregroundColor(Theme.ink).lineSpacing(3)
        Spacer()
    }
    .padding(12)
    .background(Theme.accentSoft.opacity(0.65))
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
}

private func failureBanner(_ message: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(Theme.danger)
        Text(message).font(.caption).foregroundColor(Theme.ink).lineSpacing(3)
        Spacer()
    }
    .padding(12)
    .background(Theme.danger.opacity(0.09))
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
}

private var tipsCard: some View {
    Card {
        VStack(alignment: .leading, spacing: 9) {
            Label("使用小贴士", systemImage: "lightbulb.fill")
            .font(.headline).foregroundColor(Theme.ink)
            tipRow("photo.stack.fill", "照片页有缩略图预览,点图看大图,勾选后批量导入系统相册。")
            tipRow("checkmark.seal.fill", "已导入的照片会标「已导入」,重复导入自动跳过。")
            tipRow("wand.and.stars", "云创页内置大型 LUT 库:云创、富士胶片模拟、柯达、松下等风格,选照片即可实时预览、导出,不用管任何 LUT 文件。")
            if brand == .nikon {
                tipRow("moon.zzz.fill", "防息屏断 Wi-Fi:相机 自定义设定 c3「电源关闭延迟」→「待机定时器」设为「无限」或更长,息屏就不会关掉 Wi-Fi 热点。")
            } else {
                tipRow("moon.zzz.fill", "防息屏断 Wi-Fi:相机省电/自动关机时间设长一些,避免遥控连接中途息屏断开。")
            }
            tipRow("arrow.left.arrow.right", "有线/无线互斥:用有线前先关相机 Wi-Fi 并断开无线连接;用无线前先拔掉数据线,反之亦然。")
            tipRow("calendar", "日期范围默认「最近1天」:卡里照片再多也只扫最近的,连接更快;要翻旧照片再切到 1 个月 / 3 个月 / 全部。")
            tipRow("lock.shield.fill", "导入只下载不删原图;删除机内照片必须经你二次确认。")
        }
    }
}

private func tipRow(_ icon: String, _ text: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
        Image(systemName: icon).foregroundColor(Theme.accent).frame(width: 22)
        Text(text).font(.subheadline).foregroundColor(Theme.textSecondary).lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
    }
}
}

/// 相机实拍图卡:按已连接型号显示对应机身照片,未连接时显示所选品牌的通用机型图。
/// 型号变化(连接成功 / 切换品牌)时照片交叉淡入淡出。
private struct CameraPhotoCard: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    /// 平板 220 / 手机竖屏 168 / 手机横屏 140(横屏高仅
    /// ~393,168 的机身卡占近半屏,把连接按钮顶出首屏)
    private var cardHeight: CGFloat {
        isPhoneLandscape ? 140 : isPhoneLayout ? 168 : 220
    }
    var modelText: String
    var connected: Bool
    var brand: CameraBrand

    private var info: CameraImageInfo {
        CameraImageCatalog.info(for: modelText, brand: brand)
    }

    var body: some View {
        ZStack {
            // 蓝白底:照片加载前 / 比例留白时与主题一致
            LinearGradient(
            colors: [Color(red: 0.886, green: 0.933, blue: 1.000),
            Color(red: 0.749, green: 0.847, blue: 0.984)],
            startPoint: .topLeading, endPoint: .bottomTrailing)

            // v5.5:机身图为透明底抠图,主体居中完整显示在蓝白渐变上,
            // 上下留白避开状态胶囊与型号名;定框 + 不参与命中测试,
            // 绝不溢出吞相邻控件的点击(v5.4 品牌按钮事故)
            Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: cardHeight)
            .overlay {
                Image(info.assetName)
                .resizable()
                .scaledToFit()
                .padding(.horizontal, isPhoneLandscape ? 48 : 26)
                .padding(.top, isPhoneLandscape ? 28 : isPhoneLayout ? 30 : 40)
                .padding(.bottom, isPhoneLandscape ? 30 : isPhoneLayout ? 34 : 44)
                .shadow(color: Theme.ink.opacity(0.28), radius: 14, x: 0, y: 8)
                .allowsHitTesting(false)
            }
            .clipped()
            .id(info.assetName)
            .transition(.opacity.combined(with: .scale(scale: 1.04)))

            VStack {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Circle().fill(connected ? Theme.success : Theme.textTertiary.opacity(0.6))
                        .frame(width: 8, height: 8)
                        Text(connected ? "已连接" : "未连接")
                        .font(.caption.weight(.semibold)).foregroundColor(Theme.ink)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.white.opacity(0.88)).clipShape(Capsule())
                    Spacer()
                    Text(brand == .sony ? "E MOUNT" : "Z MOUNT")
                    .font(.caption2.weight(.bold)).tracking(1.6)
                    .foregroundColor(Theme.accent)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.white.opacity(0.88)).clipShape(Capsule())
                }
                Spacer()
                HStack(alignment: .bottom, spacing: 8) {
                    Text(info.displayName)
                    .font(.title3.weight(.bold)).foregroundColor(Theme.ink)
                    .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
                    .id(info.displayName)
                    .transition(.opacity)
                    Spacer(minLength: 0)
                    if !connected {
                        Text("连接后显示你的机型")
                        .font(.caption.weight(.medium)).foregroundColor(Theme.textSecondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                    }
                }
            }
            .padding(isPhoneLayout ? 12 : 14)
        }
        .frame(height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
        .stroke(Theme.accentSoft, lineWidth: 1)
        .allowsHitTesting(false))
        // 纯展示卡:整卡不参与命中测试,绝不挡相邻控件(v5.4 品牌按钮事故)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.45), value: info.assetName)
        .animation(.easeInOut(duration: 0.3), value: connected)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(info.displayName)\(connected ? ",已连接" : ",未连接")")
    }
}

// MARK: - 索尼凭据易填:解析 / 核对表 / OCR / 扫码
//
// 安全约定:解析、OCR、扫码全在本机;凭据与 OCR 原文绝不写日志;
// 照片/扫码结果必须经核对表确认才填入输入框,且不自动保存。

private enum SonyCredentialField {
    case username, password, fingerprint
}

/// 待核对的凭据草稿(照片识别 / 扫码 / 智能粘贴共用)。
private struct SonyCredentialDraft: Identifiable {
    let id = UUID()
    var username: String
    var password: String
    var fingerprint: String
    /// 来源文案:照片识别 / 扫码 / 智能粘贴
    var source: String
}

/// 凭据文本解析:带标签(用户名/密码/指纹等中英文)优先,
/// 无标签时恰好三项按序(或按 43 位指纹定位)兜底。
/// 指纹可跨行断开,自动拼接至 43 位;MAC 地址行忽略。
private enum SonyCredentialTextParser {
    struct Parsed: Equatable {
        var username = ""
        var password = ""
        var fingerprint = ""
        var isEmpty: Bool {
            username.isEmpty && password.isEmpty && fingerprint.isEmpty
        }
    }

    struct WiFiInfo {
        var ssid = ""
        var password = ""
    }

    private enum Field {
        case username, password, fingerprint
    }

    /// 标签表:长标签在前,重叠命中时取更长的(如 用户名 > 用户)。
    private static let labelDefinitions: [(Field, [String])] = [
    (.username, ["用户名", "用户名称", "账号", "账户", "用户",
    "user name", "username", "account", "user"]),
    (.password, ["密码", "口令", "password", "passcode", "passwd", "pwd"]),
    (.fingerprint, ["主机指纹", "指纹信息", "指纹",
    "sha256 fingerprint", "fingerprint", "finger print"]),
]

    static func parse(_ raw: String) -> Parsed? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // 纯 Wi-Fi 加入码不是凭据,交给 parseWiFi 解释
        if text.uppercased().hasPrefix("WIFI:") { return nil }

        var result = Parsed()
        var fingerprintBuffer = ""
        var collectingFingerprint = false
        var pendingField: Field?
        var unlabeledTokens: [String] = []
        var sawAnyLabel = false

        let lines = text.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = removingMACAddresses(
            rawLine.trimmingCharacters(in: .whitespaces))
            if line.isEmpty { continue}
            let occurrences = labelOccurrences(in: line)
            if occurrences.isEmpty {
                if isMACLabelLine(line) { continue}
                if collectingFingerprint, isBase64Chunk(line) {
                    fingerprintBuffer += fingerprintChars(line)
                    if fingerprintBuffer.count >= 43 {
                        fingerprintBuffer = String(fingerprintBuffer.prefix(43))
                        collectingFingerprint = false
                    }
                    continue
                }
                if let pending = pendingField {
                    pendingField = nil
                    switch pending {
                        case .username:
                        result.username = cleanToken(line)
                        case .password:
                        result.password = cleanToken(line)
                        case .fingerprint:
                        fingerprintBuffer = fingerprintChars(line)
                        collectingFingerprint = fingerprintBuffer.count < 43
                        if fingerprintBuffer.count > 43 {
                            fingerprintBuffer = String(fingerprintBuffer.prefix(43))
                            collectingFingerprint = false
                        }
                    }
                    continue
                }
                // 无标签行:收集 ASCII 词元,供三项兜底(中文 UI 文案不算)
                for token in line.split(whereSeparator: { $0.isWhitespace}) {
                    let cleaned = cleanToken(String(token))
                    if cleaned.contains(where: { $0.isASCII && ($0.isLetter || $0.isNumber)}) {
                        unlabeledTokens.append(cleaned)
                    }
                }
                continue
            }

            sawAnyLabel = true
            pendingField = nil
            collectingFingerprint = false
            for (index, occurrence) in occurrences.enumerated() {
                let segmentStart = occurrence.range.upperBound
                let segmentEnd = index + 1 < occurrences.count
                ? occurrences[index + 1].range.lowerBound
                : line.endIndex
                let segment = stripLabelSeparator(
                String(line[segmentStart..<segmentEnd]))
                if segment.isEmpty {
                    // 标签独占一行,值在下一行
                    pendingField = occurrence.field
                    if occurrence.field == .fingerprint {
                        fingerprintBuffer = ""
                        collectingFingerprint = true
                    }
                    continue
                }
                switch occurrence.field {
                    case .username:
                    result.username = cleanToken(segment)
                    case .password:
                    result.password = cleanToken(segment)
                    case .fingerprint:
                    fingerprintBuffer = fingerprintChars(segment)
                    if fingerprintBuffer.count > 43 {
                        fingerprintBuffer = String(fingerprintBuffer.prefix(43))
                    }
                    collectingFingerprint = fingerprintBuffer.count < 43
                }
            }
        }
        result.fingerprint = SonyCredentialStore.normalizeFingerprint(fingerprintBuffer)
        if result.fingerprint.count > 43 {
            result.fingerprint = String(result.fingerprint.prefix(43))
        }

        if !sawAnyLabel {
            // 无标签兜底:逗号/分号/竖线分隔三段,或恰好三个词元
            let separated = text
            .split(whereSeparator: { ",;|，；".contains($0)})
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines)}
            .filter { !$0.isEmpty}
            if separated.count == 3 {
                return assignThree(separated.map(cleanToken))
            }
            if unlabeledTokens.count == 3 {
                return assignThree(unlabeledTokens)
            }
            if unlabeledTokens.count == 1,
            SonyCredentialStore.isValidFingerprint(unlabeledTokens[0]) {
                result.fingerprint = SonyCredentialStore
                .normalizeFingerprint(unlabeledTokens[0])
                return result
            }
            return nil
        }

        // 带标签但缺指纹:从无标签词元里找 43 位指纹补上
        if result.fingerprint.isEmpty,
        let token = unlabeledTokens.first(where: {
            SonyCredentialStore.isValidFingerprint($0)
        }) {
            result.fingerprint = SonyCredentialStore.normalizeFingerprint(token)
        }
        return result.isEmpty ? nil : result
    }

    /// 三项兜底:先按 43 位指纹定位,其余两项按序为用户名/密码;
    /// 认不出指纹时整体按 用户名/密码/指纹 顺序。
    private static func assignThree(_ tokens: [String]) -> Parsed? {
        guard tokens.count == 3, tokens.allSatisfy({ !$0.isEmpty}) else {
            return nil
        }
        var result = Parsed()
        if let fpIndex = tokens.firstIndex(where: {
            SonyCredentialStore.isValidFingerprint($0)
        }) {
            result.fingerprint = SonyCredentialStore
            .normalizeFingerprint(tokens[fpIndex])
            let rest = tokens.enumerated()
            .filter { $0.offset !=  fpIndex}
            .map { $0.element}
            result.username = rest[0]
            result.password = rest[1]
        } else {
            result.username = tokens[0]
            result.password = tokens[1]
            result.fingerprint = SonyCredentialStore.normalizeFingerprint(tokens[2])
            if result.fingerprint.count > 43 {
                result.fingerprint = String(result.fingerprint.prefix(43))
            }
        }
        return result.isEmpty ? nil : result
    }

    /// Wi-Fi 加入二维码:WIFI:S:<热点名>;T:WPA;P:<热点密码>;;
    /// 字段值里的 \; \: \\ 为转义。只取热点名/热点密码作说明,
    /// 绝不当作访问认证凭据填入。
    static func parseWiFi(_ raw: String) -> WiFiInfo? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.uppercased().hasPrefix("WIFI:") else { return nil }
        var fields: [String: String] = [:]
        var key = ""
        var value = ""
        var inValue = false
        var escaped = false
        for char in text.dropFirst("WIFI:".count) {
            if escaped {
                if inValue { value.append(char)} else { key.append(char)}
                escaped = false
            } else if char == "\\" {
                escaped = true
            } else if char == ":" && !inValue {
                inValue = true
            } else if char == ";" {
                if inValue, !key.isEmpty { fields[key.uppercased()] = value}
                key = ""
                value = ""
                inValue = false
            } else if inValue {
                value.append(char)
            } else {
                key.append(char)
            }
        }
        if inValue, !key.isEmpty { fields[key.uppercased()] = value}
        var info = WiFiInfo()
        info.ssid = fields["S"] ?? ""
        info.password = fields["P"] ?? ""
        return info
    }

    // MARK: 标签定位

    private struct LabelOccurrence {
        var field: Field
        var range: Range<String.Index>
    }

    /// 找一行内全部标签。英文标签要求词边界,避免把密码/指纹
    /// 里恰好出现的 user/pwd 等子串误认成标签。
    private static func labelOccurrences(in line: String) -> [LabelOccurrence] {
        var candidates: [LabelOccurrence] = []
        for (field, labels) in labelDefinitions {
            for label in labels {
                var searchStart = line.startIndex
                while searchStart < line.endIndex,
                let range = line.range(
                of: label,
                options: .caseInsensitive,
                range: searchStart..<line.endIndex) {
                    if isValidLabelBoundary(label: label, range: range, in: line) {
                        candidates.append(LabelOccurrence(field: field, range: range))
                    }
                    searchStart = range.upperBound
                }
            }
        }
        // 按位置排序,同位置长标签优先;去掉与已保留标签重叠的
        let sorted = candidates.sorted { a, b in
            if a.range.lowerBound != b.range.lowerBound {
                return a.range.lowerBound < b.range.lowerBound
            }
            return line.distance(from: a.range.lowerBound, to: a.range.upperBound)
            > line.distance(from: b.range.lowerBound, to: b.range.upperBound)
        }
        var kept: [LabelOccurrence] = []
        for candidate in sorted {
            if kept.contains(where: { $0.range.overlaps(candidate.range)}) {
                continue
            }
            kept.append(candidate)
        }
        return kept
    }

    private static func isValidLabelBoundary(
    label: String, range: Range<String.Index>, in line: String
) -> Bool {
        // 中文标签不会出现在字母数字的凭据值里,不查边界
        guard label.allSatisfy({ $0.isASCII}) else { return true}
        if range.lowerBound > line.startIndex {
            let before = line[line.index(before: range.lowerBound)]
            if before.isLetter || before.isNumber || before == "_" {
                return false
            }
        }
        if range.upperBound < line.endIndex {
            let after = line[range.upperBound]
            if !(after.isWhitespace || after == ":" || after == "："
            || after == "=") {
                return false
            }
        }
        return true
    }

    // MARK: 值清洗

    /// 去标签后的分隔符(: ： = 与空白),只去一层,保住值本身
    /// 可能的开头符号。
    private static func stripLabelSeparator(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if let first = text.first, first == ":" || first == "：" || first == "=" {
            text = String(text.dropFirst())
            .trimmingCharacters(in: .whitespaces)
        }
        return text
    }

    /// 取第一个词元,剥掉引号/括号与中文标点(OCR 常见杂质);
    /// ASCII 符号可能是密码本身,不动。
    private static func cleanToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = trimmed.split(whereSeparator: { $0.isWhitespace})
        .first.map(String.init) ?? ""
        let junk = CharacterSet(charactersIn: "\"'`“”‘’「」『』[]()<>，。；、")
        return first.trimmingCharacters(in: junk)
    }

    /// 从指纹段里抽 Base64 字符(去 SHA256: 前缀与空白),
    /// 跨行断开的指纹靠调用方逐行拼接。
    private static func fingerprintChars(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        // 只剥开头的 SHA256: 前缀——指纹本体也可能恰好含这串字符
        if text.lowercased().hasPrefix("sha256") {
            let rest = text.dropFirst("sha256".count)
            if let colon = rest.firstIndex(of: ":") {
                text = String(rest[rest.index(after: colon)...])
            } else {
                text = String(rest)
            }
        }
        return text.filter { char in
            char.isASCII && (char.isLetter || char.isNumber
            || char == "+" || char == "/" || char == "=")
        }
    }

    /// 整行是否像指纹续行:去空白后全是 Base64 字符。
    private static func isBase64Chunk(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace}
        guard compact.count >= 4 else { return false}
        return compact.allSatisfy { char in
            char.isASCII && (char.isLetter || char.isNumber
            || char == "+" || char == "/" || char == "=")
        }
    }

    private static func isMACLabelLine(_ line: String) -> Bool {
        if line.contains("物理地址") { return true}
        return line.range(of: "\\bmac\\b",
        options: [.regularExpression,.caseInsensitive]) != nil
    }

    private static func removingMACAddresses(_ line: String) -> String {
        line.replacingOccurrences(
        of: "(?i)\\b[0-9A-F]{2}([:-][0-9A-F]{2}){5}\\b",
        with: " ",
        options: .regularExpression)
    }
}

/// 识别结果核对表:逐项可改,确认才填入输入框,不自动保存。
private struct SonyCredentialConfirmSheet: View {
    let source: String
    var onConfirm: (SonyCredentialDraft) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    @State private var username: String
    @State private var password: String
    @State private var fingerprint: String
    @State private var showPassword = false

    init(draft: SonyCredentialDraft,
    onConfirm: @escaping (SonyCredentialDraft) -> Void) {
        self.source = draft.source
        self.onConfirm = onConfirm
        _username = State(initialValue: draft.username)
        _password = State(initialValue: draft.password)
        _fingerprint = State(initialValue: draft.fingerprint)
    }

    private var fingerprintWarning: String? {
        let normalized = SonyCredentialStore.normalizeFingerprint(fingerprint)
        guard !normalized.isEmpty,
        !SonyCredentialStore.isValidFingerprint(fingerprint) else {
            return nil
        }
        return "指纹规范化后应为 43 位 Base64 字符(当前 \(normalized.count) 位),"
        + "请对照相机屏幕逐字核对,OCR 最容易把 0/O、1/l 看混。"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading, spacing: 14) {
                    Text("这是从\(source)认出的内容,请对照相机「访问身份验证信息」屏幕逐项核对,有错直接改。确认只会填入输入框,不会自动保存到钥匙串。")
                    .font(.subheadline).foregroundColor(Theme.textSecondary)
                    .lineSpacing(3)
                    confirmField(title: "用户名") {
                        TextField("未识别到,可手动补填", text: $username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    }
                    confirmField(title: "密码") {
                        HStack(spacing: 8) {
                            if showPassword {
                                TextField("未识别到,可手动补填", text: $password)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            } else {
                                SecureField("未识别到,可手动补填", text: $password)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            }
                            Button {
                                showPassword.toggle()
                            } label: {
                                Image(systemName: showPassword
                                ? "eye.slash" : "eye")
                                .foregroundColor(Theme.accent)
                                .frame(width: isPhoneLayout ? 44 : nil,
                                       height: isPhoneLayout ? 44 : nil)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(showPassword ? "隐藏密码" : "显示密码核对")
                        }
                    }
                    confirmField(title: "指纹") {
                        TextField("未识别到,可手动补填", text: $fingerprint)
                        .font(.system(.caption, design:.monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    }
                    if let warning = fingerprintWarning {
                        Label(warning,
                        systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundColor(Theme.danger)
                        .lineSpacing(3)
                    }
                    HStack(spacing: 10) {
                        SecondaryButton(title: "取消", systemImage: "xmark") {
                            dismiss()
                        }
                        PrimaryButton(
                        title: "填入输入框",
                        systemImage: "checkmark",
                        enabled:!username.trimmingCharacters(
                        in: .whitespaces).isEmpty
                        || !password.isEmpty
                        || !SonyCredentialStore
                        .normalizeFingerprint(fingerprint).isEmpty
                    ) {
                            onConfirm(SonyCredentialDraft(
                            username: username, password: password,
                            fingerprint: fingerprint, source: source))
                            dismiss()
                        }
                    }
                }
                .padding(.horizontal, isPhoneLayout ? 16 : 20)
                .padding(.vertical, isPhoneLandscape ? 12 : 20)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.background)
            .navigationTitle("核对识别结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("取消") { dismiss()}
                }
            }
        }
    }

    private func confirmField<Content: View>(
    title: String, @ViewBuilder content: () -> Content
) -> some View {
        VStack(alignment:.leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            .foregroundColor(Theme.ink)
            content()
            .padding(.horizontal, 12)
            // 手机输入框高度 ≥44pt(原约 40)
            .padding(.vertical, isPhoneLayout ? 13 : 10)
            .background(Theme.chip)
            .foregroundColor(Theme.ink)
            .clipShape(RoundedRectangle(cornerRadius: 10,
            style:.continuous))
        }
    }
}

/// 本机 OCR:Vision 文字识别(简体中文 + 英文),关语言纠正,
/// 免得把密码/指纹"纠正"成别的词。结果按阅读顺序拼行。
private enum SonyCredentialOCR {
    static func recognizeText(in image: UIImage) async -> String? {
        guard let cgImage = image.cgImage else { return nil }
        let orientation = cgOrientation(image.imageOrientation)
        return await Task.detached(priority:.userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            request.customWords = ["用户名", "密码", "指纹",
            "Fingerprint", "SHA256"]
            let handler = VNImageRequestHandler(
            cgImage: cgImage, orientation: orientation, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return nil
            }
            let observations = request.results ?? []
            // Vision 坐标原点在左下:按行(自上而下)再按 x 排序
            let sorted = observations.sorted { a, b in
                let rowA = Int((1 - a.boundingBox.midY) * 40)
                let rowB = Int((1 - b.boundingBox.midY) * 40)
                if rowA != rowB { return rowA < rowB}
                return a.boundingBox.minX < b.boundingBox.minX
            }
            let lines = sorted.compactMap {
                $0.topCandidates(1).first?.string
            }
            let joined = lines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }.value
    }

    private static func cgOrientation(
    _ orientation: UIImage.Orientation
) -> CGImagePropertyOrientation {
        switch orientation {
            case .up: return.up
            case .down: return.down
            case .left: return.left
            case .right: return.right
            case .upMirrored: return.upMirrored
            case .downMirrored: return.downMirrored
            case .leftMirrored: return.leftMirrored
            case .rightMirrored: return.rightMirrored
            @unknown default: return.up
        }
    }
}

/// 扫码 sheet:相机预览 + 取消;无权限时给出说明与设置入口。
private struct SonyQRScannerSheet: View {
    var onCode: (String) -> Void
    var onCancel: () -> Void
    @State private var errorText: String?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let errorText {
                VStack(spacing: 14) {
                    Image(systemName: "camera.fill")
                    .font(.largeTitle).foregroundColor(.white)
                    Text(errorText)
                    .font(.subheadline).foregroundColor(.white)
                    .multilineTextAlignment(.center).lineSpacing(3)
                    Button("打开系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .frame(minHeight: isPhoneLayout ? 48 : nil)
                    .padding(.vertical, isPhoneLayout ? 0 : 10)
                    .background(Theme.accent).foregroundColor(.white)
                    .clipShape(Capsule()).contentShape(Capsule())
                    Button("关闭") { onCancel()}
                    .foregroundColor(.white)
                    .frame(minWidth: isPhoneLayout ? 64 : nil,
                           minHeight: isPhoneLayout ? 44 : nil)
                    .contentShape(Rectangle())
                }
                .padding(28)
            } else {
                SonyQRScannerView(
                onCode: onCode,
                onError: { errorText = $0})
                .ignoresSafeArea()
                VStack {
                    HStack {
                        Button { onCancel()} label: {
                            HStack(spacing: 4) {
                                Image(systemName: "xmark")
                                Text("取消")
                            }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: isPhoneLayout ? 44 : nil)
                            .padding(.vertical, isPhoneLayout ? 0 : 9)
                            .background(Color.black.opacity(0.55))
                            .foregroundColor(.white)
                            .clipShape(Capsule()).contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        Spacer()
                    }
                    Spacer()
                    Text("对准相机屏幕上的二维码\nWi-Fi 热点码只能加入热点,不是访问认证凭据")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .frame(maxWidth: 520)
                    .background(Color.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 14,
                    style:.continuous))
                }
                .padding(18)
            }
        }
    }
}

private struct SonyQRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void
    var onError: (String) -> Void

    func makeUIViewController(context: Context) -> SonyQRScannerViewController {
        let controller = SonyQRScannerViewController()
        controller.onCode = onCode
        controller.onError = onError
        return controller
    }

    func updateUIViewController(
    _ controller: SonyQRScannerViewController, context: Context
) {
        controller.onCode = onCode
        controller.onError = onError
    }

    static func dismantleUIViewController(
    _ controller: SonyQRScannerViewController, coordinator: ()
) {
        controller.stopSession()
    }
}

/// AVFoundation 二维码扫描:只认 QR,扫到即停、只回调一次。
private final class SonyQRScannerViewController: UIViewController,
AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(
    label: "com.bo.ztransfer.sony-qr-scanner")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didFinish = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for:.video) {
            case .authorized:
            setupSession()
            case .notDetermined:
            AVCaptureDevice.requestAccess(for:.video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.setupSession()
                    } else {
                        self.fail("没有相机权限,无法扫码。请在系统设置里允许「影调即传」使用相机,或改用「从照片识别」/手动填写。")
                    }
                }
            }
            default:
            fail("没有相机权限,无法扫码。请在系统设置里允许「影调即传」使用相机,或改用「从照片识别」/手动填写。")
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        if let connection = previewLayer?.connection {
            let angle: CGFloat
            switch view.window?.windowScene?.interfaceOrientation {
                case .portraitUpsideDown: angle = 270
                case .landscapeLeft: angle = 180
                case .landscapeRight: angle = 0
                default: angle = 90
            }
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopSession()
    }

    func stopSession() {
        let session = self.session
        sessionQueue.async {
            if session.isRunning { session.stopRunning()}
        }
    }

    private func fail(_ message: String) {
        guard !didFinish else { return }
        didFinish = true
        // 异步回调,避免在 viewDidLoad 里同步改 SwiftUI 状态
        DispatchQueue.main.async { [weak self] in
            self?.onError?(message)
        }
    }

    private func setupSession() {
        guard !didFinish else { return }
        guard let device = AVCaptureDevice.default(
        .builtInWideAngleCamera, for:.video, position:.back),
        let input = try? AVCaptureDeviceInput(device: device) else {
            fail("这台设备没有可用的后置相机,无法扫码,请改用「从照片识别」或手动填写。")
            return
        }
        let output = AVCaptureMetadataOutput()
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            fail("相机启动失败,无法扫码,请改用「从照片识别」或手动填写。")
            return
        }
        session.addInput(input)
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue:.main)
        output.metadataObjectTypes = [.qr]
        session.commitConfiguration()

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        let session = self.session
        sessionQueue.async {
            if !session.isRunning { session.startRunning()}
        }
    }

    func metadataOutput(
    _ output: AVCaptureMetadataOutput,
    didOutput metadataObjects: [AVMetadataObject],
    from connection: AVCaptureConnection
) {
        guard !didFinish,
        let object = metadataObjects.first
        as? AVMetadataMachineReadableCodeObject,
        object.type == .qr,
        let value = object.stringValue,
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        didFinish = true
        stopSession()
        onCode?(value)
    }
}


/// 拍照识别取景:系统相机拍整屏,原图直接进 OCR,不存相册。
private struct SonyCredentialCameraPicker: UIViewControllerRepresentable {
    var onImage: (UIImage) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onImage: onImage, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject,
        UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onImage: (UIImage) -> Void
        private let onCancel: () -> Void

        init(onImage: @escaping (UIImage) -> Void,
             onCancel: @escaping () -> Void) {
            self.onImage = onImage
            self.onCancel = onCancel
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                onImage(image)
            } else {
                onCancel()
            }
        }

        func imagePickerControllerDidCancel(
            _ picker: UIImagePickerController) {
            onCancel()
        }
    }
}
