import Foundation

// 一个影视源（猫源）。JS 源（猫影视系 .js/.js.md5）或苹果CMS v10 HTTP 接口源。
struct MaoSource: Identifiable, Codable, Hashable {
    var key: String
    var name: String
    var api: String
    var searchable: Int = 1
    var isPreset: Bool = false
    var id: String { key }

    // 判断是 JS 爬虫源（猫影视/影视仓系 .js / .js.md5）还是苹果CMS HTTP 接口源
    var isJSSource: Bool {
        let a = api.lowercased()
        return a.hasSuffix(".js") || a.hasSuffix(".js.md5")
    }

    // Node 猫源站点：api 形如 "node://<siteKey>|<spiderApiPath>"
    // 走内嵌 Node.js 运行时 + 本地 HTTP 桥接（NodeCatClient）。
    var isNodeSource: Bool { api.lowercased().hasPrefix("node://") }

    // 配置站点：脚本自带配置入口（searchable=0），只进菜单不进搜索/播放。
    // MaoSource 没有 type 字段，用名字与 key 判定；node:// 源带 node_ 前缀，
    // 因此额外比对解析出的原始 siteKey，避免 "node_baseset" 漏判。
    var isConfigSite: Bool {
        name.contains("配置") || key == "baseset" || nodeSite?.key == "baseset"
    }

    // 解析 node:// 源，返回 (siteKey, spiderApiPath)
    var nodeSite: (key: String, apiPath: String)? {
        guard isNodeSource else { return nil }
        let rest = String(api.dropFirst("node://".count))
        let parts = rest.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let key = String(parts.first ?? "")
        let path = parts.count > 1 ? String(parts[1]) : "/spider/\(key)/3"
        guard !key.isEmpty else { return nil }
        return (key, path)
    }

    enum CodingKeys: String, CodingKey {
        case key, name, api, searchable
    }
}

struct VodClass: Codable, Identifiable, Hashable {
    var type_id: String
    var type_name: String
    var id: String { type_id }

    enum CodingKeys: String, CodingKey { case type_id, type_name }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type_id = flexString(c, .type_id)
        type_name = flexString(c, .type_name)
    }

    init(type_id: String, type_name: String) {
        self.type_id = type_id
        self.type_name = type_name
    }
}

// 猫源返回的 JSON 字段类型经常不稳定（vod_id 可能是数字、字段可能缺失），
// 统一用宽容解码，避免一行数据解析失败导致整页白屏。
private func flexString<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> String {
    if let s = try? c.decode(String.self, forKey: key) { return s }
    if let i = try? c.decode(Int.self, forKey: key) { return String(i) }
    if let d = try? c.decode(Double.self, forKey: key) {
        let s = String(d)
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }
    if let b = try? c.decode(Bool.self, forKey: key) { return b ? "1" : "0" }
    return ""
}

private func flexOptional<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> String? {
    let s = flexString(c, key)
    return s.isEmpty ? nil : s
}

struct VideoItem: Identifiable, Codable, Hashable {
    var vod_id: String
    var vod_name: String
    var vod_pic: String
    var vod_remarks: String?
    var type_name: String?
    var vod_year: String?
    var id: String { vod_id }

    enum CodingKeys: String, CodingKey {
        case vod_id, vod_name, vod_pic, vod_remarks, type_name, vod_year
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vod_id = flexString(c, .vod_id)
        vod_name = flexString(c, .vod_name)
        vod_pic = flexString(c, .vod_pic)
        vod_remarks = flexOptional(c, .vod_remarks)
        type_name = flexOptional(c, .type_name)
        vod_year = flexOptional(c, .vod_year)
    }

    // 方便从收藏 / 历史记录还原成可跳转的条目
    init(vod_id: String,
         vod_name: String,
         vod_pic: String,
         vod_remarks: String? = nil,
         type_name: String? = nil,
         vod_year: String? = nil) {
        self.vod_id = vod_id
        self.vod_name = vod_name
        self.vod_pic = vod_pic
        self.vod_remarks = vod_remarks
        self.type_name = type_name
        self.vod_year = vod_year
    }
}

struct VodDetail: Codable, Identifiable {
    var vod_id: String
    var vod_name: String
    var vod_pic: String
    var vod_content: String?
    var vod_play_url: String?
    var vod_play_from: String?
    var vod_director: String?
    var vod_actor: String?
    var vod_year: String?
    var type_name: String?
    var id: String { vod_id }

    enum CodingKeys: String, CodingKey {
        case vod_id, vod_name, vod_pic, vod_content, vod_play_url, vod_play_from
        case vod_director, vod_actor, vod_year, type_name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vod_id = flexString(c, .vod_id)
        vod_name = flexString(c, .vod_name)
        vod_pic = flexString(c, .vod_pic)
        vod_content = flexOptional(c, .vod_content)
        vod_play_url = flexOptional(c, .vod_play_url)
        vod_play_from = flexOptional(c, .vod_play_from)
        vod_director = flexOptional(c, .vod_director)
        vod_actor = flexOptional(c, .vod_actor)
        vod_year = flexOptional(c, .vod_year)
        type_name = flexOptional(c, .type_name)
    }

    // 便捷成员构造（供 Node 猫源宽容解析使用）
    init(vod_id: String, vod_name: String, vod_pic: String,
         vod_content: String? = nil, vod_play_url: String? = nil, vod_play_from: String? = nil,
         vod_director: String? = nil, vod_actor: String? = nil,
         vod_year: String? = nil, type_name: String? = nil) {
        self.vod_id = vod_id
        self.vod_name = vod_name
        self.vod_pic = vod_pic
        self.vod_content = vod_content
        self.vod_play_url = vod_play_url
        self.vod_play_from = vod_play_from
        self.vod_director = vod_director
        self.vod_actor = vod_actor
        self.vod_year = vod_year
        self.type_name = type_name
    }
}

struct PageInfo: Codable {
    var page: Int?
    var pagecount: Int?
    var pagesize: Int?
    var recordcount: Int?
}

struct VodListResponse: Codable {
    var code: Int?
    var msg: String?
    var list: [VideoItem]
    var `class`: [VodClass]?
    var page: PageInfo?

    enum CodingKeys: String, CodingKey {
        case code, msg, list, page
        case `class`
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try? c.decode(Int.self, forKey: .code)
        msg = try? c.decode(String.self, forKey: .msg)
        list = (try? c.decode([VideoItem].self, forKey: .list)) ?? []
        `class` = try? c.decode([VodClass].self, forKey: .class)
        page = try? c.decode(PageInfo.self, forKey: .page)
    }
}

struct VodDetailResponse: Codable {
    var code: Int?
    var list: [VodDetail]

    enum CodingKeys: String, CodingKey { case code, list }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try? c.decode(Int.self, forKey: .code)
        list = (try? c.decode([VodDetail].self, forKey: .list)) ?? []
    }
}

struct PlayEpisode: Identifiable, Hashable {
    var name: String
    var url: String
    // 猫源 /play 返回的防盗链头（Referer/Cookie/UA）；默认空，兼容其他构造点。
    var headers: [String: String] = [:]
    var id: String { url }
}

struct PlayGroup: Identifiable, Hashable {
    var name: String
    var episodes: [PlayEpisode]
    var id: String { name }
}

// 解析 vod_play_url。
// 格式： 线路1$url1#线路2$url2$$$线路1$url3
// 用 $$$ 分隔不同播放线路，用 # 分隔同线路下的集数，每集为 "名字$地址"。
// 猫源（type 3）的"地址"其实是 spider 内部 token，需要再调 /play 才能换成真实
// m3u8；线路名（vod_play_from）就是 /play 需要的 flag，所以这里一并带上。
func parsePlayUrl(_ raw: String, from: String? = nil, isNodeSource: Bool = false) -> [PlayGroup] {
    guard !raw.isEmpty else { return [] }
    let fromNames = (from ?? "").components(separatedBy: "$$$")
    var groups: [PlayGroup] = []
    let groupStrings = raw.components(separatedBy: "$$$")
    for (index, group) in groupStrings.enumerated() {
        let pieces = group.components(separatedBy: "#")
        var episodes: [PlayEpisode] = []
        for piece in pieces {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.components(separatedBy: "$")
            if parts.count >= 2 {
                let name = parts[0]
                let url = parts.dropFirst().joined(separator: "$")
                episodes.append(PlayEpisode(name: name, url: url))
            } else if parts.count == 1, let only = parts.first,
                      only.contains("://") || isNodeSource {
                episodes.append(PlayEpisode(name: "播放", url: only))
            }
        }
        if !episodes.isEmpty {
            let flag = index < fromNames.count ? fromNames[index] : ""
            let title = flag.isEmpty ? "线路\(index + 1)" : flag
            groups.append(PlayGroup(name: title, episodes: episodes))
        }
    }
    return groups
}

/// 剧集名清洗（v35）：仅用于胶囊 / 首播按钮等展示文案，绝不参与播放寻址。
/// 流水线顺序即下方代码顺序；pattern 使用 ASCII 直引号，NSRegularExpression 在 iOS 15.3 可用。
func cleanEpisodeName(_ raw: String, index: Int? = nil) -> String {
    // 1) 去首尾空白与换行
    var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)

    /// 按正则移除命中片段，并清掉移除后残留的空白。
    func remove(_ pattern: String, from text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: full, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // 2) 去行首体积前缀：[12.3MB] / [8.7 GB] / [512KB]
    result = remove("^\\[\\s*\\d+(?:\\.\\d+)?\\s*(?:MB|GB|KB)\\s*\\]", from: result)
    // 3) 去行尾扩展名（2-5 位字母数字）：.mp4 / .mkv
    result = remove("\\.[A-Za-z0-9]{2,5}$", from: result)
    // 4) 去水印【...】：任意位置、可多次
    result = remove("【[^】]*】", from: result)

    // 5) 纯数字按数值归一化：01 → 第1集，152 → 第152集
    if !result.isEmpty, result.allSatisfy(\.isNumber), let number = Int(result) {
        return "第\(number)集"
    }
    // 6) 片头 / 片尾 / 预告 / 花絮 / 彩蛋等语义词不是纯数字，自然保留。

    // 7) 空值兜底：有下标用下标，无下标返回「播放」
    if result.isEmpty {
        if let index = index { return "第\(index)集" }
        return "播放"
    }
    // 8) 按 Character 截断，中文安全（不用 prefix 的 UTF-16 字节下标）
    return String(result.prefix(10))
}

// MARK: - 本地片单 / 历史 / 播放会话

struct LibraryEntry: Codable, Identifiable, Hashable {
    var id: String { "\(sourceKey)::\(vodId)" }
    var vodId: String
    var sourceKey: String
    var title: String
    var image: String
    var typeName: String?
    var addedAt: Date

    // TMDB 元数据（可选，向后兼容旧 UserDefaults 数据 / 新 Bundle ID 独立沙盒）。
    // 仅用于本地清单的标题/海报/评分补全，不参与猫源播放寻址。
    var tmdbId: Int? = nil
    var tmdbMediaType: String? = nil
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id: UUID
    var sessionID: UUID
    var vodId: String
    var sourceKey: String
    var title: String
    var image: String
    var episodeName: String
    var episodeURL: String
    var typeName: String?
    var date: Date
    var progress: Double
}

struct PlaybackSession: Identifiable {
    let id: UUID
    let url: URL
    let title: String
    let vodId: String
    let sourceKey: String
    let episodeName: String
    let typeName: String?
    let image: String
}

// MARK: - 匹配资源（v16）

/// 「清单」Tab 的展示模式：收藏 / 观看历史。
/// 声明 Equatable 便于条件分支；无关联值，编译器可合成。
enum LibraryMode: Equatable {
    case favorites
    case history
}

/// 一条匹配结果：猫源真实条目 + 匹配分 + 展示标签。
/// `id` 即去重键 `source.key::vod_id`（同键只留分数最高者，不同源全保留）。
struct MatchEntry: Identifiable, Hashable {
    var source: MaoSource
    var item: VideoItem
    var score: Int
    var sourceLabel: String
    var groupKey: String

    var id: String { "\(source.key)::\(item.vod_id)" }
}

/// 一次匹配的完整结果集合（值类型，Task 只回传此类对象，无野指针回调）。
struct MatchCollection {
    var entries: [MatchEntry] = []
    var hint: String = ""
    var truncated: Bool = false
    var duration: TimeInterval = 0
    var sourceCount: Int = 0
    /// v50 搜索进度：已响应源数 / 实际入池源数 / 是否已搜完。
    /// 均带默认值，collect(media:) 等旧调用点无需改动即可编译。
    var searchedSiteCount: Int = 0
    var totalSiteCount: Int = 0
    var finished: Bool = false

    init() {}

    /// 按 groupKey 分组；组顺序沿用 entries 已排好的次序（可信源在前），
    /// 只统计截断后实际可见条数，避免组头角标与可见行不符。
    func grouped() -> [(String, [MatchEntry])] {
        var order: [String] = []
        var buckets: [String: [MatchEntry]] = [:]
        for entry in entries {
            let key = entry.groupKey
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
            }
            buckets[key]?.append(entry)
        }
        return order.compactMap { key in
            guard let items = buckets[key] else { return nil }
            return (key, items)
        }
    }
}

/// 匹配结果按源分组后的一个组（Identifiable），供分组列表与换平台弹窗共用。
/// `title` 取组内首条的源名；groupKey 为空/异常时回退显示 key，保证标签不空白。
struct MatchGroup: Identifiable, Hashable {
    let key: String
    let rows: [MatchEntry]

    var id: String { key }
    var title: String { rows.first?.source.name ?? key }
}

extension MatchCollection {
    /// 便捷构造：把扁平 `[MatchEntry]` 归类为 MatchCollection。
    /// 供搜索页把 `maoResults` 直接交给共享分组组件；`sourceCount` 按 groupKey 去重统计。
    /// 不改变 `grouped()` 的既有语义：组顺序仍沿用 entries 已排好的次序（可信源在前）。
    init(entries: [MatchEntry],
         hint: String = "",
         truncated: Bool = false,
         duration: TimeInterval = 0,
         searchedSiteCount: Int = 0,
         totalSiteCount: Int = 0,
         finished: Bool = false) {
        self.entries = entries
        self.hint = hint
        self.truncated = truncated
        self.duration = duration
        self.sourceCount = Set(entries.map { $0.groupKey }).count
        self.searchedSiteCount = searchedSiteCount
        self.totalSiteCount = totalSiteCount
        self.finished = finished
    }

    /// 按 groupKey 归组为可 Identifiable 的 MatchGroup 数组，
    /// 是 `grouped()` 的包装，供 ForEach / 换平台 sheet 直接使用。
    func groupedModels() -> [MatchGroup] {
        grouped().map { MatchGroup(key: $0.0, rows: $0.1) }
    }
}
