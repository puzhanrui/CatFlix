import Foundation

// 猫源网络层：根据源类型自动分流——苹果CMS 走 HTTP 接口，JS 源走 JavaScriptCore 引擎。
final class ApiService {

    static func fetchList(source: MaoSource, typeId: String?, page: Int) async throws
        -> (items: [VideoItem], classes: [VodClass]?) {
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
        let (data, _) = try await URLSession.shared.data(from: url)
        let response = try JSONDecoder().decode(VodListResponse.self, from: data)
        return (response.list, response.class)
    }

    static func fetchDetail(source: MaoSource, id: String) async throws -> VodDetail? {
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
        let (data, _) = try await URLSession.shared.data(from: url)
        let response = try JSONDecoder().decode(VodDetailResponse.self, from: data)
        return response.list.first
    }

    static func search(source: MaoSource, keyword: String, page: Int = 1) async throws -> [VideoItem] {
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
        let (data, _) = try await URLSession.shared.data(from: url)
        let response = try JSONDecoder().decode(VodListResponse.self, from: data)
        return response.list
    }
}
