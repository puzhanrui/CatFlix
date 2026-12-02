import Foundation

/// 猫源 /play 解析结果：真实地址 + CDN 防盗链所需请求头。
/// header 里的 Referer / Cookie 是播放能否成功的关键，必须原样透传到播放器。
struct PlayResult {
    let url: String
    let headers: [String: String]
}

// 通过本地 HTTP 调用 Node 猫源（Fastify 服务端）的 spider 接口。
//
// Fastify 猫源把影视接口挂在 /spider/{siteKey}/{type} 前缀下，全部为 POST + JSON body：
//   POST /spider/{key}/{type}/home
//   POST /spider/{key}/{type}/category   { cateId/id/tid, page }
//   POST /spider/{key}/{type}/detail     { id }
//   POST /spider/{key}/{type}/search     { kw }
//   POST /spider/{key}/{type}/play       { flag, id }
// 站点清单来自 GET /config -> video.sites[]，每个 site.api 形如 /spider/xxx/3。
//
// 返回体就是标准猫影视 JSON（class/list/vod_* 字段），可直接映射到 CatFlix 模型。
final class NodeCatClient {

    static let shared = NodeCatClient()

    /// v35：引擎未就绪日志节流。fan-out 下大量请求会同时撞上未启动的引擎，
    /// 5s 内只写一条 debug，防止日志刷屏；每个请求仍照常抛 NodeError.notReady。
    private let notReadyLogLock = NSLock()
    private var lastNotReadyLogUptime: UInt64 = 0
    private static let notReadyLogIntervalNs: UInt64 = 5 * 1_000_000_000

    private func logEngineNotReadyOnce(_ endpoint: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        notReadyLogLock.lock()
        let shouldLog: Bool
        if lastNotReadyLogUptime == 0 || now - lastNotReadyLogUptime >= Self.notReadyLogIntervalNs {
            lastNotReadyLogUptime = now
            shouldLog = true
        } else {
            shouldLog = false
        }
        notReadyLogLock.unlock()
        guard shouldLog else { return }
        AppLogger.shared.log(.debug, "引擎未就绪，跳过 \(endpoint) 请求（5s 内仅记一次）",
                             screen: "引擎", operation: endpoint)
    }

    private var baseURL: String { NodeRunner.shared.baseURL }

    // MARK: - 站点清单

    struct Site: Codable, Identifiable {
        let key: String
        let name: String
        let type: Int
        let api: String
        let searchable: Int?
        let filterable: Int?
        var id: String { key }
    }

    private struct ConfigResponse: Codable {
        let video: Video?
        struct Video: Codable { let sites: [Site]? }
    }

    /// 可搜索站点（搜索 / 豆瓣 / 播放链路专用）。配置站点 searchable=0 会被剔除。
    func fetchSites() async throws -> [Site] {
        guard await NodeRunner.shared.ensureStarted() else {
            throw NodeError.notReady
        }
        let data = try await post("/config", body: [:], method: "GET")
        return try Self.decodeSites(data, filterSearchable: true)
    }

    /// 只发一次 GET /config，绝不触发 ensureStarted()。
    /// 热换源在 reload 之前需要读旧站点集合；此时 engineState 可能仍是 .failed，
    /// 若走 ensureStarted 会命中 performStart → reload(主 index.js)，把待换的源交叉覆盖。
    func fetchAllSitesIfReady() async throws -> [Site] {
        let data = try await post("/config", body: [:], method: "GET")
        return try Self.decodeSites(data, filterSearchable: false)
    }

    /// /config 全量站点（菜单 / 源列表专用），含 searchable=0 的「配置|中心」。
    /// 调用方必须自行保证不把配置站点当视频源（激活源选择、搜索池均已硬化）。
    func fetchAllSites() async throws -> [Site] {
        guard await NodeRunner.shared.ensureStarted() else {
            throw NodeError.notReady
        }
        let data = try await post("/config", body: [:], method: "GET")
        return try Self.decodeSites(data, filterSearchable: false)
    }

    /// 唯一解码口：fetchSites / fetchAllSites 共用，避免两处过滤规则跑偏。
    /// internal 而非 private 是为了让单测能直接喂 mock /config JSON。
    static func decodeSites(_ data: Data, filterSearchable: Bool) throws -> [Site] {
        let cfg = try JSONDecoder().decode(ConfigResponse.self, from: data)
        let all = cfg.video?.sites ?? []
        return filterSearchable ? all.filter { $0.searchable != 0 } : all
    }

    // MARK: - 内容接口

    func home(site: Site) async throws -> (items: [VideoItem], classes: [VodClass]?) {
        let data = try await call(site, "home", [:])
        return decodeList(data)
    }

    func category(site: Site, cateId: String, page: Int) async throws -> (items: [VideoItem], classes: [VodClass]?) {
        let body: [String: Any] = ["cateId": cateId, "id": cateId, "tid": cateId, "page": page, "pg": page]
        let data = try await call(site, "category", body)
        return decodeList(data)
    }

    /// v51：单源搜索超时（秒）。透传式搜索 + 全并发 + 逐源增量：
    /// 快源 0.3-3s 先出，慢源最多 20s 自行放弃（v50 的 10s → 20s），
    /// 与 Net.searchSession.timeoutIntervalForRequest 一致，正片 / 网盘 / 直链慢源不再被误杀。
    /// 仅用于 search；详情 /play /config 走 call/post 默认 8s，播放链路不受影响。
    private static let searchTimeout: TimeInterval = 20

    // v34：仅详情接口提高超时并做一次瞬时失败重试；搜索 / 播放 / 站点清单全部沿用原策略。
    /// 详情单请求超时（秒）：慢源详情解析常比 8s 略长，放宽到 15s。
    private static let detailTimeout: TimeInterval = 15
    /// 两次详情请求之间的退避（纳秒）：0.3s，给瞬时抖动留恢复窗口。
    private static let retryDelayNs: UInt64 = 300_000_000

    /// - session: 由 ApiService.search 传入 Net.searchSession；默认 Net.session 兼容其他调用方。
    func search(site: Site, keyword: String,
                session: URLSession = Net.session) async throws -> [VideoItem] {
        let data = try await call(site, "search", ["kw": keyword, "key": keyword],
                                  timeout: Self.searchTimeout, session: session)
        return decodeList(data).items
    }

    func detail(site: Site, id: String) async throws -> VodDetail? {
        // v34：仅这里走「15s 超时 + 单次瞬时失败重试」，下方宽容解析逻辑完全不动。
        let data = try await callDetailWithRetry(site, id)
        let dec = JSONDecoder()
        if let resp = try? dec.decode(VodDetailResponse.self, from: data) {
            return resp.list.first
        }
        // 有些站点详情直接返回单个对象或 list 里字段不同，做宽容解析
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var d = VodDetail(vod_id: id, vod_name: "", vod_pic: "")
            d.vod_id = flex(obj["vod_id"]) ?? id
            d.vod_name = flex(obj["vod_name"]) ?? ""
            d.vod_pic = flex(obj["vod_pic"]) ?? ""
            d.vod_content = flex(obj["vod_content"])
            d.vod_play_url = flex(obj["vod_play_url"])
            d.vod_play_from = flex(obj["vod_play_from"])
            d.vod_director = flex(obj["vod_director"])
            d.vod_actor = flex(obj["vod_actor"])
            d.type_name = flex(obj["type_name"])
            if !d.vod_name.isEmpty { return d }
        }
        return nil
    }

    /// v34：详情专用请求——15s 超时，瞬时失败（5xx / 网络抖动）退避 0.3s 后重试一次。
    /// 非瞬时错误立即抛出；第 2 次失败记 error 并抛出。与 call()/post() 默认 8s 完全隔离。
    private func callDetailWithRetry(_ site: Site, _ id: String) async throws -> Data {
        // 与原 call(site,"detail") 行为一致：请求前确保引擎就绪。
        guard await NodeRunner.shared.ensureStarted() else {
            throw NodeError.notReady
        }
        let path = "\(site.api)/detail"
        let body: [String: Any] = ["id": id, "ids": id]
        do {
            return try await post(path, body: body, method: "POST", timeout: Self.detailTimeout)
        } catch {
            guard Self.isRetryableTransient(error) else { throw error }
            AppLogger.shared.log(.warn,
                                 "detail 瞬时失败，重试1次：\(Self.briefError(error))",
                                 screen: "猫源详情", operation: "detailRetry")
            try await Task.sleep(nanoseconds: Self.retryDelayNs)
            do {
                return try await post(path, body: body, method: "POST", timeout: Self.detailTimeout)
            } catch {
                AppLogger.shared.log(.error,
                                     "detail 重试仍失败：\(Self.briefError(error))",
                                     screen: "猫源详情", operation: "detailRetry")
                throw error
            }
        }
    }

    /// 仅把明确的瞬时错误判定为可重试：5xx 服务端错误 + 常见网络抖动 URLError。
    /// Swift 5.9 / iOS 15.3 兼容写法：URLError.Code 用 == 逐项比较，不用 @unknown。
    private static func isRetryableTransient(_ error: Error) -> Bool {
        if case NodeError.http(let code, _, _) = error {
            return code == 500 || code == 502 || code == 503 || code == 504
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .secureConnectionFailed,
                 .serverCertificateUntrusted, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost, .cannotLoadFromNetwork:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// 日志里只保留错误类型 + code / path，绝不含响应体、Cookie、凭证。
    private static func briefError(_ error: Error) -> String {
        if case NodeError.http(let code, let path, _) = error {
            return "http(\(code),\(path))"
        }
        if let urlError = error as? URLError {
            return "URLError(\(urlError.code.rawValue))"
        }
        return "\(type(of: error))"
    }

    /// 解析真实播放地址。猫源 play 接口返回 {url:"...", header:{Referer, Cookie, ...}}。
    /// header 是 CDN 防盗链必需（实测不带 → 403，带完整 → 200），必须原样带回播放器。
    func playURL(site: Site, flag: String, id: String) async throws -> PlayResult? {
        AppLogger.shared.log(.info, "play 接口请求：site=\(site.key) flag=\(flag)",
                             screen: "猫源详情", operation: "playURL")
        let data = try await call(site, "play", ["flag": flag, "id": id])
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            AppLogger.shared.log(.warn, "play 返回非 JSON", screen: "猫源详情", operation: "playURL")
            WatchdogSnapshot.shared.mark(.playParsed, operation: "play 返回非 JSON")
            return nil
        }
        for k in ["url", "playUrl", "jxUrl", "play_url"] {
            if let s = flex(obj[k]), !s.isEmpty {
                // 猫影视常见前缀：jx|m3u8|mp4 等，取真正地址部分。
                // header 字段名各源不一（header / headers / playHeaders / data.header），
                // 且可能是字典、数组或 "Referer=x&Cookie=y" 字符串，统一宽容解析。
                var headers = parsePlayHeaders(obj["header"] ?? obj["headers"] ?? obj["playHeaders"])
                if headers.isEmpty, let data = obj["data"] as? [String: Any] {
                    headers = parsePlayHeaders(data["header"] ?? data["headers"])
                }
                let result = PlayResult(url: cleanPlayURL(s), headers: headers)
                AppLogger.shared.log(.info,
                                     "play 解析成功：header 数=\(result.headers.count) keys=\(result.headers.keys.sorted().joined(separator: ","))",
                                     screen: "猫源详情", operation: "playURL")
                WatchdogSnapshot.shared.mark(.playParsed, operation: "play 解析成功")
                return result
            }
        }
        AppLogger.shared.log(.warn, "play 未解析出地址字段", screen: "猫源详情", operation: "playURL")
        WatchdogSnapshot.shared.mark(.playParsed, operation: "play 未解析出地址")
        return nil
    }

    /// 解析 /play 响应里的 header：键名原样保留，值转字符串；缺失 / 异常返回空字典。
    /// 兼容三种真实形态：字典、[{key,value}] 数组、"Referer=x&Cookie=y" 查询串（含 JSON 字符串）。
    private func parsePlayHeaders(_ value: Any?) -> [String: String] {
        guard let value = value else { return [:] }
        var result: [String: String] = [:]

        func put(_ rawKey: Any?, _ rawValue: Any?) {
            guard let key = self.flex(rawKey), !key.isEmpty,
                  let text = self.flex(rawValue), !text.isEmpty else { return }
            result[key] = text
        }

        if let dict = value as? [String: Any] {
            for (key, raw) in dict {
                if let nested = raw as? [String: Any],
                   let inner = nested["value"] ?? nested["val"] {
                    put(key, inner)
                } else {
                    put(key, raw)
                }
            }
            return result
        }

        if let array = value as? [[String: Any]] {
            for item in array {
                put(item["key"] ?? item["name"] ?? item["k"],
                    item["value"] ?? item["val"] ?? item["v"])
            }
            return result
        }

        if let text = flex(value), !text.isEmpty {
            for pair in text.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1,
                                       omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                put(String(parts[0]).trimmingCharacters(in: .whitespaces),
                    String(parts[1]).trimmingCharacters(in: .whitespaces))
            }
            if result.isEmpty,
               let data = text.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data) {
                return parsePlayHeaders(nested)
            }
            return result
        }

        return result
    }

    private func cleanPlayURL(_ raw: String) -> String {
        var s = raw
        // 去掉 "jx$$" / "$" 前缀标记
        if let idx = s.range(of: "$$") { s = String(s[idx.upperBound...]) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 底层请求

    private func call(_ site: Site,
                      _ endpoint: String,
                      _ body: [String: Any],
                      timeout: TimeInterval = 8,
                      session: URLSession = Net.session) async throws -> Data {
        guard await NodeRunner.shared.ensureStarted() else {
            logEngineNotReadyOnce(endpoint)
            throw NodeError.notReady
        }
        let path = "\(site.api)/\(endpoint)"
        do {
            return try await post(path, body: body, method: "POST", timeout: timeout,
                                  session: session)
        } catch {
            // v57：本地引擎路由层未注册时整批源会同时 404 Route not found
            // （Safe Mode 仅保留 /config、冷启动脚本未建全 /spider 路由）。
            // 降级 debug 防止几十条 error 刷屏；由 MatchCollector 统计后触发一次自愈重载。
            if NodeError.isRouteNotFound(error) {
                AppLogger.shared.log(.debug, "猫源 \(endpoint) 路由未注册（待引擎自愈）：\(Self.briefError(error))",
                                     screen: "猫源", operation: "routeMissing")
            } else if !Task.isCancelled {
                // 取消（换词 / 切页）属正常流程，不再以 error 刷屏。
                AppLogger.shared.log(.error, "猫源 \(endpoint) 请求失败：\(error.localizedDescription)",
                                     screen: "猫源", operation: endpoint)
            }
            throw error
        }
    }

    private func post(_ path: String,
                      body: [String: Any],
                      method: String,
                      timeout: TimeInterval = 8,
                      session: URLSession = Net.session) async throws -> Data {
        // 站点 api 来自 /config，可能含空格 / 中文 / 特殊字符，直接 URL(string:) 会返回 nil → badURL。
        // 按 path 规则编码并保留 "/"（urlPathAllowed 含斜杠），search/detail/play 全部受益。
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        guard let url = URL(string: baseURL + encodedPath) else { throw NodeError.badURL }
        var req = URLRequest(url: url)
        req.httpMethod = method
        // 默认 8s 供详情 / 播放 / 站点清单复用；搜索显式传 20s（v51，与 searchTimeout 一致）。
        req.timeoutInterval = timeout
        if method == "POST" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        // v50：搜索由调用方传入 Net.searchSession；其余接口用默认 Net.session，行为不变。
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let msg = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw NodeError.http(http.statusCode, path, msg)
        }
        return data
    }

    // MARK: - 解析

    private func decodeList(_ data: Data) -> (items: [VideoItem], classes: [VodClass]?) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], nil)
        }
        var classes: [VodClass]?
        if let cls = obj["class"] as? [[String: Any]] {
            classes = cls.compactMap { c in
                guard let tid = flex(c["type_id"]), let name = flex(c["type_name"]) else { return nil }
                return VodClass(type_id: tid, type_name: name)
            }
        }
        guard let list = obj["list"] as? [[String: Any]] else { return ([], classes) }
        let items: [VideoItem] = list.compactMap { d in
            guard let id = flex(d["vod_id"]) else { return nil }
            return VideoItem(
                vod_id: id,
                vod_name: flex(d["vod_name"]) ?? "",
                vod_pic: flex(d["vod_pic"]) ?? "",
                vod_remarks: flex(d["vod_remarks"]),
                type_name: flex(d["type_name"]),
                vod_year: flex(d["vod_year"])
            )
        }
        return (items, classes)
    }

    private func flex(_ value: Any?) -> String? {
        guard let v = value else { return nil }
        if let s = v as? String { return s.isEmpty ? nil : s }
        if let i = v as? Int { return String(i) }
        if let d = v as? Double {
            let s = String(d)
            return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
        }
        return "\(v)"
    }
}

enum NodeError: LocalizedError {
    case notReady
    case badURL
    case http(Int, String, String)

    var errorDescription: String? {
        switch self {
        case .notReady: return "Node.js 猫源引擎尚未就绪（正在首次启动，请稍候重试）"
        case .badURL: return "猫源接口地址无效"
        case .http(let code, let path, let msg): return "猫源接口 \(path) 返回 \(code)：\(msg)"
        }
    }
}

extension NodeError {
    /// v57：识别本地 Fastify 引擎「路由层未注册」的 404。
    /// 响应体形如 {"message":"Route POST:/spider/xxx/3/search not found",...}，
    /// 由 engine-boot.js 的 Safe Server 对未注册路由统一返回；
    /// 与源站业务 404（"站源不存在"）严格区分，避免误触发引擎自愈。
    static func isRouteNotFound(_ error: Error) -> Bool {
        guard case NodeError.http(let code, _, let message) = error, code == 404 else { return false }
        return message.contains("Route") && message.localizedCaseInsensitiveContains("not found")
    }
}
