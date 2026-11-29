import Foundation
import AVFoundation

// 安全 HLS 加载器 —— 借鉴 TVBox-tvs 的「本地代理 + 请求头转发 + m3u8 过滤」。
//
// 为什么必须有它：
//   猫源 play 返回的 m3u8 主列表常是 http://（如 49.233.180.127:880），
//   但里面的分片是 https:// 且来自另一个域名（如 v.lzcdn27.com）。
//   AVPlayer 会用系统网络栈去请求这些分片；iOS 15.3 根证书库太旧，
//   不信任 2026 年签发的证书链 → TLS 失败 → 黑屏 / --:--。
//   同时硬编码的 Referer（douban.com）会被防盗链拒绝。
//
// 方案：把媒体 URL 改写成自定义 scheme，交给 AVAssetResourceLoaderDelegate
//   拦截，内部用 trust-all 的 Net.session 请求真实地址，把 m3u8 里的
//   http(s) 分片 / AES key / fMP4 init 全部改写成同样的 scheme，
//   于是主列表、key、分片三类请求都带正确 Referer/UA 且绕过旧证书问题。
final class SecureHLSLoader: NSObject, AVAssetResourceLoaderDelegate {

    static let shared = SecureHLSLoader()

    // 两个 scheme 分别记住原始协议，还原时不能一律当 https。
    static let schemeHTTPS = "smartplay"       // → https
    static let schemeHTTP = "smartplayhttp"    // → http

    private let session = Net.session
    private let fetchQueue = DispatchQueue(label: "catflix.hls.fetch", attributes: .concurrent)

    // 当前播放会话的完整请求头（猫源 /play 返回的 Referer/Cookie/UA 等）。
    // 缺失 Referer 时才回退到主 URL 的 origin；绝不硬编码 douban.com（会 403）。
    private static let defaultUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 15_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.3 Mobile/15E148 Safari/604.1"
    private let stateLock = NSLock()
    private var ua = SecureHLSLoader.defaultUA
    private var referer = ""
    private var extraHeaders: [String: String] = [:]

    /// 新入口：接收猫源返回的完整 header 字典，代理转发 m3u8 / 分片 / KEY 时原样注入。
    /// Referer / User-Agent 大小写不敏感查找；缺失时用兜底 Referer 与默认 UA。
    func setHeaders(_ headers: [String: String], fallbackReferer: String = "") {
        stateLock.lock()
        defer { stateLock.unlock() }
        extraHeaders = headers
        referer = Self.value(headers, forKey: "Referer") ?? fallbackReferer
        ua = Self.value(headers, forKey: "User-Agent") ?? SecureHLSLoader.defaultUA
        AppLogger.shared.log(.info, "HLS 代理更新 header：\(headers.count) 项",
                             screen: "播放器", operation: "setHeaders")
    }

    /// 旧入口保留：PlayerView 等历史回放路径仍使用单一 referer，避免破坏编译与行为。
    func setHeaders(referer: String, userAgent: String? = nil) {
        stateLock.lock()
        defer { stateLock.unlock() }
        extraHeaders = [:]
        self.referer = referer
        if let ua = userAgent, !ua.isEmpty { self.ua = ua }
    }

    /// header 键大小写不敏感查找（Referer / referer / REFERER 均可）。
    private static func value(_ headers: [String: String], forKey key: String) -> String? {
        if let direct = headers[key] { return direct }
        let target = key.lowercased()
        for (name, val) in headers where name.lowercased() == target { return val }
        return nil
    }

    // MARK: - scheme 改写

    /// 把真实 http(s) 地址改写成自定义 scheme（全链路都要走代理）。
    static func rewriteForPlayer(_ urlString: String) -> URL? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return URL(string: urlString)
        }
        if scheme == "https" {
            components.scheme = schemeHTTPS
            return components.url
        }
        if scheme == "http" {
            components.scheme = schemeHTTP
            return components.url
        }
        return url
    }

    /// 把任意绝对地址（http/https）编码成代理 scheme，供 m3u8 内容里的分片/key 使用。
    private static func encodeForProxy(_ absolute: String) -> String {
        if absolute.hasPrefix("https://") {
            return schemeHTTPS + "://" + String(absolute.dropFirst("https://".count))
        }
        if absolute.hasPrefix("http://") {
            return schemeHTTP + "://" + String(absolute.dropFirst("http://".count))
        }
        return absolute
    }

    private func realURL(from url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch scheme {
        case SecureHLSLoader.schemeHTTPS: components.scheme = "https"
        case SecureHLSLoader.schemeHTTP:  components.scheme = "http"
        default: return nil
        }
        return components.url
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let requestURL = loadingRequest.request.url,
              let real = realURL(from: requestURL) else { return false }

        let task = session.dataTask(with: request(for: real)) { data, response, error in
            if let error = error {
                loadingRequest.finishLoading(with: error)
                return
            }
            guard let data = data else {
                loadingRequest.finishLoading(with: URLError(.zeroByteResource))
                return
            }

            let mime = (response as? HTTPURLResponse)?.allHeaderFields["Content-Type"] as? String ?? ""
            let isPlaylist = mime.lowercased().contains("mpegurl")
                || String(data: data.prefix(512), encoding: .utf8)?.contains("#EXTM3U") == true

            var payload = data
            var contentType = mime.isEmpty ? "application/octet-stream" : mime

            if isPlaylist, var text = String(data: data, encoding: .utf8) {
                text = self.rewritePlaylist(text, base: real)
                payload = Data(text.utf8)
                contentType = "application/vnd.apple.mpegurl"
            } else if real.pathExtension.lowercased() == "ts" {
                contentType = "video/mp2t"
            }

            if let info = loadingRequest.contentInformationRequest {
                info.isByteRangeAccessSupported = true
                info.contentType = contentType
                info.contentLength = Int64(payload.count)
            }
            if let dataRequest = loadingRequest.dataRequest {
                // HLS 的分片/key 通常整段请求；按请求的 offset/length 精确回填，
                // 兼容个别播放器带 range 的情况。
                let offset = Int(dataRequest.requestedOffset)
                let requested = Int(dataRequest.requestedLength)
                let start = max(0, min(offset, payload.count))
                let end = requested > 0 ? min(payload.count, start + requested) : payload.count
                if start < end {
                    dataRequest.respond(with: payload.subdata(in: start..<end))
                } else {
                    dataRequest.respond(with: Data())
                }
            }
            loadingRequest.finishLoading()
        }
        task.resume()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {}

    // MARK: - 请求头

    private func request(for url: URL) -> URLRequest {
        // S7：锁内取状态快照，避免与并发 setHeaders 竞态（不破坏 header 透传内容）。
        stateLock.lock()
        let headersSnapshot = extraHeaders
        let uaSnapshot = ua
        let refererSnapshot = referer
        stateLock.unlock()

        var req = URLRequest(url: url)
        // 猫源 header 原样注入：Referer / Cookie / User-Agent / Accept 等全部透传。
        for (key, val) in headersSnapshot {
            req.setValue(val, forHTTPHeaderField: key)
        }
        // 保底：猫源未提供时沿用默认 UA / origin Referer，行为与旧版一致。
        if Self.value(headersSnapshot, forKey: "User-Agent") == nil {
            req.setValue(uaSnapshot, forHTTPHeaderField: "User-Agent")
        }
        if !refererSnapshot.isEmpty, Self.value(headersSnapshot, forKey: "Referer") == nil {
            req.setValue(refererSnapshot, forHTTPHeaderField: "Referer")
        }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return req
    }

    // MARK: - m3u8 内容重写

    private func rewritePlaylist(_ text: String, base: URL) -> String {
        var out: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#EXT-X-KEY") || trimmed.hasPrefix("#EXT-X-MAP") {
                line = rewriteURIAttribute(line, base: base)
            } else if !trimmed.hasPrefix("#") && !trimmed.isEmpty {
                line = rewriteMediaURL(trimmed, base: base)
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    /// 改写 #EXT-X-KEY / #EXT-X-MAP 里的 URI="..."
    private func rewriteURIAttribute(_ line: String, base: URL) -> String {
        guard let range = line.range(of: "URI=\"") else { return line }
        let start = range.upperBound
        guard let end = line[start...].range(of: "\"") else { return line }
        let uri = String(line[start..<end.lowerBound])
        let encoded = absoluteAndEncode(uri, base: base)
        var result = line
        result.replaceSubrange(start..<end.lowerBound, with: encoded)
        return result
    }

    private func rewriteMediaURL(_ raw: String, base: URL) -> String {
        absoluteAndEncode(raw, base: base)
    }

    /// 相对路径按 base 拼成绝对，再把 http(s) 编码成代理 scheme。
    private func absoluteAndEncode(_ raw: String, base: URL) -> String {
        guard let url = URL(string: raw, relativeTo: base) else { return raw }
        let absolute = url.absoluteString
        if absolute.hasPrefix("https://") || absolute.hasPrefix("http://") {
            return SecureHLSLoader.encodeForProxy(absolute)
        }
        return raw
    }
}
