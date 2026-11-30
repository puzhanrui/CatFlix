import Foundation

/// TMDB 网络层（K1 / K3 / P-06）。
/// 所有请求走现有 Net.session（trust-all），设置显式 timeout；
/// 任何失败抛 TmdbError，由视图层降级为占位 + 重试，绝不空白页、绝不强制解包。
final class TmdbService {
    static let shared = TmdbService()

    private let session: URLSession = Net.session
    private let decoder = JSONDecoder()
    private let requestTimeout: TimeInterval = 20

    private init() {}

    // MARK: - 栏目

    func fetchNowPlaying(page: Int = 1) async throws -> [TmdbMedia] {
        try await fetchList("movie/now_playing", page: page)
    }

    func fetchPopularMovies(page: Int = 1) async throws -> [TmdbMedia] {
        try await fetchList("movie/popular", page: page)
    }

    func fetchPopularTV(page: Int = 1) async throws -> [TmdbMedia] {
        try await fetchList("tv/popular", page: page)
    }

    func fetchTopRated(page: Int = 1) async throws -> [TmdbMedia] {
        try await fetchList("movie/top_rated", page: page)
    }

    // MARK: - 详情 / 搜索

    func fetchDetail(_ media: TmdbMedia) async throws -> TmdbDetail {
        try await fetchDetail(mediaType: media.mediaType, id: media.id)
    }

    func fetchDetail(mediaType: String, id: Int) async throws -> TmdbDetail {
        let safeType = mediaType == "tv" ? "tv" : "movie"
        let data = try await request("\(safeType)/\(id)", query: [
            URLQueryItem(name: "append_to_response", value: "credits")
        ])
        guard let payload = try? decoder.decode(DetailPayload.self, from: data) else {
            throw TmdbError.decoding
        }
        var detail = TmdbDetail(
            base: payload.base,
            genres: payload.genres,
            runtime: payload.runtime,
            numberOfSeasons: payload.numberOfSeasons,
            numberOfEpisodes: payload.numberOfEpisodes,
            status: payload.status,
            credits: []
        )
        // 端点已知，覆盖兜底判断的 mediaType。
        detail.base.mediaType = safeType
        let cast = Array(payload.credits.cast.prefix(12))
        let directors = payload.credits.crew.filter {
            $0.job.lowercased().contains("director")
        }
        detail.credits = cast + directors
        return detail
    }

    func search(query: String, page: Int = 1) async throws -> [TmdbMedia] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        let data = try await request("search/multi", query: [
            URLQueryItem(name: "query", value: keyword),
            URLQueryItem(name: "page", value: "\(max(1, page))"),
            URLQueryItem(name: "include_adult", value: "false")
        ])
        guard let response = try? decoder.decode(MediaList.self, from: data) else {
            throw TmdbError.decoding
        }
        // search/multi 会返回 person 等非影视条目，过滤掉。
        return response.results.filter {
            ($0.mediaType == "movie" || $0.mediaType == "tv") && $0.id > 0
        }
    }

    // MARK: - 图片 URL（就近转发，保证全工程只有 TmdbImage 构造图片地址）

    func posterURL(_ path: String?, _ size: String = "w342") -> URL? {
        TmdbImage.posterURL(path, size)
    }

    func backdropURL(_ path: String?, _ size: String = "w780") -> URL? {
        TmdbImage.backdropURL(path, size)
    }

    // MARK: - 底层请求

    private func fetchList(_ endpoint: String, page: Int) async throws -> [TmdbMedia] {
        let data = try await request(endpoint, query: [
            URLQueryItem(name: "page", value: "\(max(1, page))")
        ])
        guard let response = try? decoder.decode(MediaList.self, from: data) else {
            throw TmdbError.decoding
        }
        return response.results.filter { $0.id > 0 }
    }

    private func request(_ path: String, query: [URLQueryItem]) async throws -> Data {
        // v29：数据源总开关的网络层兜底，一处拦截所有 TMDB 请求（含未来新增调用点）。
        guard TmdbConfig.isEnabled else { throw TmdbError.disabled }
        let base = TmdbConfig.resolvedAPIBase()
        guard var components = URLComponents(string: "\(base)/\(path)") else {
            throw TmdbError.badURL
        }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "api_key", value: TmdbConfig.resolvedAPIKey()),
            URLQueryItem(name: "language", value: TmdbConfig.language)
        ]
        items.append(contentsOf: query)
        components.queryItems = items
        guard let url = components.url else { throw TmdbError.badURL }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = requestTimeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw TmdbError.http(status) }
        guard !data.isEmpty else { throw TmdbError.noData }
        return data
    }
}

// MARK: - 响应载荷（宽容解码）

private struct MediaList: Decodable {
    let results: [TmdbMedia]

    enum CodingKeys: String, CodingKey { case results }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        results = (try? c.decode([TmdbMedia].self, forKey: .results)) ?? []
    }
}

private struct CreditsPayload: Decodable {
    let cast: [TmdbCredit]
    let crew: [TmdbCredit]

    enum CodingKeys: String, CodingKey { case cast, crew }

    init() {
        cast = []
        crew = []
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cast = (try? c.decode([TmdbCredit].self, forKey: .cast)) ?? []
        crew = (try? c.decode([TmdbCredit].self, forKey: .crew)) ?? []
    }
}

private struct DetailPayload: Decodable {
    let base: TmdbMedia
    let genres: [TmdbGenre]
    let runtime: Int
    let numberOfSeasons: Int
    let numberOfEpisodes: Int
    let status: String
    let credits: CreditsPayload

    enum CodingKeys: String, CodingKey {
        case genres, runtime, status, credits
        case numberOfSeasons = "number_of_seasons"
        case numberOfEpisodes = "number_of_episodes"
    }

    init(from decoder: Decoder) throws {
        // 详情 JSON 与条目 JSON 字段同源，直接复用宽容解码的 TmdbMedia。
        base = try TmdbMedia(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        genres = (try? c.decode([TmdbGenre].self, forKey: .genres)) ?? []
        runtime = (try? c.decode(Int.self, forKey: .runtime)) ?? 0
        numberOfSeasons = (try? c.decode(Int.self, forKey: .numberOfSeasons)) ?? 0
        numberOfEpisodes = (try? c.decode(Int.self, forKey: .numberOfEpisodes)) ?? 0
        status = (try? c.decode(String.self, forKey: .status)) ?? ""
        credits = (try? c.decode(CreditsPayload.self, forKey: .credits)) ?? CreditsPayload()
    }
}
