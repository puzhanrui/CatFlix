import Foundation

// MARK: - 宽容解码工具
// 代理返回的字段类型经常不稳定（数字/字符串互串、字段缺失），统一宽容解码，
// 禁止强制解包与强转，避免单条坏数据导致整页解析失败（K3）。

private func flexString<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> String {
    if let s = try? c.decode(String.self, forKey: key) { return s }
    if let i = try? c.decode(Int.self, forKey: key) { return String(i) }
    if let d = try? c.decode(Double.self, forKey: key) {
        let s = String(d)
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }
    return ""
}

private func flexInt<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Int {
    if let i = try? c.decode(Int.self, forKey: key) { return i }
    if let d = try? c.decode(Double.self, forKey: key) { return Int(d) }
    if let s = try? c.decode(String.self, forKey: key), let i = Int(s) { return i }
    return 0
}

private func flexDouble<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Double {
    if let d = try? c.decode(Double.self, forKey: key) { return d }
    if let i = try? c.decode(Int.self, forKey: key) { return Double(i) }
    if let s = try? c.decode(String.self, forKey: key), let d = Double(s) { return d }
    return 0
}

private func flexIntArray<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> [Int] {
    if let arr = try? c.decode([Int].self, forKey: key) { return arr }
    if let strings = try? c.decode([String].self, forKey: key) {
        return strings.compactMap { Int($0) }
    }
    return []
}

// MARK: - 错误类型

enum TmdbError: LocalizedError {
    case badURL
    case http(Int)
    case decoding
    case noData
    case disabled

    var errorDescription: String? {
        switch self {
        case .badURL: return "TMDB 接口地址无效"
        case .http(let code): return "TMDB 接口返回 \(code)"
        case .decoding: return "TMDB 数据格式异常"
        case .noData: return "TMDB 返回空数据"
        case .disabled: return "TMDB 数据源已关闭"
        }
    }
}

// MARK: - 条目模型

struct TmdbMedia: Identifiable, Codable, Hashable {
    var id: Int = 0
    var mediaType: String = "movie"
    var title: String = ""
    var originalTitle: String = ""
    var overview: String = ""
    var posterPath: String = ""
    var backdropPath: String = ""
    var voteAverage: Double = 0
    var voteCount: Int = 0
    var releaseDate: String = ""
    var genreIds: [Int] = []

    enum CodingKeys: String, CodingKey {
        case id, title, name, overview
        case originalTitle = "original_title"
        case originalName = "original_name"
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case voteAverage = "vote_average"
        case voteCount = "vote_count"
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case genreIds = "genre_ids"
        case mediaType = "media_type"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = flexInt(c, .id)
        title = flexString(c, .title)
        if title.isEmpty { title = flexString(c, .name) }
        originalTitle = flexString(c, .originalTitle)
        if originalTitle.isEmpty { originalTitle = flexString(c, .originalName) }
        overview = flexString(c, .overview)
        posterPath = flexString(c, .posterPath)
        backdropPath = flexString(c, .backdropPath)
        voteAverage = flexDouble(c, .voteAverage)
        voteCount = flexInt(c, .voteCount)
        releaseDate = flexString(c, .releaseDate)
        if releaseDate.isEmpty { releaseDate = flexString(c, .firstAirDate) }
        genreIds = flexIntArray(c, .genreIds)

        let rawType = flexString(c, .mediaType).lowercased()
        if rawType == "movie" || rawType == "tv" {
            mediaType = rawType
        } else {
            // 端点已知时由服务层显式写入；这里用是否有 first_air_date 做兜底判断。
            let hasFirstAir = (try? c.decode(String.self, forKey: .firstAirDate)) != nil
            mediaType = hasFirstAir ? "tv" : "movie"
        }
    }

    /// 手动编码存储属性：CodingKeys 里的 name / originalName / firstAirDate
    /// 只是解码别名，无对应存储属性，故必须自定义 encode(to:) 才满足 Encodable。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(mediaType, forKey: .mediaType)
        try c.encode(title, forKey: .title)
        try c.encode(originalTitle, forKey: .originalTitle)
        try c.encode(overview, forKey: .overview)
        try c.encode(posterPath, forKey: .posterPath)
        try c.encode(backdropPath, forKey: .backdropPath)
        try c.encode(voteAverage, forKey: .voteAverage)
        try c.encode(voteCount, forKey: .voteCount)
        try c.encode(releaseDate, forKey: .releaseDate)
        try c.encode(genreIds, forKey: .genreIds)
    }

    func isMovie() -> Bool { mediaType == "movie" }

    func displayName() -> String {
        if !title.isEmpty { return title }
        if !originalTitle.isEmpty { return originalTitle }
        return "未命名作品"
    }

    func year() -> String {
        guard releaseDate.count >= 4 else { return "最新" }
        return String(releaseDate.prefix(4))
    }

    /// 仅用于海报墙 UI 展示（K5）：禁止直接传入猫源详情/播放链路。
    func toVideoItem() -> VideoItem {
        let rating = voteAverage > 0 ? String(format: "★ %.1f", voteAverage) : ""
        return VideoItem(
            vod_id: "tmdb-\(mediaType)-\(id)",
            vod_name: displayName(),
            vod_pic: TmdbImage.posterURL(posterPath)?.absoluteString ?? "",
            vod_remarks: rating.isEmpty ? nil : rating,
            type_name: isMovie() ? "电影" : "剧集",
            vod_year: year()
        )
    }
}

// MARK: - 详情相关模型

struct TmdbGenre: Codable, Hashable {
    var id: Int = 0
    var name: String = ""

    enum CodingKeys: String, CodingKey { case id, name }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = flexInt(c, .id)
        name = flexString(c, .name)
    }
}

struct TmdbCredit: Codable, Hashable {
    var id: Int = 0
    var name: String = ""
    var character: String = ""
    var job: String = ""
    var profilePath: String = ""
    var order: Int = 0

    enum CodingKeys: String, CodingKey {
        case id, name, character, job, order
        case profilePath = "profile_path"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = flexInt(c, .id)
        name = flexString(c, .name)
        character = flexString(c, .character)
        job = flexString(c, .job)
        profilePath = flexString(c, .profilePath)
        order = flexInt(c, .order)
    }
}

struct TmdbDetail {
    var base: TmdbMedia = TmdbMedia()
    var genres: [TmdbGenre] = []
    var runtime: Int = 0
    var numberOfSeasons: Int = 0
    var numberOfEpisodes: Int = 0
    var status: String = ""
    var credits: [TmdbCredit] = []

    func genreNames() -> [String] {
        genres.map(\.name).filter { !$0.isEmpty }
    }
}

// MARK: - 首页缓存 DTO

/// 首页推荐快照：只编码可重建的数据，不保存 Feed 的 error/loading 等纯 UI 态。
struct HomeFeedSnapshot: Codable {
    var savedAt: Date
    var feeds: [CachedFeed]
}

/// 单个栏目缓存：id/title 与 DiscoverView.Feed 对应，items 直接复用 TmdbMedia。
struct CachedFeed: Codable {
    let id: String
    let title: String
    var items: [TmdbMedia]
}
