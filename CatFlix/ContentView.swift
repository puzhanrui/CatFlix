import SwiftUI

struct ContentView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var selection: SelectionManager
    // v16：新 key 避免老索引语义错位（旧 1=日历，新 1=收藏）。
    @AppStorage("selectedTabV2") private var tab = 0

    private let tabs: [(title: String, icon: String)] = [
        ("视频", "play.rectangle"),
        ("收藏", "star"),
        ("历史", "clock"),
        ("资源", "folder"),
        ("设置", "gearshape")
    ]

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                AppTheme.pageBackground
                    .ignoresSafeArea()

                // 主内容：底部给 TabBar 留白，顶部回收原 capsule 占位（C5 / N03）。
                Group {
                    switch tab {
                    case 0: DiscoverView()
                    case 1: LibraryView(mode: .favorites)
                    case 2: LibraryView(mode: .history)
                    case 3: PlayerHubView()
                    default: SettingsView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, bottomBarHeight(geo))

                // 悬浮搜索：位于 ZStack 层，不随内容滚动。
                floatingSearch(geo)

                bottomTabBar(geo)
            }
            // 底部对齐物理屏幕：让图标行紧贴 Home Indicator 上方，
            // 避免 ZStack 先按安全区底对齐、内部再加 safeArea 留白的双重计算。
            .ignoresSafeArea(edges: .bottom)
        }
        .fullScreenCover(item: Binding(
            get: { selection.route },
            set: { selection.route = $0 }
        )) { route in
            routeView(route)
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
        }
    }

    // MARK: - 底部导航（v16 / T04）

    /// TabBar 总高度 = 内容区 56pt + 底部安全区。
    private func bottomBarHeight(_ geo: GeometryProxy) -> CGFloat {
        56 + geo.safeAreaInsets.bottom
    }

    private func bottomTabBar(_ geo: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Array(tabs.enumerated()), id: \.offset) { index, item in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { tab = index }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: item.icon)
                                .font(.system(size: 20,
                                              weight: tab == index ? .semibold : .regular))
                            Text(item.title)
                                .font(.caption2.weight(tab == index ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundColor(tab == index ? AppTheme.accent : AppTheme.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.top, 6)
            .overlay(Divider(), alignment: .top)

            // Home Indicator 区域只做背景延伸，不再额外抬高图标行。
            Color.clear.frame(height: geo.safeAreaInsets.bottom)
        }
        // 背景覆盖图标行 + Home Indicator 区域，一直铺到物理底部。
        .background(AppTheme.cardFill)
    }

    private func floatingSearch(_ geo: GeometryProxy) -> some View {
        Button {
            selection.showSearch = true
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 52, height: 52)
                .background(AppTheme.coolGradient())
                .clipShape(Circle())
                .shadow(color: Color.black.opacity(0.18), radius: 10, x: 0, y: 5)
        }
        .buttonStyle(PlainButtonStyle())
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(.trailing, 18)
        .padding(.bottom, bottomBarHeight(geo) + 14)
    }
}
