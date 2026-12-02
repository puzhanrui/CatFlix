import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var selection: SelectionManager
    // v55：6 格平铺自定义底栏，替换原生 TabView（iOS UITabBar 硬上限 5 项，
    // 第 5/6 项会被系统折叠进“更多”导航）。key 保持不变，升级用户保留选中位置。
    @AppStorage("selectedTabV3") private var tab = 0

    // MARK: - Tab 定义（顺序与旧 TabView 完全一致）

    private struct TabItem: Identifiable {
        let id: Int
        let title: String
        let icon: String
    }

    private static let tabs: [TabItem] = [
        TabItem(id: 0, title: "视频", icon: "play.rectangle"),
        TabItem(id: 1, title: "收藏", icon: "star"),
        TabItem(id: 2, title: "历史", icon: "clock"),
        TabItem(id: 3, title: "搜索", icon: "magnifyingglass"),
        TabItem(id: 4, title: "资源", icon: "folder.grid"),
        TabItem(id: 5, title: "设置", icon: "gearshape"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            pageContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            bottomBar
        }
        .tint(AppTheme.accent)
        .fullScreenCover(item: Binding(
            get: { selection.route },
            set: { selection.route = $0 }
        )) { route in
            routeView(route)
        }
    }

    // MARK: - 页面内容
    // 采用 switch：切 tab 会重建页面（状态重置），换取只加载当前页，
    // 避免 6 个页面同时触发 .task / onAppear（网络请求、播放器等副作用）。

    @ViewBuilder
    private var pageContent: some View {
        switch tab {
        case 0: DiscoverView()
        case 1: LibraryView(mode: .favorites)
        case 2: LibraryView(mode: .history)
        case 3: SearchView()
        case 4: ResourcesView()
        case 5: SettingsView()
        default: DiscoverView()
        }
    }

    // MARK: - 自定义 6 格平铺底栏

    private var bottomBar: some View {
        VStack(spacing: 0) {
            separator
            HStack(spacing: 0) {
                ForEach(Self.tabs) { item in
                    tabButton(item)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
        // 背景延伸到 home indicator 区域，内容仍受安全区约束。
        .background(barBackground.ignoresSafeArea(edges: .bottom))
    }

    private func tabButton(_ item: TabItem) -> some View {
        let selected = tab == item.id
        return Button {
            tab = item.id
        } label: {
            VStack(spacing: 4) {
                Image(systemName: item.icon)
                    .font(.system(
                        size: 21,
                        weight: selected ? Font.Weight.semibold : Font.Weight.regular
                    ))
                Text(item.title)
                    .font(.system(
                        size: 10,
                        weight: selected ? Font.Weight.semibold : Font.Weight.regular
                    ))
            }
            .foregroundColor(selected ? AppTheme.accent : AppTheme.secondary)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var separator: some View {
        Rectangle()
            .fill(separatorColor)
            .frame(height: 0.5)
    }

    private var barBackground: Color {
        Color(uiColor: UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: "1F1D24")
                : UIColor(hex: "F5F3F7")
        })
    }

    private var separatorColor: Color {
        Color(uiColor: UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: "2E2B36")
                : UIColor(hex: "E2DEE8")
        })
    }

    // MARK: - 模态路由（单一 present 权威）

    @ViewBuilder
    private func routeView(_ route: AppRoute) -> some View {
        switch route {
        case .detail(let item):
            DetailView(item: item)

        case .tmdbDetail(let media):
            TmdbDetailView(media: media)

        case .search:
            SearchView()

        case .player(let session):
            ZStack(alignment: .topTrailing) {
                PlayerView(url: session.url, title: session.title) { progress in
                    library.updateProgress(sessionID: session.id, progress: progress)
                }
                .ignoresSafeArea()

                Button {
                    selection.playback = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.white.opacity(0.92))
                        .background(Circle().fill(Color.black.opacity(0.38)))
                }
                .buttonStyle(PlainButtonStyle())
                .padding(.top, 14)
                .padding(.trailing, 18)
            }
            .background(Color.black)
            .onAppear {
                library.record(session: session)
            }

        case .matchResources(let media):
            MatchResourcesView(media: media)

        case .calendar:
            // 日历原本无 dismiss，route 包装右上角关闭按钮（Q5）。
            ZStack(alignment: .topTrailing) {
                CalendarView()
                    .padding(.top, 8)

                Button {
                    selection.showCalendar = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(AppTheme.secondary)
                        .background(Circle().fill(AppTheme.chipFill))
                }
                .buttonStyle(PlainButtonStyle())
                .padding(.top, 14)
                .padding(.trailing, 16)
            }
            .background(AppTheme.pageBackground)

        case .sourceConfig:
            SourceConfigView()
        }
    }
}
