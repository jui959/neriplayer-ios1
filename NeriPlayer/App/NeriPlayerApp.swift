import SwiftUI

@main
struct NeriPlayerApp: App {
    @StateObject private var coordinator = AppCoordinator()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(coordinator)
                .onAppear {
                    // CarPlay / Widget / Live Activity / 畫中畫歌詞共用同一個 coordinator
                    ExternalSurfacesCoordinator.shared.bind(coordinator)
                }
        }
    }
}
