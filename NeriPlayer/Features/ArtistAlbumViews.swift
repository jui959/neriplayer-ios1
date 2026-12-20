import SwiftUI

/// 歌手详情页 / 专辑详情页（网易云，对齐原版 NeteaseArtistDetailScreen 与专辑详情）。
/// 入口：SearchView 歌手 / 专辑搜索结果以 sheet 呈现（与歌单详情一致）；
/// 歌手页内的专辑、专辑页内的歌手名用 NavigationLink 推入（showsCloseButton = false）。

// MARK: - 歌手详情
struct ArtistDetailView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) var dismiss
    let artist: Artist
    var showsCloseButton = true

    @State private var detail: NeteaseArtistDetail?
    @State private var songs: [NeteaseSong] = []
    @State private var albums: [NeteaseAlbumSummary] = []
    @State private var songsHasMore = false
    @State private var albumsHasMore = false
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var loadingMoreSongs = false
    @State private var loadingMoreAlbums = false
    @State private var descExpanded = false
    @State private var hasLoaded = false

    private var displayName: String {
        if let name = detail?.name, !name.isEmpty { return name }
        return artist.name
    }

    private var avatarUrl: String? {
        detail?.avatarUrl ?? detail?.coverUrl ?? artist.coverUrl
    }

    private var aliasText: String? {
        detail?.alias ?? artist.alias
    }

    var body: some View {
        if showsCloseButton {
            NavigationStack { content }
                .swipeBackToDismiss()
        } else {
            content
        }
    }

    private var content: some View {
        List {
            headerSection

            if isLoading && songs.isEmpty && albums.isEmpty {
                Section {
                    HStack {
                        Spacer()
                        ProgressView("加载歌手信息…")
                        Spacer()
                    }
                    .padding(.vertical, 12)
                }
            } else if let loadError, songs.isEmpty, albums.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(loadError)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
            } else {
                songsSection
                albumsSection
            }
        }
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .task {
            if !hasLoaded {
                hasLoaded = true
                await load()
            }
        }
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: 14) {
                DetailCoverImage(urlString: avatarUrl, placeholder: "person.crop.circle.fill",
                                 size: 88, cornerRadius: 44)
                VStack(alignment: .leading, spacing: 6) {
                    Text(displayName).font(.title3.weight(.bold)).lineLimit(2)
                    if let aliasText, !aliasText.isEmpty {
                        Text(aliasText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let stats = statsText {
                        Text(stats).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            if let desc = detail?.briefDesc, !desc.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(descExpanded ? nil : 3)
                    Button(descExpanded ? "收起" : "展开简介") {
                        withAnimation { descExpanded.toggle() }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.plain)
                }
            }
            Button {
                Task { await app.play(songs: songs, startAt: 0) }
            } label: {
                Label("播放全部热门", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(songs.isEmpty)
        }
    }

    private var statsText: String? {
        var parts: [String] = []
        if let musicSize = detail?.musicSize, musicSize > 0 { parts.append("\(musicSize) 首歌曲") }
        if let albumSize = detail?.albumSize, albumSize > 0 { parts.append("\(albumSize) 张专辑") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var songsSection: some View {
        Section("热门歌曲") {
            if songs.isEmpty {
                Text("暂无热门歌曲").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(Array(songs.enumerated()), id: \.offset) { idx, song in
                    DetailSongRow(index: idx, song: song)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let queue = songs
                            Task { await app.play(songs: queue, startAt: idx) }
                        }
                }
                if songsHasMore {
                    loadMoreButton(title: "加载更多歌曲", isLoading: loadingMoreSongs) {
                        await loadMoreSongs()
                    }
                }
            }
        }
    }

    private var albumsSection: some View {
        Section("专辑") {
            if albums.isEmpty {
                Text("暂无专辑").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(albums) { album in
                    NavigationLink {
                        AlbumDetailView(
                            album: Album(id: album.id, name: album.name,
                                         coverUrl: album.coverUrl,
                                         artistName: album.artistName ?? displayName),
                            showsCloseButton: false
                        )
                        .environmentObject(app)
                    } label: {
                        HStack(spacing: 12) {
                            DetailCoverImage(urlString: album.coverUrl, placeholder: "square.stack.fill",
                                             size: 50, cornerRadius: 8)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(album.name).lineLimit(2)
                                if let subtitle = albumSubtitle(album) {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                if albumsHasMore {
                    loadMoreButton(title: "加载更多专辑", isLoading: loadingMoreAlbums) {
                        await loadMoreAlbums()
                    }
                }
            }
        }
    }

    private func albumSubtitle(_ album: NeteaseAlbumSummary) -> String? {
        var parts: [String] = []
        if let ms = album.publishTimeMs, ms > 0 {
            parts.append(ArtistAlbumFormat.year(ms: ms))
        }
        if let size = album.size, size > 0 { parts.append("\(size) 首") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func loadMoreButton(title: String, isLoading: Bool,
                                action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            HStack {
                Spacer()
                if isLoading { ProgressView().padding(.trailing, 6) }
                Text(isLoading ? "加载中…" : title)
                Spacer()
            }
        }
        .disabled(isLoading)
    }

    // MARK: - Loading
    /// 详情 / 热门歌曲 / 专辑三路并发，单路失败不拖垮整页；
    /// 三路全失败才显示错误 + 重试。
    private func load() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }

        async let detailTask = try? await app.netease.artistDetail(id: artist.id)
        async let songsTask = try? await app.netease.artistTopSongs(id: artist.id)
        async let albumsTask = try? await app.netease.artistAlbums(id: artist.id)
        let (loadedDetail, loadedSongs, loadedAlbums) = await (detailTask, songsTask, albumsTask)

        if let loadedDetail { detail = loadedDetail }
        if let loadedSongs {
            songs = loadedSongs.songs
            songsHasMore = loadedSongs.hasMore
        }
        if let loadedAlbums {
            albums = loadedAlbums.albums
            albumsHasMore = loadedAlbums.hasMore
        }
        if loadedDetail == nil && loadedSongs == nil && loadedAlbums == nil {
            loadError = "歌手信息加载失败，请检查网络后重试"
        }
    }

    private func loadMoreSongs() async {
        guard !loadingMoreSongs, songsHasMore else { return }
        loadingMoreSongs = true
        defer { loadingMoreSongs = false }
        do {
            let page = try await app.netease.artistTopSongs(id: artist.id, offset: songs.count)
            let known = Set(songs.map(\.id))
            songs.append(contentsOf: page.songs.filter { !known.contains($0.id) })
            songsHasMore = page.hasMore && !page.songs.isEmpty
        } catch {
            app.statusMessage = "加载更多歌曲失败：\(error.localizedDescription)"
        }
    }

    private func loadMoreAlbums() async {
        guard !loadingMoreAlbums, albumsHasMore else { return }
        loadingMoreAlbums = true
        defer { loadingMoreAlbums = false }
        do {
            let page = try await app.netease.artistAlbums(id: artist.id, offset: albums.count)
            let known = Set(albums.map(\.id))
            albums.append(contentsOf: page.albums.filter { !known.contains($0.id) })
            albumsHasMore = page.hasMore && !page.albums.isEmpty
        } catch {
            app.statusMessage = "加载更多专辑失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 专辑详情
struct AlbumDetailView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) var dismiss
    let album: Album
    var showsCloseButton = true

    @State private var detail: NeteaseAlbumDetail?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var descExpanded = false
    @State private var hasLoaded = false

    private var displayName: String {
        if let name = detail?.name, !name.isEmpty { return name }
        return album.name
    }

    private var coverUrl: String? { detail?.coverUrl ?? album.coverUrl }
    private var artistName: String? { detail?.artistName ?? album.artistName }
    private var tracks: [NeteaseSong] { detail?.tracks ?? [] }

    var body: some View {
        if showsCloseButton {
            NavigationStack { content }
                .swipeBackToDismiss()
        } else {
            content
        }
    }

    private var content: some View {
        List {
            headerSection

            if isLoading && tracks.isEmpty {
                Section {
                    HStack {
                        Spacer()
                        ProgressView("加载专辑…")
                        Spacer()
                    }
                    .padding(.vertical, 12)
                }
            } else if let loadError, tracks.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(loadError)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
            } else {
                Section("曲目") {
                    if tracks.isEmpty {
                        Text("暂无曲目").font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(tracks.enumerated()), id: \.offset) { idx, song in
                            DetailSongRow(index: idx, song: song)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    let queue = tracks
                                    Task { await app.play(songs: queue, startAt: idx) }
                                }
                        }
                    }
                }
            }
        }
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .task {
            if !hasLoaded {
                hasLoaded = true
                await load()
            }
        }
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: 14) {
                DetailCoverImage(urlString: coverUrl, placeholder: "square.stack.fill",
                                 size: 100, cornerRadius: 10)
                VStack(alignment: .leading, spacing: 6) {
                    Text(displayName).font(.headline).lineLimit(3)
                    artistLine
                    if let meta = metaText {
                        Text(meta).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            if let desc = detail?.desc, !desc.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(descExpanded ? nil : 3)
                    Button(descExpanded ? "收起" : "展开简介") {
                        withAnimation { descExpanded.toggle() }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.plain)
                }
            }
            Button {
                Task { await app.play(songs: tracks, startAt: 0) }
            } label: {
                Label("播放全部", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(tracks.isEmpty)
        }
    }

    /// 歌手名可点进歌手详情（需接口回传 artistId；没有就只显示文字）。
    @ViewBuilder
    private var artistLine: some View {
        if let artistName, !artistName.isEmpty {
            if let artistId = detail?.artistId, artistId > 0 {
                NavigationLink {
                    ArtistDetailView(
                        artist: Artist(id: artistId, name: artistName, coverUrl: nil, alias: nil),
                        showsCloseButton: false
                    )
                    .environmentObject(app)
                } label: {
                    HStack(spacing: 3) {
                        Text(artistName)
                        Image(systemName: "chevron.right").font(.caption2)
                    }
                    .font(.subheadline)
                    .lineLimit(1)
                }
            } else {
                Text(artistName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var metaText: String? {
        var parts: [String] = []
        if let ms = detail?.publishTimeMs, ms > 0 {
            parts.append(ArtistAlbumFormat.date(ms: ms))
        }
        if let count = detail?.trackCount, count > 0 {
            parts.append("\(count) 首")
        }
        if let company = detail?.company, !company.isEmpty {
            parts.append(company)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func load() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            if let loaded = try await app.netease.albumDetail(id: album.id) {
                detail = loaded
            } else {
                loadError = "专辑加载失败，请稍后重试"
            }
        } catch {
            loadError = "专辑加载失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 共用小组件
private struct DetailCoverImage: View {
    let urlString: String?
    let placeholder: String
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        ZStack {
            Color.gray.opacity(0.18)
            if let urlString, !urlString.isEmpty, let url = URL(string: urlString) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: placeholder).foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: placeholder)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

private struct DetailSongRow: View {
    let index: Int
    let song: NeteaseSong

    var body: some View {
        HStack(spacing: 10) {
            Text("\(index + 1)")
                .frame(width: 26)
                .foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 3) {
                Text(song.name).font(.body).lineLimit(1)
                if !song.artistText.isEmpty {
                    Text(song.artistText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let durationMs = song.durationMs, durationMs > 0 {
                Text(ArtistAlbumFormat.duration(ms: durationMs))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}

private enum ArtistAlbumFormat {
    static func duration(ms: Int) -> String {
        let totalSeconds = ms / 1000
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    static func date(ms: Int64) -> String {
        formatter("yyyy-MM-dd").string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    static func year(ms: Int64) -> String {
        formatter("yyyy").string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = format
        return formatter
    }
}
