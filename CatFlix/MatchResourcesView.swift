import SwiftUI

/// 匹配资源页加载阶段。
enum MatchLoadPhase: Equatable {
    case loading
    case loaded
}

/// 分组展示模型：把 (groupKey, rows) 元组包成 Identifiable，
/// 避免 ForEach 对元组元素使用 key path（\.0）带来的编译不确定性。
private struct MatchGroup: Identifiable {
    let key: String
    let rows: [MatchEntry]
    var id: String { key }
}

/// 加载态可观察容器（v16 / K-M11）：
/// 延迟块与 Task 只捕获此类实例 + 环境对象引用，不捕获 View 的 @State 大对象，避免野指针式回调。
final class MatchLoadState: ObservableObject {
    @Published var collection = MatchCollection()
    @Published var phase: MatchLoadPhase = .loading
    @Published var foundCount: Int = 0
}

/// 匹配资源列表页（v16 / T02）。
/// route 只携带 TmdbMedia，页内自行加载；单一 route 权威 + 先关再开；
/// 点条目仅负责「切 active 源 → 进 .detail 真实猫源条目」，header 透传链路一行不改。
struct MatchResourcesView: View {
    let media: TmdbMedia

    @EnvironmentObject var selection: SelectionManager
    @EnvironmentObject var sourceManager: SourceManager
    @Environment(\.presentationMode) private var presentationMode

    @StateObject private var loadState = MatchLoadState()
    @State private var loadTask: Task<Void, Never>?
    @State private var preferOriginal = false
    @State private var filterGroupKey: String?
    @State private var showSources = false

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                header
                content
            }
        }
        .onAppear {
            AppLogger.shared.setScreen("匹配资源")
            AppLogger.shared.log(.info, "进入匹配资源页：\(media.displayName())",
                                 screen: "匹配资源", operation: "onAppear")
            startLoad(preferOriginal: false)
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
        // 换源 sheet 关闭后 sources 变化 → 自动重跑（P1，最小实现）。
        .onChange(of: sourceManager.sources.count) { _ in
            startLoad(preferOriginal: preferOriginal)
        }
        .sheet(isPresented: $showSources) {
            SourcesView()
        }
    }

    // MARK: - 页头

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                closePage()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(AppTheme.ink)
                    .frame(width: 38, height: 38)
                    .background(AppTheme.chipFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())

            VStack(alignment: .leading, spacing: 2) {
                Text("匹配资源")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundColor(AppTheme.ink)
                Text(media.displayName())
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                startLoad(preferOriginal: preferOriginal)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(AppTheme.accent)
                    .frame(width: 38, height: 38)
                    .background(AppTheme.chipFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    // MARK: - 主体（加载 / 空态 / 列表）

    @ViewBuilder
    private var content: some View {
        if loadState.phase == .loading {
            loadingView
        } else if visibleGroups.isEmpty {
            emptyView
        } else {
            resultView
        }
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 60)
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: AppTheme.accent))
            Text("正在多源匹配播放资源…")
                .font(.subheadline.weight(.medium))
                .foregroundColor(AppTheme.ink)
            // Q6：只更新数字，不做逐条动画。
            Text("已找到 \(loadState.foundCount) 条")
                .font(.caption)
                .foregroundColor(AppTheme.secondary)
            Button("取消返回") { closePage() }
                .font(.footnote.weight(.semibold))
                .foregroundColor(AppTheme.accent)
                .padding(.top, 8)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyView: some View {
        VStack(spacing: 0) {
            EmptyStateView(
                systemImage: "magnifyingglass",
                title: "没找到可播的源",
                message: loadState.collection.hint.isEmpty
                    ? "试试用原名重试，或换一个播放源。"
                    : loadState.collection.hint,
                buttonTitle: "用原名重试"
            ) {
                preferOriginal = true
                startLoad(preferOriginal: true)
            }
            .padding(.horizontal, 8)

            Button {
                showSources = true
            } label: {
                Text("换源")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(AppTheme.accent)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 9)
                    .background(AppTheme.chipFill)
                    .clipShape(Capsule())
            }
            .buttonStyle(PlainButtonStyle())
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var resultView: some View {
        VStack(spacing: 12) {
            filterBar
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(visibleGroups) { group in
                        groupSection(key: group.key, rows: group.rows)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 36)
            }
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(title: "全部", count: loadState.collection.entries.count,
                           key: nil)
                ForEach(allGroups) { group in
                    filterChip(title: group.rows.first?.sourceLabel ?? "源",
                               count: group.rows.count,
                               key: group.key)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }

    private func filterChip(title: String, count: Int, key: String?) -> some View {
        let selected = filterGroupKey == key
        return Button {
            filterGroupKey = key
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text("\(count)")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(selected ? AppTheme.ink : AppTheme.secondary)
            }
            .foregroundColor(selected ? AppTheme.ink : AppTheme.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected ? AppTheme.accent.opacity(0.18) : AppTheme.chipFill)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(selected ? AppTheme.accent.opacity(0.5) : AppTheme.stroke,
                            lineWidth: 0.8)
            )
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func groupSection(key: String, rows: [MatchEntry]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive.fill")
                    .font(.caption)
                    .foregroundColor(AppTheme.accent)
                Text(rows.first?.source.name ?? key)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(AppTheme.ink)
                    .lineLimit(1)
                Text("\(rows.count) 条")
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
                Spacer(minLength: 0)
            }

            ForEach(rows) { entry in
                MatchResourceRow(entry: entry) {
                    play(entry)
                }
            }
        }
    }

    // MARK: - 数据

    /// 全部分组（Identifiable 包装）；组顺序沿用 MatchCollection.grouped() 的已排好次序。
    private var allGroups: [MatchGroup] {
        loadState.collection.grouped().map { MatchGroup(key: $0.0, rows: $0.1) }
    }

    /// 筛选后的分组。
    private var visibleGroups: [MatchGroup] {
        guard let key = filterGroupKey else { return allGroups }
        return allGroups.filter { $0.key == key }
    }

    // MARK: - 行为

    /// 加载：先取消旧任务；延迟块/Task 只捕获 loadState、SelectionManager、SourceManager 引用。
    private func startLoad(preferOriginal: Bool) {
        loadTask?.cancel()
        loadState.phase = .loading
        loadState.foundCount = 0

        let state = loadState
        let allSources = sourceManager.sources
        let targetMedia = media
        let useOriginal = preferOriginal

        // 直接走 MatchCollector，以便透传 preferOriginal（「用原名重试」）。
        // 延迟块只捕获 MatchLoadState 实例 + 值类型，不捕获 View 的 @State 大对象。
        loadTask = Task {
            let result = await MatchCollector.collect(
                media: targetMedia,
                sources: allSources,
                preferOriginal: useOriginal,
                progress: { count in
                    DispatchQueue.main.async { state.foundCount = count }
                }
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                state.collection = result
                state.phase = .loaded
            }
        }
    }

    /// 点条目即播：先关当前模态 → 0.45s → setActive → route=.detail（真实猫源条目）。
    /// header 透传链路（DetailView → PlayResolver → PlayerPresenter）一行不改。
    private func play(_ entry: MatchEntry) {
        let sel = selection
        let sm = sourceManager
        let item = entry.item
        let sourceKey = entry.source.key
        let serial = selection.nextNavigationSerial()

        AppLogger.shared.log(.info, "匹配页点播放：\(item.vod_name) / \(entry.source.name)",
                             screen: "匹配资源", operation: "play")
        WatchdogSnapshot.shared.mark(.playTapped,
                                     operation: "匹配页点播放：\(item.vod_name)")

        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            // 令牌过期说明用户已在别处发起新跳转：连 active 源都不要切换。
            guard serial == sel.navigationSerial else { return }
            sm.setActive(sourceKey)
            sel.commit(.detail(item), for: serial)
        }
    }

    /// 返回：加载中先取消 Task 再 dismiss，无残留模态 / 无野指针回调。
    private func closePage() {
        loadTask?.cancel()
        loadTask = nil
        presentationMode.wrappedValue.dismiss()
    }
}
