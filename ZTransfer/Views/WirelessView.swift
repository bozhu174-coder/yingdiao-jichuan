import SwiftUI

/// 无线连接说明卡(连接页与照片页共用文案时引用)。
/// v4 界面已收敛为 连接/照片/云创 三区,无线操作在连接页与照片页完成。
struct WirelessGuideCard: View {
    var brand: CameraBrand = .persisted
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 9) {
                Label("无线连接步骤", systemImage: "wifi")
                    .font(.headline).foregroundColor(Theme.ink)
                if brand == .nikon {
                    guideRow(1, "相机:设定菜单 → 连接至智能设备 → 建立 Wi-Fi 连接,停留在显示 SSID 的界面。")
                } else {
                    guideRow(1, "相机:网络 → 连接/遥控拍摄 → 遥控拍摄功能 → 开启,选「Wi-Fi Direct 信息」。")
                }
                guideRow(2, "iPad/iPhone:设置 → Wi-Fi,加入相机热点。暂时没网是正常的,弹窗选「保持连接」。")
                guideRow(3, "回本 App 点「连接相机」,阶段条会显示连接进度,照片逐张列出。")
                if brand == .nikon {
                    guideRow(4, "防息屏断 Wi-Fi:相机 自定义设定 c3「电源关闭延迟」→「待机定时器」设为「无限」或更长。导入大文件时请让 App 停留在前台、不要切换 Wi-Fi,万一断线会自动重连并从断点续传。")
                } else {
                    guideRow(4, "防息屏断 Wi-Fi:相机省电/自动关机时间设长一些。导入大文件时请让 App 停留在前台、不要切换 Wi-Fi,万一断线会自动重连并从断点续传。")
                }
                guideRow(5, "有线/无线互斥:用有线前先关相机 Wi-Fi 并断开无线连接;用无线前先拔掉数据线,反之亦然。")
                if brand == .sony {
                    guideRow(6, "索尼:用 PC远程/远程拍摄 的 Wi-Fi Direct(默认 IP 192.168.122.1,A7M5 也可能发 192.168.0.0/16 地址,App 会自动发现);旧机型关闭访问认证或开启不配对连接,A7M5 等认证固定开启需在连接页填访问身份验证信息(网络 > 网络选项 > 访问身份验证信息)的用户名/密码;「用智能手机控制」是另一套协议,连不上。")
                }
            }
        }
    }
    private func guideRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold)).foregroundColor(.white)
                .frame(width: 20, height: 20)
                .background(Theme.accent).clipShape(Circle())
            Text(text).font(.subheadline).foregroundColor(Theme.textSecondary).lineSpacing(3)
            Spacer()
        }
    }
}
