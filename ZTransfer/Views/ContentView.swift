import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case connect = "连接"
    case photos = "照片"
    case recipes = "云创"
    case tether = "边拍边传"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .connect: return "camera.fill"
        case .photos: return "photo.stack.fill"
        case .recipes: return "wand.and.stars"
        case .tether: return "bolt.horizontal.circle.fill"
        }
    }
    var subtitle: String {
        switch self {
        case .connect: return "有线 / 无线连接相机"
        case .photos: return "预览、选择、导入相册"
        case .recipes: return "云创/胶片 LUT,一键套用"
        case .tether: return "拍一张,自动传一张"
        }
    }
}

/// 三大区:连接 / 照片 / 云创。诊断日志收进工具栏,不抢戏。
/// iPad:自绘侧边栏(蓝白配色,选中态宝蓝胶囊);iPhone:底部 Tab。
struct ContentView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    /// 手机布局:H 或 V 任一 compact。iPhone 横屏 Max/Plus 机型
    /// H=regular、V=compact,只看 H 会误显 252pt iPad 侧边栏
    /// (横屏高仅 ~393,侧边栏 4 项+关于/日志溢出、内容被挤窄)。
    /// iPad regular/regular 侧边栏保持原样。
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    @EnvironmentObject private var wired: WiredCameraManager
    @EnvironmentObject private var wireless: WirelessCameraManager
    @ObservedObject private var ftpServer = FTPTetherServer.shared
    @State private var section: AppSection = .connect
    /// 已访问过的分区(iPhone TabView 懒构造):TabView 会急切求值
    /// 全部标签页 body,冷启动时照片/云创/边拍边传三页(配方目录、
    /// 已导入网格、AVPlayer 等)全在首帧前构造,是白屏久的来源之一。
    /// 未访问的标签只放占位,首次切过去才构造;构造后常驻,
    /// 页面状态(选择/配方参数)不因切页丢失。
    @State private var visitedSections: Set<AppSection> = [.connect]
    @State private var showLog = false
    @State private var showAbout = false
    @State private var showManual = false
    /// 本次连接是否已自动跳过照片页(每条连接只跳一次,不反复抢页面)
    @State private var jumpedForWired = false
    @State private var jumpedForWireless = false

    /// 连接成功判定:进入读取列表/就绪(有线枚举中、无线扫描中都算已连上,
    /// 已列出的照片可先看先导入,不必等全部读完)
    private func isConnectedStage(_ stage: ConnectionStage) -> Bool {
        switch stage {
        case .listing, .ready, .transferring: return true
        default: return false
        }
    }

    private func autoJumpToPhotosIfNeeded() {
        if isConnectedStage(wired.stage), !jumpedForWired {
            jumpedForWired = true
            if section != .tether { withAnimation { section = .photos } }
        }
        if isConnectedStage(wireless.stage), !jumpedForWireless {
            jumpedForWireless = true
            if section != .tether { withAnimation { section = .photos } }
        }
        // 断开/失败/重新搜索后重置,下一次连接成功再跳
        if !isConnectedStage(wired.stage) { jumpedForWired = false }
        if !isConnectedStage(wireless.stage) { jumpedForWireless = false }
    }

    var body: some View {
        Group {
            if !isPhoneLayout {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    NavigationStack {
                        detail
                            .toolbar { logToolbarItem }
                    }
                }
            } else {
                TabView(selection: $section) {
                    ForEach(AppSection.allCases) { item in
                        Group {
                            if visitedSections.contains(item) {
                                NavigationStack {
                                    detailView(for: item)
                                        .toolbar { logToolbarItem }
                                }
                            } else {
                                // 未访问标签占位:不构造业务页,
                                // 首次选中时 onChange 把它加入
                                // visitedSections 后才真正构造。
                                Theme.background.ignoresSafeArea()
                            }
                        }
                        .tabItem { Label(item.rawValue, systemImage: item.icon) }
                        .tag(item)
                    }
                }
                .tint(Theme.accent)
            }
        }
        .sheet(isPresented: $showLog) {
            NavigationStack { LogView() }
        }
        .sheet(isPresented: $showAbout) {
            NavigationStack { AboutView() }
        }
        .sheet(isPresented: $showManual) {
            NavigationStack { ManualView() }
        }
        .onChange(of: section) { _, newSection in
            visitedSections.insert(newSection)
        }
        .onChange(of: wired.stage) { _, _ in autoJumpToPhotosIfNeeded() }
        .onChange(of: wireless.stage) { _, _ in autoJumpToPhotosIfNeeded() }
        // 1.27 全模式传输进度条:有线/无线导入、边拍、FTP,
        // 任何页面都可见,不挡操作(不拦截点击)。
        .overlay(alignment: .bottom) { globalTransferBar }
    }

    @ViewBuilder
    private var globalTransferBar: some View {
        let rows = transferRows
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(rows, id: \.label) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(row.label).font(.caption.weight(.semibold))
                                .foregroundColor(Theme.ink).lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            if let fraction = row.fraction {
                                Text("\(Int(min(max(fraction, 0), 1) * 100))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(Theme.accent)
                            }
                        }
                        if let fraction = row.fraction {
                            ProgressView(value: min(max(fraction, 0), 1))
                                .progressViewStyle(.linear).tint(Theme.accent)
                        } else {
                            ProgressView().progressViewStyle(.linear)
                                .tint(Theme.accent)
                        }
                        if !row.detail.isEmpty {
                            Text(row.detail).font(.caption2)
                                .foregroundColor(Theme.textSecondary).lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
            // 手机横屏宽 ~852:进度条限宽居中,不拉满整屏;
            // 底部留白避开 Tab 栏(横屏 Tab 栏更矮)
            .frame(maxWidth: isPhoneLandscape ? 560 : .infinity)
            .padding(.horizontal, isPhoneLayout ? 12 : 16)
            .padding(.bottom, isPhoneLandscape ? 54
                     : isPhoneLayout ? 62 : 12)
            .allowsHitTesting(false)
        }
    }

    private struct TransferRow {
        var label: String
        var fraction: Double?
        var detail: String
    }

    private var transferRows: [TransferRow] {
        var rows: [TransferRow] = []
        if wired.isImporting {
            rows.append(TransferRow(
                label: "有线传输\(wired.sessionBrand.map { " · \($0.shortName)" } ?? "")", fraction: wired.progress,
                detail: wired.progressText))
        }
        if wireless.isImporting {
            rows.append(TransferRow(
                label: "无线传输\(wireless.sessionBrand.map { " · \($0.shortName)" } ?? "")", fraction: wireless.progress,
                detail: wireless.progressText))
        }
        if wired.isDeleting {
            rows.append(TransferRow(
                label: "有线删除\(wired.sessionBrand.map { " · \($0.shortName)" } ?? "")", fraction: wired.progress,
                detail: wired.progressText))
        }
        if wireless.isDeleting {
            rows.append(TransferRow(
                label: "无线删除\(wireless.sessionBrand.map { " · \($0.shortName)" } ?? "")", fraction: wireless.progress,
                detail: wireless.progressText))
        }
        if let fraction = wireless.tetherTransferProgress, !wireless.isImporting {
            rows.append(TransferRow(
                label: "边拍边传\(wireless.sessionBrand.map { " · \($0.shortName)" } ?? "")", fraction: fraction,
                detail: wireless.tetherTransferText))
        }
        if let name = ftpServer.receivingName {
            let fraction: Double? = ftpServer.receivingTotal > 0
                ? Double(ftpServer.receivingBytes)
                    / Double(ftpServer.receivingTotal) : nil
            let speed = ftpServer.receivingSpeedMBps > 0
                ? String(format: " · %.1f MB/s", ftpServer.receivingSpeedMBps)
                : ""
            rows.append(TransferRow(
                label: "FTP 接收 \(name)", fraction: fraction,
                detail: "已收 \(ftpServer.receivedCount) 个\(speed)"))
        }
        return rows
    }

    /// 右上角只留说明书;关于/日志在侧边栏底部与说明书页内,不重复占位。
    private var logToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { showManual = true } label: {
                Image(systemName: "book.pages")
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: isPhoneLayout ? 44 : nil,
                           height: isPhoneLayout ? 44 : nil)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("说明书")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Theme.accent).frame(width: 40, height: 40)
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 19, weight: .semibold)).foregroundColor(.white)
                }
                .allowsHitTesting(false)
                VStack(alignment: .leading, spacing: 1) {
                    Text("影调即传").font(.headline.weight(.bold)).foregroundColor(Theme.ink)
                    Text("Z Transfer v\(AppVersion.marketing)").font(.caption).foregroundColor(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 16).padding(.top, 22).padding(.bottom, 18)

            ForEach(AppSection.allCases) { item in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { section = item }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.icon)
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 26)
                            .foregroundColor(section == item ? .white : Theme.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.rawValue)
                                .font(.body.weight(.semibold))
                                .foregroundColor(section == item ? .white : Theme.ink)
                            Text(item.subtitle)
                                .font(.caption)
                                .foregroundColor(section == item ? .white.opacity(0.85) : Theme.textSecondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(section == item ? Theme.accent : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
            }

            Spacer()

            Button { showAbout = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle").foregroundColor(Theme.textSecondary)
                    Text("关于").font(.subheadline).foregroundColor(Theme.textSecondary)
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)

            Button { showLog = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "list.bullet.rectangle").foregroundColor(Theme.textSecondary)
                    Text("诊断日志").font(.subheadline).foregroundColor(Theme.textSecondary)
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12).padding(.bottom, 16)
        }
        .frame(width: 252)
        .background(Theme.sidebar)
    }

    @ViewBuilder
    private var detail: some View { detailView(for: section) }

    @ViewBuilder
    private func detailView(for item: AppSection) -> some View {
        switch item {
        case .connect:
            HomeView { withAnimation { section = .photos } }
        case .photos:
            PhotosView()
        case .recipes:
            RecipesView()
        case .tether:
            PhotosView(isTetherPage: true)
        }
    }
}
