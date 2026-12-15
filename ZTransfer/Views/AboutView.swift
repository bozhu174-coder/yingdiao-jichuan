import SwiftUI
import UIKit

/// 关于 / 软件详情:署名、版本与功能说明。
/// 入口:连接页右上角 ⓘ、iPad 侧边栏「关于」。
struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }
    private var isPhoneLandscape: Bool { vSizeClass == .compact }

    private var versionText: String {
        let version = AppVersion.marketing
        let build = AppVersion.build
        return "版本 \(version)（build \(build)）"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: isPhoneLandscape ? 12 : 16) {
                // 与 App 图标一致的黑底 s&n 标识
                Image("BrandIcon")
                    .resizable()
                    .scaledToFill()
                // 手机竖屏 116;横屏高仅 ~393,缩到 84 少占屏;
                // 平板 regular 168 原样
                .frame(width: isPhoneLandscape ? 84 : isPhoneLayout ? 116 : 168,
                       height: isPhoneLandscape ? 84 : isPhoneLayout ? 116 : 168)
                .clipShape(RoundedRectangle(cornerRadius: isPhoneLayout ? 22 : 28, style: .continuous))
                .allowsHitTesting(false)
                .shadow(color: Theme.ink.opacity(0.25), radius: 18, x: 0, y: 8)
                .padding(.top, isPhoneLandscape ? 4 : 12)

                VStack(spacing: 6) {
                    Text("影调即传")
                        .font(.system(size: isPhoneLandscape ? 24
                                      : isPhoneLayout ? 27 : 30, weight: .bold))
                        .foregroundColor(Theme.ink)
                    Text("Z Transfer · Nikon / Sony 相机传图")
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(versionText)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Theme.accent)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Theme.accentSoft.opacity(0.7))
                        .clipShape(Capsule())
                }

                Card {
                    VStack(spacing: 8) {
                        Text("由 bo&Evelyn 制作")
                            .font(.title3.weight(.bold))
                            .foregroundColor(Theme.ink)
                        Text("1.5分享正式版")
                        Text("bo&Evelyn")
                            .font(.system(size: 17, weight: .medium, design: .serif))
                            .foregroundColor(Theme.textSecondary)
                        Text("为日常拍摄而做:传图要快、要稳,风格要一键到位。")
                            .font(.subheadline)
                            .foregroundColor(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(4)
                    }
                    .frame(maxWidth: .infinity)
                }

                Card {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("软件详情")
                            .font(.headline).foregroundColor(Theme.ink)
                        detailRow("cable.connector", "有线传输", "USB-C 直连(ImageCaptureCore),增量枚举,读到即可预览导入,批量首选。")
                        detailRow("wifi", "无线传输", "相机 Wi-Fi 热点 + PTP/IP,日期范围扫描与早停,心跳探活,断线诚实提示。")
                        detailRow("wand.and.stars", "云创", "123 款内置风格(云创 / 富士 / 柯达 / 松下 / 经典 / RED / ARRI / 哈苏 / 飞思),点选套用、强度与颗粒独立调节、原始尺寸导出并保留 EXIF。")
                        detailRow("checkmark.seal.fill", "导入相册", "缩略图预览、勾选批量导入系统相册,已导入自动跳过。")
                        detailRow("lock.shield.fill", "相机文件安全", "导入只下载、绝不自动删除;删除机内照片必须经你二次确认。不联网,只与相机局域网通信。")
                    }
                }

                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("说明")
                            .font(.headline).foregroundColor(Theme.ink)
                        Text("· 云创等风格为参数化复刻,近似各品牌色彩方向,非尼康 / 富士 / 柯达 / 松下官方 LUT / NP3 文件,无需下载或管理任何文件。")
                        Text("· 连接页相机照片来自 Wikimedia Commons 各摄影者(CC BY / CC BY-SA / CC0 许可),已缩放裁切展示。")
                        Text("· 索尼支持覆盖 a1/a9/a7S/a7R/a7/a7C/ZV-E/a6xxx/FX 系列,按机型世代自动选择 SDIO 序列;A7M4 已实机验证连接,A7M5 等访问认证固定开启的机型无线需 SSH 隧道(暂未支持,请用有线)。连不上时请看连接页排查提示与诊断日志。")
                        Text("· 免费签名安装 7 天过期,连回 Mac 重新运行即可,数据保留。")
                    }
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .lineSpacing(4)
                }

                Text("© bo&Evelyn")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Theme.textTertiary)
                    .padding(.bottom, 12)
            }
            .padding(.horizontal, isPhoneLayout ? 14 : 20)
            .padding(.vertical, isPhoneLandscape ? 10 : isPhoneLayout ? 14 : 20)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.background)
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
    }

    private func detailRow(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(Theme.accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundColor(Theme.ink)
                Text(text).font(.subheadline).foregroundColor(Theme.textSecondary).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}
