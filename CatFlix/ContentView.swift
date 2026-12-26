import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var selection: SelectionManager
    // v56：底栏照抄别催了——悬浮深色毛玻璃胶囊 + 实心图标 + 选中粉橙渐变方块。
    // v55 起用自定义 6 格平铺底栏替换原生 TabView（规避 iOS UITabBar 5 项上限折叠出“更多”）。
    // key 保持不变，升级用户保留选中位置。
    @AppStorage("selectedTabV3") private var tab = 0

    // MARK: - Tab 定义（顺序与旧 TabView 完全一致，图标全部 iOS 15.0+ 可用）

    private struct TabItem: Identifiable {
        let id: Int
        let title: String
        let icon: String
    }

    private static let tabs: [TabItem] = [
        TabItem(id: 0, title: "视频", icon: "play.fill"),
        TabItem(id: 1, title: "收藏", icon: "heart.fill"),
        TabItem(id: 2, title: "历史", icon: "clock.fill"),
        TabItem(id: 3, title: "搜索", icon: "magnifyingglass"),
        TabItem(id: 4, title: "资源", icon: "archivebox.fill"),
        TabItem(id: 5, title: "设置", icon: "gearshape.fill"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            pageContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            bottomBar
        }
        // Fill the uncovered space between short pages and the floating tab bar with the
        // same adaptive app gradient, instead of the system's white/black default surface.
        .background(AppTheme.pageBackground.ignoresSafeArea())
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

    // MARK: - 悬浮胶囊底栏（照抄别催了）

    /// 胶囊圆角半径，背景与描边共用，保证形态一致。
    private var capsuleCorner: CGFloat { 26 }

    private var capsuleShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: capsuleCorner, style: .continuous)
    }

    /// 深色毛玻璃胶囊：Material 为 iOS 15.0+，叠加半透明黑确保深浅外观下都是深色。
    private var capsuleBackground: some View {
        ZStack {
            capsuleShape.fill(Material.ultraThin)
            capsuleShape.fill(Color.black.opacity(0.32))
        }
    }

    private var capsuleBorder: some View {
        capsuleShape
            .stroke(Color.white.opacity(0.16), lineWidth: 0.8)
    }

    /// 选中项粉→橙渐变方块。
    private var selectionGradient: LinearGradient {
        LinearGradient(
            colors: [AppTheme.pink, AppTheme.orange],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            ForEach(Self.tabs) { item in
                tabButton(item)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 9)
        .background(capsuleBackground)
        .overlay(capsuleBorder)
        // 外边距让胶囊悬浮；底部位于 home indicator 上方的安全区内。
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func tabButton(_ item: TabItem) -> some View {
        let selected = tab == item.id
        return Button {
            tab = item.id
        } label: {
            VStack(spacing: 4) {
                iconView(item.icon, selected: selected)
                Text(item.title)
                    .font(.system(
                        size: 10,
                        weight: selected ? Font.Weight.semibold : Font.Weight.medium
                    ))
                    .foregroundColor(selected ? AppTheme.pink : Color.white.opacity(0.9))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func iconView(_ name: String, selected: Bool) -> some View {
        let image = Image(systemName: name)
            .font(.system(size: 22, weight: Font.Weight.semibold))
            .foregroundColor(.white)
            .frame(width: 38, height: 38)
        return Group {
            if selected {
                image.background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(selectionGradient)
                )
            } else {
                image
            }
        }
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
