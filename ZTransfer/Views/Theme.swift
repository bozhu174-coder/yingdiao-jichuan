import SwiftUI
import UIKit

/// 高级浅色系 v4:蓝白配色 —— 极浅蓝底 + 纯白卡片 + 宝蓝主色 + 天蓝柔色 + 深海军蓝文字。
/// 所有文字都显式指定深色,杜绝 v1 侧边栏白字白底的问题。
enum Theme {
    static let background = Color(red: 0.941, green: 0.965, blue: 0.992)   // 极浅蓝 #F0F6FD
    static let sidebar = Color(red: 0.969, green: 0.984, blue: 1.000)      // 近白浅蓝
    static let card = Color.white
    static let accent = Color(red: 0.043, green: 0.373, blue: 1.000)       // 宝蓝 #0B5FFF
    static let accentSoft = Color(red: 0.875, green: 0.925, blue: 1.000)   // 天蓝柔底 #DFECFF
    static let ink = Color(red: 0.055, green: 0.090, blue: 0.165)          // 深海军蓝炭黑
    static let textPrimary = ink
    static let textSecondary = Color(red: 0.325, green: 0.396, blue: 0.502) // 蓝灰
    static let textTertiary = Color(red: 0.365, green: 0.443, blue: 0.561)  // 蓝灰(白底对比度达标)
    static let success = Color(red: 0.024, green: 0.443, blue: 0.373)       // 青绿(仅状态语义)
    static let danger = Color(red: 0.780, green: 0.180, blue: 0.180)
    static let hairline = Color(red: 0.043, green: 0.145, blue: 0.373).opacity(0.10)
    static let chip = Color(red: 0.043, green: 0.255, blue: 0.675).opacity(0.07)
}

/// 手机布局判定(全 App 共用约定):只看 horizontalSizeClass 会把
/// iPhone 横屏(Max/Plus 机型 H=regular、V=compact)误判成 iPad,
/// 显示 252pt 侧边栏挤压内容。正确判定:H 或 V 任一 compact 即
/// 手机布局;V=compact 即手机横屏。iPad 全屏 regular/regular 不受
/// 影响,平板布局保持原样(iPad 分屏 compact 时按手机布局自适应)。
/// 各 View 内写法:
///   @Environment(\.horizontalSizeClass) private var sizeClass
///   @Environment(\.verticalSizeClass) private var vSizeClass
///   private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
///   private var isPhoneLandscape: Bool { vSizeClass == .compact }

struct Card<Content: View>: View {
    var padding: CGFloat = 18
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    /// 手机上默认卡片内边距 18→14,给内容多留 8pt 宽度;
    /// 调用方显式传的 padding(如 14)与平板 regular 保持原样。
    private var effectivePadding: CGFloat {
        isPhoneLayout && padding == 18 ? 14 : padding
    }
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(effectivePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Theme.hairline, lineWidth: 1)
                .allowsHitTesting(false))
            .shadow(color: Theme.accent.opacity(0.07), radius: 14, x: 0, y: 5)
    }
}

/// 填充裁切图片(v5.4):scaledToFill 的内容会溢出 frame,SwiftUI 命中测试
/// 跟随溢出后的图片边界,即使视觉上已被 clipped 裁掉——不可见区域会吞掉
/// 相邻控件的点击(机身图曾因此盖住上方品牌选择器,尼康按钮点不动)。
/// 统一用 Color.clear 定框 + overlay 图片 + 图片不参与命中测试:
/// 命中区严格等于调用方给的 frame,图片再怎么溢出也抢不到点击。
/// 调用方负责 frame/aspectRatio/clipShape;交互由外层容器 contentShape 定义。
struct AspectFillImage: View {
    let image: Image
    var body: some View {
        Color.clear
            .overlay {
                image.resizable().scaledToFill()
                    .allowsHitTesting(false)
            }
            .clipped()
            .contentShape(Rectangle())
    }
}

/// 连接状态呼吸点:忙碌时脉冲
struct StatusDot: View {
    let stage: ConnectionStage
    @State private var pulsing = false
    var body: some View {
        ZStack {
            if stage.isBusy {
                Circle().fill(color.opacity(0.35))
                    .frame(width: 17, height: 17)
                    .scaleEffect(pulsing ? 1.35 : 0.8)
                    .opacity(pulsing ? 0 : 0.8)
            }
            Circle().fill(color).frame(width: 9, height: 9)
        }
        .frame(width: 18, height: 18)
        .onAppear {
            withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) { pulsing = true }
        }
    }
    private var color: Color {
        switch stage {
        case .ready: return Theme.success
        case .failed: return Theme.danger
        case .idle: return Theme.textTertiary.opacity(0.55)
        default: return Theme.accent
        }
    }
}

struct PrimaryButton: View {
    let title: String
    var systemImage: String? = nil
    var enabled: Bool = true
    let action: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage { Image(systemName: systemImage) }
                // 手机上长标题(如「查看 1234 张照片」)居中换行,
                // 不挤压图标、不截断;平板保持原样单行。
                Text(title).fontWeight(.semibold)
                    .multilineTextAlignment(.center)
                    .lineLimit(isPhoneLayout ? 2 : 1)
                    .minimumScaleFactor(isPhoneLayout ? 0.85 : 1)
            }
            .padding(.vertical, isPhoneLayout ? 10 : 14)
            .padding(.horizontal, isPhoneLayout ? 10 : 0)
            // 手机触控高度 ≥52pt(含内边距);平板 regular 原样
            .frame(maxWidth: .infinity, minHeight: isPhoneLayout ? 52 : nil)
            .contentShape(Rectangle())
            .background(enabled ? Theme.accent : Theme.textTertiary.opacity(0.35))
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: enabled ? Theme.accent.opacity(0.30) : .clear, radius: 10, x: 0, y: 4)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .animation(.easeInOut(duration: 0.2), value: enabled)
    }
}

struct SecondaryButton: View {
    let title: String
    var systemImage: String? = nil
    var enabled: Bool = true
    let action: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title).fontWeight(.medium)
                    .multilineTextAlignment(.center)
                    .lineLimit(isPhoneLayout ? 2 : 1)
                    .minimumScaleFactor(isPhoneLayout ? 0.85 : 1)
            }
            .padding(.vertical, isPhoneLayout ? 9 : 12)
            .padding(.horizontal, isPhoneLayout ? 10 : 0)
            // 手机触控高度 ≥48pt(含内边距);平板 regular 原样
            .frame(maxWidth: .infinity, minHeight: isPhoneLayout ? 48 : nil)
            .contentShape(Rectangle())
            .background(Theme.chip)
            .foregroundColor(enabled ? Theme.ink : Theme.textTertiary)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    var body: some View {
        // 手机:标题降一号、副标题 footnote,竖屏少占首屏、
        // 横屏(高仅 ~393pt)不把内容顶出屏幕;平板原样。
        VStack(alignment: .leading, spacing: isPhoneLayout ? 3 : 5) {
            Text(title)
                .font(isPhoneLandscape ? .headline.weight(.bold)
                      : isPhoneLayout ? .title3.weight(.bold)
                      : .title2.weight(.bold))
                .foregroundColor(Theme.ink)
            if let subtitle {
                Text(subtitle)
                    .font(isPhoneLayout ? .footnote : .subheadline)
                    .foregroundColor(Theme.textSecondary).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 连接阶段步骤条:看清卡在哪一步
struct StageStepsView: View {
    let stage: ConnectionStage
    let wireless: Bool
    private var steps: [String] {
        wireless ? ["加入热点", "连接相机", "握手", "读取照片"] : ["搜索相机", "打开会话", "读取照片"]
    }
    private var currentIndex: Int {
        switch stage {
        case .idle, .waitingHotspot, .searching: return 0
        case .connectingTCP: return wireless ? 1 : 0
        case .handshake, .openingSession: return wireless ? 2 : 1
        case .listing: return steps.count - 1
        case .ready, .transferring: return steps.count
        case .failed: return -1
        }
    }
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    var body: some View {
        // 手机竖屏:4 步横排(圆+标签+连接线)在 ~330pt 卡宽内
        // 必然挤压截断,改等宽竖排小步(圆在上、标签在下),
        // 每步均分宽度不截断;手机横屏宽度充足用原横排(更矮),
        // 平板 regular 保持原横排。
        if isPhoneLayout && !isPhoneLandscape {
            HStack(alignment: .top, spacing: 4) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, label in
                    VStack(spacing: 4) {
                        ZStack {
                            Circle()
                                .fill(index < currentIndex ? Theme.success
                                      : (index == currentIndex ? Theme.accent : Theme.accentSoft))
                                .frame(width: 22, height: 22)
                            if index < currentIndex {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                            } else {
                                Text("\(index + 1)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(index == currentIndex ? .white : Theme.textSecondary)
                            }
                        }
                        Text(label)
                            .font(.caption2.weight(index == currentIndex ? .semibold : .regular))
                            .foregroundColor(index <= currentIndex ? Theme.ink : Theme.textTertiary)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("第\(index + 1)步 \(label)")
                }
            }
            .animation(.easeInOut(duration: 0.3), value: currentIndex)
        } else {
        HStack(spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, label in
                HStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(index < currentIndex ? Theme.success
                                  : (index == currentIndex ? Theme.accent : Theme.accentSoft))
                            .frame(width: 20, height: 20)
                        if index < currentIndex {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                        } else {
                            Text("\(index + 1)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(index == currentIndex ? .white : Theme.textSecondary)
                        }
                    }
                    Text(label)
                        .font(.caption.weight(index == currentIndex ? .semibold : .regular))
                        .foregroundColor(index <= currentIndex ? Theme.ink : Theme.textTertiary)
                        .lineLimit(1)
                }
                if index < steps.count - 1 {
                    Rectangle()
                        .fill(index < currentIndex ? Theme.success.opacity(0.5) : Theme.hairline)
                        .frame(height: 2).padding(.horizontal, 7)
                }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: currentIndex)
        }
    }
}

// MARK: - 品牌 / 日期范围选择器(连接页与照片页共用)

/// 品牌选择器(v5.3 重写):只收当前值 + 点击回调,不用 Binding/AppStorage 间接层。
/// 整块矩形命中区 + 按下反馈,点哪边立刻切哪边。
struct BrandSelector: View {
    var brand: CameraBrand
    var onSelect: (CameraBrand) -> Void
    var body: some View {
        HStack(spacing: 0) {
            brandButton(.nikon)
            brandButton(.sony)
        }
        .padding(4)
        .background(Theme.chip)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func brandButton(_ item: CameraBrand) -> some View {
        Button {
            onSelect(item)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: item == .nikon ? "camera.fill" : "camera.aperture")
                Text(item.displayName).fontWeight(.semibold)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(brand == item ? Theme.accent : Color.white.opacity(0.65))
            .foregroundColor(brand == item ? .white : Theme.ink)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(BrandButtonStyle())
        .accessibilityLabel("选择\(item.displayName)相机")
        .accessibilityAddTraits(brand == item ? [.isSelected] : [])
    }
}

/// 按下立刻有视觉反馈(缩小+变淡),让用户确认点到了
struct BrandButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 日期范围:今天 / 最近1天 / 1个月内 / 3个月内 / 全部
struct DateRangeSelector: View {
    @Binding var range: DateRangeFilter
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // 手机竖屏:标题+提示同行会互相挤压,提示挪到标题
            // 下方;横屏宽度充足与平板一样同行(省高度)。
            if isPhoneLayout && !isPhoneLandscape {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "calendar").foregroundColor(Theme.accent)
                        Text("照片日期范围").font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
                    }
                    Text(range == .all ? "全卡扫描,可能较慢" : "只扫范围内,更快")
                        .font(.caption).foregroundColor(Theme.textSecondary)
                }
            } else {
            HStack(spacing: 6) {
                Image(systemName: "calendar").foregroundColor(Theme.accent)
                Text("照片日期范围").font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
                Spacer()
                Text(range == .all ? "全卡扫描,可能较慢" : "只扫范围内,更快")
                    .font(.caption).foregroundColor(Theme.textSecondary)
            }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(DateRangeFilter.allCases) { item in
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { range = item }
                        } label: {
                            Text(item.label)
                                .font(.subheadline.weight(range == item ? .semibold : .regular))
                                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 14)
                                // 手机触控高度 ≥44pt(原约 32);平板原样
                                .frame(minHeight: isPhoneLayout ? 44 : nil)
                                .padding(.vertical, isPhoneLayout ? 0 : 7)
                                .contentShape(Capsule())
                                .background(range == item ? Theme.accent : Theme.chip)
                                .foregroundColor(range == item ? .white : Theme.ink)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - 相机外观插画(通用尼康 Z 系列无反,矢量绘制,非产品照片)

struct CameraIllustration: View {
    var modelText: String = "Nikon Z 系列"
    var connected: Bool = false
    var brand: CameraBrand = .nikon
    @State private var glow = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    /// 手机竖屏 168 / 横屏 132(横屏高仅 ~393,196 占半屏);
    /// 平板 regular 196 原样。机身矢量图同步等比缩放防溢出。
    private var cardHeight: CGFloat {
        isPhoneLandscape ? 132 : isPhoneLayout ? 168 : 196
    }
    private var bodyScale: CGFloat {
        isPhoneLandscape ? 0.64 : isPhoneLayout ? 0.82 : 1
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(red: 0.886, green: 0.933, blue: 1.000),
                             Color(red: 0.749, green: 0.847, blue: 0.984)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            Circle().fill(Theme.accent.opacity(glow ? 0.16 : 0.08))
                .frame(width: 190, height: 190).blur(radius: 28).offset(x: 46, y: -8)
            cameraBody
                .scaleEffect(bodyScale)
                .frame(width: 248 * bodyScale, height: 150 * bodyScale)
                .shadow(color: Theme.ink.opacity(0.30), radius: 16, x: 0, y: 10)
            VStack {
                HStack {
                    HStack(spacing: 6) {
                        Circle().fill(connected ? Theme.success : Theme.textTertiary.opacity(0.6))
                            .frame(width: 8, height: 8)
                        Text(connected ? "已连接" : "未连接")
                            .font(.caption.weight(.semibold)).foregroundColor(Theme.ink)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.white.opacity(0.82)).clipShape(Capsule())
                    Spacer()
                }
                Spacer()
                HStack {
                    Text(modelText).font(.headline.weight(.bold)).foregroundColor(Theme.ink)
                        .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
                    Spacer(minLength: 8)
                    Text(brand == .sony ? "E MOUNT" : "Z MOUNT").font(.caption2.weight(.bold)).tracking(1.6)
                        .foregroundColor(Theme.accent).lineLimit(1).fixedSize()
                }
            }
            .padding(isPhoneLayout ? 12 : 14)
        }
        .frame(height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true)) { glow = true }
        }
    }

    private var cameraBody: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(red: 0.161, green: 0.204, blue: 0.286),
                             Color(red: 0.063, green: 0.090, blue: 0.161)],
                    startPoint: .top, endPoint: .bottom))
                .frame(width: 248, height: 132).offset(y: 9)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(red: 0.110, green: 0.149, blue: 0.224))
                .frame(width: 74, height: 34).offset(x: -8, y: -66)
            RoundedRectangle(cornerRadius: 3)
                .fill(Color(red: 0.620, green: 0.690, blue: 0.780).opacity(0.85))
                .frame(width: 34, height: 6).offset(x: -8, y: -84)
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.086, green: 0.118, blue: 0.188))
                .frame(width: 42, height: 118).offset(x: 104, y: 14)
            if brand == .nikon {
                // 尼康标志性手柄红线;索尼机身无此装饰
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 0))
                    path.addQuadCurve(to: CGPoint(x: 10, y: 58), control: CGPoint(x: 16, y: 26))
                    path.addLine(to: CGPoint(x: 2, y: 58))
                    path.addQuadCurve(to: CGPoint(x: -6, y: 26), control: CGPoint(x: 6, y: 26))
                    path.closeSubpath()
                }
                .fill(Color(red: 0.78, green: 0.08, blue: 0.10))
                .frame(width: 16, height: 58).offset(x: 86, y: -22)
            } else {
                Text("α")
                    .font(.system(size: 22, weight: .bold, design: .serif))
                    .foregroundColor(.white.opacity(0.92))
                    .offset(x: 88, y: -30)
            }
            Circle().fill(Color(red: 0.247, green: 0.306, blue: 0.404))
                .frame(width: 30, height: 30).offset(x: -98, y: -52)
            Circle().fill(Color(red: 0.247, green: 0.306, blue: 0.404))
                .frame(width: 26, height: 26).offset(x: 92, y: -54)
            Circle().fill(Color(red: 0.663, green: 0.729, blue: 0.812))
                .frame(width: 13, height: 13).offset(x: 92, y: -54)
            Text(brand == .sony ? "SONY" : "Nikon")
                .font(.system(size: brand == .sony ? 14 : 17, weight: .bold, design: .rounded))
                .italic(brand == .nikon)
                .tracking(brand == .sony ? 2.5 : 0)
                .foregroundColor(.white.opacity(0.92)).offset(x: -8, y: -64)
            ZStack {
                Circle().fill(Color(red: 0.031, green: 0.055, blue: 0.106)).frame(width: 118, height: 118)
                Circle().stroke(Color(red: 0.545, green: 0.620, blue: 0.710).opacity(0.65), lineWidth: 3).frame(width: 104, height: 104)
                Circle().fill(LinearGradient(
                    colors: [Color(red: 0.10, green: 0.22, blue: 0.38),
                             Color(red: 0.03, green: 0.06, blue: 0.14)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 84, height: 84)
                Circle().fill(Color(red: 0.02, green: 0.03, blue: 0.07)).frame(width: 46, height: 46)
                Circle().fill(Color.white.opacity(0.55)).frame(width: 15, height: 15)
                    .offset(x: -17, y: -19).blur(radius: 2)
                Circle().fill(Color(red: 0.45, green: 0.75, blue: 0.95).opacity(0.5))
                    .frame(width: 9, height: 9).offset(x: 15, y: 14).blur(radius: 2)
            }
            .offset(x: -14, y: 16)
            Circle().fill(connected ? Theme.success : Theme.textTertiary.opacity(0.65))
                .frame(width: 7, height: 7).offset(x: 62, y: -34)
        }
    }
}

// MARK: - 照片网格浏览器(有线/无线共用)

struct PreviewSelection: Identifiable {
    let index: Int
    var id: Int { index }
}

struct PhotoBrowserView: View {
    let items: [CameraFileItem]
    let thumbnails: [String: UIImage]
    let thumbnailLoading: Set<String>
    let thumbnailFailed: Set<String>
    let isBusy: Bool
    let progress: Double
    let progressText: String
    let summaryText: String
    let emptyHint: String
    let onLoadThumbnail: (CameraFileItem) -> Void
    let onPreview: (CameraFileItem) async -> UIImage?
    let onImport: ([CameraFileItem], Bool) -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }
    @State private var selection: Set<String> = []
    @State private var keepOriginals = true
    @State private var preview: PreviewSelection?
    @State private var filter: String = "全部"

    private var filtered: [CameraFileItem] {
        switch filter {
        case "RAW": return items.filter { $0.isRAW }
        case "JPG": return items.filter { !$0.isRAW && !$0.isVideo }
        case "视频": return items.filter { $0.isVideo }
        default: return items
        }
    }
    private var selectedItems: [CameraFileItem] { items.filter { selection.contains($0.id) } }
    private var allFilteredSelected: Bool {
        !filtered.isEmpty && filtered.allSatisfy { selection.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 14) {
            toolbar
            if isBusy || (progress > 0 && progress < 1) { progressBar }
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
            if filtered.isEmpty { emptyState } else { grid }
        }
        .fullScreenCover(item: $preview) { sel in
            PhotoPreviewSheet(
                items: filtered, startIndex: sel.index, thumbnails: thumbnails,
                selection: $selection, onPreview: onPreview,
                onImportOne: { item in onImport([item], keepOriginals) })
        }
        .onChange(of: items) { _, newItems in
            selection = selection.intersection(Set(newItems.map { $0.id }))
        }
    }

    private var toolbar: some View {
        VStack(spacing: 10) {
            // compact:定高横向滚动,文字不压缩成竖排;regular 原样
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(["全部", "RAW", "JPG", "视频"], id: \.self) { name in
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { filter = name }
                        } label: {
                            Text(name)
                                .font(.subheadline.weight(filter == name ? .semibold : .regular))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 14)
                                // 手机触控高度 44pt;平板原 36
                                .frame(minHeight: isPhoneLayout ? 44 : 36)
                                .background(filter == name ? Theme.accent : Theme.chip)
                                .foregroundColor(filter == name ? .white : Theme.ink)
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Text("\(filtered.count) 张").font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.vertical, 2)
            }
            .frame(height: isPhoneLayout ? 48 : 44)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: isPhoneLayout ? 8 : 12) {
                Button(allFilteredSelected ? "取消全选" : "全选") {
                    // 只增删当前筛选内的选择,不误删其他筛选下已选的
                    if allFilteredSelected {
                        selection.subtract(filtered.map { $0.id })
                    } else {
                        selection.formUnion(filtered.map { $0.id })
                    }
                }
                .font(.subheadline.weight(.medium)).foregroundColor(Theme.accent)
                // 手机:全选触控区 ≥44pt 高(原仅文字高约 20)
                .frame(minWidth: isPhoneLayout ? 56 : nil,
                       minHeight: isPhoneLayout ? 44 : nil)
                .contentShape(Rectangle())
                Toggle(isOn: $keepOriginals) {
                    // 手机窄屏缩短文案防与「全选」挤压截断
                    Text(isPhoneLayout ? "保留原文件" : "同时保留原文件")
                        .font(.caption).foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .toggleStyle(.switch).tint(Theme.accent).fixedSize()
                .frame(minHeight: isPhoneLayout ? 44 : nil)
                Spacer(minLength: 0)
            }
            PrimaryButton(
                title: selectedItems.isEmpty ? "点选照片后导入相册" : "导入已选 \(selectedItems.count) 张到相册",
                systemImage: "square.and.arrow.down.on.square",
                enabled: !selectedItems.isEmpty && !isBusy
            ) { onImport(selectedItems, keepOriginals) }
            Text("导入直接进系统相册;已导入过的会先弹窗确认。删除机内照片在底部栏,需二次确认。")
                .font(.caption).foregroundColor(Theme.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var progressBar: some View {
        VStack(alignment: .leading, spacing: 7) {
            ProgressView(value: min(max(progress, 0), 1)).tint(Theme.accent).scaleEffect(y: 1.6)
            Text(progressText.isEmpty ? "传输中…" : progressText)
                .font(.caption).foregroundColor(Theme.textSecondary)
        }
        .padding(14)
        .background(Theme.accentSoft.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 42, weight: .light)).foregroundColor(Theme.textTertiary)
            Text(emptyHint).font(.subheadline).foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center).lineSpacing(4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        // 手机横屏高仅 ~393,54 上下留白占近 1/3 屏
        .padding(.vertical, isPhoneLandscape ? 24 : isPhoneLayout ? 40 : 54)
    }

    private var grid: some View {
        LazyVGrid(
            // 手机竖屏 104(约 3 列);手机横屏 140(宽屏不堆小格,
            // 勾选钮好点);平板 regular 168 原样
            columns: [GridItem(.adaptive(minimum: isPhoneLandscape ? 140
                                          : isPhoneLayout ? 104 : 168),
                               spacing: isPhoneLayout ? 10 : 12)],
            spacing: 14
        ) {
            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, item in
                PhotoCell(
                    item: item, thumbnail: thumbnails[item.id],
                    isLoading: thumbnailLoading.contains(item.id),
                    isFailed: thumbnailFailed.contains(item.id),
                    isSelected: selection.contains(item.id),
                    isImported: ImportLedger.isImported(item),
                    onTap: { preview = PreviewSelection(index: index) },
                    onToggleSelect: {
                        if selection.contains(item.id) { selection.remove(item.id) }
                        else { selection.insert(item.id) }
                    })
                .onAppear { onLoadThumbnail(item) }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: filtered.count)
    }
}

struct PhotoCell: View {
    let item: CameraFileItem
    let thumbnail: UIImage?
    let isLoading: Bool
    let isFailed: Bool
    let isSelected: Bool
    let isImported: Bool
    let onTap: () -> Void
    let onToggleSelect: () -> Void
    @State private var appeared = false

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
                    .stroke(isSelected ? Theme.accent : Theme.hairline,
                            lineWidth: isSelected ? 3 : 1)
                    .allowsHitTesting(false))
                .contentShape(Rectangle())
                .onTapGesture { onTap() }

                Button(action: onToggleSelect) {
                    ZStack {
                        Circle().fill(isSelected ? Theme.accent : Theme.ink.opacity(0.40))
                            .frame(width: 28, height: 28)
                        Image(systemName: isSelected ? "checkmark" : "plus")
                            .font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                    }
                    .shadow(color: Theme.ink.opacity(0.28), radius: 4, y: 2)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(2)
                .accessibilityLabel(isSelected ? "取消选择" : "选择照片")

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
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared ? 1 : 0.96)
        .onAppear { withAnimation(.easeOut(duration: 0.35)) { appeared = true } }
    }
}

// MARK: - 全屏预览(左右滑动)


/// Explicit aspect-fit image (1.15): fitted frame computed from the
/// image's own aspect, centered in the available box. Never cropped,
/// never squeezed, on phone/iPad portrait or landscape.
struct AspectFitImageView: View {
    let image: UIImage
    var body: some View {
        GeometryReader { geo in
            let aspect = image.size.height > 0 ? image.size.width / image.size.height : 1
            let boxAspect = geo.size.height > 0 ? geo.size.width / geo.size.height : 1
            let fittedWidth = aspect >= boxAspect ? geo.size.width : geo.size.height * aspect
            let fittedHeight = aspect >= boxAspect ? geo.size.width / aspect : geo.size.height
            Image(uiImage: image).resizable()
                .frame(width: fittedWidth, height: fittedHeight)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
                .allowsHitTesting(false)
        }
    }
}

struct PhotoPreviewSheet: View {
    let items: [CameraFileItem]
    let startIndex: Int
    let thumbnails: [String: UIImage]
    @Binding var selection: Set<String>
    let onPreview: (CameraFileItem) async -> UIImage?
    let onImportOne: (CameraFileItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    @State private var index: Int = 0

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.027, green: 0.051, blue: 0.102).ignoresSafeArea()
                TabView(selection: $index) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        PreviewPage(item: item, thumbnail: thumbnails[item.id], onPreview: onPreview)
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
                        HStack(spacing: isPhoneLayout ? 4 : 14) {
                            Button {
                                if selection.contains(item.id) { selection.remove(item.id) }
                                else { selection.insert(item.id) }
                            } label: {
                                Image(systemName: selection.contains(item.id)
                                      ? "checkmark.circle.fill" : "circle")
                                    // 手机:勾选钮触控区 44×44(原仅图标)
                                    .frame(width: isPhoneLayout ? 44 : nil,
                                           height: isPhoneLayout ? 44 : nil)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(selection.contains(item.id) ? "取消选择" : "选择这张")
                            Button("导入这张") { onImportOne(item); dismiss() }
                                .frame(minHeight: isPhoneLayout ? 44 : nil)
                                .contentShape(Rectangle())
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if items.indices.contains(index) {
                    let item = items[index]
                    HStack(spacing: 12) {
                        Text("\(index + 1) / \(items.count)")
                            .lineLimit(1).fixedSize()
                        Spacer(minLength: 0)
                        Text("\(item.badge) · \(item.sizeText)\(item.dateText.isEmpty ? "" : " · \(item.dateText)")")
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .font(.caption).foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, isPhoneLayout ? 14 : 18)
                    .padding(.vertical, 10)
                    .background(Theme.ink.opacity(0.60))
                }
            }
        }
        .onAppear { index = startIndex }
    }
}

struct PreviewPage: View {
    let item: CameraFileItem
    let thumbnail: UIImage?
    let onPreview: (CameraFileItem) async -> UIImage?
    @State private var image: UIImage?
    @State private var loading = false

    var body: some View {
        ZStack {
            if let shown = image ?? thumbnail {
                AspectFitImageView(image: shown).transition(.opacity)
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
            let loaded = await onPreview(item)
            withAnimation(.easeInOut(duration: 0.3)) { image = loaded }
            loading = false
        }
    }
}
