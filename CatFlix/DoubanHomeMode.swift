import Foundation

/// 首页模式：TMDB 首页 / 豆瓣首页。
/// RawValue 为 String，满足 SwiftUI 在 iOS 15.3 对 @AppStorage 枚举的要求。
enum HomeMode: String {
    case tmdb
    case douban
}

/// 豆瓣首页三个 tab。rawValue 仅作稳定标识，不参与持久化。
enum DoubanTab: String, CaseIterable, Identifiable {
    case hot
    case latest
    case top250

    var id: String { rawValue }

    /// MiraPlay 风格的 tab 展示文案。
    var displayName: String {
        switch self {
        case .hot: return "热门电影"
        case .latest: return "最新电影"
        case .top250: return "豆瓣 Top250"
        }
    }

    /// 从 home(site:) 返回的 VodClass 列表按 type_name 匹配 type_id 的关键词。
    /// 数组顺序即匹配优先级；实际比较大小写不敏感。
    var keywords: [String] {
        switch self {
        case .hot: return ["热门电影", "热门"]
        case .latest: return ["最新电影", "最新"]
        case .top250: return ["Top250", "TOP250", "豆瓣250", "250"]
        }
    }
}

/// 首页模式持久化 key。独立版本化，不触碰任何既有 catflix_* / selectedTabV3 键。
enum DoubanHomeModeKeys {
    static let homeMode = "catflix_home_mode_v1"
}
