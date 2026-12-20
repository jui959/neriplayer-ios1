import SwiftUI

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
