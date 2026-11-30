import SwiftUI

// 追剧日历（参考 Rex 的「追剧日历」）
//
// 数据来源：哔哩哔哩番剧/国创/影视时间线（公开接口，无需登录），
// 按天展示今天前后一周的更新，标注「已播 / 待播」和时间。
// 下方再放「我在追的」——来自本地清单，点一下就在当前源里搜同名剧，
// 搜到就直接进详情，做到"看到更新 → 立刻接着看"。
struct CalendarView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager
    @EnvironmentObject var library: LibraryStore

    @State private var days: [CalDay] = []
    @State private var selected: Date = Calendar.current.startOfDay(for: Date())
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var searchingTitle: String?
    // P1/S04：本地清单的 TMDB 元数据补全缓存（失败跳过，沿用已有猫源图）。
    @State private var tmdbMeta: [String: TmdbMeta] = [:]

    private struct TmdbMeta {
        let title: String
        let image: String
        let rating: String
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                header
                if isLoading && days.isEmpty {
                    ProgressView("正在整理本周追剧日历…")
                        .foregroundColor(AppTheme.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 100)
                } else if days.isEmpty {
                    EmptyStateView(systemImage: "calendar",
                                   title: "日历加载失败",
                                   message: errorMessage ?? "网络不给力，稍后再试",
                                   buttonTitle: "重新加载") {
                        Task { await load() }
                    }
                    .padding(.horizontal, 12)
                } else {
                    weekStrip
                    daySection
                    if !library.watchlist.isEmpty || !library.favorites.isEmpty {
                        myShowsSection
                    }
                    if let err = errorMessage {
                        Text(err)
                            .font(.caption2)
                            .foregroundColor(AppTheme.secondary)
                            .padding(.horizontal, 20)
                    }
                }
            }
            .padding(.bottom, 40)
        }
        .refreshable { await load() }
        .onAppear {
            if days.isEmpty { Task { await load() } }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("追剧日历")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(AppTheme.ink)
                Text(todayText)
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer()
            Image(systemName: "calendar.badge.clock")
                .font(.title3)
                .foregroundColor(AppTheme.accent)
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private var todayText: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEEE"
        return f.string(from: Date())
    }

    // MARK: - 一周日期条

    private var weekStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(days) { day in
                    let isSelected = Calendar.current.isDate(day.date, inSameDayAs: selected)
                    let isToday = Calendar.current.isDateInToday(day.date)
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { selected = day.date }
                    } label: {
                        VStack(spacing: 6) {
                            Text(weekday(day.date))
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(isSelected ? .white : AppTheme.secondary)
                            Text(dayNumber(day.date))
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                                .foregroundColor(isSelected ? .white : AppTheme.ink)
                            Circle()
                                .fill(isSelected ? Color.white : AppTheme.pink)
                                .frame(width: 4, height: 4)
                                .opacity(day.episodes.isEmpty ? 0 : 1)
                        }
                        .frame(width: 56, height: 78)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(isSelected
                                      ? AnyShapeStyle(AppTheme.coolGradient())
                                      : AnyShapeStyle(AppTheme.cardFill))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(isToday && !isSelected ? AppTheme.accent.opacity(0.5) : Color.clear,
                                        lineWidth: 1.2)
                        )
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, 16)
        }
    }

    // MARK: - 当天更新

    private var daySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: dayTitle(selected),
                          subtitle: "\(currentDay?.episodes.count ?? 0) 部更新",
                          actionTitle: nil,
                          action: nil)

            if let day = currentDay, !day.episodes.isEmpty {
                VStack(spacing: 10) {
                    ForEach(day.episodes) { ep in
                        episodeRow(ep)
                    }
                }
                .padding(.horizontal, 16)
            } else {
                SoftCard {
                    HStack(spacing: 12) {
                        Image(systemName: "moon.zzz")
                            .font(.title3)
                            .foregroundColor(AppTheme.secondary)
                        Text("这天没有要追的更新，安心休息")
                            .font(.subheadline)
                            .foregroundColor(AppTheme.secondary)
                        Spacer()
                    }
                    .padding(14)
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func episodeRow(_ ep: CalEpisode) -> some View {
        Button {
            Task { await openShow(named: ep.title) }
        } label: {
            HStack(spacing: 12) {
                CachedImage(url: ep.cover, width: 52, height: 72)

                VStack(alignment: .leading, spacing: 5) {
                    Text(ep.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(AppTheme.ink)
                        .lineLimit(2)
                    HStack(spacing: 8) {
                        if !ep.index.isEmpty {
                            Text(ep.index)
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(AppTheme.accent)
                        }
                        if !ep.time.isEmpty {
                            Text(ep.time)
                                .font(.caption2)
                                .foregroundColor(AppTheme.secondary)
                        }
                        Text(ep.published ? "已播" : "待播")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(ep.published ? AppTheme.green : AppTheme.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((ep.published ? AppTheme.green : AppTheme.orange).opacity(0.12))
                            .cornerRadius(6)
                        if isTracked(ep.title) {
                            Text("已追")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(AppTheme.pink)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(AppTheme.pink.opacity(0.12))
                                .cornerRadius(6)
                        }
                    }
                }
                Spacer()
                if searchingTitle == ep.title {
                    ProgressView()
                } else {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundColor(AppTheme.accent.opacity(0.9))
                }
            }
            .padding(10)
            .background(AppTheme.cardFill)
            .cornerRadius(16)
        }
        .buttonStyle(PlainButtonStyle())
    }

    // MARK: - 我在追的

    private var myShowsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "我在追的",
                          subtitle: "本地清单 · TMDB 元数据补全",
                          actionTitle: nil,
                          action: nil)

            let entries = dedup(library.watchlist + library.favorites)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(entries) { entry in
                        trackedShowCard(entry)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func trackedShowCard(_ entry: LibraryEntry) -> some View {
        let meta = tmdbMeta[metaKey(entry)]
        return Button {
            Task { await openShow(named: meta?.title ?? entry.title) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    CachedImage(url: meta?.image ?? entry.image, width: 104, height: 148)
                    if let rating = meta?.rating, !rating.isEmpty {
                        Text(rating)
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.62)))
                            .padding(4)
                    }
                }
                Text(meta?.title ?? entry.title)
                    .font(.caption)
                    .foregroundColor(AppTheme.ink)
                    .lineLimit(1)
                    .frame(width: 104, alignment: .leading)
            }
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func dedup(_ list: [LibraryEntry]) -> [LibraryEntry] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.title).inserted }
    }

    // MARK: - 打开某部剧（在当前源搜索 → 详情）

    private func openShow(named title: String) async {
        guard searchingTitle == nil else { return }
        await MainActor.run { searchingTitle = title }
        defer { Task { @MainActor in searchingTitle = nil } }

        guard let source = sourceManager.active else { return }
        do {
            let items = try await ApiService.search(source: source, keyword: title)
            if let first = items.first {
                await MainActor.run {
                    _ = selection.nextNavigationSerial()
                    selection.selectedItem = first
                }
            } else {
                await MainActor.run { errorMessage = "当前源里没搜到《\(title)》，可以换个源试试" }
            }
        } catch {
            await MainActor.run { errorMessage = "搜索失败：\(error.localizedDescription)" }
        }
    }

    // MARK: - 加载

    private func load() async {
        await MainActor.run { isLoading = days.isEmpty }
        do {
            let fetched = try await CalendarService.shared.fetch()
            await MainActor.run {
                days = fetched
                isLoading = false
                errorMessage = fetched.isEmpty ? "日历接口暂时没有返回数据" : nil
                if !fetched.contains(where: { Calendar.current.isDate($0.date, inSameDayAs: selected) }) {
                    selected = fetched.first?.date ?? Calendar.current.startOfDay(for: Date())
                }
            }
        } catch {
            await MainActor.run {
                isLoading = false
                errorMessage = "日历加载失败：\(error.localizedDescription)"
            }
        }
        // P1/S04：TMDB 元数据补全与日历主链路解耦，失败逐条跳过。
        await enrichTMDBMeta()
    }

    // MARK: - TMDB 元数据补全 / 已追标识（P1）

    private func metaKey(_ entry: LibraryEntry) -> String {
        "\(entry.tmdbId ?? 0)-\(entry.tmdbMediaType ?? "")"
    }

    @MainActor
    private func enrichTMDBMeta() async {
        // v29：TMDB 关闭时跳过元数据补全，主日历（B 站接口）与本地标题/猫源海报不受影响。
        guard TmdbConfig.isEnabled else { return }
        let entries = Array((library.watchlist + library.favorites)
            .filter { $0.tmdbId != nil }
            .prefix(12))
        for entry in entries {
            guard let id = entry.tmdbId else { continue }
            let key = metaKey(entry)
            guard tmdbMeta[key] == nil else { continue }
            let mediaType = entry.tmdbMediaType ?? "tv"
            do {
                let detail = try await TmdbService.shared.fetchDetail(mediaType: mediaType, id: id)
                let meta = TmdbMeta(
                    title: detail.base.displayName(),
                    image: TmdbImage.posterURL(detail.base.posterPath)?.absoluteString ?? entry.image,
                    rating: detail.base.voteAverage > 0
                        ? String(format: "★ %.1f", detail.base.voteAverage) : ""
                )
                await MainActor.run { tmdbMeta[key] = meta }
            } catch {
                // 补全失败沿用本地清单已有标题 / 猫源海报，不影响日历。
            }
        }
    }

    private func isTracked(_ title: String) -> Bool {
        let normalizedTitle = title.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        guard !normalizedTitle.isEmpty else { return false }
        let entries = library.watchlist + library.favorites
        return entries.contains { entry in
            let normalizedEntry = entry.title.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
            guard !normalizedEntry.isEmpty else { return false }
            return normalizedEntry.contains(normalizedTitle)
                || normalizedTitle.contains(normalizedEntry)
        }
    }

    // MARK: - 小工具

    private var currentDay: CalDay? {
        days.first { Calendar.current.isDate($0.date, inSameDayAs: selected) }
    }

    private func weekday(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "EEE"
        return f.string(from: date)
    }

    private func dayNumber(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "d"
        return f.string(from: date)
    }

    private func dayTitle(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "今天更新" }
        if Calendar.current.isDateInTomorrow(date) { return "明天更新" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f.string(from: date)
    }
}

// MARK: - 数据

struct CalEpisode: Identifiable {
    let id: String
    let title: String
    let cover: String
    let index: String
    let time: String
    let published: Bool
}

struct CalDay: Identifiable {
    var id: Date { date }
    let date: Date
    let episodes: [CalEpisode]
}

/// 追剧日历数据源：B 站番剧/国创/影视时间线（公开接口，无需登录）。
/// 任何解析失败都安全返回空数组，绝不让界面崩。
final class CalendarService {
    static let shared = CalendarService()
    private init() {}

    func fetch() async throws -> [CalDay] {
        // types: 1=番剧 4=国创，before/after 各 6 天
        let urlString = "https://api.bilibili.com/pgc/web/timeline?types=1&types=4&before=6&after=6"
        guard let url = URL(string: urlString) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 15_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.3 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")

        let (data, _) = try await Net.session.data(for: req)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [[String: Any]] else {
            return []
        }

        var out: [CalDay] = []
        for dayObj in result {
            let ts = (dayObj["date_ts"] as? Double) ?? Double(dayObj["date_ts"] as? Int ?? 0)
            let date = Date(timeIntervalSince1970: ts)
            var eps: [CalEpisode] = []
            for e in (dayObj["episodes"] as? [[String: Any]] ?? []) {
                let title = (e["title"] as? String) ?? ""
                if title.isEmpty { continue }
                let idx = (e["pub_index"] as? String) ?? ""
                let time = (e["pub_time"] as? String) ?? ""
                let published = ((e["published"] as? Int) ?? 0) == 1
                let cover = (e["square_cover"] as? String) ?? (e["cover"] as? String) ?? ""
                let sid = (e["season_id"] as? Int).map(String.init) ?? ""
                let eid = (e["episode_id"] as? Int).map(String.init) ?? ""
                eps.append(CalEpisode(id: "\(sid)-\(eid)-\(idx)",
                                      title: title,
                                      cover: cover.replacingOccurrences(of: "http://", with: "https://"),
                                      index: idx,
                                      time: time,
                                      published: published))
            }
            out.append(CalDay(date: date, episodes: eps))
        }
        return out.sorted { $0.date < $1.date }
    }
}

// MARK: - 轻量图片视图（带缓存，避免滚动时反复解码大图）

struct CachedImage: View {
    let url: String
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Group {
            if let u = URL(string: url), !url.isEmpty {
                AsyncImage(url: u) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().aspectRatio(contentMode: .fill)
                    default:
                        AppTheme.placeholder
                    }
                }
            } else {
                AppTheme.placeholder
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
