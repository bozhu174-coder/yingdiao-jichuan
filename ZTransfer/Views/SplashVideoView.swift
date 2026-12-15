import AVFoundation
import SwiftUI
import UIKit

/// 启动动画:s&n 素描显现,2.5 秒,无音频。按启动时屏幕方向选视频——
/// 横屏(iPad 横屏)播 SplashAnimationLandscape.mp4(1280×800,16:10,
/// 同渐变铺满全幅,无竖条边框);竖屏(手机/iPad 竖屏)播
/// SplashAnimation.mp4(720×1280)。等比完整显示(resizeAspect),
/// 不拉伸、不裁切图标与文字;播放层底衬为同款蓝白渐变,
/// 与视频渐变同向同色,留边处无缝衔接。
/// 完整播放、不提供点按跳过;播完回调 onFinish 进入主界面。
/// 视频缺失/播放失败时立即回调,上层回退静态闪屏,绝不卡在启动页。
struct SplashVideoView: UIViewRepresentable {
    var onFinish: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.backgroundColor = .white
        // 方向判定:以启动时屏幕尺寸为准(iOS 下 bounds 随方向变化);
        // 选中的资源缺失时回退另一方向视频,再缺失才走静态闪屏。
        let screen = UIScreen.main.bounds.size
        let preferred = screen.width > screen.height
            ? "SplashAnimationLandscape" : "SplashAnimation"
        let fallback = preferred == "SplashAnimationLandscape"
            ? "SplashAnimation" : "SplashAnimationLandscape"
        guard let url = Bundle.main.url(forResource: preferred,
                                        withExtension: "mp4")
                ?? Bundle.main.url(forResource: fallback,
                                   withExtension: "mp4") else {
            context.coordinator.finishOnce()
            return view
        }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .pause
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        context.coordinator.observe(item: item, player: player)
        player.play()
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        context.coordinator.onFinish = onFinish
    }

    static func dismantleUIView(_ uiView: PlayerView,
                                coordinator: Coordinator) {
        coordinator.stop()
        uiView.playerLayer.player?.pause()
        uiView.playerLayer.player = nil
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer {
            // layerClass 已声明为 AVPlayerLayer,此处转换恒成功
            layer as! AVPlayerLayer
        }

        /// 与启动视频同款的蓝白渐变底衬(顶 #FDFDFD → 底 #E7F0FB),
        /// 垫在视频层之下:resizeAspect 留边处渐变延续,无色条边框。
        private let gradientLayer = CAGradientLayer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            gradientLayer.colors = [
                UIColor(red: 0.992, green: 0.992, blue: 0.992,
                        alpha: 1).cgColor,
                UIColor(red: 0.906, green: 0.941, blue: 0.984,
                        alpha: 1).cgColor,
            ]
            gradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
            gradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
            layer.insertSublayer(gradientLayer, at: 0)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            gradientLayer.frame = bounds
        }
    }

    final class Coordinator {
        var onFinish: () -> Void
        private var finished = false
        private var endObserver: NSObjectProtocol?
        private var failObserver: NSObjectProtocol?
        private var statusObservation: NSKeyValueObservation?
        private weak var player: AVPlayer?

        init(onFinish: @escaping () -> Void) {
            self.onFinish = onFinish
        }

        func observe(item: AVPlayerItem, player: AVPlayer) {
            self.player = player
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item, queue: .main) { [weak self] _ in
                self?.finishOnce()
            }
            failObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: item, queue: .main) { [weak self] _ in
                self?.finishOnce()
            }
            statusObservation = item.observe(\.status,
                                             options: [.new]) {
                [weak self] item, _ in
                if item.status == .failed {
                    DispatchQueue.main.async { self?.finishOnce() }
                }
            }
        }

        func finishOnce() {
            guard !finished else { return }
            finished = true
            let callback = onFinish
            DispatchQueue.main.async { callback() }
        }

        func stop() {
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
            }
            if let failObserver {
                NotificationCenter.default.removeObserver(failObserver)
            }
            endObserver = nil
            failObserver = nil
            statusObservation?.invalidate()
            statusObservation = nil
            player?.pause()
        }
    }
}
