import Foundation
import SwiftUI

// MARK: - 收藏 / 待看 / 观看历史
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    @Published var favorites: [LibraryEntry] = [] {
        didSet { save() }
    }
    @Published var watchlist: [LibraryEntry] = [] {
        didSet { save() }
    }
    @Published var history: [HistoryEntry] = [] {
        didSet { save() }
    }

    private let favoritesKey = "rexcat_favorites"
    private let watchlistKey = "rexcat_watchlist"
    private let historyKey = "rexcat_history"
    private var isRestoring = true

    init() {
        load()
        isRestoring = false
    }

    func isFavorite(_ item: VideoItem, sourceKey: String) -> Bool {
        favorites.contains { $0.vodId == item.vod_id && $0.sourceKey == sourceKey }
    }

    func isInWatchlist(_ item: VideoItem, sourceKey: String) -> Bool {
        watchlist.contains { $0.vodId == item.vod_id && $0.sourceKey == sourceKey }
    }

    func entry(for item: VideoItem, sourceKey: String) -> LibraryEntry {
        LibraryEntry(vodId: item.vod_id,
                     sourceKey: sourceKey,
                     title: item.vod_name,
                     image: item.vod_pic,
                     typeName: item.type_name,
                     addedAt: Date())
    }

    func toggleFavorite(_ item: VideoItem, sourceKey: String) {
        let target = entry(for: item, sourceKey: sourceKey)
        if let index = favorites.firstIndex(where: { $0.id == target.id }) {
            favorites.remove(at: index)
        } else {
            favorites.insert(target, at: 0)
        }
    }

    func toggleWatchlist(_ item: VideoItem, sourceKey: String) {
        let target = entry(for: item, sourceKey: sourceKey)
        if let index = watchlist.firstIndex(where: { $0.id == target.id }) {
            watchlist.remove(at: index)
        } else {
            watchlist.insert(target, at: 0)
        }
    }

    // MARK: - TMDB 本地「我在追的」（不做 TMDB 账号 watchlist）

    func isInWatchlist(_ media: TmdbMedia) -> Bool {
        watchlist.contains { entry in
            entry.tmdbId == media.id && entry.tmdbMediaType == media.mediaType
        }
    }

    func toggleWatchlist(_ media: TmdbMedia) {
        let virtualID = "tmdb-\(media.mediaType)-\(media.id)"
        if let index = watchlist.firstIndex(where: { $0.vodId == virtualID }) {
            watchlist.remove(at: index)
            return
        }
        let entry = LibraryEntry(
            vodId: virtualID,
            sourceKey: "tmdb",
            title: media.displayName(),
            image: TmdbImage.posterURL(media.posterPath)?.absoluteString ?? "",
            typeName: media.isMovie() ? "电影" : "剧集",
            addedAt: Date(),
            tmdbId: media.id,
            tmdbMediaType: media.mediaType
        )
        watchlist.insert(entry, at: 0)
    }

    func record(session: PlaybackSession) {
        let existing = history.first { $0.vodId == session.vodId && $0.episodeURL == session.url.absoluteString }
        let entry = HistoryEntry(id: existing?.id ?? UUID(),
                                 sessionID: session.id,
                                 vodId: session.vodId,
                                 sourceKey: session.sourceKey,
                                 title: session.title,
                                 image: session.image,
                                 episodeName: session.episodeName,
                                 episodeURL: session.url.absoluteString,
                                 typeName: session.typeName,
                                 date: Date(),
                                 progress: existing?.progress ?? 0)
        history.removeAll { $0.id == entry.id }
        history.insert(entry, at: 0)
        if history.count > 200 {
            history = Array(history.prefix(200))
        }
    }

    func updateProgress(sessionID: UUID, progress: Double) {
        guard let index = history.firstIndex(where: { $0.sessionID == sessionID }) else { return }
        let clamped = min(max(progress, 0), 1)
        history[index].progress = clamped
    }

    func clearHistory() {
        history.removeAll()
    }

    /// 删除单条观看历史；以 HistoryEntry.id（每次播放唯一）为键，
    /// 不用 vodId，避免同一部剧的多条进度记录被一并误删。didSet 会自动落盘。
    func removeHistory(id: UUID) {
        history.removeAll { $0.id == id }
    }

    private func load() {
        favorites = loadArray(LibraryEntry.self, key: favoritesKey)
        watchlist = loadArray(LibraryEntry.self, key: watchlistKey)
        history = loadArray(HistoryEntry.self, key: historyKey)
            .sorted { $0.date > $1.date }
    }

    private func loadArray<T: Decodable>(_ element: T.Type, key: String) -> [T] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([T].self, from: data) else {
            return []
        }
        return decoded
    }

    private func save() {
        guard !isRestoring else { return }
        if let data = try? JSONEncoder().encode(favorites) {
            UserDefaults.standard.set(data, forKey: favoritesKey)
        }
        if let data = try? JSONEncoder().encode(watchlist) {
            UserDefaults.standard.set(data, forKey: watchlistKey)
        }
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }
}

// MARK: - 全局页面跳转 / 播放会话
enum AppRoute: Identifiable {
    case detail(VideoItem)
    case tmdbDetail(TmdbMedia)
    case search
    case player(PlaybackSession)
    // v16：匹配资源页（可返回的 fullScreenCover）与日历入口。
    case matchResources(TmdbMedia)
    case calendar
    // v34：源配置中心（WKWebView 打开源引擎自带的 /website 页面）。
    case sourceConfig

    var id: String {
        switch self {
        case .detail(let item): return "detail-\(item.vod_id)-\(item.vod_name)"
        case .tmdbDetail(let media): return "tmdb-\(media.mediaType)-\(media.id)"
        case .search: return "search"
        case .player(let session): return "player-\(session.id.uuidString)"
        case .matchResources(let media): return "match-\(media.mediaType)-\(media.id)"
        case .calendar: return "calendar"
        case .sourceConfig: return "source-config"
        }
    }
}

final class SelectionManager: ObservableObject {
    @Published var route: AppRoute?

    /// 单调递增的导航令牌：所有「先 dismiss → 0.45s 后提交」的操作都先 +1，
    /// 延迟闭包仅在令牌未变时提交，防止旧影片会话覆盖用户的新选择（片名串台）。
    @Published private(set) var navigationSerial: UInt64 = 0

    /// 发起一次新的延迟跳转，返回本次令牌。必须在 dismiss 之前调用。
    func nextNavigationSerial() -> UInt64 {
        navigationSerial += 1
        return navigationSerial
    }

    /// 仅当令牌仍是最新时提交 route；过期提交直接丢弃并记录日志。
    func commit(_ target: AppRoute?, for serial: UInt64) {
        guard serial == navigationSerial else {
            AppLogger.shared.log(.info, "丢弃过期跳转：serial=\(serial) 当前=\(navigationSerial)",
                                 screen: "路由", operation: "commit")
            return
        }
        route = target
    }

    // 保留语义化属性，内部统一收敛到一个 route，避免多个 fullScreenCover 互相覆盖。
    var selectedItem: VideoItem? {
        get {
            if case .detail(let item)? = route { return item }
            return nil
        }
        set { route = newValue.map { AppRoute.detail($0) } }
    }

    var showSearch: Bool {
        get {
            if case .search? = route { return true }
            return false
        }
        set {
            if newValue {
                route = .search
            } else if case .search? = route {
                route = nil
            }
        }
    }

    var playback: PlaybackSession? {
        get {
            if case .player(let session)? = route { return session }
            return nil
        }
        set { route = newValue.map { AppRoute.player($0) } }
    }

    // v16：匹配资源的 TMDB 展示条目（页内自行加载，route 只携带 media）。
    var matchMedia: TmdbMedia? {
        get {
            if case .matchResources(let media)? = route { return media }
            return nil
        }
        set { route = newValue.map { AppRoute.matchResources($0) } }
    }

    // v16：日历入口（并入「视频」Tab 顶部，route 呈现，关闭时只清自身 case）。
    var showCalendar: Bool {
        get {
            if case .calendar? = route { return true }
            return false
        }
        set {
            if newValue {
                route = .calendar
            } else if case .calendar? = route {
                route = nil
            }
        }
    }
}
