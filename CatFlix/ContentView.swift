import SwiftUI

struct ContentView: View {
    @EnvironmentObject var sourceManager: SourceManager

    var body: some View {
        TabView {
            HomeView()
                .tabItem { Label("首页", systemImage: "house.fill") }
            SearchView()
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
            SourcesView()
                .tabItem { Label("源管理", systemImage: "film.fill") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
    }
}
