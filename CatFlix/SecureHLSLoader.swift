import Foundation
import AVFoundation

// 安全 HLS 加载器：让 AVPlayer 在 iOS 15.3 上能播放「新证书链」的猫源。
//
// 问题：AVPlayer 播放 m3u8 时，会自己用系统网络栈去请求
//   - 主播放列表（.m3u8）
//   - AES-128 解密 key（相对路径，如 enc.key）
//   - 视频分片（.ts，通常在不同域名、不同端口）
// 这些请求绕过了 App 里的 trust-all URLSession。iOS 15.3 根证书库很旧，
// 不信任这些 2026 年新签发的证书链，导致 TLS 握手失败 → 黑屏、--:--、闪退。
//
// 方案：把媒体 URL 的 scheme 改写成自定义 scheme（smartplay://），
// 交给 AVAssetResourceLoaderDelegate 拦截，内部用 Net.session（trust-all）
// 请求真实的 https 地址，再把数据回填给 AVPlayer。这样 m3u8 / key / ts
// 三类请求全部走信任代理，老系统也能播放。
final class SecureHLSLoader: NSObject, AVAssetResourceLoaderDelegate {

    static let shared = SecureHLSLoader()
    static let scheme = "smartplay"

    private let session = Net.session

    // 把真实 http(s) 地址改写成自定义 scheme 地址，交给 AVURLAsset 加载
    static func rewriteForPlayer(_ urlString: String) -> URL? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return URL(string: urlString)
        }
        // 记录原始 scheme 到 host 中以便还原：smartplay://https-example-com/...
        // 更稳妥的做法是用 query 传递，但分片 key 相对路径会丢失 query，
        // 因此这里统一按 https 处理（猫源几乎全是 https）；http 源直接放行。
        if scheme == "http" {
            // http 源不需要证书信任，直接交给 AVPlayer
            return url
        }
        // 关键：改写成自定义 scheme，AVPlayer 才会把请求交给
        // AVAssetResourceLoaderDelegate（本类）用 trust-all 会话代理。
        components.scheme = SecureHLSLoader.scheme
        return components.url
    }

    // 把自定义 scheme 还原成真实 https
    private func realURL(from url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == SecureHLSLoader.scheme,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = "https"
        return components.url
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let requestURL = loadingRequest.request.url,
              let real = realURL(from: requestURL) else {
            return false
        }

        let task = session.dataTask(with: real) { data, response, error in
            if let error = error {
                loadingRequest.finishLoading(with: error)
                return
            }
            guard let data = data else {
                loadingRequest.finishLoading(with: URLError(.zeroByteResource))
                return
            }

            let mime = (response as? HTTPURLResponse)?.allHeaderFields["Content-Type"] as? String ?? ""
            let isPlaylist = mime.lowercased().contains("mpegurl") ||
                String(data: data.prefix(256), encoding: .utf8)?.contains("#EXTM3U") == true

            // 关键：HLS 播放列表里的分片 / key 多是绝对 https URL（且在别的域名/端口）。
            // 若原样回填，AVPlayer 会用系统栈直连这些 https 地址，绕过本代理再次 SSL 失败。
            // 这里把列表里的绝对 https 也改写成自定义 scheme，让分片和 key 同样走 trust-all 代理。
            var payload = data
            var contentType = mime.isEmpty ? "application/octet-stream" : mime
            if isPlaylist, var text = String(data: data, encoding: .utf8) {
                text = text.replacingOccurrences(of: "https://", with: "\(SecureHLSLoader.scheme)://")
                text = text.replacingOccurrences(of: "HTTPS://", with: "\(SecureHLSLoader.scheme)://")
                payload = Data(text.utf8)
                contentType = "application/vnd.apple.mpegurl"
            }

            if let info = loadingRequest.contentInformationRequest {
                info.isByteRangeAccessSupported = false
                info.contentType = contentType
                info.contentLength = Int64(payload.count)
            }

            if let dataRequest = loadingRequest.dataRequest {
                dataRequest.respond(with: payload)
            }
            loadingRequest.finishLoading()
        }
        task.resume()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        // 取消由系统回收任务，无需额外处理
    }
}
