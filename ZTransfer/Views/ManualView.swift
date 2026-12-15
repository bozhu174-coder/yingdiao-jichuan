import SwiftUI

/// 软件说明书:用法集中在这里,复杂操作配流程图。
/// 主界面只留一个入口,提示文字不在各页堆叠。
struct ManualView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                header
                connectCard
                sonyKeyCard
                photosCard
                tetherCard
                recipesCard
                safetyCard
                footerLinks
            }
            .padding(.horizontal, isPhoneLayout ? 14 : 20)
            .padding(.vertical, 14)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.background)
        .navigationTitle("说明书")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image("BrandIcon")
                .resizable()
                .scaledToFill()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 2) {
                Text("影调即传").font(.title3.weight(.bold)).foregroundColor(Theme.ink)
                Text("连接 → 选图 → 导入").font(.subheadline).foregroundColor(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            Text("v\(AppVersion.marketing)")
                .font(.caption.weight(.semibold)).foregroundColor(Theme.accent)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.accentSoft.opacity(0.7))
                .clipShape(Capsule())
        }
    }

    // MARK: - 连接

    private var connectCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("cable.connector", "连接")
                flow([
                    ("camera.fill", "选品牌"),
                    ("cable.connector", "插线"),
                    ("photo.stack.fill", "看照片"),
                ])
                Divider()
                flow([
                    ("wifi", "相机热点"),
                    ("iphone", "加入 Wi-Fi"),
                    ("antenna.radiowaves.left.and.right", "无线连接"),
                ])
                tip("批量用有线，临时挑图用无线。尼康无线约 1.7 MB/s 是机身上限。")
                tip("索尼浏览旧图：USB 选 MTP；边拍：选遥控拍摄。")
            }
        }
    }

    private var sonyKeyCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("key.fill", "索尼钥匙")
                flow([
                    ("camera.fill", "新机型"),
                    ("camera.viewfinder", "拍照识别"),
                    ("checkmark.seal.fill", "自动记住"),
                ])
                tip("A7M5 等新机才要钥匙；M4、FX3 关访问认证可直连，不弹框。")
                tip("每台机器各记一份，换机自动匹配，不用重输。")
                tip("相机里看：网络 → 网络选项 → 访问身份验证信息。")
            }
        }
    }

    // MARK: - 照片

    private var photosCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("photo.stack.fill", "选图导入")
                slideSelectDiagram
                flow([
                    ("hand.tap.fill", "点选"),
                    ("arrow.left.and.right", "横滑连选"),
                    ("arrow.up.and.down", "竖滑滚动"),
                ])
                flow([
                    ("calendar", "最近 / 其次 / 全部"),
                    ("square.and.arrow.down.fill", "导入相册"),
                ])
                tip("双击放大，长按出菜单。已导入会先问你。")
                tip("删机内照片要二次确认，删了找不回。")
            }
        }
    }

    /// 滑动选择示意图:横滑一排勾选,竖滑是滚动
    private var slideSelectDiagram: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(0..<6, id: \.self) { index in
                    ZStack(alignment: .topTrailing) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(index < 4 ? Theme.accentSoft : Theme.chip)
                            .frame(height: 44)
                        if index < 4 {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundColor(Theme.accent)
                                .padding(3)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.and.right")
                    .foregroundColor(Theme.accent)
                Rectangle().fill(Theme.accent.opacity(0.5)).frame(height: 2)
                Text("横滑选这一排").font(.caption.weight(.semibold)).foregroundColor(Theme.accent)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(10)
        .background(Theme.background)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityLabel("横滑连选示意")
    }

    // MARK: - 边拍边传

    private var tetherCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("bolt.horizontal.circle.fill", "边拍边传")
                flow([
                    ("switch.2", "手动开启"),
                    ("camera.fill", "按快门"),
                    ("bolt.fill", "自动传一张"),
                ])
                tip("默认关闭，插线只连接不自动导入，要用时自己开。")
                Divider()
                Text("索尼 FTP（不跳导入画面）")
                    .font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
                flow([
                    ("wifi.router.fill", "同一 Wi-Fi"),
                    ("server.rack", "开 FTP 开关"),
                    ("camera.fill", "相机自动 FTP"),
                ])
                ftpInfo
                tip("外出用手机热点：相机和平板都连热点，提前改好服务器地址。")
                tip("用 FTP 时关遥控拍摄和智能手机连接。")
            }
        }
    }

    private var ftpInfo: some View {
        VStack(spacing: 6) {
            infoRow("端口", "2121")
            infoRow("用户名", "ztransfer")
            infoRow("密码", "1234")
            infoRow("安全 / 被动", "关 / 开")
        }
        .padding(10)
        .background(Theme.background)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 云创

    private var recipesCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("wand.and.stars", "云创")
                flow([
                    ("photo.on.rectangle.angled", "选照片"),
                    ("paintpalette.fill", "点风格"),
                    ("slider.horizontal.3", "调强度"),
                    ("square.and.arrow.up.fill", "导出"),
                ])
                Divider()
                Text("批量套 LUT")
                    .font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
                flow([
                    ("square.stack.3d.up.fill", "批量选图"),
                    ("wand.and.stars", "选一个风格"),
                    ("checkmark.circle.fill", "导出全部 N 张"),
                ])
                tip("主按钮写几张就导几张；中途取消，未导的还留着可继续。")
                tip("长按看原图。风格是参数化复刻，不是官方 LUT 文件。")
            }
        }
    }

    private var safetyCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("lock.shield.fill", "放心用")
                flow([
                    ("iphone", "只连相机"),
                    ("key.fill", "钥匙存本机"),
                    ("trash.slash.fill", "不自动删图"),
                ])
                tip("连不上先看连接页提示，再发诊断日志。")
            }
        }
    }

    private var footerLinks: some View {
        VStack(spacing: 10) {
            NavigationLink {
                AboutView()
            } label: {
                footerRow("info.circle", "关于")
            }
            .buttonStyle(.plain)
            NavigationLink {
                LogView()
            } label: {
                footerRow("list.bullet.rectangle", "诊断日志")
            }
            .buttonStyle(.plain)
            Text("© bo&Evelyn")
                .font(.caption.weight(.semibold))
                .foregroundColor(Theme.textTertiary)
                .padding(.top, 2)
        }
    }

    private func footerRow(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundColor(Theme.accent).frame(width: 24)
            Text(title).font(.subheadline.weight(.medium)).foregroundColor(Theme.ink)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold)).foregroundColor(Theme.textTertiary)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 52)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
    }

    // MARK: - 小组件

    private func cardTitle(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundColor(Theme.accent)
            Text(title).font(.headline).foregroundColor(Theme.ink)
            Spacer(minLength: 0)
        }
    }

    private func tip(_ text: String) -> some View {
        Text(text)
            .font(.subheadline).foregroundColor(Theme.textSecondary)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func infoRow(_ name: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.caption).foregroundColor(Theme.textSecondary)
            Spacer(minLength: 8)
            Text(value).font(.subheadline.weight(.semibold).monospaced())
                .foregroundColor(Theme.ink)
                .lineLimit(1)
        }
    }

    /// 流程图:图标节点 + 箭头,手机上等宽不挤压
    private func flow(_ steps: [(String, String)]) -> some View {
        HStack(alignment: .top, spacing: 4) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                VStack(spacing: 5) {
                    ZStack {
                        Circle().fill(Theme.accentSoft).frame(width: 42, height: 42)
                        Image(systemName: step.0)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(Theme.accent)
                    }
                    Text(step.1)
                        .font(.caption.weight(.medium)).foregroundColor(Theme.ink)
                        .multilineTextAlignment(.center)
                        .lineLimit(2).minimumScaleFactor(0.8)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                if index < steps.count - 1 {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.textTertiary)
                        .padding(.top, 15)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(steps.map { $0.1 }.joined(separator: "，然后"))
    }
}
