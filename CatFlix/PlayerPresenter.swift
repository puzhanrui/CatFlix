import UIKit
import AVKit
import AVFoundation

// 播放器呈现器（UIKit 直接 present）。
//
// 为什么不用 SwiftUI 的 fullScreenCover：
//   CatFlix 原本用单个 fullScreenCover(item:) 同时承载详情页和播放页。
//   当用户在详情页点击播放、把 item 从 .detail 换成 .player 时，
//   SwiftUI 会在同一个 presentation 内替换内容 —— iOS 15 上这极易触发
//   "Attempt to present ... while a presentation is in progress" 一类的
//   NSException（objc_exception_throw → _presentViewController），表现为点播放闪退。
//
//   改为从当前最顶层 UIViewController 直接 present AVPlayerViewController，
//   与详情页的呈现彻底解耦，不会再出现 present 冲突。
//
// 证书兼容：https 媒体仍走 SecureHLSLoader（trust-all 代理），
// 解决 iOS 15.3 不信任新证书链导致的黑屏 / --:--。
enum PlayerPresenter {

    private static var current: PlayerSession?

    static func present(url: URL,
                        title: String,
                        onProgress: @escaping (Double) -> Void,
                        onClose: @escaping () -> Void) {
        DispatchQueue.main.async {
            guard let top = topViewController() else {
                onClose()
                return
            }

            let asset: AVURLAsset
            if let rewritten = SecureHLSLoader.rewriteForPlayer(url.absoluteString),
               rewritten.scheme == SecureHLSLoader.scheme {
                asset = AVURLAsset(url: rewritten)
                asset.resourceLoader.setDelegate(SecureHLSLoader.shared,
                                                 queue: .global(qos: .userInitiated))
            } else {
                asset = AVURLAsset(url: url)
            }

            let item = AVPlayerItem(asset: asset)
            let player = AVPlayer(playerItem: item)
            let controller = PlayerViewController()
            controller.player = player
            controller.title = title
            controller.allowsPictureInPicturePlayback = true
            controller.videoGravity = .resizeAspect

            let session = PlayerSession(player: player,
                                        controller: controller,
                                        onProgress: onProgress,
                                        onClose: onClose)
            current = session
            controller.onDisappear = { [weak session] in
                session?.finish()
            }

            // 监听播放失败，记录日志，避免黑屏无提示。
            session.observeError()

            top.present(controller, animated: true) {
                player.play()
            }
        }
    }

    /// 从最顶层控制器开始查找，避开已 present 的控制器向上叠加冲突。
    private static func topViewController() -> UIViewController? {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
            ?? UIApplication.shared.windows.first { $0.isKeyWindow }

        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    // 玩家控制器：覆写 viewDidDisappear 以便在关闭时清理。
    final class PlayerViewController: AVPlayerViewController {
        var onDisappear: (() -> Void)?
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            onDisappear?()
        }
    }

    // 单个播放会话：持有 player/observer，统一清理。
    final class PlayerSession {
        let player: AVPlayer
        let controller: PlayerViewController
        private let onProgress: (Double) -> Void
        private let onClose: () -> Void
        private var timeObserver: Any?
        private var statusObservation: NSKeyValueObservation?
        private var finished = false

        init(player: AVPlayer,
             controller: PlayerViewController,
             onProgress: @escaping (Double) -> Void,
             onClose: @escaping () -> Void) {
            self.player = player
            self.controller = controller
            self.onProgress = onProgress
            self.onClose = onClose

            self.timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 1),
                queue: .main
            ) { [weak player] time in
                guard let item = player?.currentItem else { return }
                let duration = item.duration
                guard duration.isValid, duration.seconds > 0 else { return }
                let value = min(max(time.seconds / duration.seconds, 0), 1)
                onProgress(value)
            }
        }

        func observeError() {
            statusObservation = player.currentItem?.observe(\.status, options: [.new]) { item, _ in
                if item.status == .failed {
                    NSLog("[PlayerPresenter] 播放失败: %@",
                          item.error?.localizedDescription ?? "unknown")
                }
            }
        }

        // 控制器消失时调用一次。
        func finish() {
            guard !finished else { return }
            finished = true
            if let observer = timeObserver {
                player.removeTimeObserver(observer)
                timeObserver = nil
            }
            statusObservation?.invalidate()
            statusObservation = nil
            player.pause()
            onClose()
        }
    }
}
