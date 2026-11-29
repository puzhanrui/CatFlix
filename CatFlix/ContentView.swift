import SwiftUI

struct ContentView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var selection: SelectionManager
    @AppStorage("selectedTab") private var tab = 0

    private let tabs = ["目录", "日历", "清单", "播放器", "设置"]

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            Group {
                switch tab {
                case 0: DiscoverView()
                case 1: CalendarView()
                case 2: LibraryView()
                case 3: PlayerHubView()
                default: SettingsView()
                }
            }
            .padding(.top, 74)

            topCapsule
        }
        .fullScreenCover(item: Binding(
            get: { selection.route },
            set: { selection.route = $0 }
        )) { route in
            routeView(route)
        }
    }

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
        }
    }

    private var topCapsule: some View {
        HStack(spacing: 8) {
            // 左侧等宽占位，使中间胶囊视觉居中、与右侧搜索按钮左右对称。
            Color.clear.frame(width: 42, height: 42)

            HStack(spacing: 0) {
                ForEach(Array(tabs.enumerated()), id: \.offset) { index, title in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { tab = index }
                    } label: {
                        Text(title)
                            .font(.footnote.weight(tab == index ? .bold : .medium))
                            .foregroundColor(tab == index ? AppTheme.ink : AppTheme.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(tab == index ? AppTheme.cardFill : Color.clear)
                            )
                            .shadow(color: tab == index ? Color.black.opacity(0.06) : .clear,
                                    radius: 5, x: 0, y: 2)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(4)
            .background(AppTheme.cardFill)
            .cornerRadius(24)
            .fixedSize(horizontal: false, vertical: true)

            Button {
                selection.showSearch = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(AppTheme.ink)
                    .frame(width: 42, height: 42)
                    .background(AppTheme.cardFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())
            .frame(width: 42, height: 42)
        }
        .shadow(color: Color.black.opacity(0.08), radius: 16, x: 0, y: 6)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}
