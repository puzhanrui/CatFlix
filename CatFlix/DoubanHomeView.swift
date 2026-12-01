import SwiftUI

/// 豆瓣态首页：三 tab 条 + 海报流 + 加载 / 空 / 错态 + 下拉刷新 + 详情链路。
/// 顶部胶囊由 HomeView 以 header 传入，两态共用同一套「首页模式 / 站源」菜单，
/// 因此豆瓣态下用户仍可切回 TMDB。Node 调用集中在 DoubanHomeViewModel 内。
struct DoubanHomeView<Header: View>: View {
    @StateObject private var viewModel = DoubanHomeViewModel()
    @EnvironmentObject var selection: SelectionManager

    let header: Header

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 10)

            tabBar

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 16) {
                    content
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 36)
            }
            .refreshable { await viewModel.refresh() }
        }
        .task { await viewModel.loadIfNeeded() }
    }

    // MARK: - 三 tab

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 20) {
                ForEach(DoubanTab.allCases) { tab in
                    Button {
                        Task { await viewModel.selectTab(tab) }
                    } label: {
                        VStack(spacing: 6) {
                            Text(tab.displayName)
                                .font(.subheadline.weight(
                                    tab == viewModel.currentTab ? .bold : .medium
                                ))
                                .foregroundColor(
                                    tab == viewModel.currentTab ? AppTheme.ink : AppTheme.secondary
                                )
                            Capsule()
                                .fill(tab == viewModel.currentTab
                                      ? AppTheme.pink : Color.clear)
                                .frame(height: 2)
                        }
                        .fixedSize()
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.top, 14)
    }

    // MARK: - 主体状态

    @ViewBuilder
    private var content: some View {
        if viewModel.siteUnavailable {
            EmptyStateView(
                systemImage: "wand.and.stars",
                title: "暂无豆瓣站点",
                message: "当前源未提供豆瓣站点，请检查订阅 /config",
                buttonTitle: "重新检测"
            ) {
                Task { await viewModel.retry() }
            }
        } else if viewModel.isLoading && viewModel.items.isEmpty {
            ProgressView("正在加载豆瓣首页…")
                .foregroundColor(AppTheme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        } else if viewModel.items.isEmpty {
            EmptyStateView(
                systemImage: "film",
                title: viewModel.errorMessage == nil ? "暂时没有内容" : "加载失败",
                message: viewModel.errorMessage ?? "该分类暂时没有豆瓣条目，稍后再试。",
                buttonTitle: "重新加载"
            ) {
                Task { await viewModel.retry() }
            }
        } else {
            posterGrid
            inlineError
            loadMoreFooter
        }
    }

    private var posterGrid: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 104), spacing: 14)],
            spacing: 20
        ) {
            ForEach(viewModel.items) { item in
                Button {
                    openDetail(item)
                } label: {
                    DoubanPosterCard(item: item)
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var inlineError: some View {
        if let error = viewModel.errorMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundColor(AppTheme.orange)
                Text(error)
                    .font(.caption)
                    .foregroundColor(AppTheme.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    Task { await viewModel.retry() }
                } label: {
                    Text("重试")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(AppTheme.accent)
                }
                .buttonStyle(PlainButtonStyle())
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(AppTheme.chipFill)
            )
        }
    }

    @ViewBuilder
    private var loadMoreFooter: some View {
        if viewModel.isLoadingMore {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        } else if viewModel.hasMore {
            Button {
                Task { await viewModel.loadMore() }
            } label: {
                Text("加载更多")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(AppTheme.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(PlainButtonStyle())
        }
    }

    // MARK: - 详情链路（复用既有 AppRoute.detail）

    private func openDetail(_ item: VideoItem) {
        let serial = selection.nextNavigationSerial()
        selection.commit(.detail(item), for: serial)
    }
}
