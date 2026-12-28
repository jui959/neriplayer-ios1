import SwiftUI

/// 探索頁（對齊安卓 NeriPlayer ExploreScreen）：
/// 搜尋框 + 音源（網易雲 / 嗶哩嗶哩 / 連結）+ 搜尋歷史 + 分類歌單卡片瀑布流；
/// 輸入關鍵詞後顯示搜尋結果。
struct SearchView: View {
    @EnvironmentObject var app: AppCoordinator

    @State private var keyword = ""
    @State private var source: String = SourceRegistry.neteaseId
    @State private var category: SearchCategory = .song

    @State private var songs: [NeteaseSong] = []
    @State private var collections: [Playlist] = []
    @State private var biliVideos: [BiliVideo] = []
    @State private var ytTracks: [YouTubeTrack] = []

    @State private var searchTask: Task<Void, Never>?
    @State private var selectedPlaylist: Playlist?
    @State private var selectedArtist: Artist?
    @State private var selectedAlbum: Album?
    @State private var isSearching = false
    @State private var showBiliLogin = false
    @State private var showYouTubeLogin = false

    // 探索頁（空關鍵詞）
    @State private var history: [String] = []
    @State private var hotKeywords: [HotSearchKeyword] = []
    @State private var hotLoaded = false
    @State private var exploreCat = "全部"
    @State private var catPlaylists: [Playlist] = []
    @State private var catLoading = false
    @State private var catError: String?
    @State private var exploreRequestID = 0
    @State private var exploreLoaded = false

    // 連結解析
    @State private var linkText = ""
    @State private var linkBusy = false
    @State private var linkStatus = ""
    @State private var linkError = false

    private let linkSource = "link"
    private let exploreCats = ["全部", "流行", "影視原聲", "華語", "懷舊", "搖滾", "民謠", "電子", "二次元", "說唱", "爵士", "輕音樂", "古典"]
    private let sources: [(id: String, title: String)] = [
        (SourceRegistry.neteaseId, "網易雲"),
        (SourceRegistry.bilibiliId, "嗶哩嗶哩"),
        (SourceRegistry.youtubeMusicId, "YouTube"),
        (SourceRegistry.spotifyId, "Spotify"),
        ("link", "連結")
    ]

    private var isBili: Bool { source == SourceRegistry.bilibiliId }
    private var isYouTube: Bool { source == SourceRegistry.youtubeMusicId }
    private var isSpotify: Bool { source == SourceRegistry.spotifyId }
    private var isLink: Bool { source == linkSource }
    private var trimmedKeyword: String { keyword.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("探索")
                        .font(.system(size: 28, weight: .heavy))
                        .padding(.horizontal, 16)
                        .padding(.top, 4)

                    searchField
                    sourcePicker

                    if isLink {
                        linkPanel
                    } else if isBili {
                        biliAccountBar
                        if trimmedKeyword.isEmpty {
                            placeholderInfo("搜尋 B站影片", "輸入關鍵詞搜尋 B站影片，點選即可播放其音訊流")
                        } else if isSearching && biliVideos.isEmpty {
                            loadingRow
                        } else if biliVideos.isEmpty {
                            emptyRow("沒有找到相關影片")
                        } else {
                            biliResultList
                        }
                    } else if isSpotify {
                        SpotifyBrowseView(keyword: keyword)
                    } else if isYouTube {
                        youtubeAccountBar
                        if trimmedKeyword.isEmpty {
                            placeholderInfo("搜尋 YouTube Music", "輸入關鍵詞搜尋 YouTube Music 歌曲，點選即可播放音訊流\n（遊客可用；播放被風控時登入帳號即可）")
                        } else if isSearching && ytTracks.isEmpty {
                            loadingRow
                        } else if ytTracks.isEmpty {
                            emptyRow("沒有找到相關 YouTube Music 歌曲")
                        } else {
                            youtubeResultList
                        }
                    } else {
                        if trimmedKeyword.isEmpty {
                            neteaseExplore
                        } else {
                            resultTypePicker
                            if isSearching && songs.isEmpty && collections.isEmpty {
                                loadingRow
                            } else if category == .song {
                                if songs.isEmpty { emptyRow("沒有找到相關歌曲") }
                                else { songResultList }
                            } else {
                                if collections.isEmpty { emptyRow("沒有找到相關結果") }
                                else { collectionResultList }
                            }
                        }
                    }
                }
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .task {
                if history.isEmpty { history = SearchHistoryStore.load() }
                if !hotLoaded {
                    hotLoaded = true
                    // 熱門搜尋抓不到就保持空（只顯示歷史，不用假資料填充）；
                    // 並行載入，不阻塞探索頁歌單
                    Task { hotKeywords = await app.netease.hotSearchKeywords(limit: 20) }
                }
                if !exploreLoaded {
                    exploreLoaded = true
                    await loadExplore(cat: exploreCat)
                }
            }
            .onChange(of: keyword) { newValue in
                triggerSearch(newValue)
            }
            .onChange(of: category) { _ in
                songs = []
                collections = []
                if !trimmedKeyword.isEmpty && !isBili && !isLink && !isSpotify && !isYouTube {
                    triggerSearch(trimmedKeyword)
                }
            }
            .sheet(item: $selectedPlaylist) { pl in
                PlaylistDetailView(playlist: pl).environmentObject(app)
            }
            .sheet(item: $selectedArtist) { artist in
                ArtistDetailView(artist: artist).environmentObject(app)
            }
            .sheet(item: $selectedAlbum) { album in
                AlbumDetailView(album: album).environmentObject(app)
            }
        }
    }

    // MARK: - Search field + source picker
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(searchPlaceholder, text: $keyword)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { submitSearch() }
            if !keyword.isEmpty {
                Button {
                    keyword = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜尋詞")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
    }

    private var searchPlaceholder: String {
        if isLink { return "貼上連結" }
        if isBili { return "搜尋 B站影片" }
        if isYouTube { return "搜尋 YouTube Music 歌曲" }
        if isSpotify { return "搜尋 Spotify 歌曲" }
        return "搜尋關鍵詞"
    }

    private var sourcePicker: some View {
        HStack(spacing: 4) {
            ForEach(sources, id: \.id) { item in
                Button {
                    changeSource(item.id)
                } label: {
                    Text(item.title)
                        .font(.subheadline.weight(source == item.id ? .semibold : .regular))
                        .foregroundStyle(source == item.id ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(source == item.id ? Color(.systemBackground) : Color.clear, in: Capsule())
                        .shadow(color: source == item.id ? Color.black.opacity(0.08) : Color.clear, radius: 4, y: 1)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
        .padding(.horizontal, 16)
    }

    private func changeSource(_ newSource: String) {
        guard source != newSource else { return }
        source = newSource
        searchTask?.cancel()
        songs = []
        collections = []
        biliVideos = []
        ytTracks = []
        isSearching = false
        linkStatus = ""
        linkError = false
        if !trimmedKeyword.isEmpty && newSource != linkSource {
            triggerSearch(trimmedKeyword)
        }
        if newSource == SourceRegistry.neteaseId {
            Task { await loadExplore(cat: exploreCat) }
        }
    }

    // MARK: - 網易雲探索（搜尋歷史 + 分類 + 歌單瀑布流）
    private var neteaseExplore: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !history.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("搜尋歷史")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("清空") { clearHistory() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                }
                .padding(.horizontal, 16)

                FlowLayout(spacing: 8) {
                    ForEach(history, id: \.self) { item in
                        HStack(spacing: 6) {
                            Button {
                                searchFromKeyword(item)
                            } label: {
                                Text(item)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            Button {
                                removeHistory(item)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("刪除搜尋歷史 \(item)")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                    }
                }
                .padding(.horizontal, 16)
            }

            if !hotKeywords.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "flame.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text("熱門搜尋")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }
                .padding(.horizontal, 16)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                          alignment: .leading, spacing: 4) {
                    ForEach(Array(hotKeywords.prefix(10).enumerated()), id: \.element.id) { idx, item in
                        Button {
                            searchFromKeyword(item.word)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Text("\(idx + 1)")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(idx < 3 ? Color.red : Color.secondary)
                                    .frame(width: 20, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.word)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if let content = item.content, !content.isEmpty {
                                        Text(content)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(.horizontal, 16)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(exploreCats, id: \.self) { cat in
                        Button {
                            Task { await loadExplore(cat: cat) }
                        } label: {
                            Text(cat)
                                .font(.subheadline.weight(exploreCat == cat ? .semibold : .regular))
                                .foregroundStyle(exploreCat == cat ? Color.accentColor : Color.primary)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(exploreCat == cat ? Color.accentColor.opacity(0.08) : Color(.secondarySystemGroupedBackground), in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(exploreCat == cat ? Color.accentColor : Color.clear, lineWidth: 1.2)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }

            if catLoading && catPlaylists.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("載入歌單…")
                    Spacer()
                }
                .padding(.top, 36)
            } else if let err = catError, catPlaylists.isEmpty {
                VStack(spacing: 10) {
                    Text("歌單載入失敗：\(err)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("重試") {
                        Task { await loadExplore(cat: exploreCat) }
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 30)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                          alignment: .leading, spacing: 16) {
                    ForEach(catPlaylists) { pl in
                        Button {
                            selectedPlaylist = pl
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                exploreCover(pl.coverUrl)
                                Text(pl.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text(exploreSubtitle(pl))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func exploreSubtitle(_ pl: Playlist) -> String {
        var parts: [String] = []
        if let pc = pl.playCount { parts.append("\(formatCount(pc)) 播放") }
        if let tc = pl.trackCount { parts.append("\(tc) 首") }
        if parts.isEmpty, let creator = pl.creatorName { parts.append(creator) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func exploreCover(_ urlString: String?) -> some View {
        ZStack {
            Color.gray.opacity(0.15)
            if let s = urlString, let url = URL(string: s) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    ProgressView()
                }
            } else {
                Image(systemName: "music.note")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 網易雲搜尋結果
    private var resultTypePicker: some View {
        Picker("搜尋型別", selection: $category) {
            ForEach(SearchCategory.allCases) { c in
                Text(c.label).tag(c)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
    }

    private var songResultList: some View {
        LazyVStack(spacing: 0) {
            ForEach(songs) { song in
                songRow(song)
                Divider().padding(.leading, 76)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }

    private var collectionResultList: some View {
        LazyVStack(spacing: 0) {
            ForEach(collections) { pl in
                collectionRow(pl)
                Divider().padding(.leading, 76)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func songRow(_ song: NeteaseSong) -> some View {
        HStack(spacing: 12) {
            coverThumb(song.coverUrl, placeholder: "music.note", width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(song.name).lineLimit(1)
                Text(song.artistText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                Task { await playSong(song) }
            } label: {
                Image(systemName: "play.circle").font(.title3)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            Task { await playSong(song) }
        }
    }

    private func playSong(_ song: NeteaseSong) async {
        recordHistory(trimmedKeyword)
        let idx = songs.firstIndex(where: { $0.id == song.id }) ?? 0
        await app.play(songs: songs, startAt: idx)
    }

    /// 專輯 / 歌手 / 歌單結果行：點選進對應詳情頁
    /// （searchCollections 統一以 Playlist 返回，creatorName = 專輯歌手名 / 歌手別名）。
    private func collectionRow(_ pl: Playlist) -> some View {
        HStack(spacing: 12) {
            coverThumb(pl.coverUrl, placeholder: collectionPlaceholder, width: 50, height: 50)
            VStack(alignment: .leading, spacing: 3) {
                Text(pl.name).lineLimit(2)
                if let creator = pl.creatorName, !creator.isEmpty {
                    Text(creator).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if category == .artist {
                    Text("歌手").font(.caption).foregroundStyle(.secondary)
                } else if category == .album {
                    Text("專輯").font(.caption).foregroundStyle(.secondary)
                }
                if let count = pl.trackCount {
                    Text("\(count) 首").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            recordHistory(trimmedKeyword)
            switch category {
            case .playlist:
                selectedPlaylist = pl
            case .artist:
                selectedArtist = Artist(id: pl.id, name: pl.name,
                                        coverUrl: pl.coverUrl, alias: pl.creatorName)
            case .album:
                selectedAlbum = Album(id: pl.id, name: pl.name,
                                      coverUrl: pl.coverUrl, artistName: pl.creatorName)
            case .song:
                break
            }
        }
    }

    private var collectionPlaceholder: String {
        switch category {
        case .artist: return "person.crop.circle.fill"
        case .album: return "square.stack.fill"
        default: return "square.grid.2x2"
        }
    }

    // MARK: - B站
    private var biliAccountBar: some View {
        HStack(spacing: 8) {
            Image(systemName: app.bilibili.auth.isLoggedIn ? "checkmark.circle.fill" : "person.crop.circle")
                .font(.caption)
                .foregroundStyle(app.bilibili.auth.isLoggedIn ? Color.green : Color.secondary)
            if app.bilibili.auth.isLoggedIn {
                Text("已登入 B站：\(app.bilibili.auth.uname ?? "B站帳號")")
                    .font(.caption)
                    .lineLimit(1)
            } else {
                Text("未登入 B站（登入後音質更好、解析更穩）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(app.bilibili.auth.isLoggedIn ? "切換帳號" : "登入 B站") {
                showBiliLogin = true
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .sheet(isPresented: $showBiliLogin) {
            BiliLoginView().environmentObject(app)
        }
    }

    private var biliResultList: some View {
        LazyVStack(spacing: 0) {
            ForEach(biliVideos) { video in
                biliRow(video)
                Divider().padding(.leading, 92)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func biliRow(_ video: BiliVideo) -> some View {
        HStack(spacing: 12) {
            coverThumb(video.coverUrl, placeholder: "play.rectangle", width: 72, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(video.name).font(.subheadline).lineLimit(2)
                Text("UP: \(video.author)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let sec = video.durationSeconds {
                    Text(formatDuration(sec))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Button {
                Task { await playBili(video) }
            } label: {
                Image(systemName: "play.circle").font(.title3)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            Task { await playBili(video) }
        }
    }

    private func playBili(_ video: BiliVideo) async {
        recordHistory(trimmedKeyword)
        let idx = biliVideos.firstIndex(where: { $0.id == video.id }) ?? 0
        await app.play(bilibili: biliVideos, startAt: idx)
    }

    // MARK: - YouTube Music
    private var youtubeAccountBar: some View {
        HStack(spacing: 8) {
            Image(systemName: app.youtube.isLoggedIn ? "checkmark.circle.fill" : "play.rectangle.fill")
                .font(.caption)
                .foregroundStyle(app.youtube.isLoggedIn ? Color.green : Color.red.opacity(0.75))
            if app.youtube.isLoggedIn {
                Text("已登入 YouTube Music（\(app.youtube.savedCookieCount) 個 Cookie）")
                    .font(.caption)
                    .lineLimit(1)
            } else {
                Text("未登入 YouTube（遊客可搜尋/播放，被風控時請登入）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(app.youtube.isLoggedIn ? "切換帳號" : "登入 YouTube") {
                showYouTubeLogin = true
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .sheet(isPresented: $showYouTubeLogin) {
            YouTubeLoginView().environmentObject(app)
        }
    }

    private var youtubeResultList: some View {
        LazyVStack(spacing: 0) {
            ForEach(ytTracks) { item in
                youtubeRow(item)
                Divider().padding(.leading, 76)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func youtubeRow(_ item: YouTubeTrack) -> some View {
        HStack(spacing: 12) {
            coverThumb(item.coverUrl, placeholder: "play.rectangle.fill", width: 56, height: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.subheadline).lineLimit(2)
                Text(albumLine(item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let sec = item.durationSeconds, sec > 0 {
                    Text(formatDuration(sec))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Button {
                Task { await playYoutube(item) }
            } label: {
                Image(systemName: "play.circle").font(.title3)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            Task { await playYoutube(item) }
        }
    }

    private func albumLine(_ item: YouTubeTrack) -> String {
        var parts = [item.artist]
        if let album = item.album, !album.isEmpty, album != item.artist {
            parts.append(album)
        }
        return parts.joined(separator: " · ")
    }

    private func playYoutube(_ item: YouTubeTrack) async {
        recordHistory(trimmedKeyword)
        let idx = ytTracks.firstIndex(where: { $0.videoId == item.videoId }) ?? 0
        await app.play(youtube: ytTracks, startAt: idx)
    }

    // MARK: - 連結解析
    private var linkPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("貼上連結播放")
                .font(.headline)
            Text("支援網易雲歌曲/歌單連結、純數字歌曲 ID、B站影片連結或 BV 號、YouTube 影片連結（youtube.com/watch?v= / youtu.be / music.youtube.com）或 11 位影片 ID。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $linkText)
                    .font(.footnote)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .frame(minHeight: 110)
                    .padding(6)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                if linkText.isEmpty {
                    Text("例如：https://music.163.com/song?id=123456\n或 https://www.bilibili.com/video/BV...")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
            }
            Button {
                Task { await resolveLink() }
            } label: {
                HStack(spacing: 6) {
                    if linkBusy { ProgressView().tint(.white) }
                    Text(linkBusy ? "正在解析…" : "解析並播放")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(linkBusy || linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if !linkStatus.isEmpty {
                Text(linkStatus)
                    .font(.caption)
                    .foregroundStyle(linkError ? Color.red : Color.secondary)
            }
        }
        .padding(.horizontal, 16)
    }

    private func resolveLink() async {
        let raw = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        linkBusy = true
        linkStatus = ""
        linkError = false
        defer { linkBusy = false }

        if let bvid = Self.extractBvid(raw) {
            do {
                guard let video = try await app.bilibili.videoDetail(bvid: bvid) else {
                    linkStatus = "未找到該 B站影片"
                    linkError = true
                    return
                }
                linkStatus = "正在播放：\(video.name)"
                await app.play(bilibili: [video], startAt: 0)
            } catch {
                linkStatus = "B站解析失敗：\(error.localizedDescription)"
                linkError = true
            }
            return
        }

        if let ytId = YouTubeMusicAPI.extractVideoId(from: raw) {
            linkStatus = "正在解析 YouTube 影片…"
            do {
                let info = try await app.youtube.fetchVideoInfo(videoId: ytId)
                linkStatus = "正在播放：\(info.title) - \(info.artist)"
                await app.play(youtube: [info], startAt: 0)
            } catch {
                linkStatus = "YouTube 解析失敗：\(error.localizedDescription)"
                linkError = true
            }
            return
        }

        guard let parsed = Self.extractNetease(from: raw) else {
            linkStatus = "無法識別連結，請檢查後重試"
            linkError = true
            return
        }

        do {
            if parsed.isPlaylist {
                guard let detail = try await app.netease.playlistDetail(id: parsed.id), !detail.tracks.isEmpty else {
                    linkStatus = "歌單為空或載入失敗"
                    linkError = true
                    return
                }
                linkStatus = "正在播放歌單：\(detail.name)（\(detail.tracks.count) 首）"
                await app.play(songs: detail.tracks, startAt: 0)
            } else {
                guard let song = try await app.netease.songDetail(id: parsed.id) else {
                    linkStatus = "未找到該歌曲"
                    linkError = true
                    return
                }
                linkStatus = "正在播放：\(song.name) - \(song.artistText)"
                await app.play(songs: [song], startAt: 0)
            }
        } catch {
            linkStatus = "網易雲解析失敗：\(error.localizedDescription)"
            linkError = true
        }
    }

    static func extractBvid(_ text: String) -> String? {
        guard let range = text.range(of: "BV[0-9A-Za-z]{10}", options: .regularExpression) else { return nil }
        return String(text[range])
    }

    static func extractNetease(from text: String) -> (id: Int64, isPlaylist: Bool)? {
        let lower = text.lowercased()
        if let range = text.range(of: "(?i)id=(\\d+)", options: .regularExpression) {
            let match = String(text[range])
            let idStr = match.components(separatedBy: "=").last ?? ""
            if let id = Int64(idStr) {
                let isPlaylist = lower.contains("playlist") || lower.contains("toplist") || lower.contains("discover")
                return (id, isPlaylist)
            }
        }
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = Int64(digits) { return (id, false) }
        return nil
    }

    // MARK: - Helpers
    @ViewBuilder
    private func coverThumb(_ urlString: String?, placeholder: String, width: CGFloat, height: CGFloat) -> some View {
        if let s = urlString, !s.isEmpty, let url = URL(string: s) {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ZStack { Color.gray.opacity(0.18); Image(systemName: placeholder).foregroundStyle(.secondary) }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            ZStack { Color.gray.opacity(0.18); Image(systemName: placeholder).foregroundStyle(.secondary) }
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private var loadingRow: some View {
        HStack {
            Spacer()
            ProgressView("搜尋中…")
            Spacer()
        }
        .padding(.top, 36)
    }

    private func emptyRow(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 44)
    }

    private func placeholderInfo(_ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: isBili || isYouTube ? "play.rectangle" : "magnifyingglass")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text(title).font(.headline).foregroundStyle(.secondary)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 44)
    }

    private func formatCount(_ n: Int) -> String {
        if n >= 100_000_000 { return String(format: "%.1f億", Double(n) / 100_000_000) }
        if n >= 10_000 { return String(format: "%.1f萬", Double(n) / 10_000) }
        return "\(n)"
    }

    private func formatDuration(_ sec: Int) -> String {
        let m = sec / 60
        let s = sec % 60
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Loading
    private func loadExplore(cat: String) async {
        exploreCat = cat
        exploreRequestID += 1
        let req = exploreRequestID
        catLoading = true
        catError = nil
        do {
            let list = try await app.netease.playlistList(cat: cat, limit: 24)
            if req == exploreRequestID {
                catPlaylists = list
                catLoading = false
            }
        } catch {
            if req == exploreRequestID {
                catError = error.localizedDescription
                catPlaylists = []
                catLoading = false
            }
        }
    }

    private func submitSearch(record: Bool = true) {
        let q = trimmedKeyword
        guard !q.isEmpty else { return }
        if record && !isBili && !isLink {
            recordHistory(q)
        }
        triggerSearch(q)
    }

    private func triggerSearch(_ newValue: String) {
        searchTask?.cancel()
        let q = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            songs = []
            collections = []
            biliVideos = []
            ytTracks = []
            isSearching = false
            return
        }
        let currentSource = source
        let currentCategory = category
        if currentSource == linkSource { return }
        if currentSource == SourceRegistry.spotifyId { return }  // SpotifyBrowseView 自行載入

        searchTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            if currentSource == SourceRegistry.bilibiliId {
                await MainActor.run { isSearching = true }
                do {
                    let found = try await app.bilibili.search(keyword: q)
                    if !Task.isCancelled {
                        await MainActor.run {
                            biliVideos = found
                            songs = []
                            collections = []
                            ytTracks = []
                            isSearching = false
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        await MainActor.run {
                            isSearching = false
                            app.statusMessage = "搜尋失敗：\(error.localizedDescription)"
                        }
                    }
                }
                return
            }

            if currentSource == SourceRegistry.youtubeMusicId {
                await MainActor.run { isSearching = true }
                do {
                    let found = try await app.youtube.search(keyword: q)
                    if !Task.isCancelled {
                        await MainActor.run {
                            ytTracks = found
                            songs = []
                            collections = []
                            biliVideos = []
                            isSearching = false
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        await MainActor.run {
                            isSearching = false
                            ytTracks = []
                            app.statusMessage = "YouTube 搜尋失敗：\(error.localizedDescription)"
                        }
                    }
                }
                return
            }

            await MainActor.run { isSearching = true }
            do {
                if currentCategory == .song {
                    let found = try await app.netease.search(keyword: q, type: .song)
                    if !Task.isCancelled {
                        await MainActor.run {
                            songs = found
                            collections = []
                            biliVideos = []
                            isSearching = false
                        }
                    }
                } else {
                    let found = try await app.netease.searchCollections(keyword: q, type: currentCategory)
                    if !Task.isCancelled {
                        await MainActor.run {
                            collections = found
                            songs = []
                            biliVideos = []
                            isSearching = false
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        isSearching = false
                        app.statusMessage = "搜尋失敗：\(error.localizedDescription)"
                    }
                }
            }
        }
    }

    // MARK: - History
    /// 歷史 / 熱門詞點選：填入搜尋框、記入歷史（置頂）並立即搜尋。
    private func searchFromKeyword(_ word: String) {
        let q = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        keyword = q
        recordHistory(q)
        submitSearch(record: false)
    }

    private func recordHistory(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        history.removeAll { $0 == q }
        history.insert(q, at: 0)
        if history.count > SearchHistoryStore.maxCount {
            history = Array(history.prefix(SearchHistoryStore.maxCount))
        }
        SearchHistoryStore.save(history)
    }

    private func removeHistory(_ item: String) {
        history.removeAll { $0 == item }
        SearchHistoryStore.save(history)
    }

    private func clearHistory() {
        history = []
        SearchHistoryStore.clear()
    }
}

// MARK: - 搜尋歷史儲存（UserDefaults，最近 20 條，去重、最新在前）
enum SearchHistoryStore {
    static let maxCount = 20
    private static let key = "search_history"

    static func load() -> [String] {
        normalized(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    static func save(_ items: [String]) {
        UserDefaults.standard.set(normalized(items), forKey: key)
    }

    private static func normalized(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in items {
            let q = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty, !seen.contains(q) else { continue }
            seen.insert(q)
            out.append(q)
            if out.count >= maxCount { break }
        }
        return out
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// MARK: - FlowLayout（搜尋歷史 chips 自動換行，iOS 16 Layout）
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
                       proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
