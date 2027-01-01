import Foundation
import Flutter
import Network

// MARK: - 共享 URLSession 的 delegate（trust-all + 数据回调转发）

/// iOS 15.3 根证书库旧，系统栈连新证书链 TLS 失败；此处在 TLS 挑战阶段放行。
///
/// R44：全代理共用一个 URLSession（见 CatHLSProxyServer.session），
/// delegate 只做转发：TLS 挑战就地处理，response/data/complete 转交
/// server 按 taskIdentifier 路由到各自的 CatProxyContext。
/// URLSession 强引用 delegate，delegate 弱引用 server，不成环；
/// server 是进程级单例，session 随进程存活、不逐请求新建（旧版每请求
/// 新建 session 且从不 invalidate，连接池/线程逐请求泄漏）。
final class CatProxySessionDelegate: NSObject, URLSessionDataDelegate {
    weak var server: CatHLSProxyServer?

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

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        // 先把处理入队到代理串行队列，再放行数据，保证 response 一定
        // 先于后续 data 被处理（delegate 回调本身在 session 的串行
        // delegateQueue 上，入队顺序即回调顺序）。
        server?.handleResponse(task: dataTask, response: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        server?.handleData(task: dataTask, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        server?.handleComplete(task: task, error: error)
    }

    // 重定向：不实现 willPerformHTTPRedirection，系统默认跟随；
    // playlist 改写的 base 取 response.url（最终 URL），见 handleResponse。
}

// MARK: - 单请求上下文

/// 一个代理请求（一条 NWConnection ↔ 一个 URLSessionTask）的全部状态。
/// 所有字段只在代理串行队列上读写：NWConnection 的 receive/send 完成
/// 回调在该队列，URLSession delegate 回调经 handle* 转投该队列，
/// 因此上下文本身不需要锁；跨线程共享的只有 server 的
/// headers/会话映射/端口/eventSink，由 stateLock 保护。
private final class CatProxyContext {
    enum Mode {
        case undecided   // 可能是 playlist：只缓冲首块嗅探 #EXTM3U
        case streaming   // 媒体/错误体：响应头到即回、data 逐块转发
        case playlist    // 已确认 playlist：缓冲全文改写后一次回
        case headOnly    // HEAD：只回响应头
    }

    let connection: NWConnection
    let method: String
    let realURL: URL
    let token: String?
    let rangeStart: Int64        // 日志用：Range 起点，无 Range = -1
    let hasClientRange: Bool     // 含后缀区间（rangeStart=-1 但有 Range）
    let rangeOpenEndedFromZero: Bool  // R70：Range 恰为 bytes=0-（mpv 拉
    // playlist 的写法，从头开始的开放区间，语义等价于整取；这类请求
    // 仍可嗅探改写，其它区间保持流式透传，见 isPlaylistCandidate）
    let startedAt = Date()

    var task: URLSessionTask?
    var mode: Mode = .undecided
    var status = 0
    var finalURL: URL
    var upstreamHeaders: [String: String] = [:]  // 小写名 → 值
    var contentLength: Int64?                    // 上游 Content-Length
    var ttfbMs = -1                              // 上游响应头到达耗时
    var bytes: Int64 = 0                         // 上游 body 字节数
    var sniffBuffer = Data()                     // undecided 阶段的首块
    var playlistBuffer = Data()
    var headersSent = false
    var chunked = false                          // 下行是否 chunked 编码
    var pendingSendBytes = 0                     // NWConnection 未完成 send 积压
    var taskSuspended = false                    // 背压挂起中
    var upstreamDone = false
    var clientGone = false                       // 客户端断开/send 失败
    var finished = false                         // 已收尾并打日志（只打一次）
    var closeErrCode = 0                         // final send 完成时日志 err 码

    init(connection: NWConnection, method: String, realURL: URL,
         token: String?, rangeStart: Int64, hasClientRange: Bool,
         rangeOpenEndedFromZero: Bool = false) {
        self.connection = connection
        self.method = method
        self.realURL = realURL
        self.token = token
        self.rangeStart = rangeStart
        self.hasClientRange = hasClientRange
        self.rangeOpenEndedFromZero = rangeOpenEndedFromZero
        self.finalURL = realURL
    }
}

// MARK: - HLS 本地代理（移植 v63 HLSProxyServer.swift，R44 流式重写）

/// 分片/AES KEY 改写成
/// http://127.0.0.1:<随机端口>/__proxy__?u=<全编码真实URL>&t=<会话token>，
/// 本 server 用 trust-all 共享会话请求真实地址并注入蜘蛛 headers。
///
/// R44 要点（旧版整包缓冲 + 30s 资源上限 + 8MiB Range 截断是网盘
/// 长片「能播一会儿又不行 / Failed to open」的主因）：
/// - 流式转发：媒体响应头到即回、data 逐块转发；仅 playlist 缓冲
///   全文改写，未知类型只缓冲首块嗅探 #EXTM3U，不整包缓冲媒体。
/// - 背压：下行 send 积压过高 suspend 上游 task，排空 resume；
///   客户端断开/send 失败立即 cancel 上游。
/// - Range/If-Range 原样转发（不再截断），HEAD 只回头，上游状态码
///   与关键响应头透传（403/404/416 不再压成 502），无 Content-Length
///   时下行 chunked 编码逐块发送。
/// - headers 按 prepare 会话隔离：代理 URL 带不透明 token（UUID，
///   不含 cookie 本身）映射 headers，playlist 子资源继承 token；
///   无 token 的旧 URL 兼容全局快照。
///
/// R70 分片 404 根因（2026-12-11 日志 14:19:13 第二次播放）：
/// mpv 拉 playlist 带 `Range: bytes=0-`，旧 isPlaylistCandidate
/// 见 Range 即判「非 playlist」原样流式回 mpv（两次 353160B
/// 取流都是 range=0、playlist=0）；mpv 再把列表里相对分片按
/// 代理 URL（http://127.0.0.1:<port>/__proxy__?u=…）解析成
/// 本机裸路径 /media-*.ts，654 次 bad_target 404、90s 空转。
/// 修法：bytes=0-（开放区间、等价整取）仍嗅探改写（改写在代理
/// 返回前完成）；另记最近一次 playlist 基地址，裸分片路径到
/// 达时补全（fallbackTarget，[stage=proxy-segment] 只记 host）。
/// 分片连续 404 的熔断在 Dart 侧（ProxySegmentMonitor，5 次即
/// 停恢复梯子），见 lib/player/proxy_segment_monitor.dart。
final class CatHLSProxyServer {
    static let shared = CatHLSProxyServer()

    private let queue = DispatchQueue(label: "catflix.hls.proxy", qos: .userInitiated)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var startAttempted = false

    // 旧版全局 headers 快照（无 token 时的兼容回退）。
    private var globalHeaders: [String: String] = [:]
    // prepare 会话：token → headers，LRU 淘汰。R60：fm.res
    // 资源（图片等）也走本代理注册会话，一页可达上百次，
    // 上限 32 会把尚未加载的资源会话与播放会话互相淘汰
    // （淘汰后回退全局快照 = 带错 headers）；headers 本身
    // 很小，上限抬到 256 并对相同 headers 去重共用 token。
    private var sessions: [String: [String: String]] = [:]
    private var sessionOrder: [String] = []
    // R73 续轮去 m3u8 插播广告：开启过滤的会话 token 集
    // （prepare 时按设置写入，playlist 改写时查）。与 headers
    // 会话同生命周期，LRU 淘汰时同步移除。
    private var stripAdsTokens: Set<String> = []
    private let maxSessions = 256

    // R70：最近一次改写 playlist 的基地址（最终 URL）+ token。
    // mpv 拿到未改写列表时会把相对分片解析到代理本机裸路径
    // （/media-*.ts），见 fallbackTarget；只记基地址，不记签名。
    private var lastPlaylistBase: (base: URL, token: String?)?

    // 代理日志事件 sink（Flutter EventChannel，见插件入口）。
    private var eventSink: ((String) -> Void)?
    private var pendingLogLines: [String] = []   // Dart 未订阅时暂存
    private let maxPendingLogLines = 100

    // R59 日志限频：bad_target/bad_request/bad_method 同类行
    // 5 秒窗口合并计数（R58 真机 13 秒数百行刷屏）。key=行
    // 全文，value=(窗口起点, 窗口内总数)；首条照发，窗口内
    // 重复只计数，窗口过期后下一条先补汇总再发本条。Dart
    // AppLogger 另有一层同规则兜底（含 mpv-error）。
    private var rateWindows: [String: (start: Date, count: Int)] = [:]

    // 在途请求：taskIdentifier → 上下文。只在 queue 上访问。
    private var contexts: [Int: CatProxyContext] = [:]

    private let sessionDelegate = CatProxySessionDelegate()
    private let session: URLSession

    // 背压水位：下行积压超 4MiB 挂起上游，排空到 1MiB 以下恢复。
    private let sendHighWater = 4 * 1024 * 1024
    private let sendLowWater = 1 * 1024 * 1024
    // playlist 缓冲上限：超限说明不是正常 m3u8，降级为原始流式转发。
    private let playlistCap = 16 * 1024 * 1024

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 空闲超时约 20s：timeoutIntervalForRequest 是「无数据到达」
        // 的空闲计时（有数据即重置），慢 CDN 首包/分片间隔给足余量，
        // 死连接也不会无限挂。单请求另设 req.timeoutInterval 同值。
        cfg.timeoutIntervalForRequest = 20
        // 资源总时长不设硬上限：旧版 30s 把网盘长片/慢速流在播放
        // 中途掐断（日志 stage=completed 约 28s 即此）。取系统默认
        // 量级 7 天等效于不限；真正的收尾靠空闲超时 + 客户端断开
        // 取消上游。不能设 0：该字段 0 的语义未定义（不像
        // URLRequest.timeoutInterval 的 0=默认），有立即超时的风险。
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.waitsForConnectivity = false
        // delegateQueue nil = session 自建串行队列，回调有序。
        session = URLSession(configuration: cfg, delegate: sessionDelegate, delegateQueue: nil)
        sessionDelegate.server = self
    }

    var isReady: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return boundPort > 0
    }

    // MARK: headers 会话

    /// 旧入口：更新全局快照（setPlaybackHeaders / 无 token 兼容）。
    func setHeaders(_ headers: [String: String]) {
        stateLock.lock(); globalHeaders = headers; stateLock.unlock()
    }

    /// 为一次 prepare 注册 headers 会话，返回不透明 token。
    /// R60 去重：相同 headers 已有会话则共用并刷新 LRU
    /// 顺序（fm.res 同页上百次多为同一组 Referer/UA，
    /// 不去重会瞬间占满会话表）。空 headers 也注册空会话，
    /// 避免无 token 时回退到播放的全局快照带错 Cookie。
    private func registerSession(headers: [String: String],
                                 stripAds: Bool = false) -> String {
        stateLock.lock()
        // 去重须连 stripAds 一起比：同 headers、去广告开关
        // 不同是两个会话，否则开关会被先注册的那份吞掉。
        for (existing, value) in sessions
        where value == headers
            && stripAdsTokens.contains(existing) == stripAds {
            if let idx = sessionOrder.firstIndex(of: existing) {
                sessionOrder.remove(at: idx)
                sessionOrder.append(existing)
            }
            stateLock.unlock()
            return existing
        }
        let token = UUID().uuidString.lowercased()
        sessions[token] = headers
        if stripAds { stripAdsTokens.insert(token) }
        sessionOrder.append(token)
        while sessionOrder.count > maxSessions {
            let evicted = sessionOrder.removeFirst()
            sessions.removeValue(forKey: evicted)
            stripAdsTokens.remove(evicted)
        }
        stateLock.unlock()
        return token
    }

    /// token 命中返回会话 headers 并刷新 LRU 顺序；无 token 或已淘汰
    /// 回退全局快照（旧 URL / 会话过期时至少还能带上最近的 headers）。
    private func headers(forToken token: String?) -> [String: String] {
        stateLock.lock(); defer { stateLock.unlock() }
        if let token = token, let hit = sessions[token] {
            if let idx = sessionOrder.firstIndex(of: token) {
                sessionOrder.remove(at: idx)
                sessionOrder.append(token)
            }
            return hit
        }
        return globalHeaders
    }

    /// 本会话是否开启去插播广告（无 token/已淘汰 = 关，
    /// 宁可不删也不误删）。
    private func stripAds(forToken token: String?) -> Bool {
        guard let token = token else { return false }
        stateLock.lock(); defer { stateLock.unlock() }
        return stripAdsTokens.contains(token)
    }

    // MARK: URL 构造与解析

    /// u 全编码：只放行 RFC 3986 unreserved（A-Za-z0-9-._~），其余
    /// 字节一律 %XX。旧版 URLComponents.queryItems 对 ?&=% 等保留
    /// 字符编码不全，签名 URL 的 query 在代理入口被截断/串位。
    static func percentEncodeAll(_ s: String) -> String {
        let hex: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7",
                                "8", "9", "A", "B", "C", "D", "E", "F"]
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for byte in s.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39,   // A-Z a-z 0-9
                 0x2D, 0x2E, 0x5F, 0x7E:                   // - . _ ~
                out.append(Character(UnicodeScalar(byte)))
            default:
                out.append("%")
                out.append(hex[Int(byte >> 4)])
                out.append(hex[Int(byte & 0x0F)])
            }
        }
        return out
    }

    func proxyURL(for real: URL, token: String?) -> URL? {
        stateLock.lock(); let port = boundPort; stateLock.unlock()
        guard port > 0 else { return nil }
        var s = "http://127.0.0.1:\(port)/__proxy__?u=\(Self.percentEncodeAll(real.absoluteString))"
        if let token = token { s += "&t=\(token)" }
        return URL(string: s)
    }

    func proxyURL(for real: URL) -> URL? { proxyURL(for: real, token: nil) }

    /// 解析请求目标，兼容新旧两种编码：
    /// - 新：/__proxy__?u=<全编码>&t=<uuid>（也接受 /proxy 路径）
    /// - 旧：/__proxy__?u=<URLComponents 编码>（无 token）
    /// u 的值取到串尾（旧编码里签名 query 的 & 可能未编码，不能按
    /// & 切分）；仅当串尾 &t=<UUID 形态> 时才剥离 token。解码只做
    /// 一次 removingPercentEncoding，还原原始签名串。
    static func parseTarget(_ target: String) -> (real: URL, token: String?)? {
        var pathAndQuery = target
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            // absolute-form 请求行（少数客户端）：取 path + 原始 query。
            guard let c = URLComponents(string: target) else { return nil }
            pathAndQuery = c.percentEncodedPath
            if let q = c.percentEncodedQuery { pathAndQuery += "?" + q }
        }
        guard let qMark = pathAndQuery.firstIndex(of: "?") else { return nil }
        let path = String(pathAndQuery[..<qMark])
        guard path == "/__proxy__" || path == "/proxy" else { return nil }
        let query = String(pathAndQuery[pathAndQuery.index(after: qMark)...])
        let rest: String
        if query.hasPrefix("u=") {
            rest = String(query.dropFirst(2))
        } else if let r = query.range(of: "&u=") {
            rest = String(query[r.upperBound...])
        } else {
            return nil
        }
        var encoded = rest
        var token: String? = nil
        if let r = rest.range(of: "&t=", options: .backwards) {
            let suffix = String(rest[r.upperBound...])
            if Self.isUUIDShape(suffix) {
                token = suffix
                encoded = String(rest[..<r.lowerBound])
            }
        }
        let decoded = encoded.removingPercentEncoding ?? encoded
        guard let real = URL(string: decoded),
              ["http", "https"].contains(real.scheme?.lowercased() ?? ""),
              real.host != nil else { return nil }
        return (real, token)
    }

    private static func isUUIDShape(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map({ $0.count }) == [8, 4, 4, 4, 12] else { return false }
        return s.allSatisfy { $0 == "-" || $0.isHexDigit }
    }

    /// R78：宽容解析流地址——源给的地址含空格/非 ASCII 等未
    /// 编码字符时 URL(string:) 直接 nil 判 invalidURL，代理步
    /// 退化成重复直连（真机日志 YY/斗鱼频道实证）。先原样解析，
    /// 失败再 percent-encode（保留已编码的 % 防双重编码）。
    static func lenientURL(_ url: String) -> URL? {
        if let u = URL(string: url) { return u }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: "%")
        guard let encoded = url.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: encoded)
    }

    // MARK: prepare（插件入口调用）

    /// 返回给 Dart 的字典：url/headers/proxied + transport/reason。
    /// forceDirect 或任何失败都原样返回真实 URL + headers 并说明
    /// reason，绝不静默降级（日志事件同步发一份，host 脱敏）。
    func prepare(url: String, headers: [String: String], forceDirect: Bool,
                 stripAds: Bool = false) -> [String: Any] {
        func direct(_ reason: String) -> [String: Any] {
            emitLog("[stage=proxy-prepare] transport=direct reason=\(reason) host=\(URL(string: url)?.host ?? "-")")
            return ["url": url, "headers": headers, "proxied": false,
                    "transport": "direct", "reason": reason]
        }
        if forceDirect { return direct("forceDirect") }
        // R174：本机引擎流（127.0.0.1/localhost）直连跳代理。
        // 真机日志实证（YouTube 猫源 v4.1/v4.2）：本地 master
        // 清单经代理改写后 MPV 报 Failed to recognize file
        // format、AVPlayer -12884，播放器从不请求 variant，
        // 代理连接挂 65-80s err=-2；同一清单直连 ffprobe
        // 正常识别音视频。本地源清单/分片本就在本机，代理
        // 改写只多一层双重代理与无扩展名代理 URL（ffmpeg
        // hls 分片扩展名白名单拒绝 /__proxy__ 形态），直连
        // 让播放器直接面对引擎清单，分片由源自己转发或
        // 绝对地址直达。远程源行为不变。
        if let u = Self.lenientURL(url),
           ["127.0.0.1", "localhost", "::1"].contains((u.host ?? "").lowercased()) {
            return direct("loopbackDirect")
        }
        guard let real = Self.lenientURL(url), real.host != nil else {
            return direct("invalidURL")
        }
        guard ["http", "https"].contains(real.scheme?.lowercased() ?? "") else {
            return direct("unsupportedScheme")
        }
        // 兼容旧行为：prepare 同时刷新全局快照，无 token 的旧子资源
        // 请求仍能拿到这份 headers；带 token 的走会话隔离。
        setHeaders(headers)
        startIfNeeded()
        guard isReady else { return direct("proxyNotReady") }
        let token = registerSession(headers: headers, stripAds: stripAds)
        guard let proxied = proxyURL(for: real, token: token) else {
            return direct("proxyNotReady")
        }
        emitLog("[stage=proxy-prepare] transport=proxy reason=ok host=\(real.host ?? "-") stripAds=\(stripAds ? 1 : 0)")
        return ["url": proxied.absoluteString, "headers": headers, "proxied": true,
                "transport": "proxy", "reason": "ok"]
    }

    /// R60 fm.res 本地网关入口：与 prepare 同一代理承载任意
    /// http(s) 资源 URL + headers（GET/HEAD、Range/重定向/
    /// Content-Type 透传、trust-all），返回 127.0.0.1 代理
    /// 地址供 WebView img/fetch 使用。差异（刻意）：
    /// - 不刷新全局 headers 快照：fm.res 一页上百次，刷新
    ///   会污染播放链无 token 旧 URL 的回退 headers；
    /// - 不逐次 emitLog：Dart 侧按 host 5 秒采样记
    ///   stage=html-fm-res，失败 reason 由 Dart 点名，
    ///   避免 R59 的 106 行刷屏换个 stage 重演。
    /// 失败原样返回真实 URL + reason，Dart 回退直连。
    func proxyResource(url: String, headers: [String: String]) -> [String: Any] {
        func direct(_ reason: String) -> [String: Any] {
            return ["url": url, "headers": headers, "proxied": false,
                    "transport": "direct", "reason": reason]
        }
        guard let real = Self.lenientURL(url), real.host != nil else {
            return direct("invalidURL")
        }
        guard ["http", "https"].contains(real.scheme?.lowercased() ?? "") else {
            return direct("unsupportedScheme")
        }
        startIfNeeded()
        guard isReady else { return direct("proxyNotReady") }
        let token = registerSession(headers: headers)
        guard let proxied = proxyURL(for: real, token: token) else {
            return direct("proxyNotReady")
        }
        return ["url": proxied.absoluteString, "headers": headers, "proxied": true,
                "transport": "proxy", "reason": "ok"]
    }

    // MARK: 监听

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
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] content, _, isComplete, error in
            guard let self = self else { connection.cancel(); return }
            var data = buffer
            if let chunk = content, !chunk.isEmpty { data.append(chunk) }
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil || data.count > 64 * 1024 { connection.cancel() }
                else { self.receive(connection, buffer: data) }
                return
            }
            let headerData = data.subdata(in: data.startIndex..<end.lowerBound)
            self.process(headerData, on: connection)
        }
    }

    // MARK: 请求处理（queue 上）

    private func process(_ headerData: Data, on connection: NWConnection) {
        guard let text = String(data: headerData, encoding: .utf8) else {
            respondSimple(connection, status: 400, body: "bad request")
            emitLog("[stage=proxy] method=- range=-1 host=- status=400 ttfbMs=-1 bytes=0 durMs=0 err=bad_request")
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        let method = parts.first.map(String.init) ?? "-"
        // R60 CORS 预检：WebView 里 fetch 代理 URL 且带自定义
        // 头时先发 OPTIONS；本地网关直接应答，不打上游。
        if method == "OPTIONS" {
            let reqHeaders = Self.parseClientHeaders(lines)
            var extra = ["Access-Control-Allow-Origin": "*",
                         "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
                         "Access-Control-Max-Age": "86400"]
            if let want = reqHeaders["access-control-request-headers"] {
                extra["Access-Control-Allow-Headers"] =
                    Self.sanitizeHeaderValue(want)
            } else {
                extra["Access-Control-Allow-Headers"] = "*"
            }
            respondSimple(connection, status: 204, body: "", extraHeaders: extra)
            return
        }
        guard parts.count >= 2, method == "GET" || method == "HEAD" else {
            respondSimple(connection, status: 405, body: "method not allowed",
                          extraHeaders: ["Allow": "GET, HEAD"])
            emitLog("[stage=proxy] method=\(method) range=-1 host=- status=405 ttfbMs=-1 bytes=0 durMs=0 err=bad_method")
            return
        }
        let rawTarget = String(parts[1])
        // R70：先认 __proxy__ 目标；认不出且是裸 HLS 子资源路径时，
        // 用最近一次 playlist 的基地址补全（mpv 把未改写列表里的
        // 相对分片解析到代理本机所致，见 fallbackTarget）；两者都
        // 不认才 404 bad_target（原行为不变）。
        var parsed = Self.parseTarget(rawTarget)
        var viaFallback = false
        if parsed == nil, let fb = self.fallbackTarget(rawTarget) {
            parsed = fb
            viaFallback = true
        }
        guard let target = parsed else {
            respondSimple(connection, status: 404, body: "not found")
            // R59：补 path 形态（去 query、字符白名单、截断）
            // 定位播放器到底在请求什么路径；query 可能含签名
            // 的 u=，绝不记。
            emitLog("[stage=proxy] method=\(method) range=-1 host=- status=404 ttfbMs=-1 bytes=0 durMs=0 err=bad_target path=\(Self.sanitizedPathHead(rawTarget))")
            return
        }
        if viaFallback {
            emitLog("[stage=proxy-segment] via=last-playlist-base host=\(target.real.host ?? "-") path=\(Self.sanitizedPathHead(rawTarget))")
        }
        let clientHeaders = Self.parseClientHeaders(lines)
        let spiderHeaders = headers(forToken: target.token)

        var req = URLRequest(url: target.real)
        req.httpMethod = method
        // R123：上游是本机引擎流（127.0.0.1/localhost，源引擎
        // 现拉现转）时首字节可达 15s+，空闲超时放宽到 60s，
        // 字节在流动不掐断；远程上游保持 20s 死连接快断。
        let upstreamHost = (target.real.host ?? "").lowercased()
        req.timeoutInterval =
            (upstreamHost == "127.0.0.1" || upstreamHost == "localhost")
            ? 60 : 20
        // 客户端请求头先行，蜘蛛 headers 覆盖同名（Cookie/
        // Referer/UA 以蜘蛛为准）；Range/If-Range 是播放器
        // 的 seek 语义，最后原样转发、不截断、不被蜘蛛覆盖。
        // R60：转发范围由固定五头扩为「除逐跳/代理专用头外
        // 全部」——fm.res 资源在 WebView 里以 img/fetch 加载
        // 代理 URL 时，WebKit 带的 Referer/Origin/UA 及页面
        // fetch 自定义头需到达上游才等价于直连；播放器
        // （AVPlayer/MPV）多带的头同理无害。Host/Connection/
        // Content-Length/Accept-Encoding（下方强制 identity）/
        // Range/If-Range（下方单独处理）/Access-Control-*
        // （预检专用）不转发。
        let skipClientHeaders: Set<String> = [
            "host", "connection", "content-length", "accept-encoding",
            "range", "if-range", "proxy-connection",
        ]
        for (name, v) in clientHeaders {
            if skipClientHeaders.contains(name)
                || name.hasPrefix("access-control-") { continue }
            req.setValue(v, forHTTPHeaderField: name)
        }
        for (k, v) in spiderHeaders {
            let lower = k.lowercased()
            if lower == "host" || lower == "content-length" || lower == "connection" { continue }
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let range = clientHeaders["range"] {
            req.setValue(range, forHTTPHeaderField: "Range")
        }
        if let ifRange = clientHeaders["if-range"] {
            req.setValue(ifRange, forHTTPHeaderField: "If-Range")
        }
        // 蜘蛛与客户端都没给 UA 时补 iPhone Safari UA（与 Dart 侧
        // DoubanService.userAgent 同串）；部分 CDN 见 CFNetwork UA 拒/挂。
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 15_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.3 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        }
        // identity：避免上游 gzip 后 URLSession 透明解压与透传的
        // Content-Length 对不上。Referer 不臆造，蜘蛛给了才有。
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let ctx = CatProxyContext(connection: connection, method: method,
                                  realURL: target.real, token: target.token,
                                  rangeStart: Self.rangeStart(clientHeaders["range"]),
                                  hasClientRange: clientHeaders["range"] != nil,
                                  rangeOpenEndedFromZero: Self.isOpenEndedZeroRange(clientHeaders["range"]))
        let task = session.dataTask(with: req)
        ctx.task = task
        contexts[task.taskIdentifier] = ctx
        // 客户端断开 → 取消上游。state 回调在 queue 上，与上下文
        // 字段同队列；我们自己收尾 cancel 时 finished 已置位，忽略。
        connection.stateUpdateHandler = { [weak self, weak ctx] state in
            guard let self = self, let ctx = ctx, !ctx.finished else { return }
            switch state {
            case .failed, .cancelled:
                ctx.clientGone = true
                ctx.task?.cancel()
                self.finish(ctx, errCode: -2)   // -2 = client disconnect
            default:
                break
            }
        }
        task.resume()
    }

    // MARK: URLSession 回调（转投 queue 后处理）

    func handleResponse(task: URLSessionDataTask, response: URLResponse) {
        queue.async { [weak self] in
            guard let self = self, let ctx = self.contexts[task.taskIdentifier],
                  !ctx.finished else { return }
            let http = response as? HTTPURLResponse
            ctx.status = http?.statusCode ?? 200
            ctx.finalURL = http?.url ?? ctx.realURL   // 重定向后的最终 URL
            ctx.ttfbMs = Int(Date().timeIntervalSince(ctx.startedAt) * 1000)
            if let fields = http?.allHeaderFields {
                for (k, v) in fields {
                    ctx.upstreamHeaders[String(describing: k).lowercased()] =
                        Self.sanitizeHeaderValue(String(describing: v))
                }
            }
            if let cl = ctx.upstreamHeaders["content-length"] {
                ctx.contentLength = Int64(cl.trimmingCharacters(in: .whitespaces))
            }
            if ctx.method == "HEAD" {
                ctx.mode = .headOnly
                // 只回头并立即收尾：不等上游 complete，播放器拿到
                // 头即可；finish 会 cancel 尚在途的 task。
                self.sendHeaders(ctx, playlistLength: nil)
                self.closeAfterSend(ctx, errCode: 0)
            } else if Self.isPlaylistCandidate(ctx: ctx) {
                ctx.mode = .undecided   // 等首块嗅探，暂不回头
            } else {
                ctx.mode = .streaming
                self.sendHeaders(ctx, playlistLength: nil)
            }
        }
    }

    func handleData(task: URLSessionDataTask, data: Data) {
        queue.async { [weak self] in
            guard let self = self, let ctx = self.contexts[task.taskIdentifier],
                  !ctx.finished, !data.isEmpty else { return }
            ctx.bytes += Int64(data.count)
            switch ctx.mode {
            case .streaming:
                self.enqueueBody(ctx, data)
            case .playlist:
                ctx.playlistBuffer.append(data)
                if ctx.playlistBuffer.count > self.playlistCap {
                    // 超大「playlist」多半是误判/异常流：降级原始
                    // 流式转发（chunked），不再缓冲。
                    ctx.mode = .streaming
                    self.sendHeaders(ctx, playlistLength: nil, forceChunked: true)
                    let buffered = ctx.playlistBuffer
                    ctx.playlistBuffer = Data()
                    self.enqueueBody(ctx, buffered)
                }
            case .undecided:
                ctx.sniffBuffer.append(data)
                self.decideSniff(ctx, final: false)
            case .headOnly:
                break   // HEAD 不应有 body，忽略
            }
        }
    }

    func handleComplete(task: URLSessionTask, error: Error?) {
        queue.async { [weak self] in
            guard let self = self, let ctx = self.contexts[task.taskIdentifier],
                  !ctx.finished else { return }
            ctx.upstreamDone = true
            if let error = error {
                let code = (error as NSError).code
                if ctx.clientGone || code == NSURLErrorCancelled {
                    self.finish(ctx, errCode: ctx.clientGone ? -2 : code)
                } else if !ctx.headersSent {
                    // 上游还没回头就失败：502 + 脱敏说明（不带 URL）。
                    ctx.status = 502
                    let body = Data("upstream error \(code)".utf8)
                    self.enqueueRawFinal(ctx, Self.simpleResponse(status: 502, body: body),
                                         errCode: code)
                } else {
                    // 已回头后上游中断：直接断连接（chunked 不发终止
                    // 块 / Content-Length 未满），让播放器感知截断重试，
                    // 而不是伪造完整结束。
                    self.finish(ctx, errCode: code)
                }
                return
            }
            switch ctx.mode {
            case .undecided:
                self.decideSniff(ctx, final: true)
                if ctx.mode == .playlist {
                    self.sendPlaylist(ctx)
                } else if !ctx.finished {
                    // 空 body 或嗅探后已转 streaming 并 flush。
                    if !ctx.headersSent { self.sendHeaders(ctx, playlistLength: nil) }
                    self.closeStream(ctx)
                }
            case .playlist:
                self.sendPlaylist(ctx)
            case .streaming:
                self.closeStream(ctx)
            case .headOnly:
                break   // 已在 handleResponse 收尾
            }
        }
    }

    /// 首块嗅探：#EXTM3U（容忍 BOM/前导空白）→ playlist 缓冲改写；
    /// 否则立即转 streaming 并 flush 已缓冲字节。首块过短且仍可能
    /// 凑成 #EXTM3U 时多等一块（上限 64 字节），媒体不整包缓冲。
    private func decideSniff(_ ctx: CatProxyContext, final: Bool) {
        let head = Self.sniffHead(ctx.sniffBuffer)
        if head.hasPrefix("#EXTM3U") {
            ctx.mode = .playlist
            ctx.playlistBuffer = ctx.sniffBuffer
            ctx.sniffBuffer = Data()
            return
        }
        if !final && head.count < 7 && "#EXTM3U".hasPrefix(head) && ctx.sniffBuffer.count < 64 {
            return   // 再等一块
        }
        ctx.mode = .streaming
        sendHeaders(ctx, playlistLength: nil)
        let buffered = ctx.sniffBuffer
        ctx.sniffBuffer = Data()
        if !buffered.isEmpty { enqueueBody(ctx, buffered) }
    }

    private static func sniffHead(_ data: Data) -> String {
        var bytes = [UInt8](data.prefix(512))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        while let first = bytes.first, first == 0x20 || first == 0x09
                || first == 0x0A || first == 0x0D {
            bytes.removeFirst()
        }
        return String(decoding: bytes.prefix(16), as: UTF8.self)
    }

    /// playlist 候选：200 + 非 HEAD + 无 Range（带 Range 的请求按
    /// 原始字节语义透传，改写会破坏区间），且 MIME 是 m3u8 类或
    /// URL 以 .m3u8 结尾或类型未知（octet-stream/text/plain 等常见
    /// 误标）。明确的媒体 MIME 直接流式，不嗅探。
    /// R70 例外（根因，见本文件头注释）：mpv 拉 playlist 常带
    /// `Range: bytes=0-`（14:19:13 日志：两次 353160B 取流都是
    /// range=0、playlist=0——playlist 被当媒体原样流式回 mpv，
    /// 未改写；mpv 再把相对分片按代理 URL 解析成 127.0.0.1 裸
    /// 路径，654 个 bad_target 404）。bytes=0- 是从头开始的开放
    /// 区间、语义等价于整取，改写后仍回完整文档，故放行嗅探；
    /// 上游对它回 206 时 body 同样是完整列表，也放行（sendPlaylist
    /// 里把下游状态归一为 200）。后缀/中段区间仍排除。
    private static func isPlaylistCandidate(ctx: CatProxyContext) -> Bool {
        guard ctx.status == 200
                || (ctx.status == 206 && ctx.rangeOpenEndedFromZero),
              !ctx.hasClientRange || ctx.rangeOpenEndedFromZero else { return false }
        let mime = (ctx.upstreamHeaders["content-type"] ?? "").lowercased()
        if mime.contains("mpegurl") { return true }
        if ctx.finalURL.path.lowercased().hasSuffix(".m3u8")
            || ctx.realURL.path.lowercased().hasSuffix(".m3u8") { return true }
        if mime.hasPrefix("video/") || mime.hasPrefix("audio/")
            || mime.hasPrefix("image/") || mime.hasPrefix("font/")
            || mime.contains("mp4") || mime.contains("matroska")
            || mime.contains("mp2t") || mime.contains("octet-stream") && ctx.contentLength != nil && (ctx.contentLength ?? 0) > 16 * 1024 * 1024 {
            return false
        }
        return true   // 未知类型：首块嗅探定性
    }

    // MARK: 下行发送（queue 上）

    /// 拼并发送响应头。状态码透传上游（403/404/416 不再压 502）；
    /// Content-Type/Content-Range/Accept-Ranges/ETag/Last-Modified/
    /// Content-Disposition 透传；Content-Length：playlist 用改写后
    /// 长度，HEAD/流式用上游长度，无长度的流式 GET 用 chunked。
    private func sendHeaders(_ ctx: CatProxyContext, playlistLength: Int?,
                             forceChunked: Bool = false) {
        guard !ctx.headersSent else { return }
        ctx.headersSent = true
        let isPlaylist = playlistLength != nil
        var head = "HTTP/1.1 \(ctx.status) \(Self.reason(ctx.status))\r\n"
        let up = ctx.upstreamHeaders
        let contentType = isPlaylist
            ? "application/vnd.apple.mpegurl"
            : (up["content-type"] ?? "application/octet-stream")
        head += "Content-Type: \(contentType)\r\n"
        if !isPlaylist, let v = up["content-range"] { head += "Content-Range: \(v)\r\n" }
        if let v = up["accept-ranges"] {
            if !isPlaylist { head += "Accept-Ranges: \(v)\r\n" }
        } else if !isPlaylist && (ctx.status == 200 || ctx.status == 206) {
            // 上游没声明但我们确实转发 Range；声明 bytes 让播放器
            // 敢 seek，上游若忽略 Range 回 200 播放器也能处理。
            head += "Accept-Ranges: bytes\r\n"
        }
        // playlist body 已改写，ETag 与新 body 不对应，丢弃防误缓存；
        // Last-Modified 保留。流式原样透传两者。
        if !isPlaylist, let v = up["etag"] { head += "ETag: \(v)\r\n" }
        if let v = up["last-modified"] { head += "Last-Modified: \(v)\r\n" }
        if let v = up["content-disposition"] { head += "Content-Disposition: \(v)\r\n" }
        if (300..<400).contains(ctx.status), let v = up["location"] { head += "Location: \(v)\r\n" }
        if ctx.status == 401, let v = up["www-authenticate"] { head += "WWW-Authenticate: \(v)\r\n" }
        // R60 CORS：fm.res 代理 URL 在 WebView 里被 fetch/XHR
        // 跨源读取时需要 ACAO（img 不需要但无害）；Expose 让
        // 页面 JS 能读到长度/区间头。播放器忽略未知头。
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Access-Control-Expose-Headers: Content-Length, Content-Range, Accept-Ranges, Content-Type\r\n"
        head += "Cache-Control: no-store\r\n"
        if let len = playlistLength {
            head += "Content-Length: \(len)\r\n"
        } else if ctx.method == "HEAD" {
            if let len = ctx.contentLength { head += "Content-Length: \(len)\r\n" }
            // HEAD 无 body：不发 chunked，无长度就靠 Connection: close。
        } else if ctx.status == 204 || ctx.status == 304 {
            head += "Content-Length: 0\r\n"
        } else if let len = ctx.contentLength, !forceChunked {
            head += "Content-Length: \(len)\r\n"
        } else {
            ctx.chunked = true
            head += "Transfer-Encoding: chunked\r\n"
        }
        head += "Connection: close\r\n\r\n"
        enqueueSend(ctx, Data(head.utf8), final: false)
    }

    /// 发送一块 body（chunked 时加帧头/帧尾）。
    private func enqueueBody(_ ctx: CatProxyContext, _ data: Data) {
        guard !data.isEmpty else { return }
        if ctx.chunked {
            var framed = Data(String(data.count, radix: 16).utf8)
            framed.append(Data("\r\n".utf8))
            framed.append(data)
            framed.append(Data("\r\n".utf8))
            enqueueSend(ctx, framed, final: false)
        } else {
            enqueueSend(ctx, data, final: false)
        }
    }

    /// 流式正常结束：chunked 发 0 终止块，有长度直接收尾。
    private func closeStream(_ ctx: CatProxyContext) {
        if ctx.chunked {
            enqueueSend(ctx, Data("0\r\n\r\n".utf8), final: true)
        } else {
            closeAfterSend(ctx, errCode: 0)
        }
    }

    /// playlist 改写后一次发送（头 + body），base 用最终 URL，
    /// 子资源继承同一 token（headers 会话隔离不串）。
    private func sendPlaylist(_ ctx: CatProxyContext) {
        // R70：bytes=0- 的 playlist 改写后回的是完整文档，下游
        // 状态归一为 200（不带 Content-Range 的 206 会让播放器
        // 按区间语义误读长度）。记下本次基地址供裸分片兜底用，
        // 并记一行改写确认（只记 host，不记签名）。
        if ctx.rangeOpenEndedFromZero { ctx.status = 200 }
        stateLock.lock()
        lastPlaylistBase = (base: ctx.finalURL, token: ctx.token)
        stateLock.unlock()
        emitLog("[stage=proxy-segment] playlist rewritten baseHost=\(ctx.finalURL.host ?? "-")")
        // R134：清单形态诊断（只记标签/计数/分片后缀，不记
        // 地址）：移动云盘 HLS 分片 MPV 认不出格式时，靠这行
        // 区分加密/主清单/分片形态，不用再猜。
        if let text = String(data: ctx.playlistBuffer, encoding: .utf8) {
            var segCount = 0
            var segExt = "-"
            for raw in text.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                segCount += 1
                if segExt == "-" {
                    let path = line.split(separator: "?").first ?? ""
                    if let dot = path.lastIndex(of: ".") {
                        segExt = String(path[path.index(after: dot)...])
                            .prefix(8).description
                    }
                }
            }
            let upper = text.uppercased()
            emitLog("[stage=playlist-shape] host=\(ctx.finalURL.host ?? "-") "
                + "bytes=\(ctx.playlistBuffer.count) segs=\(segCount) "
                + "segExt=\(segExt) "
                + "key=\(upper.contains("#EXT-X-KEY") ? 1 : 0) "
                + "map=\(upper.contains("#EXT-X-MAP") ? 1 : 0) "
                + "streamInf=\(upper.contains("#EXT-X-STREAM-INF") ? 1 : 0) "
                + "endlist=\(upper.contains("#EXT-X-ENDLIST") ? 1 : 0)")
        }
        // R73 续轮去 m3u8 插播广告：改写前先过滤异主机短
        // 片段组（保守规则见 stripInsertedAds）；删了多少
        // 只记组数/片段数/秒数，不记地址。
        var playlistData = ctx.playlistBuffer
        if stripAds(forToken: ctx.token),
           let stripped = Self.stripInsertedAds(playlistData,
                                                base: ctx.finalURL) {
            playlistData = stripped.data
            emitLog("[stage=proxy-strip-ads] removedGroups=\(stripped.groups) "
                + "removedSegments=\(stripped.segments) "
                + "removedSeconds=\(Int(stripped.seconds.rounded()))")
        }
        let payload = Self.rewritePlaylist(playlistData, base: ctx.finalURL,
                                           token: ctx.token)
        ctx.playlistBuffer = Data()
        sendHeaders(ctx, playlistLength: payload.count)
        enqueueSend(ctx, payload, final: true)
    }

    /// final send：其完成回调触发 finish 打日志并关连接。
    private func closeAfterSend(_ ctx: CatProxyContext, errCode: Int) {
        ctx.closeErrCode = errCode
        enqueueSend(ctx, Data(), final: true)
    }

    private func enqueueRawFinal(_ ctx: CatProxyContext, _ data: Data, errCode: Int) {
        ctx.headersSent = true
        ctx.closeErrCode = errCode
        enqueueSend(ctx, data, final: true)
    }

    /// 统一 send 入口：记账积压做背压，send 失败取消上游。
    /// NWConnection.send 的完成回调在连接队列（即 queue）上执行，
    /// 与上下文字段同队列，无需加锁。
    private func enqueueSend(_ ctx: CatProxyContext, _ data: Data, final: Bool) {
        ctx.pendingSendBytes += data.count
        let sentCount = data.count
        ctx.connection.send(content: data.isEmpty ? nil : data,
                            contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: final,
                            completion: .contentProcessed { [weak self, weak ctx] error in
            guard let self = self, let ctx = ctx else { return }
            ctx.pendingSendBytes -= sentCount
            if let error = error {
                if !ctx.finished {
                    ctx.clientGone = true
                    ctx.task?.cancel()
                    self.finish(ctx, errCode: (error as NSError).code)
                }
                return
            }
            if ctx.taskSuspended && ctx.pendingSendBytes < self.sendLowWater
                && !ctx.finished && !ctx.upstreamDone {
                ctx.taskSuspended = false
                ctx.task?.resume()
            }
            if final {
                self.finish(ctx, errCode: ctx.closeErrCode)
            }
        })
        if ctx.pendingSendBytes > sendHighWater && !ctx.taskSuspended
            && !ctx.upstreamDone {
            ctx.taskSuspended = true
            ctx.task?.suspend()
        }
    }

    /// 收尾（只执行一次）：摘除上下文、取消在途上游、关连接、打
    /// 脱敏日志事件（只有 host，无 query/cookie/签名串）。
    private func finish(_ ctx: CatProxyContext, errCode: Int) {
        guard !ctx.finished else { return }
        ctx.finished = true
        if let task = ctx.task {
            contexts.removeValue(forKey: task.taskIdentifier)
            if !ctx.upstreamDone { task.cancel() }
        }
        ctx.connection.stateUpdateHandler = nil
        ctx.connection.cancel()
        let durMs = Int(Date().timeIntervalSince(ctx.startedAt) * 1000)
        emitLog("[stage=proxy] method=\(ctx.method) range=\(ctx.rangeStart) "
            + "host=\(ctx.finalURL.host ?? ctx.realURL.host ?? "-") status=\(ctx.status) "
            + "ttfbMs=\(ctx.ttfbMs) bytes=\(ctx.bytes) durMs=\(durMs) err=\(errCode) "
            + "playlist=\(ctx.mode == .playlist ? 1 : 0) chunked=\(ctx.chunked ? 1 : 0)")
    }

    // MARK: playlist 改写

    /// R73 续轮去 m3u8 插播广告（设置 → 播放，默认开）：
    /// 点播清单里插播的广告通常是 EXT-X-DISCONTINUITY 分隔
    /// 的异主机短片段组（正片在主 CDN、广告在另一域名）。
    /// 保守规则，任一不满足整份不改（返回 nil）：
    /// - 必须是点播媒体清单（有 EXT-X-ENDLIST、无
    ///   EXT-X-STREAM-INF 主清单标记）；
    /// - 无 EXT-X-KEY / EXT-X-MAP / EXT-X-MEDIA（加密或
    ///   多轨清单删组可能破坏密钥/初始化段对应关系）；
    /// - 有 DISCONTINUITY 分组且至少两个不同分片主机；
    /// - 只删「主机 != 主机（总时长最大者）且组时长
    ///   <= 60 秒」的组；删除总时长超全片 20% 或片段数超
    ///   30% 时整份放弃（多半是多 CDN 正片，不是广告）。
    /// 同主机插播（同域名不同路径）本规则删不掉，如实保留。
    /// 返回改写后数据与删除统计（日志只记统计不记地址）。
    static func stripInsertedAds(
        _ data: Data, base: URL
    ) -> (data: Data, groups: Int, segments: Int, seconds: Double)? {
        guard let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let upper = text.uppercased()
        guard upper.contains("#EXT-X-ENDLIST"),
              upper.contains("#EXT-X-DISCONTINUITY"),
              !upper.contains("#EXT-X-STREAM-INF"),
              !upper.contains("#EXT-X-KEY"),
              !upper.contains("#EXT-X-MAP"),
              !upper.contains("#EXT-X-MEDIA") else {
            return nil
        }

        struct Segment {
            var lines: [String]
            var duration: Double
            var host: String
        }
        var header: [String] = []
        var footer: [String] = []
        var groups: [[Segment]] = []
        var current: [Segment] = []
        var pendingTags: [String] = []
        var pendingDuration: Double? = nil
        var sawSegment = false

        for rawLine in text.split(separator: "\n",
                                  omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#EXT-X-DISCONTINUITY")
                && !trimmed.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                if !current.isEmpty {
                    groups.append(current)
                    current = []
                }
                pendingTags = []
                pendingDuration = nil
                continue
            }
            if trimmed.hasPrefix("#EXTINF:") {
                let value = trimmed.dropFirst("#EXTINF:".count)
                    .split(separator: ",").first
                pendingDuration = value.flatMap { Double($0) } ?? 0
                pendingTags.append(line)
                continue
            }
            if trimmed.hasPrefix("#") || trimmed.isEmpty {
                if !sawSegment && pendingDuration == nil {
                    header.append(line)
                } else if trimmed.hasPrefix("#EXT-X-ENDLIST") {
                    footer.append(line)
                } else {
                    pendingTags.append(line)
                }
                continue
            }
            // 分片 URI 行。
            sawSegment = true
            let host = URL(string: trimmed, relativeTo: base)?
                .absoluteURL.host?.lowercased() ?? ""
            current.append(Segment(
                lines: pendingTags + [line],
                duration: pendingDuration ?? 0,
                host: host))
            pendingTags = []
            pendingDuration = nil
        }
        if !current.isEmpty { groups.append(current) }
        guard groups.count >= 2 else { return nil }

        func groupDuration(_ group: [Segment]) -> Double {
            group.reduce(0) { $0 + $1.duration }
        }
        func groupHost(_ group: [Segment]) -> String {
            var byHost: [String: Double] = [:]
            for segment in group {
                byHost[segment.host, default: 0] += segment.duration
            }
            return byHost.max(by: { $0.value < $1.value })?.key ?? ""
        }

        var durationByHost: [String: Double] = [:]
        for group in groups {
            durationByHost[groupHost(group), default: 0] +=
                groupDuration(group)
        }
        guard durationByHost.count >= 2,
              let mainHost = durationByHost
                .max(by: { $0.value < $1.value })?.key,
              !mainHost.isEmpty else {
            return nil
        }
        let totalDuration = groups.reduce(0) { $0 + groupDuration($1) }
        let totalSegments = groups.reduce(0) { $0 + $1.count }
        guard totalDuration > 0, totalSegments > 0 else { return nil }

        var kept: [[Segment]] = []
        var removedGroups = 0
        var removedSegments = 0
        var removedSeconds = 0.0
        var removedBeforeFirstKept = 0
        var removedGroupsBeforeFirstKept = 0
        for group in groups {
            let duration = groupDuration(group)
            if groupHost(group) != mainHost
                && duration > 0 && duration <= 60 {
                removedGroups += 1
                removedSegments += group.count
                removedSeconds += duration
                if kept.isEmpty {
                    removedBeforeFirstKept += group.count
                    removedGroupsBeforeFirstKept += 1
                }
            } else {
                kept.append(group)
            }
        }
        guard removedGroups > 0, !kept.isEmpty,
              removedSeconds <= totalDuration * 0.2,
              Double(removedSegments) <= Double(totalSegments) * 0.3
        else {
            return nil
        }

        // 头部序号修正：删掉首组时 MEDIA-SEQUENCE /
        // DISCONTINUITY-SEQUENCE 按删除量前移，保持编号连续。
        var outHeader: [String] = []
        for line in header {
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#EXT-X-MEDIA-SEQUENCE:"),
               removedBeforeFirstKept > 0,
               let value = Int(trimmed
                    .dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) {
                outHeader.append(
                    "#EXT-X-MEDIA-SEQUENCE:\(value + removedBeforeFirstKept)")
            } else if trimmed
                .hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:"),
                      removedGroupsBeforeFirstKept > 0,
                      let value = Int(trimmed.dropFirst(
                        "#EXT-X-DISCONTINUITY-SEQUENCE:".count)) {
                outHeader.append("#EXT-X-DISCONTINUITY-SEQUENCE:"
                    + "\(value + removedGroupsBeforeFirstKept)")
            } else {
                outHeader.append(line)
            }
        }

        var out = outHeader
        for (index, group) in kept.enumerated() {
            if index > 0 { out.append("#EXT-X-DISCONTINUITY") }
            for segment in group {
                out.append(contentsOf: segment.lines)
            }
        }
        out.append(contentsOf: footer)
        return (data: Data(out.joined(separator: "\n").utf8),
                groups: removedGroups,
                segments: removedSegments,
                seconds: removedSeconds)
    }

    /// 改写嵌套 m3u8 / 分片 / AES KEY 为本地代理地址，子资源继承
    /// 同一 token。base 为重定向后的最终 URL。
    static func rewritePlaylist(_ data: Data, base: URL, token: String?) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        shared.startIfNeeded()
        var out: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#") && trimmed.contains("URI=") {
                // KEY/MAP/EXT-X-MEDIA（音轨/字幕）/SESSION-KEY 都走
                // 代理，否则播放器直连取 key/音轨时无蜘蛛 headers、
                // 无 trust-all，iOS 15.3 易失败。
                line = rewriteURI(line, base: base, token: token)
            } else if !trimmed.hasPrefix("#") && !trimmed.isEmpty {
                line = absoluteAndEncode(trimmed, base: base, token: token)
            }
            out.append(line)
        }
        return Data(out.joined(separator: "\n").utf8)
    }

    private static func rewriteURI(_ line: String, base: URL, token: String?) -> String {
        if let r = line.range(of: "URI=\""),
           let end = line[r.upperBound...].range(of: "\"") {
            let uri = String(line[r.upperBound..<end.lowerBound])
            var result = line
            result.replaceSubrange(r.upperBound..<end.lowerBound,
                                   with: absoluteAndEncode(uri, base: base, token: token))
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
                               with: absoluteAndEncode(uri, base: base, token: token))
        return result
    }

    private static func absoluteAndEncode(_ raw: String, base: URL, token: String?) -> String {
        guard let url = URL(string: raw, relativeTo: base) else { return raw }
        let abs = url.absoluteURL
        guard ["http", "https"].contains(abs.scheme?.lowercased() ?? ""),
              let proxied = shared.proxyURL(for: abs, token: token) else { return raw }
        return proxied.absoluteString
    }

    // MARK: 日志事件

    /// 设置/清除 EventChannel sink；订阅时把暂存行补发。
    /// FlutterEventSink 统一在主队列调用。
    func setEventSink(_ sink: ((String) -> Void)?) {
        stateLock.lock()
        eventSink = sink
        let backlog = sink == nil ? [] : pendingLogLines
        if sink != nil { pendingLogLines = [] }
        stateLock.unlock()
        if let sink = sink, !backlog.isEmpty {
            DispatchQueue.main.async { backlog.forEach { sink($0) } }
        }
    }

    private func emitLog(_ line: String) {
        // R59 限频（见 rateWindows 注释）：只限 bad_* 三类，
        // 其余行逐条不变。汇总行不含 bad_* 标记，不会被再限。
        var linesToSend = [line]
        if line.contains("err=bad_target") || line.contains("err=bad_request")
            || line.contains("err=bad_method") {
            stateLock.lock()
            let now = Date()
            if var window = rateWindows[line],
               now.timeIntervalSince(window.start) < 5 {
                window.count += 1
                rateWindows[line] = window
                stateLock.unlock()
                return
            }
            if let old = rateWindows[line], old.count > 1 {
                linesToSend = [
                    "[stage=log-rate-limit] 同类日志合并 count=\(old.count) window=5s（首条已记，其余 \(old.count - 1) 条合并）",
                    line,
                ]
            }
            rateWindows[line] = (start: now, count: 1)
            stateLock.unlock()
        }
        for item in linesToSend {
            stateLock.lock()
            let sink = eventSink
            if sink == nil {
                pendingLogLines.append(item)
                if pendingLogLines.count > maxPendingLogLines {
                    pendingLogLines.removeFirst(pendingLogLines.count - maxPendingLogLines)
                }
            }
            stateLock.unlock()
            if let sink = sink {
                DispatchQueue.main.async { sink(item) }
            }
        }
    }

    /// 请求目标的 path 形态（日志用）：剥 query，只留
    /// [A-Za-z0-9/._-]，其余替换为 _，截断 48 字符。
    static func sanitizedPathHead(_ target: String) -> String {
        var path = target
        if let q = path.firstIndex(of: "?") {
            path = String(path[..<q])
        }
        var out = ""
        for ch in path.prefix(48) {
            if ch.isLetter || ch.isNumber || ch == "/" || ch == "."
                || ch == "_" || ch == "-" {
                out.append(ch)
            } else {
                out.append("_")
            }
        }
        return out.isEmpty ? "-" : out
    }

    // MARK: 小工具

    private func respondSimple(_ connection: NWConnection, status: Int, body: String,
                               extraHeaders: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        let bodyData = Data(body.utf8)
        // R60：简单响应（400/404/405/OPTIONS 预检）也带 ACAO，
        // 否则 WebView fetch 只能看到不透明的 CORS 失败。
        if extraHeaders["Access-Control-Allow-Origin"] == nil {
            head += "Access-Control-Allow-Origin: *\r\n"
        }
        head += "Content-Type: text/plain\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8); payload.append(bodyData)
        connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func simpleResponse(status: Int, body: Data) -> Data {
        var head = "HTTP/1.1 \(status) \(reason(status))\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Content-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8); payload.append(body)
        return payload
    }

    private static func reason(_ status: Int) -> String {
        let s = HTTPURLResponse.localizedString(forStatusCode: status)
        return s.isEmpty ? "Status" : s
    }

    /// 客户端请求头：小写名 → 值（同名取首个）。
    private static func parseClientHeaders(_ lines: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for line in lines.dropFirst() {
            let p = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard p.count == 2 else { continue }
            let name = String(p[0]).trimmingCharacters(in: .whitespaces).lowercased()
            if out[name] == nil {
                out[name] = String(p[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        return out
    }

    /// Range 起点（日志用）：bytes=123-… → 123；后缀区间/无 Range → -1。
    private static func rangeStart(_ range: String?) -> Int64 {
        guard let range = range else { return -1 }
        let value = range.trimmingCharacters(in: .whitespaces).lowercased()
        guard value.hasPrefix("bytes=") else { return -1 }
        let spec = value.dropFirst("bytes=".count)
        let first = spec.split(separator: "-", omittingEmptySubsequences: false).first ?? ""
        return Int64(first.trimmingCharacters(in: .whitespaces)) ?? -1
    }

    /// R70：Range 是否恰为从头开始的开放区间 `bytes=0-`
    ///（mpv 拉 playlist 的写法；见 isPlaylistCandidate）。
    private static func isOpenEndedZeroRange(_ range: String?) -> Bool {
        guard let range = range else { return false }
        return range.trimmingCharacters(in: .whitespaces).lowercased() == "bytes=0-"
    }

    /// R70 裸分片路径兜底：mpv 拿到未改写 m3u8 时，相对分片按
    /// playlist 的代理 URL 解析成 127.0.0.1 裸路径（/media-*.ts），
    /// parseTarget 认不出。此时用最近一次 playlist 的基地址补全：
    /// 只救 .ts/.m3u8/.key 三种 HLS 子资源形态，其它裸路径仍
    /// 404；无基地址也不臆造 host。调用方另记 [stage=proxy-segment]
    ///（只记 host，不记签名/完整 URL）。
    private func fallbackTarget(_ target: String) -> (real: URL, token: String?)? {
        var pathAndQuery = target
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            guard let c = URLComponents(string: target) else { return nil }
            pathAndQuery = c.percentEncodedPath
            if let q = c.percentEncodedQuery { pathAndQuery += "?" + q }
        }
        var path = pathAndQuery
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        let lower = path.lowercased()
        guard path.hasPrefix("/"),
              lower.hasSuffix(".ts") || lower.hasSuffix(".m3u8") || lower.hasSuffix(".key") else { return nil }
        stateLock.lock()
        let remembered = lastPlaylistBase
        stateLock.unlock()
        guard let remembered = remembered,
              let resolved = URL(string: path, relativeTo: remembered.base)?.absoluteURL,
              ["http", "https"].contains(resolved.scheme?.lowercased() ?? ""),
              resolved.host != nil else { return nil }
        return (resolved, remembered.token)
    }

    /// 上游响应头值去 CR/LF，防响应头注入串行。
    private static func sanitizeHeaderValue(_ v: String) -> String {
        v.replacingOccurrences(of: "\r", with: " ")
         .replacingOccurrences(of: "\n", with: " ")
         .trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Flutter 插件入口

/// play channel：prepare() / setPlaybackHeaders() / openNativeFallback()；
/// playEvents EventChannel：代理脱敏日志行（stage=proxy / proxy-prepare）。
final class CatHLSProxyPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    private static let shared = CatHLSProxyPlugin()

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "com.catflix.catflix/play",
                                           binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(shared, channel: channel)
        let events = FlutterEventChannel(name: "com.catflix.catflix/playEvents",
                                         binaryMessenger: registrar.messenger())
        events.setStreamHandler(shared)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        let headers = (args["headers"] as? [String: Any] ?? [:])
            .reduce(into: [String: String]()) { $0[$1.key] = String(describing: $1.value) }
        switch call.method {
        case "prepare":
            let url = args["url"] as? String ?? ""
            let forceDirect = args["forceDirect"] as? Bool ?? false
            let stripAds = args["stripAds"] as? Bool ?? false
            result(CatHLSProxyServer.shared.prepare(url: url, headers: headers,
                                                    forceDirect: forceDirect,
                                                    stripAds: stripAds))
        case "proxyResource":
            // R60 fm.res 本地网关（见 proxyResource 注释）。
            let url = args["url"] as? String ?? ""
            result(CatHLSProxyServer.shared.proxyResource(url: url, headers: headers))
        case "setPlaybackHeaders":
            CatHLSProxyServer.shared.setHeaders(headers)
            result(true)
        case "openNativeFallback":
            // 原生 AVPlayer 回退入口占位（播放器实例由 player_page 侧管理）。
            result(false)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    func onListen(withArguments arguments: Any?,
                  eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        CatHLSProxyServer.shared.setEventSink { line in events(line) }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        CatHLSProxyServer.shared.setEventSink(nil)
        return nil
    }
}
