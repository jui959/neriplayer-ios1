import SwiftUI

// MARK: - Spotify 瀏覽（探索頁「Spotify」來源）
//
// 播放方式（官方限制，見 SpotifyAPI 說明）：
// - 點歌預設：換源播放（歌名+歌手到網易雲/B站找原曲，在本 App 內聽，
//   照清單順序從點的那首播；一起聽房間內同步給成員）。
// - 「在 Spotify 播放」只在選單明確選時才走 Web API Player 控制
//   （需 Premium + 可用裝置），點歌本身不會跳「找不到裝置」。
// - 「在 Spotify 開啟」：跳轉 Spotify App / 網頁。

struct SpotifyBrowseView: View {
    @EnvironmentObject var app: AppCoordinator
    let keyword: String

    @State private var segment = 0  // 0 搜尋 / 1 我的歌單 / 2 收藏歌曲
    @State private var searchResults: [SpotifyTrackItem] = []
    @State private var playlists: [SpotifyPlaylistItem] = []
    @State private var saved: [SpotifyTrackItem] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var loadedLibrary = false

    private var trimmedKeyword: String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let remote = app.spotify.remotePlayback {
                SpotifyRemoteBar(remote: remote)
                    .padding(.horizontal, 16)
            }

            if !app.spotify.isConnected {
                SpotifyConnectPanel()
                    .padding(.horizontal, 16)
            } else {
                Picker("Spotify", selection: $segment) {
                    Text("搜尋").tag(0)
                    Text("我的歌單").tag(1)
                    Text("收藏歌曲").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                if app.ltw.isInRoom {
                    Label("一起聽房間內：點 Spotify 歌曲會換源播放並同步給所有成員",
                          systemImage: "person.2.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }

                content
            }
        }
        .task(id: "\(segment)|\(trimmedKeyword)|\(app.spotify.isConnected)") {
            await load()
        }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && searchResults.isEmpty && playlists.isEmpty && saved.isEmpty {
            HStack(spacing: 8) {
                ProgressView()
                Text("載入中…").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
        } else if let loadError {
            VStack(alignment: .leading, spacing: 8) {
                Text(loadError).font(.callout).foregroundStyle(.secondary)
                Button("重試") { Task { await load(force: true) } }
            }
            .padding(.horizontal, 16)
        } else {
            switch segment {
            case 1:
                if playlists.isEmpty {
                    emptyText("沒有歌單（或尚未載入）")
                } else {
                    VStack(spacing: 0) {
                        ForEach(playlists) { playlist in
                            NavigationLink {
                                SpotifyPlaylistView(playlist: playlist)
                                    .environmentObject(app)
                            } label: {
                                playlistRow(playlist)
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 76)
                        }
                    }
                    .padding(.horizontal, 16)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 16)
                }
            case 2:
                trackList(saved, emptyMessage: "沒有收藏歌曲（或尚未載入）")
            default:
                if trimmedKeyword.isEmpty {
                    emptyText("輸入關鍵字搜尋 Spotify 歌曲，或切到「我的歌單 / 收藏歌曲」")
                } else {
                    trackList(searchResults, emptyMessage: "沒有找到相關 Spotify 歌曲")
                }
            }
        }
    }

    private func emptyText(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
    }

    private func trackList(_ items: [SpotifyTrackItem], emptyMessage: String) -> some View {
        Group {
            if items.isEmpty {
                emptyText(emptyMessage)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        Task { await app.playSpotifyListViaAlternateSource(items) }
                    } label: {
                        Label("全部換源播放（在本 App 內聽）",
                              systemImage: "arrow.triangle.2.circlepath")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16)

                    VStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            SpotifyTrackRow(item: item, list: items, index: index)
                            Divider().padding(.leading, 76)
                        }
                    }
                    .padding(.horizontal, 16)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private func playlistRow(_ playlist: SpotifyPlaylistItem) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: playlist.coverUrl ?? "")) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ZStack {
                    Color.green.opacity(0.15)
                    Image(systemName: "music.note.list").foregroundStyle(.green)
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name).lineLimit(1).foregroundStyle(.primary)
                HStack(spacing: 6) {
                    if let owner = playlist.ownerName {
                        Text(owner)
                    }
                    if let count = playlist.trackCount {
                        Text("\(count) 首")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    private func load(force: Bool = false) async {
        guard app.spotify.isConnected else { return }
        loadError = nil
        switch segment {
        case 0:
            let q = trimmedKeyword
            guard !q.isEmpty else {
                searchResults = []
                return
            }
            // 輸入防抖，避免每打一個字就打 API
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            isLoading = true
            defer { isLoading = false }
            do {
                searchResults = try await app.spotify.searchTracks(keyword: q)
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        case 1, 2:
            if loadedLibrary && !force { return }
            isLoading = true
            defer { isLoading = false }
            do {
                async let playlistsTask = app.spotify.myPlaylists()
                async let savedTask = app.spotify.savedTracks()
                playlists = try await playlistsTask
                saved = try await savedTask
                loadedLibrary = true
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        default:
            break
        }
    }
}

// MARK: - 連結面板（未登入時）

struct SpotifyConnectPanel: View {
    @EnvironmentObject var app: AppCoordinator
    @State private var clientIdInput = ""
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("連結 Spotify", systemImage: "music.note")
                .font(.headline)
            Text("需要你自己的 Spotify Client ID：到 developer.spotify.com/dashboard 建立 App，Redirect URI 填 \(SpotifyAPI.redirectURI)，再把 Client ID 貼到設定頁「Spotify」區（或下方）。連結後可搜尋、看歌單與收藏；完整歌曲由 Spotify 播放（需 Premium），或用「換源播放」在本 App 內聽。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !app.spotify.hasClientId {
                TextField("Spotify Client ID", text: $clientIdInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Button("儲存 Client ID") {
                    app.spotify.clientId = clientIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    clientIdInput = ""
                }
                .disabled(clientIdInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button {
                    busy = true
                    errorMessage = nil
                    Task {
                        do {
                            try await app.spotify.connect()
                            app.statusMessage = "已連結 Spotify：\(app.spotify.profile?.displayName ?? "")"
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                        busy = false
                    }
                } label: {
                    if busy {
                        ProgressView()
                    } else {
                        Label("登入 Spotify", systemImage: "person.crop.circle.badge.plus")
                    }
                }
                .disabled(busy)
            }

            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - 正在 Spotify 播放（遠端控制列）

struct SpotifyRemoteBar: View {
    @EnvironmentObject var app: AppCoordinator
    let remote: SpotifyRemotePlayback

    var body: some View {
        HStack(spacing: 10) {
            AsyncImage(url: URL(string: remote.coverUrl ?? "")) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ZStack {
                    Color.green.opacity(0.15)
                    Image(systemName: "music.note").foregroundStyle(.green)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text("正在 Spotify 播放\(remote.deviceName.map { " · \($0)" } ?? "")")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .lineLimit(1)
                Text(remote.trackName ?? "未知歌曲")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(remote.artistText ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                Task { await app.spotifyRemotePrevious() }
            } label: {
                Image(systemName: "backward.fill")
            }
            Button {
                Task { await app.spotifyRemoteToggle() }
            } label: {
                Image(systemName: remote.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
            }
            Button {
                Task { await app.spotifyRemoteNext() }
            } label: {
                Image(systemName: "forward.fill")
            }
        }
        .buttonStyle(.plain)
        .padding(10)
        .background(Color.green.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task {
            await app.spotify.refreshRemotePlayback()
        }
    }
}

// MARK: - 歌曲列

struct SpotifyTrackRow: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.openURL) private var openURL
    let item: SpotifyTrackItem
    /// 所在清單與序號：點歌照清單順序播（舊版只播單首，Spotify 隨機接管）。
    var list: [SpotifyTrackItem] = []
    var index: Int = 0
    /// 在歌單內時帶 playlist id，Spotify 端用 context_uri 照歌單順序續播。
    var playlistId: String? = nil

    @State private var alertMessage: String?
    @State private var showAlert = false
    /// 只有「在 Spotify 播放」找不到裝置時，對話框才提供換源播放；
    /// 換源本身失敗時不再提供同一顆按鈕，避免點了整批重匹配迴圈。
    @State private var alertOffersAlternateSource = false

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: item.coverUrl ?? "")) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ZStack {
                    Color.green.opacity(0.15)
                    Image(systemName: "music.note").foregroundStyle(.green)
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).lineLimit(1)
                Text(item.artistText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let album = item.album, !album.isEmpty {
                    Text(album)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer()

            // 換源播放：在本 App 內聽完整版（一起聽同步也走這條）
            Button {
                Task {
                    if let message = await app.playSpotifyListViaAlternateSource(list.isEmpty ? [item] : list, startAt: index) {
                        alertOffersAlternateSource = false
                        alertMessage = message
                        showAlert = true
                    }
                }
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.body)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("換源播放")

            Menu {
                Button {
                    playOnSpotifyDevice()
                } label: {
                    Label(app.ltw.isInRoom ? "換源播放並同步一起聽" : "在 Spotify 播放",
                          systemImage: "play.circle")
                }
                Button {
                    Task {
                        if let message = await app.playSpotifyListViaAlternateSource(list.isEmpty ? [item] : list, startAt: index) {
                            alertMessage = message
                            showAlert = true
                        }
                    }
                } label: {
                    Label("換源播放（本 App 內聽）",
                          systemImage: "arrow.triangle.2.circlepath")
                }
                if item.previewUrl != nil {
                    Button {
                        Task { await app.playTrack(item.track) }
                    } label: {
                        Label("試聽 30 秒", systemImage: "timer")
                    }
                }
                Button {
                    if let url = item.openInSpotifyURL { openURL(url) }
                } label: {
                    Label("在 Spotify 開啟", systemImage: "arrow.up.forward.app")
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture { primaryPlay() }
        .alert("Spotify", isPresented: $showAlert) {
            Button("在 Spotify 開啟") {
                if let url = item.openInSpotifyURL { openURL(url) }
            }
            if alertOffersAlternateSource {
                Button("換源播放") {
                    Task {
                        if let message = await app.playSpotifyListViaAlternateSource(list.isEmpty ? [item] : list, startAt: index) {
                            alertOffersAlternateSource = false
                            alertMessage = message
                            showAlert = true
                        }
                    }
                }
            }
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    /// 點歌預設動作（上一版行為）：直接換源播放原曲，在本 App 內聽，
    /// 照清單順序從點的那首播（找不到原曲的跳過並回報）；一起聽
    /// 房間內同步給成員。不走 Spotify 裝置控制、不跳「找不到裝置」。
    private func primaryPlay() {
        Task {
            if let message = await app.playSpotifyListViaAlternateSource(
                list.isEmpty ? [item] : list, startAt: index) {
                alertOffersAlternateSource = false
                alertMessage = message
                showAlert = true
            }
        }
    }

    /// 明確選「在 Spotify 播放」才走 Web API 控制 Spotify 裝置
    /// （照清單順序、關隨機）；沒裝置時才顯示找不到裝置訊息。
    private func playOnSpotifyDevice() {
        Task {
            let contextUri = playlistId.map { "spotify:playlist:\($0)" }
            if let message = await app.playOnSpotify(
                item, list: list.isEmpty ? nil : list,
                startAt: index, contextUri: contextUri) {
                alertOffersAlternateSource = true
                alertMessage = message
                showAlert = true
            }
        }
    }
}

// MARK: - 歌單曲目

struct SpotifyPlaylistView: View {
    @EnvironmentObject var app: AppCoordinator
    let playlist: SpotifyPlaylistItem

    @State private var tracks: [SpotifyTrackItem] = []
    @State private var isLoading = true
    @State private var loadError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let remote = app.spotify.remotePlayback {
                    SpotifyRemoteBar(remote: remote)
                        .padding(.horizontal, 16)
                }
                if app.ltw.isInRoom {
                    Label("一起聽房間內：點歌會換源播放並同步給所有成員",
                          systemImage: "person.2.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
                HStack(spacing: 10) {
                    let fav = FavoritePlaylist.spotify(playlist)
                    let isFav = app.isFavoritePlaylist(source: fav.source,
                                                       playlistId: fav.playlistId)
                    Button {
                        app.toggleFavoritePlaylist(fav)
                    } label: {
                        Label(isFav ? "已收藏歌單" : "收藏歌單",
                              systemImage: isFav ? "star.fill" : "star")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .foregroundStyle(isFav ? Color.orange : Color.primary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                if isLoading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("載入中…").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                } else if let loadError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(loadError).font(.callout).foregroundStyle(.secondary)
                        Button("重試") { Task { await load() } }
                    }
                    .padding(.horizontal, 16)
                } else if tracks.isEmpty {
                    Text("這個歌單沒有可顯示的歌曲")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                } else {
                    Button {
                        Task { await app.playSpotifyListViaAlternateSource(tracks) }
                    } label: {
                        Label("全部換源播放（在本 App 內聽）",
                              systemImage: "arrow.triangle.2.circlepath")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16)

                    VStack(spacing: 0) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, item in
                            SpotifyTrackRow(item: item, list: tracks, index: index,
                                            playlistId: playlist.id)
                            Divider().padding(.leading, 76)
                        }
                    }
                    .padding(.horizontal, 16)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 16)
                }
            }
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        loadError = nil
        do {
            tracks = try await app.spotify.playlistTracks(playlistId: playlist.id)
        } catch {
            loadError = error.localizedDescription
        }
        isLoading = false
    }
}
