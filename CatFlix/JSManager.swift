import Foundation
import CryptoKit

// 管理各个 JS 猫源的引擎实例，负责下载、MD5 校验并加载 JS。
// 标准猫影视/影视仓的 ".js.md5" 源协议：
//   1) 请求 index.js.md5 得到 32 位校验值
//   2) 请求 index.js（去掉 .md5 后缀）得到脚本
//   3) 计算脚本 MD5 与校验值比对，一致才加载（防止脚本损坏/被篡改）
//   4) 缓存 key 带上 md5，源更新后自动失效并重新加载
final class JSManager {
    static let shared = JSManager()
    private var cache: [String: JSSpiderEngine] = [:]
    private let lock = NSLock()

    func engine(for source: MaoSource) async throws -> JSSpiderEngine {
        let isMD5Source = source.api.lowercased().hasSuffix(".md5")

        var cacheKey = source.key
        var expectedMD5: String?

        if isMD5Source {
            expectedMD5 = try await fetchExpectedMD5(from: source.api)
            cacheKey += "::\(expectedMD5!)"
        }

        lock.lock()
        let cached = cache[cacheKey]
        lock.unlock()
        if let hit = cached { return hit }

        // .md5 源去掉尾部后缀得到真实脚本地址；纯 .js 源直接使用
        let jsUrl = isMD5Source ? String(source.api.dropLast(4)) : source.api
        guard let url = URL(string: jsUrl) else {
            throw SpiderError.loadFailed("非法的猫源地址：\(jsUrl)")
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw SpiderError.loadFailed("下载 JS 失败（HTTP \(http.statusCode)）：\(jsUrl)")
        }

        // MD5 校验：不一致则拒绝加载，并给出可诊断的信息
        if let expect = expectedMD5 {
            let actual = Insecure.MD5.hash(data: data)
                .map { String(format: "%02x", $0) }.joined()
            guard actual.lowercased() == expect.lowercased() else {
                throw SpiderError.loadFailed(
                    "MD5 校验失败：期望 \(expect)，实际 \(actual)。脚本与校验文件不一致（源更新中或内容被篡改）"
                )
            }
        }

        guard let code = String(data: data, encoding: .utf8), !code.isEmpty else {
            throw SpiderError.loadFailed("下载到的猫源 JS 为空或非文本内容")
        }
        let engine = try JSSpiderEngine(jsCode: code)

        lock.lock()
        cache[cacheKey] = engine
        lock.unlock()
        return engine
    }

    // 读取 .md5 文件内容。兼容两种常见格式：
    //   "d8e69da8c37a29afe50fdc8de9dbf268"
    //   "d8e69da8c37a29afe50fdc8de9dbf268  index.js"
    private func fetchExpectedMD5(from api: String) async throws -> String {
        guard let url = URL(string: api) else {
            throw SpiderError.loadFailed("非法的 MD5 地址：\(api)")
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw SpiderError.loadFailed("读取 MD5 失败（HTTP \(http.statusCode)）")
        }
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let token = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let hex = token.lowercased().filter { $0.isNumber || "abcdef".contains($0) }
        guard hex.count == 32 else {
            throw SpiderError.loadFailed("MD5 文件内容不是 32 位哈希：\(text.prefix(64))")
        }
        return hex
    }

    // 清除缓存（下拉刷新或切换源时调用）
    func clearCache() {
        lock.lock(); cache.removeAll(); lock.unlock()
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
