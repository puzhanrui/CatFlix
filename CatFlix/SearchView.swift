import SwiftUI

/// 搜索页（S01）：默认 TMDB 搜索并进入 TMDB 详情；
/// 「猫源」页签并发遍历订阅脚本 /config 返回的 node 站点，聚合结果后进入真实猫源条目详情。
struct SearchView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @EnvironmentObject var selection: SelectionManager
    @Environment(\.presentationMode) private var presentationMode

    private enum Scope: String, CaseIterable, Equatable {
        case tmdb = "TMDB"
        case mao = "猫源"
    }

    @State private var query = ""
    @State private var scope: Scope = .tmdb
    @State private var results: [TmdbMedia] = []
    /// 猫源结果必须携带命中源：DetailView 用 sourceManager.active 取源，
    /// 多源搜索后先切到命中源，才能用正确的源请求详情/播放。
    @State private var maoResults: [MatchEntry] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var isLoading = false
    @State private var didSearch = false
    @State private var errorMessage: String?

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                searchBar
                scopePicker
                content
            }
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Button {
                presentationMode.wrappedValue.dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(AppTheme.ink)
                    .frame(width: 40, height: 44)
                    .background(AppTheme.cardFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())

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
            ProgressView("正在搜索…")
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
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("找到 \(resultCount) 部作品")
                        .font(.caption)
                        .foregroundColor(AppTheme.secondary)
                        .padding(.horizontal, 18)

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 100, maximum: 132), spacing: 16)],
                        spacing: 20
                    ) {
                        if scope == .tmdb {
                            ForEach(results) { media in
                                Button { openTmdbDetail(media) } label: {
                                    PosterCard(tmdb: media, width: 108)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }
                        } else {
                            ForEach(maoResults) { entry in
                                Button { openMaoDetail(entry) } label: {
                                    PosterCard(item: entry.item, width: 108)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }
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

    private var resultCount: Int {
        scope == .tmdb ? results.count : maoResults.count
    }

    private func clearResults() {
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

        // 先取消上一次搜索，避免慢源回调覆盖新关键词的结果。
        searchTask?.cancel()
        isLoading = true
        didSearch = true
        errorMessage = nil
        results = []
        maoResults = []

        // 只捕获值类型快照（Bool / 引用），不把 View / @State 大对象带进异步闭包。
        let isTmdbScope = scope == .tmdb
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
                let hits = await MatchCollector.collect(keyword: keyword, sources: liveSources)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    maoResults = hits
                    isLoading = false
                    if hits.isEmpty {
                        errorMessage = "订阅猫源里没找到，试试用原名重试"
                    }
                }
            }
        }
    }

    // K7：先 dismiss 当前搜索模态，0.45s 后再设置单一 route，避免 present 冲突。
    private func openTmdbDetail(_ media: TmdbMedia) {
        let serial = selection.nextNavigationSerial()
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            selection.commit(.tmdbDetail(media), for: serial)
        }
    }

    /// 点猫源结果：结果可能来自非激活源，必须在提交详情前切到命中源，
    /// 否则 DetailView 仍用旧的（可能失效的）active 源请求详情/播放。
    /// 令牌 + 0.45s 延迟与 MatchResourcesView.play() 保持一致，header / 播放链路零改动。
    private func openMaoDetail(_ entry: MatchEntry) {
        let sm = sourceManager
        let sel = selection
        let item = entry.item
        let sourceKey = entry.source.key
        let serial = sel.nextNavigationSerial()
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard serial == sel.navigationSerial else { return }
            sm.setActive(sourceKey)
            sel.commit(.detail(item), for: serial)
        }
    }
}
