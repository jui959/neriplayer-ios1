import SwiftUI
import UIKit

/// 點輸入框以外的地方收鍵盤。全域手勢掛在 window 上，
/// 不攔截觸摸（cancelsTouchesInView = false），按鈕照常觸發；
/// 點在輸入框本身時不收，避免鍵盤開不起來。
private final class KeyboardDismissTap: NSObject, UIGestureRecognizerDelegate {
    static let shared = KeyboardDismissTap()
    private var installed = false

    func install() {
        guard !installed else { return }
        DispatchQueue.main.async {
            guard let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows })
                .first(where: { $0.isKeyWindow }) else { return }
            let tap = UITapGestureRecognizer(target: self, action: #selector(self.dismissKeyboard))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            window.addGestureRecognizer(tap)
            self.installed = true
        }
    }

    @objc private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current is UITextField || current is UITextView || current is UISearchBar {
                return false
            }
            view = current.superview
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

struct ContentView: View {
    @EnvironmentObject var app: AppCoordinator
    @State private var selectedTab = 0
    @State private var showPlayer = false

    var body: some View {
        TabView(selection: $selectedTab) {
            MiniPlayerHost(onExpand: { showPlayer = true }) {
                DiscoverView(onSearch: { selectedTab = 1 })
            }
            .tabItem { Label("首页", systemImage: "house.fill") }
            .tag(0)

            MiniPlayerHost(onExpand: { showPlayer = true }) {
                SearchView()
            }
            .tabItem { Label("探索", systemImage: "magnifyingglass") }
            .tag(1)

            MiniPlayerHost(onExpand: { showPlayer = true }) {
                LibraryView()
            }
            .tabItem { Label("音乐库", systemImage: "music.note.list") }
            .tag(2)

            MiniPlayerHost(onExpand: { showPlayer = true }) {
                RoomView()
            }
            .tabItem { Label("一起听", systemImage: "person.2.fill") }
            .tag(3)

            MiniPlayerHost(onExpand: { showPlayer = true }) {
                SettingsView()
            }
            .tabItem { Label("设置", systemImage: "gearshape") }
            .tag(4)
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear { KeyboardDismissTap.shared.install() }
        .fullScreenCover(isPresented: $showPlayer) {
            PlayerView().environmentObject(app)
        }
        .task {
            // 启动时校验已保存的 cookie 是否仍然有效，避免"假登录"状态。
            if app.netease.isLoggedIn {
                await app.netease.verifyLogin()
            }
            if app.bilibili.auth.isLoggedIn {
                await app.bilibili.auth.refreshProfile()
            }
            // 预热 B站设备指纹与 wbi mixinKey，首次自动换源少一次 nav/spi 请求延迟。
            await app.bilibili.warmUp()
            if app.spotify.isConnected {
                try? await app.spotify.refreshProfile()
                await app.spotify.refreshRemotePlayback()
            }
        }
        .overlay(alignment: .top) {
            if !app.statusMessage.isEmpty {
                Text(app.statusMessage)
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { app.statusMessage = "" }
                    .onAppear {
                        // 只清掉自己這則提示：同步結果若在 3 秒內取代了
                        // 「已加入我喜歡」，不能被舊計時器提前清掉看不到。
                        let shown = app.statusMessage
                        Task {
                            try? await Task.sleep(nanoseconds: 6_000_000_000)
                            await MainActor.run {
                                if app.statusMessage == shown {
                                    app.statusMessage = ""
                                }
                            }
                        }
                    }
            }
        }
    }
}
