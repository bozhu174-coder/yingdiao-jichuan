import SwiftUI
import UIKit

/// 启动计时:App 结构体初始化时打点,首帧/内容就绪时写进诊断日志,
/// 下次再出现「重开白屏很久」能直接从日志看出时间花在哪一段。
enum LaunchClock {
    static let startUptime = ProcessInfo.processInfo.systemUptime
    static var elapsedMs: Int {
        Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000)
    }
}

/// 主线程卡顿看门狗:后台队列每 2 秒向主队列投递心跳,
/// 心跳迟到超过 3 秒说明主线程被堵(同步 IO/解码/死锁等),
/// 恢复后把卡顿时长写进诊断日志。只记录,不干预、不杀进程。
final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()
    private let queue = DispatchQueue(label: "ztransfer.watchdog",
                                      qos: .utility)
    private var started = false
    private var heartbeatSentAt: TimeInterval = 0
    private var heartbeatPending = false
    weak var log: LogStore?

    func start(log: LogStore) {
        self.log = log
        guard !started else { return }
        started = true
        queue.async { [weak self] in self?.tick() }
    }

    private func tick() {
        // 上一拍心跳还没被主线程处理:计算已堵时长,超阈值只报一次
        if heartbeatPending {
            let blocked = ProcessInfo.processInfo.systemUptime
                - heartbeatSentAt
            if blocked > 3 {
                log?.append("[看门狗] 主线程已阻塞约 \(Int(blocked)) 秒"
                    + "(界面无响应);若持续,请杀进程重开并导出日志")
                heartbeatPending = false  // 本轮只报一次,等恢复后重新计时
            }
        } else {
            heartbeatPending = true
            heartbeatSentAt = ProcessInfo.processInfo.systemUptime
            let sentAt = heartbeatSentAt
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let lag = ProcessInfo.processInfo.systemUptime - sentAt
                if lag > 3 {
                    self.log?.append(
                        "[看门狗] 主线程刚恢复,本次阻塞约 \(Int(lag)) 秒")
                }
                self.queue.async { self.heartbeatPending = false }
            }
        }
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.tick()
        }
    }
}

/// 影调即传 (Z Transfer)
/// 有线 USB(ImageCaptureCore)+ 无线 Wi-Fi(PTP/IP)双通道,
/// 缩略图预览、批量导入系统相册、云创大型 LUT 库(云创/富士/柯达/松下)。
/// 导入只下载不删原图;删除机内照片必须经你二次确认。
///
/// 启动顺序(防白屏/冻结):系统启动屏(Info.plist UILaunchScreen)
/// → 本页轻量闪屏(只画底色+图标+标题,不构造任何业务页)
/// → 首帧提交后才构造 ContentView → 内容出现后再启动
/// 有线浏览器自动搜索与看门狗。各管理器 init 必须保持廉价:
/// 同步文件 IO、钥匙串、ICDeviceBrowser 创建一律延后到首帧之后。
@main
struct ZTransferApp: App {
    @StateObject private var log = LogStore()
    @StateObject private var wired = WiredCameraManager()
    @StateObject private var wireless = WirelessCameraManager()
    @StateObject private var tetherStore = TetherStore.shared
    /// false = 只显示闪屏(首帧);true = 构造并显示主界面
    @State private var contentReady = false
    @State private var splashVisible = true
    /// 启动动画播完/失败置 true;完整播放 2.5 秒,不提供点按跳过
    @State private var splashFinished = false

    init() {
        _ = LaunchClock.startUptime
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                if contentReady {
                    ContentView()
                        .environmentObject(log)
                        .environmentObject(wired)
                        .environmentObject(wireless)
                        .environmentObject(tetherStore)
                        .transition(.opacity)
                }
                if splashVisible {
                    splash
                        .transition(.opacity)
                }
            }
            .preferredColorScheme(.light)
            .task {
                // .task 在首帧提交后运行:先让闪屏真正上屏一帧,
                // 再构造主界面(构造期间闪屏仍盖在最上层),
                // 最后淡出闪屏并启动延后初始化。任何一步卡住,
                // 用户看到的都是品牌闪屏而不是白屏。
                log.append("App 启动 — 影调即传 v\(AppVersion.marketing) (build \(AppVersion.build)),首帧 \(LaunchClock.elapsedMs)ms")
                log.append("设备:\(UIDevice.current.model),系统:\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
                wired.log = log
                wireless.log = log
                try? await Task.sleep(nanoseconds: 120_000_000)
                withAnimation(.easeOut(duration: 0.25)) {
                    contentReady = true
                }
                log.append("[启动] 主界面已构造,\(LaunchClock.elapsedMs)ms")
                // 启动动画完整播放(2.5 秒,无点按跳过);主界面已在
                // 动画下构造好,播完立即淡出。看门狗 3.8 秒:视频
                // 异常/卡住也强制进入,绝不卡启动页。无视频资源时
                // 静态闪屏停留 0.8 秒兜底。
                let hasVideo = Bundle.main.url(
                    forResource: "SplashAnimation",
                    withExtension: "mp4") != nil
                    || Bundle.main.url(
                        forResource: "SplashAnimationLandscape",
                        withExtension: "mp4") != nil
                let deadline = Date().addingTimeInterval(
                    hasVideo ? 3.3 : 0.8)
                while !splashFinished && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                log.append("[启动] 启动动画结束"
                    + "(finished=\(splashFinished)),"
                    + "\(LaunchClock.elapsedMs)ms")
                withAnimation(.easeOut(duration: 0.3)) {
                    splashVisible = false
                }
                // 首帧与主界面都已上屏,才做可能慢的初始化:
                // 有线浏览器创建+授权+自动搜索、卡顿看门狗。
                wired.activateAfterLaunch()
                MainThreadWatchdog.shared.start(log: log)
                log.append("[启动] 延后初始化完成(有线自动搜索/看门狗),\(LaunchClock.elapsedMs)ms")
            }
        }
    }

    /// 启动闪屏:静态图打底(视频首帧/失败兜底)+ 启动动画视频
    /// 全屏完整播放 2.5 秒,无音频、无点按跳过,播完淡出进主界面。
    /// 按方向选视频:横屏播 16:10 横版(渐变铺满、无竖条),
    /// 竖屏播竖版;等比完整显示,不裁切、不拉伸。
    /// 不触发业务管理器/目录解码;点击被闪屏吸收,不穿透到主界面。
    private var splash: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            VStack(spacing: 16) {
                Image("LaunchIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 120, height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 26,
                                                style: .continuous))
                Text("影调即传")
                    .font(.title2.weight(.bold))
                    .foregroundColor(Theme.ink)
            }
            if Bundle.main.url(forResource: "SplashAnimation",
                               withExtension: "mp4") != nil
                || Bundle.main.url(
                    forResource: "SplashAnimationLandscape",
                    withExtension: "mp4") != nil {
                SplashVideoView {
                    splashFinished = true
                }
                .ignoresSafeArea()
            }
        }
        .contentShape(Rectangle())
    }
}
