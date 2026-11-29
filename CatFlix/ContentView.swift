import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var selection: SelectionManager
    // v16：新 key 避免老索引语义错位（旧 1=日历，新 1=收藏）。
    @AppStorage("selectedTabV2") private var tab = 0

    init() {
        // 原生 TabView 样式：深色/浅色都跟随 AppTheme 色板，选中色为品牌紫。
        let appearance = UITabBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: "1F1D24")
                : UIColor(hex: "F5F3F7")
        }
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
        UITabBar.appearance().isTranslucent = false
        UITabBar.appearance().tintColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: "8B7CF6")
                : UIColor(hex: "6C5CE7")
        }
        UITabBar.appearance().unselectedItemTintColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(hex: "A9A3B2")
                : UIColor(hex: "77717F")
        }
    }

    /// 原生 tab bar 高度 49pt + Home Indicator 安全区。
    private var bottomInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }?.safeAreaInsets.bottom ?? 0
    }

    var body: some View {
        TabView(selection: $tab) {
            DiscoverView()
                .tabItem { Label("视频", systemImage: "play.rectangle") }
                .tag(0)

            LibraryView(mode: .favorites)
                .tabItem { Label("收藏", systemImage: "star") }
                .tag(1)

            LibraryView(mode: .history)
                .tabItem { Label("历史", systemImage: "clock") }
                .tag(2)

            PlayerHubView()
                .tabItem { Label("资源", systemImage: "folder") }
                .tag(3)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(4)
        }
        .tint(AppTheme.accent)
        // v20 根治：悬浮按钮只用 52x52 圆形命中区，offset 仅位移、不扩大 hit target；
        // 不用 padding，避免透明扩展区盖住原生 TabBar 导致点击无响应。
        .overlay(alignment: .bottomTrailing) {
            floatingSearchButton
                .offset(x: -18, y: -(49 + bottomInset + 14))
        }
        .fullScreenCover(item: Binding(
            get: { selection.route },
            set: { selection.route = $0 }
        )) { route in
            routeView(route)
        }
    }

    private var floatingSearchButton: some View {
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
        .contentShape(Circle())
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
}
