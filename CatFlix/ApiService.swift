import Foundation

// 猫源网络层：根据源类型自动分流——苹果CMS 走 HTTP 接口，JS 源走 JavaScriptCore 引擎。
final class ApiService {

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
            return try await JSManager.shared.fetchHome(source: source, typeId: typeId, page: page)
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
            return try await JSManager.shared.detail(source: source, id: id)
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

    static func search(source: MaoSource, keyword: String, page: Int = 1) async throws -> [VideoItem] {
        if source.isNodeSource, let ns = source.nodeSite {
            let site = NodeCatClient.Site(key: ns.key, name: source.name, type: 3,
                                          api: ns.apiPath, searchable: 1, filterable: 1)
            return try await NodeCatClient.shared.search(site: site, keyword: keyword)
        }
        if source.isJSSource {
            return try await JSManager.shared.search(source: source, keyword: keyword)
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
        let (data, _) = try await Net.session.data(from: url)
        let response = try JSONDecoder().decode(VodListResponse.self, from: data)
        return response.list
    }

    // 详情页：先取详情，优先解析 vod_play_url；JS 源为空时再调用 playerContent 兜底。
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

        if groups.isEmpty && source.isJSSource {
            if let url = try await JSManager.shared.playUrl(source: source, flag: "", id: id),
               let playable = URL(string: url) {
                groups = [PlayGroup(name: "线路1",
                                    episodes: [PlayEpisode(name: "播放", url: playable.absoluteString)])]
            }
        }

        return (detail, groups)
    }
}
