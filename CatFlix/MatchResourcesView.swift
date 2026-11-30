import SwiftUI

/// 匹配资源页加载阶段。
enum MatchLoadPhase: Equatable {
    case loading
    case loaded
}

/// 加载态可观察容器（v16 / K-M11）：
/// 延迟块与 Task 只捕获此类实例 + 环境对象引用，不捕获 View 的 @State 大对象，避免野指针式回调。
final class MatchLoadState: ObservableObject {
    @Published var collection = MatchCollection()
    @Published var phase: MatchLoadPhase = .loading
    @Published var foundCount: Int = 0
    /// 引擎启动失败时展示可重试空态；成功加载或重新发起加载时清空。
    @Published var engineFailure: String? = nil
}

/// 匹配资源列表页（v16 / T02）。
/// route 只携带 TmdbMedia，页内自行加载；单一 route 权威 + 先关再开；
/// 点条目仅负责「切 active 源 → 进 .detail 真实猫源条目」，header 透传链路一行不改。
///
/// UI 改造第 2 批：结果区改用共享 `MatchGroupedResultsView`（进度 / 筛选 / 分组 / 换平台）；
/// `startLoad` 与 `play(entry)` 的语义保持原样，播放链路零改动。
struct MatchResourcesView: View {
    let media: TmdbMedia

    @EnvironmentObject var selection: SelectionManager
    @EnvironmentObject var sourceManager: SourceManager
    @Environment(\.presentationMode) private var presentationMode

    @StateObject private var loadState = MatchLoadState()
    @State private var loadTask: Task<Void, Never>?
    @State private var preferOriginal = false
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
        if let msg = loadState.engineFailure {
            engineFailureView(msg)
        } else if loadState.phase == .loading {
            loadingView
        } else if loadState.collection.entries.isEmpty {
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
            // Q6：只更新数字，不做逐条动画。进度文案接 collect(media:progress:) 的回调。
            Text("正在搜索 \(sourceManager.sources.count) 个站点… 已找到 \(loadState.foundCount) 条")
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
        // 第 2 批：结果区统一交给共享分组组件（进度 / 筛选 / 换平台由组件内部处理）。
        // 点条目仍走 play(entry)：切 active 源 → .detail，播放链路零改动。
        MatchGroupedResultsView(
            collection: loadState.collection,
            onPick: { entry in play(entry) },
            searchingSiteCount: sourceManager.sources.count
        )
    }

    // MARK: - 数据

    /// 加载：先取消旧任务；延迟块/Task 只捕获 loadState、SelectionManager、SourceManager 引用。
    private func startLoad(preferOriginal: Bool) {
        loadTask?.cancel()
        loadState.engineFailure = nil
        loadState.phase = .loading
        loadState.foundCount = 0

        let state = loadState
        let allSources = sourceManager.sources
        let targetMedia = media
        let useOriginal = preferOriginal

        // 直接走 MatchCollector，以便透传 preferOriginal（「用原名重试」）。
        // 延迟块只捕获 MatchLoadState 实例 + 值类型，不捕获 View 的 @State 大对象。
        loadTask = Task {
            // v35 gate：先确保站点已注入（内部幂等、并发复用），再做透明 fan-out 匹配。
            await SubscriptionManager.shared.ensureSubscriptionSourcesReady()
            let engine = NodeRunner.shared.engineState
            if engine == .failed {
                await MainActor.run {
                    state.engineFailure = "猫源引擎启动失败，站点列表暂不可用。"
                    state.phase = .loaded
                }
                return
            }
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

    /// 引擎启动失败的可重试空态；沿用当前「是否用原名」偏好重走完整加载流程。
    private func engineFailureView(_ msg: String) -> some View {
        SoftCard {
            EmptyStateView(
                systemImage: "exclamationmark.triangle",
                title: "引擎未就绪",
                message: msg,
                buttonTitle: "重试"
            ) {
                startLoad(preferOriginal: preferOriginal)
            }
        }
    }

    // MARK: - 行为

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
