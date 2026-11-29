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
// 方案（v17 返工）：主列表继续用自定义 scheme 交给 AVAssetResourceLoaderDelegate，
//   内部用 trust-all 的 Net.session 抓取并改写内容；列表里的分片 / AES KEY /
//   嵌套 m3u8 则改写成 http://127.0.0.1:<port>/__proxy__?u=<真实地址>，
//   由 HLSProxyServer 用同一 trust-all 会话取字节并显式注入 header。
//   分片使用标准 http scheme：系统 HLS 栈可直接请求（不会 -12881），
//   同时不绕开 trust-all（不会因 iOS 15.3 旧根证书库而 TLS 失败）。
//   代理未启动时降级为真实地址直连，并记录日志。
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

    /// 把任意绝对地址（http/https）改写成标准 http 的本地代理地址。
    /// 分片 / KEY 不能再用自定义 scheme（CoreMedia -12881）；也不能 302 回
    /// 真实 https（会绕过 trust-all）。代理不可用时降级为真实地址直连。
    private static func proxyAddress(_ absolute: String) -> String {
        guard let url = URL(string: absolute),
              let proxied = HLSProxyServer.shared.proxyURL(for: url) else {
            return absolute
        }
        return proxied.absoluteString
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

    /// 供本地代理使用：完整 header 快照（与 v12 主列表透传语义一致，显式注入分片 / KEY）。
    func proxyRequest(for url: URL) -> URLRequest {
        request(for: url)
    }

    /// 供本地代理使用：嵌套 m3u8 里的子资源也要改写成代理地址。
    func rewrittenPlaylist(_ data: Data, base: URL) -> Data {
        guard var text = String(data: data, encoding: .utf8) else { return data }
        text = rewritePlaylist(text, base: base)
        return Data(text.utf8)
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let requestURL = loadingRequest.request.url,
              let real = realURL(from: requestURL) else { return false }

        // 自定义 scheme 只承载主列表；分片 / KEY 已在列表改写为本地 http 代理地址。
        let task = session.dataTask(with: request(for: real)) { data, response, error in
            if let error = error {
                loadingRequest.finishLoading(with: error)
                return
            }
            guard let data = data else {
                loadingRequest.finishLoading(with: URLError(.zeroByteResource))
                return
            }
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                AppLogger.shared.log(.warn, "HLS 资源 HTTP \(http.statusCode)：\(real.lastPathComponent)",
                                     screen: "播放器", operation: "resourceLoader")
                loadingRequest.finishLoading(with: URLError(.badServerResponse))
                return
            }

            let mime = (response as? HTTPURLResponse)?.allHeaderFields["Content-Type"] as? String ?? ""
            let isPlaylist = mime.lowercased().contains("mpegurl")
                || String(data: data.prefix(512), encoding: .utf8)?.contains("#EXTM3U") == true

            var payload = data
            let contentType: String
            if isPlaylist, var text = String(data: data, encoding: .utf8) {
                text = self.rewritePlaylist(text, base: real)
                payload = Data(text.utf8)
                contentType = "application/vnd.apple.mpegurl"
            } else {
                // 兜底：极端情况下自定义 scheme 指向非列表资源，按原始 MIME 回填。
                contentType = mime.isEmpty ? "application/octet-stream" : mime
            }

            if let info = loadingRequest.contentInformationRequest {
                info.isByteRangeAccessSupported = true
                info.contentType = contentType
                info.contentLength = Int64(payload.count)
            }
            if let dataRequest = loadingRequest.dataRequest {
                // 播放列表整段回填；range 请求按 offset/length 精确响应。
                let offset = Int(dataRequest.requestedOffset)
                let requested = Int(dataRequest.requestedLength)
                let start = max(0, min(offset, payload.count))
                let end: Int
                if requested > 0, requested < Int.max - start {
                    end = min(payload.count, start + requested)
                } else {
                    end = payload.count
                }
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
        HLSProxyServer.shared.startIfNeeded()
        if !HLSProxyServer.shared.isReady {
            AppLogger.shared.log(.warn, "HLS 本地代理不可用，分片降级为真实地址直连",
                                 screen: "播放器", operation: "rewritePlaylist")
        }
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

    /// 相对路径按 base 拼成绝对，再把 http(s) 改写成标准 http 的本地代理地址。
    private func absoluteAndEncode(_ raw: String, base: URL) -> String {
        guard let url = URL(string: raw, relativeTo: base) else { return raw }
        let absolute = url.absoluteURL.absoluteString
        if absolute.hasPrefix("https://") || absolute.hasPrefix("http://") {
            return SecureHLSLoader.proxyAddress(absolute)
        }
        return raw
    }
}
