import Foundation
import Flutter
import Network

// MARK: - trust-all 会话（移植 v63 Net.swift）

/// iOS 15.3 根证书库旧，系统栈连新证书链 TLS 失败；此处在 TLS 挑战阶段放行。
final class CatTrustAllDelegate: NSObject, URLSessionDelegate {
    static let shared = CatTrustAllDelegate()
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - HLS 本地代理（移植 v63 HLSProxyServer.swift）

/// 分片/AES KEY 改写成 http://127.0.0.1:<随机端口>/__proxy__?u=<真实URL>，
/// 本 server 用 trust-all 会话请求真实地址并显式注入 header。
/// 接受 200/206（mpv 的 Range: bytes=0- → 206），每响应 Connection: close（libcurl 不挂）。
final class CatHLSProxyServer {
    static let shared = CatHLSProxyServer()
    private let proxyPath = "/__proxy__"
    private let urlParam = "u"
    private let queue = DispatchQueue(label: "catflix.hls.proxy", qos: .userInitiated)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var startAttempted = false
    private var headers: [String: String] = [:]

    var isReady: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return boundPort > 0
    }

    func setHeaders(_ headers: [String: String]) {
        stateLock.lock(); self.headers = headers; stateLock.unlock()
    }

    func proxyURL(for real: URL) -> URL? {
        stateLock.lock(); let port = boundPort; stateLock.unlock()
        guard port > 0, var c = URLComponents(string: "http://127.0.0.1:\(port)") else { return nil }
        c.path = proxyPath
        c.queryItems = [URLQueryItem(name: urlParam, value: real.absoluteString)]
        return c.url
    }

    func startIfNeeded() {
        stateLock.lock()
        if startAttempted || boundPort > 0 { stateLock.unlock(); return }
        startAttempted = true
        stateLock.unlock()
        guard let port = NWEndpoint.Port(rawValue: 0) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        guard let listener = try? NWListener(using: params) else {
            stateLock.lock(); startAttempted = false; stateLock.unlock(); return
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self = self else { ready.signal(); return }
            switch state {
            case .ready:
                self.stateLock.lock()
                self.boundPort = UInt16(listener.port?.rawValue ?? 0)
                self.stateLock.unlock()
                ready.signal()
            case .failed, .cancelled:
                self.stateLock.lock()
                self.boundPort = 0; self.startAttempted = false
                self.stateLock.unlock()
                listener.cancel(); ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 1.0)
        stateLock.lock(); self.listener = listener; stateLock.unlock()
    }

    private func handle(_ connection: NWConnection) {
        connection.stateUpdateHandler = { state in
            // Xcode 16+/Swift 6：failed 是带 NWError 关联值的 case，
            // 用 switch 模式匹配（可省略关联值），跨 SDK 兼容。
            switch state {
            case .cancelled, .failed:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] content, _, isComplete, error in
            guard let self = self else { connection.cancel(); return }
            var data = buffer
            if let chunk = content, !chunk.isEmpty { data.append(chunk) }
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil { connection.cancel() }
                else { self.receive(connection, buffer: data) }
                return
            }
            let headerData = data.subdata(in: data.startIndex..<end.lowerBound)
            self.process(headerData, on: connection)
        }
    }

    private func process(_ headerData: Data, on connection: NWConnection) {
        guard let text = String(data: headerData, encoding: .utf8) else {
            respond(connection, status: 400, body: Data("bad request".utf8)); return
        }
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2, String(parts[0]) == "GET" else {
            respond(connection, status: 405, body: Data("method not allowed".utf8)); return
        }
        guard let c = URLComponents(string: String(parts[1])), c.path == proxyPath,
              let encoded = c.queryItems?.first(where: { $0.name == urlParam })?.value,
              let real = URL(string: encoded),
              ["http", "https"].contains(real.scheme?.lowercased() ?? "") else {
            respond(connection, status: 404, body: Data("not found".utf8)); return
        }
        var req = URLRequest(url: real)
        // R42：上游请求必须有上限。旧版无 timeout，慢 CDN/加密分片
        // 挂起时代理永远不回包，MPV/AVPlayer 只剩黑屏转圈。
        req.timeoutInterval = 15
        stateLock.lock(); let snapshot = headers; stateLock.unlock()
        for (k, v) in snapshot { req.setValue(v, forHTTPHeaderField: k) }
        // R42：蜘蛛没给 UA 时补 iPhone Safari UA（与 Dart 侧
        // DoubanService.userAgent 同串）。旧版落到 URLSession 默认
        // CFNetwork UA，部分 CDN 见非浏览器 UA 直接拒/挂。Referer
        // 不臆造：蜘蛛给了才透传，没给不编。
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 15_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.3 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        }
        if let range = Self.headerValue(lines, "Range") {
            req.setValue(Self.cappedOpenEndedRange(range), forHTTPHeaderField: "Range")
        }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        let session = URLSession(configuration: cfg, delegate: CatTrustAllDelegate.shared, delegateQueue: nil)
        let task = session.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error { self.respond(connection, status: 502, body: Data(error.localizedDescription.utf8)); return }
            guard let data = data else { self.respond(connection, status: 502, body: Data("empty".utf8)); return }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 200
            // 同时接受 200 与 206。
            guard (200..<400).contains(status) else { self.respond(connection, status: 502, body: Data("upstream \(status)".utf8)); return }
            let mime = (http?.allHeaderFields["Content-Type"] as? String) ?? ""
            let isPlaylist = mime.lowercased().contains("mpegurl")
                || String(data: data.prefix(512), encoding: .utf8)?.contains("#EXTM3U") == true
            let payload = isPlaylist ? Self.rewritePlaylist(data, base: http?.url ?? real, headers: snapshot) : data
            var outHeaders: [String: String] = [
                "Content-Type": isPlaylist ? "application/vnd.apple.mpegurl" : (mime.isEmpty ? "application/octet-stream" : mime),
                "Cache-Control": "no-store",
            ]
            if let cr = http?.allHeaderFields["Content-Range"] as? String { outHeaders["Content-Range"] = cr }
            if let ar = http?.allHeaderFields["Accept-Ranges"] as? String { outHeaders["Accept-Ranges"] = ar }
            self.respond(connection, status: status, headers: outHeaders, body: payload)
        }
        task.resume()
    }

    /// 改写嵌套 m3u8 / 分片 / AES KEY 为本地代理地址。
    static func rewritePlaylist(_ data: Data, base: URL, headers: [String: String]) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        shared.startIfNeeded()
        var out: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") && trimmed.contains("URI=") {
                // R42：KEY/MAP 之外，EXT-X-MEDIA（音轨/字幕 rendition）
                // 与 SESSION-KEY 也必须走代理，否则播放器直连取 key/
                // 音轨时无蜘蛛 headers、无 trust-all，iOS 15.3 易失败。
                line = rewriteURI(line, base: base)
            } else if !trimmed.hasPrefix("#") && !trimmed.isEmpty {
                line = absoluteAndEncode(trimmed, base: base)
            }
            out.append(line)
        }
        return Data(out.joined(separator: "\n").utf8)
    }

    private static func rewriteURI(_ line: String, base: URL) -> String {
        if let r = line.range(of: "URI=\"") ,
           let end = line[r.upperBound...].range(of: "\"") {
            let uri = String(line[r.upperBound..<end.lowerBound])
            var result = line
            result.replaceSubrange(r.upperBound..<end.lowerBound,
                                   with: absoluteAndEncode(uri, base: base))
            return result
        }
        // 兼容无引号 URI=...（到逗号或行尾为止）。
        guard let r = line.range(of: "URI=") else { return line }
        let tail = line[r.upperBound...]
        let end = tail.firstIndex(of: ",") ?? tail.endIndex
        let uri = String(tail[..<end]).trimmingCharacters(in: .whitespaces)
        guard !uri.isEmpty else { return line }
        var result = line
        result.replaceSubrange(r.upperBound..<end,
                               with: absoluteAndEncode(uri, base: base))
        return result
    }

    /// 网盘 mp4/mkv 常见 `Range: bytes=0-`：旧代理把整文件下载完
    /// 才回第一个字节。开区间请求先截到 8 MiB，播放器按
    /// Content-Range 继续发后续 Range；精确区间（HLS BYTERANGE）
    /// 原样透传，不改变其语义。
    private static func cappedOpenEndedRange(_ range: String) -> String {
        let value = range.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes=") else { return range }
        let spec = String(value.dropFirst("bytes=".count))
        guard !spec.contains(",") else { return range }
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1].isEmpty,
              let start = Int64(parts[0]), start >= 0 else { return range }
        let chunk: Int64 = 8 * 1024 * 1024
        return "bytes=\(start)-\(start + chunk - 1)"
    }

    private static func absoluteAndEncode(_ raw: String, base: URL) -> String {
        guard let url = URL(string: raw, relativeTo: base) else { return raw }
        let abs = url.absoluteURL.absoluteString
        guard abs.hasPrefix("http://") || abs.hasPrefix("https://"),
              let real = URL(string: abs), let proxied = shared.proxyURL(for: real) else { return raw }
        return proxied.absoluteString
    }

    private func respond(_ connection: NWConnection, status: Int,
                         headers: [String: String] = [:], body: Data = Data()) {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8); payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 502: return "Bad Gateway"
        default: return "OK"
        }
    }

    private static func headerValue(_ lines: [String], _ name: String) -> String? {
        let target = name.lowercased()
        for line in lines.dropFirst() {
            let p = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if p.count == 2 && String(p[0]).trimmingCharacters(in: .whitespaces).lowercased() == target {
                return String(p[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}

// MARK: - Flutter 插件入口

/// play channel：prepare() / setPlaybackHeaders() / openNativeFallback()。
final class CatHLSProxyPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "com.catflix.catflix/play",
                                           binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(CatHLSProxyPlugin(), channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        let headers = (args["headers"] as? [String: Any] ?? [:])
            .reduce(into: [String: String]()) { $0[$1.key] = String(describing: $1.value) }
        switch call.method {
        case "prepare":
            let url = args["url"] as? String ?? ""
            CatHLSProxyServer.shared.setHeaders(headers)
            CatHLSProxyServer.shared.startIfNeeded()
            var out: [String: Any] = ["url": url, "headers": headers, "proxied": false]
            if let real = URL(string: url),
               let proxied = CatHLSProxyServer.shared.proxyURL(for: real) {
                out["url"] = proxied.absoluteString
                out["proxied"] = true
            }
            result(out)
        case "setPlaybackHeaders":
            CatHLSProxyServer.shared.setHeaders(headers)
            result(true)
        case "openNativeFallback":
            // 阶段 A：原生 AVPlayer 回退入口占位（播放器实例由 player_page 侧管理）。
            // 当前返回 false 让上层展示原生模式提示；阶段 C 接入 SecureHLSLoader AVPlayer。
            result(false)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}
