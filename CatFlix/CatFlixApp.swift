import SwiftUI

@main
struct CatFlixApp: App {
    @StateObject private var sourceManager = SourceManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(sourceManager)
        }
    }
}
