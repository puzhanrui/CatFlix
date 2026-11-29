import SwiftUI
import AVKit

// 系统播放器：mp4 / m3u8 等原生格式，支持画中画与系统控制。
// 对 https 媒体走 SecureHLSLoader（自定义 scheme + trust-all 代理），
// 解决 iOS 15.3 不信任新证书链导致黑屏 / --:-- / 闪退的问题。
struct PlayerView: UIViewControllerRepresentable {
    let url: URL
    let title: String
    let onProgress: (Double) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onProgress: onProgress)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()

        // 全部媒体改写为自定义 scheme，交给 SecureHLSLoader 用 trust-all 会话加载，
        // 以统一处理 http 主列表 + https 分片混合场景与旧系统证书问题。
        let asset: AVURLAsset
        if let rewritten = SecureHLSLoader.rewriteForPlayer(url.absoluteString),
           rewritten.scheme == SecureHLSLoader.schemeHTTPS
                || rewritten.scheme == SecureHLSLoader.schemeHTTP {
            SecureHLSLoader.shared.setHeaders(referer: {
                guard let scheme = url.scheme, let host = url.host else { return "" }
                return scheme + "://" + host + "/"
            }())
            asset = AVURLAsset(url: rewritten)
            asset.resourceLoader.setDelegate(SecureHLSLoader.shared, queue: .global(qos: .userInitiated))
        } else {
            asset = AVURLAsset(url: url)
        }

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        controller.player = player
        controller.title = title
        controller.allowsPictureInPicturePlayback = true
        controller.videoGravity = .resizeAspect

        let onProgress = context.coordinator.onProgress
        context.coordinator.player = player
        context.coordinator.timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 1),
            queue: .main
        ) { [weak player] time in
            guard let item = player?.currentItem else { return }
            let duration = item.duration
            guard duration.isValid, duration.seconds > 0 else { return }
            let value = min(max(time.seconds / duration.seconds, 0), 1)
            onProgress(value)
        }

        player.play()
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController,
                                          coordinator: Coordinator) {
        if let observer = coordinator.timeObserver, let player = coordinator.player {
            player.removeTimeObserver(observer)
        }
        coordinator.player?.pause()
        coordinator.player = nil
        uiViewController.player = nil
    }

    final class Coordinator {
        let onProgress: (Double) -> Void
        var timeObserver: Any?
        weak var player: AVPlayer?

        init(onProgress: @escaping (Double) -> Void) {
            self.onProgress = onProgress
        }
    }
}
