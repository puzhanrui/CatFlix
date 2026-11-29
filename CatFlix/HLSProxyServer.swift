import Foundation
import Network

/// HLS 分片 / AES KEY 的本地 loopback HTTP 反向代理（Network.framework，iOS 12+）。
///
/// 为什么不用 v17 的 302 重定向（QA P1-1）：
/// - 302 会把 https 分片交回系统 HLS 栈，绕开 Net.session 的 trust-all；
///   项目自建 trust-all 的根因是 iOS 15.3 根证书库不信任 2026 年新证书链，
///   因此 302 很可能把 -12881 换成 TLS 失败黑屏。
/// - 让分片继续留在自定义 scheme 会命中 CoreMediaErrorDomain -12881
///   "custom url not redirect"：Apple 只允许 m3u8 走自定义 scheme，
///   分片必须由 HLS 栈直接拉取（Apple 开发者论坛 thread/113063）。
/// - 本方案把分片 / KEY URI 改写成标准 http://127.0.0.1:<随机端口>/__proxy__?u=<真实URL>，
///   系统 HLS 栈按普通 http 请求（不触发 -12881、无 TLS），本地 server 再用
///   trust-all 的 Net.session 请求真实地址并显式注入完整 header。
///   同构方案已被 HLSCachingReverseProxyServer 等社区项目验证。
final class HLSProxyServer {

    static let shared = HLSProxyServer()

    private static let proxyPath = "/__proxy__"
    private static let urlParameter = "u"

    private let queue = DispatchQueue(label: "catflix.hls.proxy", qos: .userInitiated)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var startAttempted = false

    /// 代理是否已就绪。未就绪时调用方必须降级为真实地址直连。
    var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return boundPort > 0
    }

    /// 真实地址 → 本地 http 代理地址；代理不可用时返回 nil（由调用方降级）。
    func proxyURL(for real: URL) -> URL? {
        stateLock.lock()
        let port = boundPort
        stateLock.unlock()
        guard port > 0, var components = URLComponents(string: "http://127.0.0.1:\(port)") else {
            return nil
        }
        components.path = Self.proxyPath
        components.queryItems = [URLQueryItem(name: Self.urlParameter, value: real.absoluteString)]
        return components.url
    }

    /// 同步启动（最多等 1 秒）：m3u8 重写发生在 URLSession 回调线程，
    /// 必须等端口就绪后才生成分片地址，否则会整表降级为直连。
    func startIfNeeded() {
        stateLock.lock()
        if startAttempted || boundPort > 0 {
            stateLock.unlock()
            return
        }
        startAttempted = true
        stateLock.unlock()

        guard let port = NWEndpoint.Port(rawValue: 0) else { return }
        let parameters = NWParameters.tcp
        // 只通过 parameters 指定 loopback + 端口 0（系统分配），
        // 不再向 init(using:on:) 重复传端口，避免双重 endpoint 未定义行为。
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            stateLock.lock()
            startAttempted = false
            stateLock.unlock()
            AppLogger.shared.log(.warn, "HLS 本地代理启动失败：\(error.localizedDescription)",
                                 screen: "播放器", operation: "proxyStart")
            return
        }

        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self = self else {
                ready.signal()
                return
            }
            switch state {
            case .ready:
                let actualPort = UInt16(listener.port?.rawValue ?? 0)
                self.stateLock.lock()
                self.boundPort = actualPort
                self.stateLock.unlock()
                AppLogger.shared.log(.info, "HLS 本地代理就绪：127.0.0.1:\(actualPort)",
                                     screen: "播放器", operation: "proxyStart")
                ready.signal()
            case .failed, .cancelled:
                self.stateLock.lock()
                self.boundPort = 0
                self.startAttempted = false
                if self.listener === listener { self.listener = nil }
                self.stateLock.unlock()
                listener.cancel()
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        if ready.wait(timeout: .now() + 1.0) == .timedOut {
            stateLock.lock()
            if boundPort == 0 { startAttempted = false }
            stateLock.unlock()
        }
        stateLock.lock()
        self.listener = listener
        stateLock.unlock()
    }

    // MARK: - HTTP/1.1 最小子集（GET + Content-Length + Connection: close）

    private func handle(_ connection: NWConnection) {
        let fetch = FetchBox()
        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                fetch.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data(), fetch: fetch)
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data, fetch: FetchBox) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
            [weak self] content, _, isComplete, error in
            guard let self = self else {
                connection.cancel()
                return
            }
            var data = buffer
            if let chunk = content, !chunk.isEmpty { data.append(chunk) }
            guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.receiveRequest(connection, buffer: data, fetch: fetch)
                }
                return
            }
            let headerData = data.subdata(in: data.startIndex..<headerEnd.lowerBound)
            self.process(headerData, on: connection, fetch: fetch)
        }
    }

    private func process(_ headerData: Data, on connection: NWConnection, fetch: FetchBox) {
        guard let text = String(data: headerData, encoding: .utf8) else {
            respond(connection, status: 400, body: Data("bad request".utf8))
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2, String(parts[0]) == "GET" else {
            respond(connection, status: 405, body: Data("method not allowed".utf8))
            return
        }
        let target = String(parts[1])
        guard let components = URLComponents(string: target),
              components.path == Self.proxyPath,
              let encoded = components.queryItems?.first(where: { $0.name == Self.urlParameter })?.value,
              let real = URL(string: encoded),
              let scheme = real.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            respond(connection, status: 404, body: Data("not found".utf8))
            return
        }

        // header 显式注入：不依赖 AVURLAssetHTTPHeaderFieldsKey 对 HLS 子请求的透传（QA P2-1）。
        var request = SecureHLSLoader.shared.proxyRequest(for: real)
        if let range = Self.headerValue(lines, name: "Range"), !range.isEmpty {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        let task = Net.session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                AppLogger.shared.log(.warn, "HLS 代理取流失败：\(error.localizedDescription)",
                                     screen: "播放器", operation: "proxyFetch")
                self.respond(connection, status: 502, body: Data(error.localizedDescription.utf8))
                return
            }
            guard let data = data else {
                self.respond(connection, status: 502, body: Data("empty upstream".utf8))
                return
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 200
            guard (200..<400).contains(status) else {
                self.respond(connection, status: 502, body: Data("upstream \(status)".utf8))
                return
            }

            let mime = (http?.allHeaderFields["Content-Type"] as? String) ?? ""
            let isPlaylist = mime.lowercased().contains("mpegurl")
                || String(data: data.prefix(512), encoding: .utf8)?.contains("#EXTM3U") == true
            // 嵌套 m3u8 也要改写，否则其中 https 分片仍会走系统旧证书栈。
            let payload = isPlaylist
                ? SecureHLSLoader.shared.rewrittenPlaylist(data, base: http?.url ?? real)
                : data
            var headers: [String: String] = [
                "Content-Type": isPlaylist
                    ? "application/vnd.apple.mpegurl"
                    : (mime.isEmpty ? "application/octet-stream" : mime),
                "Cache-Control": "no-store"
            ]
            if let contentRange = http?.allHeaderFields["Content-Range"] as? String {
                headers["Content-Range"] = contentRange
            }
            if let acceptRanges = http?.allHeaderFields["Accept-Ranges"] as? String {
                headers["Accept-Ranges"] = acceptRanges
            }
            self.respond(connection, status: status, headers: headers, body: payload)
        }
        fetch.set(task)
        task.resume()
    }

    private func respond(_ connection: NWConnection,
                         status: Int,
                         headers: [String: String] = [:],
                         body: Data = Data()) {
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\n"
        for (key, value) in headers {
            head += "\(key): \(value)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func reasonPhrase(_ status: Int) -> String {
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

    private static func headerValue(_ lines: [String], name: String) -> String? {
        let target = name.lowercased()
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  String(parts[0]).trimmingCharacters(in: .whitespaces).lowercased() == target else {
                continue
            }
            return String(parts[1]).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// 连接取消时终止未完成的取流任务，避免无谓占用。
    private final class FetchBox {
        private let lock = NSLock()
        private var task: URLSessionDataTask?

        func set(_ task: URLSessionDataTask) {
            lock.lock()
            self.task = task
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            let current = task
            task = nil
            lock.unlock()
            current?.cancel()
        }
    }
}
