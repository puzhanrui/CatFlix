import SwiftUI

/// 搜索页（S01）：默认「猫源」页签，并发遍历订阅脚本 /config 返回的 node 站点，
/// 聚合结果后进入真实猫源条目详情；「TMDB」页签可切到元数据搜索并进入 TMDB 详情。
struct SearchView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager

    private enum Scope: String, CaseIterable, Equatable {
        case tmdb = "TMDB"
        case mao = "猫源"
    }

    @State private var query = ""
    @State private var scope: Scope = .mao
    @State private var results: [TmdbMedia] = []
    /// 猫源结果必须携带命中源：DetailView 用 sourceManager.active 取源，
    /// 多源搜索后先切到命中源，才能用正确的源请求详情/播放。
    @State private var maoResults: [MatchEntry] = []
    @State private var searchTask: Task<Void, Never>?
    /// 搜索代次：增量快照通过独立 Task 回主线程，需用代次挡住上一轮搜索的迟到回调。
    @State private var searchSerial: UInt64 = 0
    @State private var isLoading = false
    @State private var didSearch = false
    @State private var errorMessage: String?
    /// v29：TMDB 数据源总开关；关闭时隐藏 scopePicker 并强制猫源。
    @AppStorage(TmdbConfig.enabledKey) private var tmdbEnabled = true

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                searchBar
                // v29：TMDB 关闭时隐藏整个 scopePicker，仅保留猫源 tab。
                if tmdbEnabled { scopePicker }
                content
            }
        }
        .onDisappear {
            searchSerial += 1
            searchTask?.cancel()
            searchTask = nil
        }
        .onChange(of: tmdbEnabled) { _ in
            guard !tmdbEnabled else { return }
            scope = .mao
            clearResults()
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(AppTheme.secondary)
                TextField("搜索片名、演员、年份", text: $query)
                    .textFieldStyle(PlainTextFieldStyle())
                    .submitLabel(.search)
                    .onSubmit { runSearch() }

                if !query.isEmpty {
                    Button {
                        query = ""
                        clearResults()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(AppTheme.secondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(AppTheme.cardFill)
            .cornerRadius(22)

            Button(action: runSearch) {
                Text("搜索")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(AppTheme.coolGradient())
                    .cornerRadius(20)
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private var scopePicker: some View {
        Picker("搜索范围", selection: $scope) {
            ForEach(Scope.allCases, id: \.self) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .pickerStyle(SegmentedPickerStyle())
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .onChange(of: scope) { _ in clearResults() }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView(scope == .mao
                         ? "正在搜索 \(sourceManager.sources.count) 个站点…"
                         : "正在搜索…")
                .foregroundColor(AppTheme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        } else if !hasResults {
            if didSearch {
                EmptyStateView(systemImage: "magnifyingglass",
                               title: "没有找到结果",
                               message: errorMessage ?? "换个关键词试试，或者切换搜索范围。",
                               buttonTitle: "重试") { runSearch() }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass.circle")
                        .font(.system(size: 36, weight: .light))
                        .foregroundColor(AppTheme.accent)
                    Text("想看什么，搜一下")
                        .font(.headline)
                        .foregroundColor(AppTheme.ink)
                    Text(scope == .tmdb ? "在 TMDB 海量影视里发现好剧" : "将并发搜索全部订阅猫源，结果来自当前可用站点")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
            }
        } else if scope == .mao {
            // UI 改造第 2 批：猫源结果按源分组展示（进度 / 筛选 / 换平台由共享组件负责）。
            // 点条目走第 1 批已改好的 openMaoDetail：切命中源 → 同步提交真实猫源详情。
            MatchGroupedResultsView(
                collection: MatchCollection(entries: maoResults),
                onPick: { entry in openMaoDetail(entry) },
                searchingSiteCount: sourceManager.sources.count
            )
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("找到 \(results.count) 部作品")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                        .padding(.horizontal, 18)

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 100, maximum: 132), spacing: 16)],
                        spacing: 20
                    ) {
                        ForEach(results) { media in
                            Button { openTmdbDetail(media) } label: {
                                PosterCard(tmdb: media, width: 108)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                }
                .padding(.bottom, 30)
            }
        }
    }

    private var hasResults: Bool {
        scope == .tmdb ? !results.isEmpty : !maoResults.isEmpty
    }

    private func clearResults() {
        searchSerial += 1
        searchTask?.cancel()
        searchTask = nil
        results = []
        maoResults = []
        didSearch = false
        errorMessage = nil
        isLoading = false
    }

    private func runSearch() {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }

        // 先取消上一次搜索并升代，避免旧批次 / 增量快照覆盖新关键词的结果。
        searchSerial += 1
        let serial = searchSerial
        searchTask?.cancel()
        isLoading = true
        didSearch = true
        errorMessage = nil
        results = []
        maoResults = []

        // 只捕获值类型快照（Bool / 引用），不把 View / @State 大对象带进异步闭包。
        // v29：TMDB 关闭时即使残留 scope 也强制走猫源，绝不发出 TMDB 请求。
        let isTmdbScope = tmdbEnabled && scope == .tmdb
        let sourceManagerRef = sourceManager

        searchTask = Task {
            if isTmdbScope {
                do {
                    let items = try await TmdbService.shared.search(query: keyword)
                    guard !Task.isCancelled else { return }
                    await MainActor.run { results = items; isLoading = false }
                } catch {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        isLoading = false
                        errorMessage = error.localizedDescription
                    }
                }
            } else {
                // 猫源：先兜底补源——覆盖安装 / 预热失败时源列表可能仍为空，
                // 补偿入口按需拉起引擎并从 /config 注入 node 源（幂等，已就绪立即返回）。
                await SubscriptionManager.shared.ensureSubscriptionSourcesReady()
                let liveSources = await MainActor.run { sourceManagerRef.sources }
                guard !Task.isCancelled else { return }
                // collect(keyword:) 内部吞掉单源异常，超时/上限/去重全部沿用匹配资源页策略。
                // 逐批快照回主线程刷新：第一批有结果就收起 loading，列表随后继续长大。
                let hits = await MatchCollector.collect(
                    keyword: keyword,
                    sources: liveSources,
                    progress: { snapshot in
                        // 只把值快照送回主线程；代次不符说明用户已换词 / 切页，丢弃迟到回调。
                        Task { @MainActor in
                            guard serial == searchSerial else { return }
                            maoResults = snapshot
                            if !snapshot.isEmpty { isLoading = false }
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard serial == searchSerial else { return }
                    maoResults = hits
                    isLoading = false
                    if hits.isEmpty {
                        errorMessage = "该片名在可用猫源里没有匹配。试试用原名或别名搜索；若怀疑订阅已过期，可到「设置 → 诊断与订阅」刷新订阅后重试。"
                    }
                }
            }
        }
    }

    /// 搜索已内嵌为 tab，无需 dismiss，同步取令牌并提交单一模态路由。
    private func openTmdbDetail(_ media: TmdbMedia) {
        guard tmdbEnabled else { return }
        let serial = selection.nextNavigationSerial()
        selection.commit(.tmdbDetail(media), for: serial)
    }

    /// 点猫源结果：结果可能来自非激活源，必须在提交详情前切到命中源，
    /// 否则 DetailView 仍用旧的（可能失效的）active 源请求详情/播放。
    /// 搜索已内嵌为 tab，同步取令牌 → 切源 → 提交，无需 dismiss / 延迟。
    private func openMaoDetail(_ entry: MatchEntry) {
        let serial = selection.nextNavigationSerial()
        sourceManager.setActive(entry.source.key)
        selection.commit(.detail(entry.item), for: serial)
    }
}
