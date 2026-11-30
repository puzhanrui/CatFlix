import SwiftUI

/// 首页（DiscoverView）—— TMDB 内容发现（P-01 / K8）。
/// 启动期唯一数据源是 TmdbService（Net.session HTTP）；
/// 全文件不得出现 ApiService.fetchList / NodeCatClient / NodeRunner.ensureStarted。
struct DiscoverView: View {
    @EnvironmentObject var selection: SelectionManager
    @EnvironmentObject var library: LibraryStore

    @State private var feeds: [Feed] = Feed.blankFeeds
    @State private var heroItems: [TmdbMedia] = []
    @State private var heroIndex = 0
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// v29：TMDB 数据源总开关（唯一写入点在设置页，此处只读 + 联动）。
    @AppStorage(TmdbConfig.enabledKey) private var tmdbEnabled = true

    private struct Feed: Identifiable {
        let id: String
        let title: String
        var items: [TmdbMedia] = []
        var error: String?
        var loading: Bool = true

        static let blankFeeds: [Feed] = [
            Feed(id: "now_playing", title: "正在热映"),
            Feed(id: "popular_movies", title: "热门电影"),
            Feed(id: "popular_tv", title: "热门剧集"),
            Feed(id: "top_rated", title: "高分榜")
        ]
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 22) {
                header
                content
            }
            .padding(.bottom, 36)
        }
        .refreshable { await load(force: true) }
        .onAppear {
            // 缓存优先：有快照时秒显并静默后台刷新；无快照时才走全屏 loading。
            Task { await load(force: false) }
        }
        .onChange(of: tmdbEnabled) { _ in
            // 开关即时生效：关闭走空态分支，开启重新拉取。
            Task { await load(force: true) }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("专属好剧")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(AppTheme.ink)
                Text("TMDB 每日精选 · 海报 / 评分 / 简介自动刮削")
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
            }
            Spacer()
            // v16：日历入口并入「视频」Tab 顶部；只设 route，不引入任何猫源/Node 调用。
            Button {
                selection.showCalendar = true
            } label: {
                Image(systemName: "calendar")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(AppTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(AppTheme.chipFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    @ViewBuilder
    private var content: some View {
        // v29：TMDB 关闭态与"加载失败"区分——标题/文案专门提示，且不显示重试按钮。
        if !tmdbEnabled {
            EmptyStateView(
                systemImage: "tv.slash",
                title: "TMDB 已关闭",
                message: "可在 设置 → TMDB 数据 重新开启，也可以直接用「搜索」页的猫源 tab 找片",
                buttonTitle: nil,
                action: nil
            )
            .padding(.horizontal, 8)
        } else if isLoading && heroItems.isEmpty {
            ProgressView("正在从 TMDB 整理推荐…")
                .foregroundColor(AppTheme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        } else if heroItems.isEmpty {
            EmptyStateView(
                systemImage: "wifi.exclamationmark",
                title: errorMessage == nil ? "暂时没有内容" : "加载失败",
                message: errorMessage ?? "TMDB 暂时没有返回推荐，稍后再试。",
                buttonTitle: "重新加载"
            ) { Task { await load() } }
            .padding(.horizontal, 8)
        } else {
            heroCarousel
            pageDots
            ForEach(feeds) { feed in
                sectionView(feed)
            }
        }
    }

    private var heroCarousel: some View {
        TabView(selection: $heroIndex) {
            ForEach(Array(heroItems.enumerated()), id: \.offset) { index, media in
                Button {
                    openDetail(media)
                } label: {
                    ZStack(alignment: .bottomLeading) {
                        TmdbBackdrop(path: media.backdropPath.isEmpty
                                     ? media.posterPath : media.backdropPath)
                            .frame(height: 420)

                        LinearGradient(
                            colors: [
                                Color.black.opacity(0.02),
                                Color.black.opacity(0.22),
                                Color.black.opacity(0.88)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 420)

                        VStack(alignment: .leading, spacing: 10) {
                            Text(media.displayName())
                                .font(.system(size: 28, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                                .lineLimit(2)

                            HStack(spacing: 8) {
                                if media.voteAverage > 0 {
                                    InfoTag(rating: media.voteAverage, color: AppTheme.orange)
                                }
                                InfoTag(text: media.year(), color: AppTheme.blue)
                                InfoTag(text: media.isMovie() ? "电影" : "剧集", color: AppTheme.pink)
                            }

                            if !media.overview.isEmpty {
                                Text(media.overview)
                                    .font(.footnote)
                                    .foregroundColor(.white.opacity(0.82))
                                    .lineLimit(2)
                            }

                            HStack(spacing: 10) {
                                HStack(spacing: 6) {
                                    Image(systemName: "play.fill")
                                        .font(.caption)
                                    Text("找资源")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .foregroundColor(.black)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(Color.white))

                                HStack(spacing: 5) {
                                    Image(systemName: library.isInWatchlist(media) ? "bookmark.fill" : "bookmark")
                                    Text("我在追的")
                                }
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(Color.white.opacity(0.18)))
                            }
                            .padding(.top, 4)
                        }
                        .padding(20)
                    }
                }
                .buttonStyle(PlainButtonStyle())
                .tag(index)
            }
        }
        .tabViewStyle(PageTabViewStyle(indexDisplayMode: .never))
        .frame(height: 420)
        .clipped()
        .cornerRadius(30)
        .shadow(color: Color.black.opacity(0.18), radius: 18, x: 0, y: 10)
        .padding(.horizontal, 14)
    }

    private var pageDots: some View {
        HStack(spacing: 6) {
            ForEach(Array(heroItems.prefix(8).indices), id: \.self) { index in
                Circle()
                    .fill(index == heroIndex ? AppTheme.accent : Color.gray.opacity(0.35))
                    .frame(width: index == heroIndex ? 8 : 6,
                           height: index == heroIndex ? 8 : 6)
                    .animation(.easeInOut, value: heroIndex)
            }
        }
    }

    private func sectionView(_ feed: Feed) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // P0：隐藏「更多」入口，避免触发遗留猫源 CatalogView（会启动 Node）。
            SectionHeader(title: feed.title,
                          subtitle: "\(feed.items.count) 部作品",
                          actionTitle: nil,
                          action: nil)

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
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(feed.items.prefix(14)) { media in
                            Button {
                                openDetail(media)
                            } label: {
                                PosterCard(tmdb: media, width: 112)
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

    // MARK: - 行为（启动期只走 TMDB / Net.session）

    private func openDetail(_ media: TmdbMedia) {
        // UI 改造第 2 批：首页影片直达「匹配资源」页（真实猫源条目 + 换平台）。
        // 单一 present 权威 + 导航令牌：先取令牌再 commit，避免旧会话覆盖本次选择。
        let serial = selection.nextNavigationSerial()
        selection.commit(.matchResources(media), for: serial)
    }

    @MainActor
    private func load(force: Bool = false) async {
        // v29：TMDB 已关闭 → 清空 feed/hero、置空态，不发任何 TMDB 请求（缓存快照保留不清）。
        guard tmdbEnabled else {
            feeds = Feed.blankFeeds
            heroItems = []
            heroIndex = 0
            isLoading = false
            errorMessage = nil
            return
        }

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
        guard tmdbEnabled else { return }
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
