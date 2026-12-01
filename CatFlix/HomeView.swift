import SwiftUI

/// 首页（DiscoverView）—— TMDB 内容发现（P-01 / K8）。
/// 启动期唯一数据源是 TmdbService（Net.session HTTP）；
/// 本文件不直接触达任何猫源网络层或引擎启动调用（相关逻辑全部隔离在 Douban*.swift）。
/// v38：按竞品图2改造——顶部悬浮「源 / 分类」胶囊下拉、大幅轮播海报、
/// 「TMDB 每周趋势」/「今日趋势」横滑栏目与安全的页内「查看更多」展开。
struct DiscoverView: View {
    @EnvironmentObject var selection: SelectionManager
    /// 顶部源胶囊：切换 active key 只改 SourceManager.activeKey，不触发任何 Node 启动。
    @EnvironmentObject var sourceManager: SourceManager

    /// 首页模式：@AppStorage 存目标态，effectiveMode 恒从 tmdb 起，首屏可交互后再同步。
    @AppStorage(DoubanHomeModeKeys.homeMode) private var storedMode: HomeMode = .tmdb
    @State private var effectiveMode: HomeMode = .tmdb

    @State private var feeds: [Feed] = Feed.blankFeeds
    @State private var heroItems: [TmdbMedia] = []
    @State private var heroIndex = 0
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// 右侧分类下拉（真实筛选首页 feed 与轮播）。
    @State private var category: String = "全部"
    /// 「查看更多」：页内展开条目，不触发会启动 Node 的遗留猫源 CatalogView。
    @State private var expandedFeedId: String?

    private let categories = ["全部", "电影", "剧集"]
    private let movieFeedIDs: Set<String> = ["now_playing", "popular_movies", "top_rated"]
    private let tvFeedIDs: Set<String> = ["popular_tv"]

    private struct Feed: Identifiable {
        let id: String
        let title: String
        var items: [TmdbMedia] = []
        var error: String?
        var loading: Bool = true

        /// 标题只做本地展示，缓存按 id 匹配，改动标题不影响历史快照反序列化。
        static let blankFeeds: [Feed] = [
            Feed(id: "now_playing", title: "TMDB 每周趋势"),
            Feed(id: "popular_movies", title: "今日趋势"),
            Feed(id: "popular_tv", title: "热播剧集"),
            Feed(id: "top_rated", title: "高分电影")
        ]
    }

    var body: some View {
        Group {
            if effectiveMode == .douban {
                // 顶部胶囊由本文件提供，两态共用同一套菜单；Node 调用全在 Douban*.swift 内。
                DoubanHomeView(header: topControls)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 22) {
                        content
                    }
                    .padding(.bottom, 36)
                }
                .refreshable { await load(force: true) }
                .onAppear {
                    // 缓存优先：有快照时秒显并静默后台刷新；无快照时才走全屏 loading。
                    Task { await load(force: false) }
                }
                // iOS 15 单参数闭包；切分类后轮播从头开始，避免越界索引。
                .onChange(of: category) { _ in heroIndex = 0 }
            }
        }
        // 冷启动先渲染 TMDB 骨架，首屏可交互后再同步上次选择，启动期不触碰 Node。
        .task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if storedMode != effectiveMode { effectiveMode = storedMode }
        }
    }

    // MARK: - 顶部悬浮胶囊（图2）

    private var topControls: some View {
        HStack(spacing: 8) {
            sourceMenu
            categoryMenu
            Spacer(minLength: 0)
            // 保留日历入口：只设 route，不引入任何猫源/Node 调用。
            Button {
                selection.showCalendar = true
            } label: {
                Image(systemName: "calendar")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Color(hex: "1F1D24").opacity(0.68))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 0.8))
            }
            .buttonStyle(PlainButtonStyle())
        }
    }

    private var sourceMenu: some View {
        Menu {
            if sourceManager.sources.isEmpty {
                Text("暂无可用源，请到「设置 → 猫源」刷新订阅")
            } else {
                ForEach(sourceManager.sources, id: \.key) { source in
                    sourceRow(source)
                }
            }
        } label: {
            capsuleLabel {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack")
                    Text(sourceManager.active?.name ?? "选择源")
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
            }
        }
    }

    /// 原样渲染订阅源：配置站点点开配置页，其余切换 active。
    @ViewBuilder
    private func sourceRow(_ source: MaoSource) -> some View {
        Button {
            if source.name.contains("配置") {
                let serial = selection.nextNavigationSerial()
                selection.commit(.sourceConfig, for: serial)
            } else {
                sourceManager.setActive(source.key)
            }
        } label: {
            HStack(spacing: 8) {
                Text(source.name)
                if source.key == sourceManager.activeKey {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    private var categoryMenu: some View {
        Menu {
            Section("首页模式") {
                Button {
                    storedMode = .douban
                    effectiveMode = .douban
                } label: {
                    HStack(spacing: 8) {
                        Text("豆瓣首页")
                        if effectiveMode == .douban { Image(systemName: "checkmark") }
                    }
                }
                Button {
                    storedMode = .tmdb
                    effectiveMode = .tmdb
                } label: {
                    HStack(spacing: 8) {
                        Text("TMDB 首页")
                        if effectiveMode == .tmdb { Image(systemName: "checkmark") }
                    }
                }
            }
            // Q4：豆瓣态隐藏 TMDB 语义的「全部 / 电影 / 剧集」分类分组。
            if effectiveMode == .tmdb {
                ForEach(categories, id: \.self) { item in
                    Button {
                        category = item
                    } label: {
                        HStack(spacing: 8) {
                            Text(item)
                            if item == category {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            capsuleLabel {
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up")
                    Text(effectiveMode == .douban
                         ? "豆瓣"
                         : (category == "全部" ? "TMDB" : "TMDB · \(category)"))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
            }
        }
    }

    /// 半透明深色胶囊 + 白字 + 细描边，悬浮覆盖在大图上。
    @ViewBuilder
    private func capsuleLabel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .font(.subheadline.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(hex: "1F1D24").opacity(0.68))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.28), lineWidth: 0.8))
    }

    // MARK: - 主体

    @ViewBuilder
    private var content: some View {
        if isLoading && visibleHeroItems.isEmpty {
            ProgressView("正在从 TMDB 整理推荐…")
                .foregroundColor(AppTheme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        } else if visibleHeroItems.isEmpty {
            EmptyStateView(
                systemImage: "wifi.exclamationmark",
                title: errorMessage == nil ? "暂时没有内容" : "加载失败",
                message: errorMessage ?? "TMDB 暂时没有返回推荐，稍后再试。",
                buttonTitle: "重新加载"
            ) { Task { await load() } }
            .padding(.horizontal, 8)
        } else {
            heroSection
            pageDots
            ForEach(filteredFeeds) { feed in
                sectionView(feed)
            }
        }
    }

    private var heroSection: some View {
        ZStack(alignment: .top) {
            heroCarousel
            topControls
                .padding(.horizontal, 14)
                .padding(.top, 14)
        }
    }

    private var heroCarousel: some View {
        TabView(selection: Binding(
            get: { safeHeroIndex },
            set: { heroIndex = $0 }
        )) {
            ForEach(Array(visibleHeroItems.enumerated()), id: \.offset) { index, media in
                Button {
                    openDetail(media)
                } label: {
                    ZStack(alignment: .bottomLeading) {
                        TmdbBackdrop(path: media.backdropPath.isEmpty
                                     ? media.posterPath : media.backdropPath)
                            .frame(height: 460)

                        LinearGradient(
                            colors: [
                                Color.black.opacity(0.04),
                                Color.black.opacity(0.25),
                                Color.black.opacity(0.92)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 460)

                        // 图2：只保留大号艺术字片名 + 年份·评分，去掉「找资源 / 我在追的」按钮。
                        VStack(alignment: .leading, spacing: 12) {
                            Text(media.displayName())
                                .font(.system(size: 38, weight: .black, design: .rounded))
                                .foregroundColor(.white)
                                .lineLimit(2)
                                .shadow(color: Color.black.opacity(0.55), radius: 8, x: 0, y: 3)

                            HStack(spacing: 10) {
                                if media.voteAverage > 0 {
                                    Text(String(format: "★ %.1f", media.voteAverage))
                                        .font(.subheadline.weight(.bold))
                                        .foregroundColor(.white)
                                }
                                Text(media.year())
                                    .font(.subheadline.weight(.medium))
                                    .foregroundColor(.white.opacity(0.9))
                                Text(media.isMovie() ? "电影" : "剧集")
                                    .font(.caption2.weight(.medium))
                                    .foregroundColor(.white.opacity(0.86))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.white.opacity(0.18)))
                            }
                        }
                        .padding(20)
                        .padding(.bottom, 22)
                    }
                }
                .buttonStyle(PlainButtonStyle())
                .tag(index)
            }
        }
        .tabViewStyle(PageTabViewStyle(indexDisplayMode: .never))
        .frame(height: 460)
        .clipped()
        .cornerRadius(28)
        .shadow(color: Color.black.opacity(0.18), radius: 18, x: 0, y: 10)
        .padding(.horizontal, 14)
    }

    private var pageDots: some View {
        HStack(spacing: 6) {
            ForEach(Array(visibleHeroItems.prefix(8).indices), id: \.self) { index in
                Circle()
                    .fill(index == safeHeroIndex ? AppTheme.accent : Color.gray.opacity(0.35))
                    .frame(width: index == safeHeroIndex ? 8 : 6,
                           height: index == safeHeroIndex ? 8 : 6)
                    .animation(.easeInOut, value: safeHeroIndex)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func sectionView(_ feed: Feed) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: feed.title,
                          subtitle: "\(feed.items.count) 部作品",
                          actionTitle: "查看更多",
                          action: {
                              // 页内展开：绝不进入遗留猫源 CatalogView（会启动 Node）。
                              expandedFeedId = (expandedFeedId == feed.id) ? nil : feed.id
                          })

            if feed.loading && feed.items.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else if feed.items.isEmpty {
                SoftCard {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundColor(AppTheme.orange)
                        Text(feed.error ?? "这个栏目暂时没有内容")
                            .font(.footnote)
                            .foregroundColor(AppTheme.secondary)
                            .lineLimit(2)
                        Spacer()
                        Button("重试") { Task { await reloadSection(feed.id) } }
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(AppTheme.accent)
                    }
                    .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
            } else {
                let items = expandedFeedId == feed.id ? feed.items : Array(feed.items.prefix(14))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(items) { media in
                            Button {
                                openDetail(media)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    PosterCard(tmdb: media, width: 112)
                                    // 图2：海报下方补一行「年份 · 评分」（片名已在卡片内）。
                                    Text("\(media.year()) · \(ratingText(media))")
                                        .font(.caption2)
                                        .foregroundColor(AppTheme.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    // MARK: - 分类筛选 / 轮播兜底

    private var filteredFeeds: [Feed] {
        switch category {
        case "电影": return feeds.filter { movieFeedIDs.contains($0.id) }
        case "剧集": return feeds.filter { tvFeedIDs.contains($0.id) }
        default: return feeds
        }
    }

    /// 筛选后轮播只取当前可见栏目的条目；优先带剧照的，缺失时用可见栏目第一条兜底。
    private var visibleHeroItems: [TmdbMedia] {
        guard category != "全部" else { return heroItems }
        let candidates = filteredFeeds.flatMap { $0.items }
        guard !candidates.isEmpty else { return heroItems }
        let withBackdrop = candidates.filter { !$0.backdropPath.isEmpty }
        return Array((withBackdrop.isEmpty ? candidates : withBackdrop).prefix(6))
    }

    private var safeHeroIndex: Int {
        guard !visibleHeroItems.isEmpty else { return 0 }
        return min(max(heroIndex, 0), visibleHeroItems.count - 1)
    }

    private func ratingText(_ media: TmdbMedia) -> String {
        media.voteAverage > 0 ? String(format: "★ %.1f", media.voteAverage) : "暂无评分"
    }

    // MARK: - 行为（启动期只走 TMDB / Net.session）

    private func openDetail(_ media: TmdbMedia) {
        // UI 改造第 2 批：首页影片直达「匹配资源」页（真实猫源条目 + 换平台）。
        // 单一 present 权威 + 导航令牌：先取令牌再 commit，避免旧会话覆盖本次选择。
        let serial = selection.nextNavigationSerial()
        selection.commit(.matchResources(media), for: serial)
    }

    @MainActor
    private func load(force: Bool = false) async {
        // 1) 缓存优先：命中则秒显缓存内容，isLoading 立即为 false（后台静默刷新）。
        var restored = false
        if !force, let snapshot = CacheStore.shared.loadHome() {
            var cached = Feed.blankFeeds
            for feed in snapshot.feeds {
                guard let index = cached.firstIndex(where: { $0.id == feed.id }) else { continue }
                cached[index].items = feed.items
                cached[index].error = nil
                cached[index].loading = false
            }
            feeds = cached
            let nowItems = cached.first(where: { $0.id == "now_playing" })?.items ?? []
            let withBackdrop = nowItems.filter { !$0.backdropPath.isEmpty }
            heroItems = Array((withBackdrop.isEmpty ? nowItems : withBackdrop).prefix(6))
            if heroIndex >= heroItems.count { heroIndex = 0 }
            isLoading = false
            errorMessage = nil
            restored = true
        }
        if !restored {
            isLoading = true
            errorMessage = nil
            feeds = Feed.blankFeeds
        }

        // 2) 后台并发刷新：有缓存时保留旧 items，失败栏目不清空旧数据。
        async let now = safeFetch { try await TmdbService.shared.fetchNowPlaying(page: 1) }
        async let movies = safeFetch { try await TmdbService.shared.fetchPopularMovies(page: 1) }
        async let tv = safeFetch { try await TmdbService.shared.fetchPopularTV(page: 1) }
        async let top = safeFetch { try await TmdbService.shared.fetchTopRated(page: 1) }
        let results = await (now, movies, tv, top)

        var updated = feeds
        let all: [Result<[TmdbMedia], Error>] = [results.0, results.1, results.2, results.3]
        var anySuccess = false
        for (index, result) in all.enumerated() {
            switch result {
            case .success(let items):
                anySuccess = true
                updated[index].items = items
                updated[index].error = items.isEmpty ? "这个栏目暂时没有内容" : nil
            case .failure(let error):
                // 缓存命中时 updated[index].items 仍是旧数据，保留不清。
                updated[index].error = error.localizedDescription
            }
            updated[index].loading = false
        }
        feeds = updated

        // 3) hero 只在 now_playing 成功时重建；失败时保留缓存轮播，首页不空白。
        if case .success(let items) = results.0 {
            let withBackdrop = items.filter { !$0.backdropPath.isEmpty }
            heroItems = Array((withBackdrop.isEmpty ? items : withBackdrop).prefix(6))
            if heroIndex >= heroItems.count { heroIndex = 0 }
        }
        isLoading = false

        // 4) 至少一个栏目成功才覆盖缓存；全部失败保持旧快照不动。
        if anySuccess { persistHomeCache() }

        let allFailed = all.allSatisfy { result in
            if case .failure = result { return true }
            return false
        }
        if heroItems.isEmpty && allFailed {
            errorMessage = "TMDB 接口暂时不可用，请检查网络或到「设置 → TMDB 接口配置」更换代理"
        }
    }

    /// 把当前 feeds 写成首页快照（后台刷新成功后调用）。
    @MainActor
    private func persistHomeCache() {
        let snapshot = HomeFeedSnapshot(
            savedAt: Date(),
            feeds: feeds.map { CachedFeed(id: $0.id, title: $0.title, items: $0.items) }
        )
        CacheStore.shared.saveHome(snapshot)
    }

    @MainActor
    private func reloadSection(_ id: String) async {
        guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
        feeds[index].loading = true
        feeds[index].error = nil

        let result: Result<[TmdbMedia], Error>
        switch id {
        case "now_playing": result = await safeFetch { try await TmdbService.shared.fetchNowPlaying(page: 1) }
        case "popular_movies": result = await safeFetch { try await TmdbService.shared.fetchPopularMovies(page: 1) }
        case "popular_tv": result = await safeFetch { try await TmdbService.shared.fetchPopularTV(page: 1) }
        case "top_rated": result = await safeFetch { try await TmdbService.shared.fetchTopRated(page: 1) }
        default:
            feeds[index].loading = false
            return
        }

        switch result {
        case .success(let items):
            feeds[index].items = items
            feeds[index].error = items.isEmpty ? "这个栏目暂时没有内容" : nil
            if id == "now_playing" {
                let valid = items.filter { !$0.backdropPath.isEmpty }
                heroItems = Array((valid.isEmpty ? items : valid).prefix(6))
                if heroIndex >= heroItems.count { heroIndex = 0 }
            }
            persistHomeCache()
        case .failure(let error):
            feeds[index].error = error.localizedDescription
        }
        feeds[index].loading = false
    }

    private func safeFetch(_ work: () async throws -> [TmdbMedia]) async -> Result<[TmdbMedia], Error> {
        do {
            return .success(try await work())
        } catch {
            return .failure(error)
        }
    }
}
