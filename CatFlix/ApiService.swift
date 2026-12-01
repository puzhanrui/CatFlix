import Foundation

// 猫源网络层：根据源类型自动分流——苹果CMS 走 HTTP 接口，Node 订阅源走本地 HTTP 桥接。
// JSCore 路线已废弃：iOS15 JSCore 不支持脚本里的后行断言且无 spider 接口，
// 任何路径遇到 isJSSource 都封死（返回空/throw），绝不加载 JS 脚本。
final class ApiService {

    /// JSCore 路线已废弃：封死 JS 源并记录日志，避免走回"未找到导出的 spider"死路。
    private static func logDeprecatedJS(_ operation: String) {
        AppLogger.shared.log(.warn, "JSCore 路线已废弃，忽略 JS 源请求：\(operation)",
                             screen: "猫源", operation: "isJSSource")
    }

    static func fetchList(source: MaoSource, typeId: String?, page: Int) async throws
        -> (items: [VideoItem], classes: [VodClass]?) {
        if source.isNodeSource {
            guard let ns = source.nodeSite else { return ([], nil) }
            let site = NodeCatClient.Site(key: ns.key, name: source.name, type: 3,
                                          api: ns.apiPath, searchable: 1, filterable: 1)
            if let tid = typeId, !tid.isEmpty {
                return try await NodeCatClient.shared.category(site: site, cateId: tid, page: page)
            }
            return try await NodeCatClient.shared.home(site: site)
        }
        if source.isJSSource {
            Self.logDeprecatedJS("fetchList")
            return ([], nil)
        }
        guard var components = URLComponents(string: source.api) else {
            throw URLError(.badURL)
        }
        var items = [URLQueryItem(name: "ac", value: "list"),
                     URLQueryItem(name: "pg", value: "\(page)")]
        if let typeId = typeId, !typeId.isEmpty {
            items.append(URLQueryItem(name: "t", value: typeId))
        }
        components.queryItems = items
        guard let url = components.url else { throw URLError(.badURL) }
        let (data, _) = try await Net.session.data(from: url)
        let response = try JSONDecoder().decode(VodListResponse.self, from: data)
        return (response.list, response.class)
    }

    static func fetchDetail(source: MaoSource, id: String) async throws -> VodDetail? {
        if source.isNodeSource, let ns = source.nodeSite {
            let site = NodeCatClient.Site(key: ns.key, name: source.name, type: 3,
                                          api: ns.apiPath, searchable: 1, filterable: 1)
            return try await NodeCatClient.shared.detail(site: site, id: id)
        }
        if source.isJSSource {
            Self.logDeprecatedJS("fetchDetail")
            return nil
        }
        guard var components = URLComponents(string: source.api) else {
            throw URLError(.badURL)
        }
        components.queryItems = [
            URLQueryItem(name: "ac", value: "detail"),
            URLQueryItem(name: "ids", value: id)
        ]
        guard let url = components.url else { throw URLError(.badURL) }
        let (data, _) = try await Net.session.data(from: url)
        let response = try JSONDecoder().decode(VodDetailResponse.self, from: data)
        return response.list.first
    }

    /// v50：搜索链路（node 源 + 网络源）统一走短超时的 Net.searchSession，
    /// 与 fetchList / fetchDetail / 播放的 Net.session 长超时隔离；其余方法不动。
    static func search(source: MaoSource, keyword: String, page: Int = 1) async throws -> [VideoItem] {
        if source.isNodeSource, let ns = source.nodeSite {
            let site = NodeCatClient.Site(key: ns.key, name: source.name, type: 3,
                                          api: ns.apiPath, searchable: 1, filterable: 1)
            return try await NodeCatClient.shared.search(site: site, keyword: keyword,
                                                          session: Net.searchSession)
        }
        if source.isJSSource {
            Self.logDeprecatedJS("search")
            return []
        }
        guard var components = URLComponents(string: source.api) else {
            throw URLError(.badURL)
        }
        components.queryItems = [
            URLQueryItem(name: "ac", value: "search"),
            URLQueryItem(name: "wd", value: keyword),
            URLQueryItem(name: "pg", value: "\(page)")
        ]
        guard let url = components.url else { throw URLError(.badURL) }
        // v50：仅搜索改走 10s 短超时会话，避免慢源拖慢整批；详情 / 播放仍用 Net.session。
        let (data, _) = try await Net.searchSession.data(from: url)
        let response = try JSONDecoder().decode(VodListResponse.self, from: data)
        return response.list
    }

    // 详情页：先取详情，优先解析 vod_play_url；Node 源为空时再调用 /play 兜底。
    // JSCore 路线已废弃，不再有 playerContent 兜底。
    static func resolvePlayGroups(source: MaoSource, id: String) async throws
        -> (detail: VodDetail?, groups: [PlayGroup]) {
        let detail = try await fetchDetail(source: source, id: id)
        // 猫源的 vod_play_url 是内部 token，必须配合 vod_play_from（线路名）才能解析
        var groups = parsePlayUrl(detail?.vod_play_url ?? "",
                                 from: detail?.vod_play_from,
                                 isNodeSource: source.isNodeSource)

        // Node 猫源：用 /play 接口解析真实播放地址
        if groups.isEmpty, source.isNodeSource, let ns = source.nodeSite {
            let site = NodeCatClient.Site(key: ns.key, name: source.name, type: 3,
                                          api: ns.apiPath, searchable: 1, filterable: 1)
            if let play = try await NodeCatClient.shared.playURL(site: site, flag: "", id: id),
               !play.url.isEmpty {
                groups = [PlayGroup(name: "线路1",
                                    episodes: [PlayEpisode(name: "播放", url: play.url,
                                                           headers: play.headers)])]
            }
        }

        if source.isJSSource {
            Self.logDeprecatedJS("resolvePlayGroups")
        }

        return (detail, groups)
    }
}
