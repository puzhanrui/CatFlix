import SwiftUI

@main
struct CatFlixApp: App {
    @StateObject private var sourceManager = SourceManager.shared
    @StateObject private var library = LibraryStore.shared
    @StateObject private var selection = SelectionManager()
    @AppStorage("appearanceMode") private var appearanceMode = 0

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(sourceManager)
                .environmentObject(library)
                .environmentObject(selection)
                .preferredColorScheme(colorScheme)
        }
    }

    private var colorScheme: ColorScheme? {
        switch appearanceMode {
        case 1: return .light
        case 2: return .dark
        default: return nil
        }
    }
}
