import SwiftUI

@main
struct NeriPlayerApp: App {
    @StateObject private var coordinator = AppCoordinator()
    @StateObject private var theme = ThemeStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(coordinator)
                .environmentObject(theme)
                .tint(theme.color)
                .onAppear {
                    // CarPlay / Widget / Live Activity / 畫中畫歌詞共用同一個 coordinator
                    ExternalSurfacesCoordinator.shared.bind(coordinator)
                }
        }
    }
}
