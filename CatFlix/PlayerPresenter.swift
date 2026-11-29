import UIKit
import AVKit
import AVFoundation

// 播放器呈现器（UIKit 直接 present）。
//
// 为什么不用 SwiftUI 的 fullScreenCover：
//   iOS 15 上在详情页把 fullScreenCover 的 item 从 .detail 换成 .player，
//   会在同一 presentation 内替换内容，触发
//   "Attempt to present ... while a presentation is in progress"
//   （objc_exception_throw → _presentViewController），表现为点播放闪退。
//
// 本类还处理两个稳定性问题：
//   1) 转场冲突：如果顶层控制器正在 present/dismiss/转场动画中，延后重试，
//      绝不在动画期间叠加 present（这正是之前崩溃日志里的根因）。
//   2) 播放失败回退：先直连播放（带 UA/Referer 头）；失败时自动改用
//      SecureHLSLoader（trust-all 代理）重试一次，解决旧系统证书链问题。
enum PlayerPresenter {

    private static var current: PlayerSession?

    /// 明确禁止注入的私有 / 危险键（避免 AVURLAsset 私有 key 对异常值敏感）。
    /// 采用「排除法」而非严格白名单：猫源 /play 可能返回自定义 CDN 验证头，
    /// 一律保留合法键名，避免过滤掉防盗链必需头而重新引入 403（v12 核心修复）。
    fileprivate static let blockedHeaderKeys: Set<String> = [
        "avurlassethttpheaderfieldskey", "content-length", "host", "connection",
        "transfer-encoding", "proxy-authorization"
    ]

    /// 合法 HTTP header 键名：非空、ASCII token（RFC 7230），不含空格/冒号/控制字符。
    fileprivate static func isValidHeaderKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        let allowed = "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        return key.utf8.allSatisfy { byte in allowed.utf8.contains(byte) }
    }

    static func present(url: URL,
                        title: String,
                        headers: [String: String] = [:],
                        onProgress: @escaping (Double) -> Void,
                        onClose: @escaping () -> Void) {
        AppLogger.shared.log(.info, "present 请求：\(title)，header 数=\(headers.count)",
                             screen: "播放器", operation: "present")
        WatchdogSnapshot.shared.mark(.playerPresent, operation: "播放器 present：\(title)")
        DispatchQueue.main.async {
            // 已有播放器时先关掉，避免叠加 present
            if let existing = current {
                existing.controller.dismiss(animated: false)
                current = nil
            }
            presentWhenReady(attempt: 0, url: url, title: title, headers: headers,
                             onProgress: onProgress, onClose: onClose)
        }
    }

    private static func presentWhenReady(attempt: Int,
                                         url: URL,
                                         title: String,
                                         headers: [String: String],
                                         onProgress: @escaping (Double) -> Void,
                                         onClose: @escaping () -> Void) {
        guard attempt < 10 else {
            onClose()
            return
        }
        guard let top = topViewController() else {
            onClose()
            return
        }

        // 正在转场 / 正在 present 时不要抢着 present，等动画结束再试
        let busy = top.transitionCoordinator != nil
            || top.isBeingPresented
            || top.isBeingDismissed
            || (top.presentedViewController != nil && top.presentedViewController?.isBeingDismissed == true)

        if busy {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                presentWhenReady(attempt: attempt + 1, url: url, title: title,
                                 headers: headers,
                                 onProgress: onProgress, onClose: onClose)
            }
            return
        }

        let controller = PlayerViewController()
        let session = PlayerSession(url: url, controller: controller, headers: headers,
                                    onProgress: onProgress, onClose: onClose)
        controller.player = session.player
        controller.title = title
        controller.allowsPictureInPicturePlayback = true
        controller.videoGravity = .resizeAspect
        controller.onDisappear = { [weak session] in session?.finish() }
        current = session
        session.observeError()

        top.present(controller, animated: true) {
            session.player.play()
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
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    // 玩家控制器：覆写 viewDidDisappear 以便在关闭时清理。
    final class PlayerViewController: AVPlayerViewController {
        var onDisappear: (() -> Void)?
        private var hasDisappeared = false
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            guard !hasDisappeared else { return }
            hasDisappeared = true
            onDisappear?()
        }
    }

    // 单个播放会话：持有 player / observer，统一清理。
    final class PlayerSession {
        let player: AVPlayer
        let controller: PlayerViewController
        private let rawURL: URL
        // 猫源 /play 返回的防盗链头；为空时沿用原有 UA + origin Referer 兜底。
        private let headers: [String: String]
        private let onProgress: (Double) -> Void
        private let onClose: () -> Void
        private var timeObserver: Any?
        private var statusObservation: NSKeyValueObservation?
        private var finished = false
        private var usedProxy = true
        private var failObserver: NSObjectProtocol?

        private static let defaultUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 15_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.3 Mobile/15E148 Safari/604.1"

        init(url: URL,
             controller: PlayerViewController,
             headers: [String: String],
             onProgress: @escaping (Double) -> Void,
             onClose: @escaping () -> Void) {
            self.rawURL = url
            self.headers = headers
            self.controller = controller
            self.onProgress = onProgress
            self.onClose = onClose

            // 默认直接走 trust-all 代理。猫源 m3u8 常是 http 主列表 + https 分片，
            // 直连会让分片走系统栈触发 iOS 15.3 证书链失败（黑屏），所以先代理。
            SecureHLSLoader.shared.setHeaders(headers,
                                              fallbackReferer: Self.referer(for: url, headers: headers))
            self.player = AVPlayer(playerItem: AVPlayerItem(asset: Self.makeAsset(url, proxy: true, headers: headers)))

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

        /// Referer 优先取猫源返回的 header（大小写不敏感），缺失才从 URL origin 兜底。
        /// 绝不能总是用播放 URL 的 origin：CDN 校验的是源站 Referer（如 libvio.io）。
        private static func referer(for url: URL, headers: [String: String] = [:]) -> String {
            if let value = headerValue(headers, forKey: "Referer"), !value.isEmpty {
                return value
            }
            guard let scheme = url.scheme, let host = url.host else { return "" }
            var port = ""
            if let p = url.port { port = ":\(p)" }
            return "\(scheme)://\(host)\(port)/"
        }

        /// header 键大小写不敏感查找（Referer / referer / REFERER 均可）。
        private static func headerValue(_ headers: [String: String], forKey key: String) -> String? {
            if let direct = headers[key] { return direct }
            let target = key.lowercased()
            for (name, value) in headers where name.lowercased() == target { return value }
            return nil
        }

        func observeError() {
            statusObservation = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
                guard let self = self, item.status == .failed else { return }
                AppLogger.shared.log(.warn, "播放失败：\(item.error?.localizedDescription ?? "unknown")，尝试直连回退",
                                     screen: "播放器", operation: "observeError")
                self.retryFallback()
            }
            failObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: player.currentItem,
                queue: .main
            ) { [weak self] _ in
                self?.retryFallback()
            }
        }

        // 代理也失败时，最后直连试一次（有些源不需要代理、且直连更省事）。
        private func retryFallback() {
            guard usedProxy else { return }
            usedProxy = false
            AppLogger.shared.log(.info, "直连回退：\(rawURL.absoluteString)，header 数=\(headers.count)",
                                 screen: "播放器", operation: "retryFallback")
            // 旧 item 上的 KVO / 通知必须失效并重新绑定，否则直连回退再次失败时无人感知。
            statusObservation?.invalidate()
            statusObservation = nil
            if let token = failObserver {
                NotificationCenter.default.removeObserver(token)
                failObserver = nil
            }
            let direct = Self.makeAsset(rawURL, proxy: false, headers: headers)
            player.replaceCurrentItem(with: AVPlayerItem(asset: direct))
            observeError()
            player.play()
        }

        /// 直连分支用猫源返回的完整 header（含 Referer/Cookie），缺失项才用默认值兜底。
        /// 代理分支沿用同一份过滤结果；分片 / KEY 的 header 由 HLSProxyServer
        /// 通过 SecureHLSLoader.proxyRequest(for:) 显式注入，不依赖私有 key 透传。
        private static func makeAsset(_ url: URL, proxy: Bool, headers: [String: String]) -> AVURLAsset {
            // S6：过滤非法键名与私有键，保留全部合法 CDN 头（Referer/Cookie/自定义验证头）。
            let finalHeaders = filteredHeaders(url, headers)
            if proxy,
               let rewritten = SecureHLSLoader.rewriteForPlayer(url.absoluteString),
               rewritten.scheme == SecureHLSLoader.schemeHTTPS
                    || rewritten.scheme == SecureHLSLoader.schemeHTTP {
                let asset = AVURLAsset(url: rewritten,
                                       options: ["AVURLAssetHTTPHeaderFieldsKey": finalHeaders])
                asset.resourceLoader.setDelegate(SecureHLSLoader.shared,
                                                 queue: .global(qos: .userInitiated))
                return asset
            }
            return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": finalHeaders])
        }

        /// 过滤非法键名 / 私有键，并用 UA、Referer 兜底。header 内容与原 v12 行为一致。
        private static func filteredHeaders(_ url: URL, _ headers: [String: String]) -> [String: String] {
            var result = headers.filter {
                PlayerPresenter.isValidHeaderKey($0.key)
                    && !PlayerPresenter.blockedHeaderKeys.contains($0.key.lowercased())
            }
            if Self.headerValue(result, forKey: "User-Agent") == nil {
                result["User-Agent"] = Self.defaultUserAgent
            }
            if Self.headerValue(result, forKey: "Referer") == nil {
                result["Referer"] = Self.referer(for: url, headers: headers)
            }
            return result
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
            if let token = failObserver { NotificationCenter.default.removeObserver(token) }
            failObserver = nil
            player.pause()
            onClose()
        }
    }
}
