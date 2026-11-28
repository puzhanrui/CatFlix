import Foundation

// 管理各个 JS 猫源的引擎实例（按 source.key 缓存），负责下载并加载 JS。
final class JSManager {
    static let shared = JSManager()
    private var cache: [String: JSSpiderEngine] = [:]
    private let lock = NSLock()

    func engine(for source: MaoSource) async throws -> JSSpiderEngine {
        lock.lock()
        if let e = cache[source.key] { lock.unlock(); return e }
        lock.unlock()

        let jsUrl = source.api.replacingOccurrences(of: ".md5", with: "")
        guard let url = URL(string: jsUrl) else {
            throw SpiderError.loadFailed("非法的猫源地址：\(source.api)")
        }
        let (data, _) = try await URLSession.shared.data(from: url)
        guard let code = String(data: data, encoding: .utf8), !code.isEmpty else {
            throw SpiderError.loadFailed("下载到的猫源 JS 为空")
        }
        let engine = try JSSpiderEngine(jsCode: code)

        lock.lock()
        cache[source.key] = engine
        lock.unlock()
        return engine
    }

    // 首页：无分类时取 homeContent；有分类时优先 categoryContent，失败回退 homeContent
    func fetchHome(source: MaoSource, typeId: String?, page: Int) async throws
        -> (items: [VideoItem], classes: [VodClass]?) {
        let engine = try await engine(for: source)
        let jsonStr: String
        if let tid = typeId, !tid.isEmpty, engine.hasMethod("categoryContent") {
            jsonStr = try engine.category(tid: tid, page: page)
        } else {
            jsonStr = try engine.home()
        }
        return try decodeList(jsonStr)
    }

    func search(source: MaoSource, keyword: String) async throws -> [VideoItem] {
        let engine = try await engine(for: source)
        let jsonStr = try engine.search(keyword: keyword)
        let (items, _) = try decodeList(jsonStr)
        return items
    }

    func detail(source: MaoSource, id: String) async throws -> VodDetail? {
        let engine = try await engine(for: source)
        let jsonStr = try engine.detail(ids: id)
        guard let data = jsonStr.data(using: .utf8) else { return nil }
        let resp = try JSONDecoder().decode(VodDetailResponse.self, from: data)
        return resp.list.first
    }

    // 解析播放地址：优先从详情的 vod_play_url 取；为空时尝试 playerContent
    func playUrl(source: MaoSource, flag: String, id: String) async throws -> String? {
        let engine = try await engine(for: source)
        guard engine.hasMethod("playerContent") else { return nil }
        let jsonStr = try engine.play(flag: flag, id: id)
        guard let data = jsonStr.data(using: .utf8) else { return nil }
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["url", "playUrl", "jxUrl", "play_url"] {
                if let v = dict[key] as? String, !v.isEmpty { return v }
            }
        }
        return nil
    }

    private func decodeList(_ jsonStr: String) throws
        -> (items: [VideoItem], classes: [VodClass]?) {
        guard let data = jsonStr.data(using: .utf8) else { return ([], nil) }
        let resp = try JSONDecoder().decode(VodListResponse.self, from: data)
        return (resp.list, resp.class)
    }
}
