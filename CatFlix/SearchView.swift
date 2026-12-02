import SwiftUI

/// 搜索页（S01，v38）：搜索固定走「猫源」——并发遍历订阅脚本 /config 返回的 node 站点，
/// 聚合结果后直接呈现图3排版（左侧分类栏 + 双列海报网格），点条目进入真实猫源条目详情。
/// 已移除 TMDB / 猫源分段切换；TMDB 元数据搜索不再从本页进入。
struct SearchView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager

    @State private var query = ""
    /// 猫源结果必须携带命中源：DetailView 用 sourceManager.active 取源，
    /// 多源搜索后先切到命中源，才能用正确的源请求详情/播放。
    @State private var maoResults: [MatchEntry] = []
    @State private var searchTask: Task<Void, Never>?
    /// 搜索代次：增量快照通过独立 Task 回主线程，需用代次挡住上一轮搜索的迟到回调。
    @State private var searchSerial: UInt64 = 0
    @State private var isLoading = false
    @State private var didSearch = false
    @State private var errorMessage: String?
    /// v50 搜索进度：已匹配源数 / 实际入池源数 / 是否已搜完，传给结果页与 loading 文案。
    @State private var searchedSiteCount: Int = 0
    @State private var totalSiteCount: Int = 0
    @State private var isSearchFinished = false

    /// loading 文案的总源数：优先实际入池数，尚未拿到时回退订阅源列表数。
    private var loadingSiteTotal: Int {
        totalSiteCount > 0 ? totalSiteCount : sourceManager.sources.count
    }

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                searchBar
                content
            }
        }
        .onDisappear {
            searchSerial += 1
            searchTask?.cancel()
            searchTask = nil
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

    @ViewBuilder
    private var content: some View {
        if isLoading {
            // v50：X 用实际入池源数，并尽量显示「已匹配 X/Y」。
            ProgressView("正在搜索 \(loadingSiteTotal) 个站点… 已匹配 \(searchedSiteCount)/\(loadingSiteTotal)")
                .foregroundColor(AppTheme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        } else if !hasResults {
            if didSearch {
                EmptyStateView(systemImage: "magnifyingglass",
                               title: "没有找到结果",
                               message: errorMessage ?? "换个关键词试试，或到「设置 → 猫源」确认订阅站点是否可用。",
                               buttonTitle: "重试") { runSearch() }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass.circle")
                        .font(.system(size: 36, weight: .light))
                        .foregroundColor(AppTheme.accent)
                    Text("想看什么，搜一下")
                        .font(.headline)
                        .foregroundColor(AppTheme.ink)
                    Text("将并发搜索全部订阅猫源，结果来自当前可用站点")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
            }
        } else {
            // v34：猫源结果改为「左侧分类栏 + 双列海报网格」（图3排版）；
            // 点条目仍走 openMaoDetail：切命中源 → 同步提交真实猫源详情。
            VStack(spacing: 0) {
                // v58：命中源极少时说明原因——订阅脚本对部分站点返回空结果属源侧限制，
                // App 不伪造结果；提示用户换订阅源而不是误以为 App 搜不到。
                if isSearchFinished, hitSourceCount <= 2 {
                    Text("当前订阅源多数站点无结果，可到「设置 → 猫源」更换订阅源后重试")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }
                MaoSearchBoardView(
                    collection: MatchCollection(entries: maoResults,
                                                searchedSiteCount: searchedSiteCount,
                                                totalSiteCount: totalSiteCount,
                                                finished: isSearchFinished),
                    onPick: { entry in openMaoDetail(entry) },
                    searchingSiteCount: sourceManager.sources.count
                )
            }
        }
    }

    private var hasResults: Bool {
        !maoResults.isEmpty
    }

    /// v58：本轮真正命中结果的源数（按 groupKey 去重），用于无结果源过多时给出说明。
    private var hitSourceCount: Int {
        Set(maoResults.map { $0.groupKey }).count
    }

    private func clearResults() {
        searchSerial += 1
        searchTask?.cancel()
        searchTask = nil
        didSearch = false
        errorMessage = nil
        isLoading = false
        maoResults = []
        searchedSiteCount = 0
        totalSiteCount = 0
        isSearchFinished = false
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
        maoResults = []
        searchedSiteCount = 0
        totalSiteCount = 0
        isSearchFinished = false

        // 只捕获引用快照，不把 View / @State 大对象带进异步闭包。
        let sourceManagerRef = sourceManager

        searchTask = Task {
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
                        maoResults = snapshot.entries
                        searchedSiteCount = snapshot.searchedSiteCount
                        totalSiteCount = snapshot.totalSiteCount
                        // 只置 true 不置回 false：防止迟到 Task 把已完成状态改回未完成。
                        if snapshot.finished { isSearchFinished = true }
                        if !snapshot.entries.isEmpty { isLoading = false }
                    }
                }
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard serial == searchSerial else { return }
                maoResults = hits
                isSearchFinished = true
                isLoading = false
                if hits.isEmpty {
                    errorMessage = "该片名在可用猫源里没有匹配。试试用原名或别名搜索；若怀疑订阅已过期，可到「设置 → 猫源」刷新订阅后重试。"
                }
            }
        }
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
