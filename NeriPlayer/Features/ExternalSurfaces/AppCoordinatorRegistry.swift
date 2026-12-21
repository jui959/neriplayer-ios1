import Foundation

extension Notification.Name {
    /// AppCoordinator 已註冊（CarPlay scene 可能比 SwiftUI onAppear 先連上，
    /// 收到此通知後應重建模板）。
    static let neriCoordinatorReady = Notification.Name("neri.coordinatorReady")
}

/// 讓非 SwiftUI 入口（CarPlay scene delegate、PiP delegate）取得同一個
/// AppCoordinator 例項，而不改動既有的 @StateObject 注入結構。
/// 由 NeriPlayerApp 在 ContentView onAppear 時註冊。
@MainActor
final class AppCoordinatorRegistry {
    static let shared = AppCoordinatorRegistry()

    private(set) weak var coordinator: AppCoordinator?

    private init() {}

    func register(_ coordinator: AppCoordinator) {
        guard self.coordinator !== coordinator else { return }
        self.coordinator = coordinator
        NotificationCenter.default.post(name: .neriCoordinatorReady, object: nil)
    }
}
