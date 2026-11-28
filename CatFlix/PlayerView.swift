import SwiftUI
import AVKit

// 系统播放器：mp4 / m3u8 等原生格式，支持画中画与系统控制。
struct PlayerView: UIViewControllerRepresentable {
    let url: URL
    let title: String
    let onProgress: (Double) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onProgress: onProgress)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        let player = AVPlayer(url: url)
        controller.player = player
        controller.title = title
        controller.allowsPictureInPicturePlayback = true
        controller.videoGravity = .resizeAspect

        let onProgress = context.coordinator.onProgress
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
        if let observer = coordinator.timeObserver, let player = uiViewController.player {
            player.removeTimeObserver(observer)
        }
        uiViewController.player?.pause()
    }

    final class Coordinator {
        let onProgress: (Double) -> Void
        var timeObserver: Any?

        init(onProgress: @escaping (Double) -> Void) {
            self.onProgress = onProgress
        }
    }
}
