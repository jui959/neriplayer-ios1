import SwiftUI

// MARK: - Subsonic 設定區塊（設定頁最小接線）

struct SubsonicSettingsSection: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject private var subsonic = SubsonicAPI.shared
    @State private var urlInput = ""
    @State private var usernameInput = ""
    @State private var passwordInput = ""
    @State private var busy = false
    @State private var didPrefill = false

    var body: some View {
        Section("Subsonic 自建伺服器") {
            if subsonic.isConfigured {
                HStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .foregroundStyle(.teal)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(subsonic.serverHostDisplay)
                        Text("帳號 \(subsonic.username) · 密碼存 Keychain")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                NavigationLink {
                    SubsonicBrowseView().environmentObject(app)
                } label: {
                    Label("瀏覽我的音樂伺服器", systemImage: "music.note.house")
                }
            }
            TextField("伺服器 URL（如 https://music.example.com 或 http://192.168.1.10:4533）",
                      text: $urlInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            TextField("帳號", text: $usernameInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField(subsonic.hasPassword ? "密碼（留空保留原密碼）" : "密碼",
                        text: $passwordInput)
            HStack {
                Button("儲存並測試連線") { saveAndTest() }
                    .disabled(busy || urlInput.trimmingCharacters(in: .whitespaces).isEmpty
                              || usernameInput.trimmingCharacters(in: .whitespaces).isEmpty)
                if busy { ProgressView() }
                Spacer()
                if subsonic.isConfigured {
                    Button("移除", role: .destructive) {
                        subsonic.clear()
                        urlInput = ""
                        usernameInput = ""
                        passwordInput = ""
                        app.statusMessage = "已移除 Subsonic 伺服器設定"
                    }
                }
            }
            Toggle(isOn: $subsonic.forceTranscodeMP3) {
                Label("強制轉碼 MP3（相容性）", systemImage: "waveform")
            }
            Text("支援 Navidrome / Airsonic / Gonic 等 Subsonic 相容伺服器。登入用 token auth（salt + MD5），密碼只存 Keychain、不送出網路；帶憑證的串流/封面 URL 只在播放當下產生，不存進歌單或同步檔案。原格式為 OGG/Opus 等 iOS 不支援的格式時，開啟上方轉碼或在伺服器設定轉碼。Subsonic 歌曲只能在本機播放，一起聽房間內無法播放。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear {
            guard !didPrefill else { return }
            didPrefill = true
            urlInput = subsonic.serverURLString
            usernameInput = subsonic.username
        }
    }

    private func saveAndTest() {
        if let error = subsonic.save(serverURL: urlInput, username: usernameInput,
                                     password: passwordInput) {
            app.statusMessage = error
            return
        }
        passwordInput = ""
        busy = true
        Task {
            do {
                app.statusMessage = "Subsonic \(try await subsonic.ping())"
            } catch {
                app.statusMessage = error.localizedDescription
            }
            busy = false
        }
    }
}

// MARK: - 首頁入口（DiscoverView 一行接線）

struct SubsonicDiscoverEntry: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject private var subsonic = SubsonicAPI.shared

    var body: some View {
        if subsonic.isConfigured {
            NavigationLink {
                SubsonicBrowseView().environmentObject(app)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "server.rack")
                        .font(.title3)
                        .foregroundStyle(.teal)
                        .frame(width: 40, height: 40)
                        .background(Color.teal.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("我的音樂伺服器")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("Subsonic · \(subsonic.serverHostDisplay)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
        }
    }
}

// MARK: - 瀏覽 / 搜尋

struct SubsonicBrowseView: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject private var subsonic = SubsonicAPI.shared
    @State private var listType: SubsonicAPI.AlbumListType = .newest
    @State private var albums: [SubsonicAlbum] = []
    @State private var searchText = ""
    @State private var searchSongs: [SubsonicSong] = []
    @State private var searchAlbums: [SubsonicAlbum] = []
    @State private var isSearching = false
    @State private var loading = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            if !subsonic.isConfigured {
                Section {
                    Text("尚未設定 Subsonic 伺服器，請到「設定 → Subsonic 自建伺服器」填 URL / 帳號 / 密碼。")
                        .foregroundStyle(.secondary)
                }
            } else if isSearching {
                if searchSongs.isEmpty && searchAlbums.isEmpty {
                    Section { Text("沒有符合「\(searchText)」的結果").foregroundStyle(.secondary) }
                }
                if !searchSongs.isEmpty {
                    Section("歌曲") {
                        ForEach(searchSongs) { song in
                            SubsonicSongRow(song: song) {
                                Task { await app.playTrack(song.track) }
                            }
                        }
                    }
                }
                if !searchAlbums.isEmpty {
                    Section("專輯") {
                        ForEach(searchAlbums) { album in albumLink(album) }
                    }
                }
            } else {
                Section {
                    Picker("排序", selection: $listType) {
                        ForEach(SubsonicAPI.AlbumListType.allCases) { type in
                            Text(type.label).tag(type)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: listType) { _ in Task { await loadAlbums() } }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                        Button("重試") { Task { await loadAlbums() } }
                    }
                }
                Section("專輯") {
                    if loading && albums.isEmpty {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    }
                    ForEach(albums) { album in albumLink(album) }
                }
            }
        }
        .navigationTitle("我的音樂伺服器")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜尋歌曲或專輯")
        .onSubmit(of: .search) { Task { await runSearch() } }
        .onChange(of: searchText) { value in
            if value.trimmingCharacters(in: .whitespaces).isEmpty {
                isSearching = false
                searchSongs = []
                searchAlbums = []
            }
        }
        .refreshable { await loadAlbums() }
        .task { if albums.isEmpty { await loadAlbums() } }
    }

    private func albumLink(_ album: SubsonicAlbum) -> some View {
        NavigationLink {
            SubsonicAlbumView(album: album).environmentObject(app)
        } label: {
            HStack(spacing: 12) {
                SubsonicCoverView(coverArtId: album.coverArtId, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(album.name).lineLimit(1)
                    Text([album.artist, album.year.map(String.init),
                          album.songCount.map { "\($0) 首" }]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    private func loadAlbums() async {
        guard subsonic.isConfigured, !loading else { return }
        loading = true
        errorMessage = nil
        do {
            albums = try await subsonic.albumList(type: listType)
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
        loading = false
    }

    private func runSearch() async {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, subsonic.isConfigured else { return }
        isSearching = true
        errorMessage = nil
        do {
            let result = try await subsonic.search(query: query)
            searchSongs = result.songs
            searchAlbums = result.albums
        } catch is CancellationError {
        } catch {
            app.statusMessage = error.localizedDescription
        }
    }
}

// MARK: - 專輯詳情

struct SubsonicAlbumView: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject private var subsonic = SubsonicAPI.shared
    let album: SubsonicAlbum
    @State private var songs: [SubsonicSong] = []
    @State private var loading = true
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    SubsonicCoverView(coverArtId: album.coverArtId, size: 84)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(album.name).font(.headline)
                        if let artist = album.artist {
                            Text(artist).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text("\(songs.count) 首 · Subsonic")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button {
                    Task { await app.playTracks(songs.map(\.track), startAt: 0) }
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                }
                .disabled(songs.isEmpty)
            }
            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red)
                    Button("重試") { Task { await load() } }
                }
            }
            Section("曲目") {
                if loading && songs.isEmpty {
                    HStack { Spacer(); ProgressView(); Spacer() }
                }
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                    SubsonicSongRow(song: song) {
                        Task { await app.playTracks(songs.map(\.track), startAt: index) }
                    }
                }
            }
        }
        .navigationTitle(album.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        loading = true
        errorMessage = nil
        do {
            songs = try await subsonic.album(id: album.id).songs
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

// MARK: - 列 / 封面

struct SubsonicSongRow: View {
    @EnvironmentObject var app: AppCoordinator
    let song: SubsonicSong
    var onPlay: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            SubsonicCoverView(coverArtId: song.coverArtId, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title).lineLimit(1)
                Text([song.artist, song.album].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let duration = song.durationSeconds {
                Text(String(format: "%d:%02d", duration / 60, duration % 60))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Menu {
                Button { onPlay() } label: { Label("播放", systemImage: "play.fill") }
                Button { app.playNext(song.track) } label: {
                    Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                Button { app.enqueue(song.track) } label: {
                    Label("加入佇列", systemImage: "text.append")
                }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onPlay() }
    }
}

struct SubsonicCoverView: View {
    @ObservedObject private var subsonic = SubsonicAPI.shared
    let coverArtId: String?
    var size: CGFloat = 48

    var body: some View {
        AsyncImage(url: subsonic.coverArtURL(coverArtId: coverArtId,
                                             size: Int(size * 3))) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Color.teal.opacity(0.12)
                Image(systemName: "music.note").foregroundStyle(.teal)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
