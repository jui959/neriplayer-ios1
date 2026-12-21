import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var showImporter = false
    @State private var selectedFavoriteNetease: Playlist?
    @State private var selectedFavoriteSpotify: SpotifyPlaylistItem?
    /// 本地自建歌單的新建 / 改名 / 新建並加入歌曲（單一 alert 驅動）
    @State private var playlistAlert: PlaylistAlert?
    @State private var playlistAlertText = ""
    @State private var deletingPlaylist: LocalPlaylist?

    private enum PlaylistAlert: Identifiable {
        case create
        case rename(LocalPlaylist)
        case createAndAdd(Track)

        var id: String {
            switch self {
            case .create: return "create"
            case .rename(let playlist): return "rename-\(playlist.id)"
            case .createAndAdd(let track): return "create-add-\(track.stableKey)"
            }
        }

        var title: String {
            switch self {
            case .create, .createAndAdd: return "新建歌單"
            case .rename: return "歌單改名"
            }
        }

        var confirmTitle: String {
            switch self {
            case .create: return "建立"
            case .rename: return "儲存"
            case .createAndAdd: return "建立並加入"
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        DownloadsView().environmentObject(app)
                    } label: {
                        LibraryEntryRow(
                            title: "離線下載",
                            subtitle: downloadsSubtitle,
                            systemImage: "arrow.down.circle.fill",
                            color: .green)
                    }
                    NavigationLink {
                        PlayStatsView()
                    } label: {
                        LibraryEntryRow(
                            title: "聽歌報告",
                            subtitle: "今日 / 本週 / 總計播放統計與排行",
                            systemImage: "chart.bar.xaxis",
                            color: .purple)
                    }
                    NavigationLink {
                        NeteaseCloudView().environmentObject(app)
                    } label: {
                        LibraryEntryRow(
                            title: "網易雲雲端硬碟",
                            subtitle: app.netease.isLoggedIn
                                ? (app.netease.nickname.map { "\($0) 的雲端硬碟歌曲" }
                                   ?? "我上傳到網易雲的歌曲")
                                : "登入網易雲後檢視雲端硬碟歌曲",
                            systemImage: "icloud.fill",
                            color: .red)
                    }
                }

                Section {
                    if app.likedTracks.isEmpty {
                        Text("還沒有喜歡的歌曲，播放時點愛心就會加入這裡")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Button {
                            Task { await app.playLikedTracks(startAt: 0) }
                        } label: {
                            Label("播放全部（\(app.likedTracks.count) 首）", systemImage: "play.fill")
                        }
                        ForEach(Array(app.likedTracks.enumerated()), id: \.offset) { idx, track in
                            HStack(spacing: 10) {
                                AsyncImage(url: URL(string: track.coverUrl ?? "")) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    ZStack {
                                        Color.gray.opacity(0.22)
                                        Image(systemName: "music.note").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.name).lineLimit(1)
                                    Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(SourceRegistry.displayName(track.channelId))
                                    .font(.caption2).foregroundStyle(.secondary)
                                Button {
                                    app.toggleLike(track)
                                } label: {
                                    Image(systemName: "heart.fill")
                                        .foregroundStyle(Color.red)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("從我喜歡的歌單移除")
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                Task { await app.playLikedTracks(startAt: idx) }
                            }
                            .contextMenu {
                                Button {
                                    app.playNext(track)
                                } label: {
                                    Label("下一首播放", systemImage: "forward.fill")
                                }
                                Button {
                                    app.enqueue(track)
                                } label: {
                                    Label("加入佇列", systemImage: "plus.circle")
                                }
                                LocalPlaylistAddMenu(track: track) {
                                    presentPlaylistAlert(.createAndAdd(track))
                                }
                                DownloadMenuButton(track: track)
                                    .environmentObject(app)
                            }
                        }
                        .onDelete { indexSet in
                            for idx in indexSet.sorted(by: >) where idx < app.likedTracks.count {
                                app.toggleLike(app.likedTracks[idx])
                            }
                        }
                    }
                } header: {
                    Label("我喜歡的歌單", systemImage: "heart.fill")
                        .foregroundStyle(Color.red)
                }

                Section {
                    if app.localPlaylists.isEmpty {
                        Text("還沒有自建歌單，點「新建歌單」，或在播放頁點「加入歌單」建立")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button {
                            presentPlaylistAlert(.create)
                        } label: {
                            Label("新建歌單", systemImage: "plus.circle")
                        }
                    } else {
                        ForEach(app.localPlaylists) { playlist in
                            NavigationLink {
                                LocalPlaylistDetailView(playlistId: playlist.id)
                                    .environmentObject(app)
                            } label: {
                                HStack(spacing: 10) {
                                    AsyncImage(url: URL(string: playlist.coverUrl ?? "")) { image in
                                        image.resizable().scaledToFill()
                                    } placeholder: {
                                        ZStack {
                                            Color.gray.opacity(0.22)
                                            Image(systemName: "music.note.list")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.name).lineLimit(1)
                                        Text("\(playlist.tracks.count) 首")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .contextMenu {
                                Button {
                                    Task { await app.playLocalPlaylist(id: playlist.id) }
                                } label: {
                                    Label("播放全部", systemImage: "play.fill")
                                }
                                .disabled(playlist.tracks.isEmpty)
                                Button {
                                    presentPlaylistAlert(.rename(playlist),
                                                         initialText: playlist.name)
                                } label: {
                                    Label("改名", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    deletingPlaylist = playlist
                                } label: {
                                    Label("刪除歌單", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    deletingPlaylist = playlist
                                } label: {
                                    Label("刪除", systemImage: "trash")
                                }
                                Button {
                                    presentPlaylistAlert(.rename(playlist),
                                                         initialText: playlist.name)
                                } label: {
                                    Label("改名", systemImage: "pencil")
                                }
                                .tint(.orange)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Label("我的歌單", systemImage: "music.note.list")
                        Spacer()
                        Button {
                            presentPlaylistAlert(.create)
                        } label: {
                            Label("新建", systemImage: "plus")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                    }
                }

                Section {
                    if app.favoritePlaylists.isEmpty {
                        Text("還沒有收藏歌單，在歌單詳情頁點「收藏歌單」就會出現在這裡")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(app.favoritePlaylists) { fav in
                            HStack(spacing: 10) {
                                AsyncImage(url: URL(string: fav.coverUrl ?? "")) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    ZStack {
                                        Color.gray.opacity(0.22)
                                        Image(systemName: "music.note.list").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fav.name).lineLimit(1)
                                    Text([fav.creatorName, fav.trackCount.map { "\($0) 首" }]
                                        .compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(SourceRegistry.displayName(fav.source))
                                    .font(.caption2).foregroundStyle(.secondary)
                                Button {
                                    app.toggleFavoritePlaylist(fav)
                                } label: {
                                    Image(systemName: "star.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("取消收藏歌單")
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { openFavorite(fav) }
                        }
                        .onDelete { indexSet in
                            for idx in indexSet.sorted(by: >) where idx < app.favoritePlaylists.count {
                                app.toggleFavoritePlaylist(app.favoritePlaylists[idx])
                            }
                        }
                    }
                } header: {
                    Label("收藏歌單", systemImage: "star.fill")
                        .foregroundStyle(Color.accentColor)
                }

                Section("當前佇列") {
                    ForEach(app.queue.indices, id: \.self) { idx in
                        let track = app.queue[idx]
                        HStack {
                            Image(systemName: idx == app.currentIndex ? "waveform" : "music.note")
                                .foregroundStyle(idx == app.currentIndex ? .blue : .secondary)
                            VStack(alignment: .leading) {
                                Text(track.name).lineLimit(1)
                                Text(track.artist).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if track.channelId == "local" {
                                Text("本地").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            app.currentIndex = idx
                            Task { await app.playTrack(track) }
                        }
                        .contextMenu {
                            Button {
                                app.playNext(track)
                            } label: {
                                Label("下一首播放", systemImage: "forward.fill")
                            }
                            Button {
                                app.enqueue(track)
                            } label: {
                                Label("加入佇列", systemImage: "plus.circle")
                            }
                            LocalPlaylistAddMenu(track: track) {
                                presentPlaylistAlert(.createAndAdd(track))
                            }
                            DownloadMenuButton(track: track)
                                .environmentObject(app)
                        }
                    }
                    .onDelete { indexSet in
                        app.queue.remove(atOffsets: indexSet)
                    }
                }

                Section("本地音樂") {
                    ForEach(app.local.tracks) { track in
                        HStack {
                            Image(systemName: "music.note")
                            VStack(alignment: .leading) {
                                Text(track.name).lineLimit(1)
                                Text(track.artist).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                app.enqueue(track)
                            } label: {
                                Image(systemName: "plus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("加入佇列")
                        }
                        .contentShape(Rectangle())
                        .contextMenu {
                            Button {
                                app.playNext(track)
                            } label: {
                                Label("下一首播放", systemImage: "forward.fill")
                            }
                            Button {
                                app.enqueue(track)
                            } label: {
                                Label("加入佇列", systemImage: "plus.circle")
                            }
                            LocalPlaylistAddMenu(track: track) {
                                presentPlaylistAlert(.createAndAdd(track))
                            }
                        }
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label("從「檔案」匯入音樂", systemImage: "folder.badge.plus")
                    }
                }
            }
            .navigationTitle("音樂庫")
            .alert(Text(playlistAlert?.title ?? ""),
                   isPresented: Binding(
                       get: { playlistAlert != nil },
                       set: { if !$0 { playlistAlert = nil } }
                   ),
                   presenting: playlistAlert) { alert in
                TextField("歌單名稱", text: $playlistAlertText)
                Button(alert.confirmTitle) {
                    handlePlaylistAlert(alert)
                }
                Button("取消", role: .cancel) {
                    playlistAlertText = ""
                }
            } message: { _ in
                Text("本地歌單儲存在這臺裝置，媒體庫「我的歌單」可檢視與播放")
            }
            .confirmationDialog(
                Text("刪除歌單「\(deletingPlaylist?.name ?? "")」？"),
                isPresented: Binding(
                    get: { deletingPlaylist != nil },
                    set: { if !$0 { deletingPlaylist = nil } }
                ),
                titleVisibility: .visible,
                presenting: deletingPlaylist
            ) { playlist in
                Button("刪除歌單", role: .destructive) {
                    app.deleteLocalPlaylist(id: playlist.id)
                    deletingPlaylist = nil
                }
                Button("取消", role: .cancel) {
                    deletingPlaylist = nil
                }
            } message: { _ in
                Text("只移除這個歌單，歌單內的歌曲本身不會被刪除")
            }
            .sheet(item: $selectedFavoriteNetease) { pl in
                PlaylistDetailView(playlist: pl).environmentObject(app)
            }
            .sheet(item: $selectedFavoriteSpotify) { pl in
                NavigationStack {
                    SpotifyPlaylistView(playlist: pl).environmentObject(app)
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    for url in urls {
                        if url.startAccessingSecurityScopedResource() {
                            app.local.add(url: url)
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                case .failure(let error):
                    app.statusMessage = "匯入失敗：\(error.localizedDescription)"
                }
            }
        }
    }

    private func presentPlaylistAlert(_ alert: PlaylistAlert, initialText: String = "") {
        playlistAlertText = initialText
        // 從 contextMenu / swipeActions 呈現 alert 需等選單關閉，否則可能被吞掉
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            playlistAlert = alert
        }
    }

    private func handlePlaylistAlert(_ alert: PlaylistAlert) {
        switch alert {
        case .create:
            _ = app.createLocalPlaylist(name: playlistAlertText)
        case .rename(let playlist):
            app.renameLocalPlaylist(id: playlist.id, name: playlistAlertText)
        case .createAndAdd(let track):
            _ = app.createLocalPlaylist(name: playlistAlertText, adding: track)
        }
        playlistAlertText = ""
        playlistAlert = nil
    }

    private var downloadsSubtitle: String {
        if downloads.activeJobCount > 0 {
            return "\(downloads.activeJobCount) 首下載中 · 已下載 \(downloads.downloads.count) 首"
        }
        if downloads.downloads.isEmpty {
            return "下載歌曲，沒網路也能播"
        }
        return "已下載 \(downloads.downloads.count) 首 · "
            + DownloadManager.formatBytes(downloads.totalDownloadedBytes)
    }

    private func openFavorite(_ fav: FavoritePlaylist) {
        if fav.source == SourceRegistry.spotifyId {
            selectedFavoriteSpotify = SpotifyPlaylistItem(
                id: fav.playlistId, name: fav.name, coverUrl: fav.coverUrl,
                trackCount: fav.trackCount, ownerName: fav.creatorName, desc: nil)
        } else if let pid = Int64(fav.playlistId) {
            selectedFavoriteNetease = Playlist(
                id: pid, name: fav.name, coverUrl: fav.coverUrl,
                playCount: nil, trackCount: fav.trackCount,
                creatorName: fav.creatorName, desc: nil)
        }
    }
}

// MARK: - 音樂庫功能入口列（離線下載 / 聽歌報告 / 網易雲雲端硬碟）

private struct LibraryEntryRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(color)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 加入本地歌單選單

/// 「加入歌單」子選單：播放頁、媒體庫歌曲列 contextMenu 共用。
/// 已在歌單中的歌曲以勾號標示；新建歌單由呼叫端以 alert 處理。
struct LocalPlaylistAddMenu: View {
    @EnvironmentObject var app: AppCoordinator
    let track: Track
    let onNewPlaylist: () -> Void

    var body: some View {
        Menu {
            if app.localPlaylists.isEmpty {
                Text("還沒有本地歌單")
            }
            ForEach(app.localPlaylists) { playlist in
                Button {
                    app.addToLocalPlaylist(track, playlistId: playlist.id)
                } label: {
                    if app.isInLocalPlaylist(track, playlistId: playlist.id) {
                        Label("\(playlist.name)（\(playlist.tracks.count) 首）",
                              systemImage: "checkmark")
                    } else {
                        Text("\(playlist.name)（\(playlist.tracks.count) 首）")
                    }
                }
            }
            Divider()
            Button {
                onNewPlaylist()
            } label: {
                Label("新建歌單並加入", systemImage: "plus")
            }
        } label: {
            Label("加入歌單", systemImage: "text.badge.plus")
        }
    }
}

// MARK: - 本地歌單詳情

/// 本地自建歌單詳情：播放全部、點曲播放、滑動刪除、編輯排序、
/// 改名與刪除歌單。歌單內容即時讀取 AppCoordinator，增刪即反映。
struct LocalPlaylistDetailView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) private var dismiss
    let playlistId: String

    @State private var detailAlert: DetailAlert?
    @State private var detailAlertText = ""
    @State private var showDeleteDialog = false

    private enum DetailAlert: Identifiable {
        case rename
        case createAndAdd(Track)

        var id: String {
            switch self {
            case .rename: return "rename"
            case .createAndAdd(let track): return "create-add-\(track.stableKey)"
            }
        }

        var title: String {
            switch self {
            case .rename: return "歌單改名"
            case .createAndAdd: return "新建歌單"
            }
        }

        var confirmTitle: String {
            switch self {
            case .rename: return "儲存"
            case .createAndAdd: return "建立並加入"
            }
        }
    }

    private var playlist: LocalPlaylist? {
        app.localPlaylists.first { $0.id == playlistId }
    }

    var body: some View {
        Group {
            if let playlist {
                List {
                    if playlist.tracks.isEmpty {
                        Text("歌單是空的，在播放頁或歌曲列長按「加入歌單」加入歌曲")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Button {
                            Task { await app.playLocalPlaylist(id: playlistId, startAt: 0) }
                        } label: {
                            Label("播放全部（\(playlist.tracks.count) 首）",
                                  systemImage: "play.fill")
                        }
                        ForEach(Array(playlist.tracks.enumerated()), id: \.offset) { idx, track in
                            HStack(spacing: 10) {
                                AsyncImage(url: URL(string: track.coverUrl ?? "")) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    ZStack {
                                        Color.gray.opacity(0.22)
                                        Image(systemName: "music.note")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.name).lineLimit(1)
                                    Text(track.artist)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(SourceRegistry.displayName(track.channelId))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                Task { await app.playLocalPlaylist(id: playlistId, startAt: idx) }
                            }
                            .contextMenu {
                                Button {
                                    app.playNext(track)
                                } label: {
                                    Label("下一首播放", systemImage: "forward.fill")
                                }
                                Button {
                                    app.enqueue(track)
                                } label: {
                                    Label("加入佇列", systemImage: "plus.circle")
                                }
                                LocalPlaylistAddMenu(track: track) {
                                    presentDetailAlert(.createAndAdd(track))
                                }
                                DownloadMenuButton(track: track)
                                    .environmentObject(app)
                                Divider()
                                Button(role: .destructive) {
                                    app.removeFromLocalPlaylist(track, playlistId: playlistId)
                                } label: {
                                    Label("從歌單移除", systemImage: "trash")
                                }
                            }
                        }
                        .onDelete { offsets in
                            app.removeLocalPlaylistTracks(playlistId: playlistId, at: offsets)
                        }
                        .onMove { offsets, destination in
                            app.moveLocalPlaylistTracks(playlistId: playlistId,
                                                        from: offsets, to: destination)
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 36))
                        .foregroundStyle(.tertiary)
                    Text("歌單已刪除").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(playlist?.name ?? "我的歌單")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if let playlist, !playlist.tracks.isEmpty {
                    EditButton()
                }
                Menu {
                    Button {
                        Task { await app.playLocalPlaylist(id: playlistId, startAt: 0) }
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                    }
                    .disabled(playlist?.tracks.isEmpty ?? true)
                    Button {
                        presentDetailAlert(.rename, initialText: playlist?.name ?? "")
                    } label: {
                        Label("改名", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        showDeleteDialog = true
                    } label: {
                        Label("刪除歌單", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("歌單選項")
            }
        }
        .alert(Text(detailAlert?.title ?? ""),
               isPresented: Binding(
                   get: { detailAlert != nil },
                   set: { if !$0 { detailAlert = nil } }
               ),
               presenting: detailAlert) { alert in
            TextField("歌單名稱", text: $detailAlertText)
            Button(alert.confirmTitle) {
                handleDetailAlert(alert)
            }
            Button("取消", role: .cancel) {
                detailAlertText = ""
            }
        } message: { _ in
            Text("本地歌單儲存在這臺裝置")
        }
        .confirmationDialog(
            Text("刪除歌單「\(playlist?.name ?? "")」？"),
            isPresented: $showDeleteDialog,
            titleVisibility: .visible
        ) {
            Button("刪除歌單", role: .destructive) {
                app.deleteLocalPlaylist(id: playlistId)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只移除這個歌單，歌單內的歌曲本身不會被刪除")
        }
    }

    private func presentDetailAlert(_ alert: DetailAlert, initialText: String = "") {
        detailAlertText = initialText
        // 從 Menu / contextMenu 呈現 alert 需等選單關閉，否則可能被吞掉
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            detailAlert = alert
        }
    }

    private func handleDetailAlert(_ alert: DetailAlert) {
        switch alert {
        case .rename:
            app.renameLocalPlaylist(id: playlistId, name: detailAlertText)
        case .createAndAdd(let track):
            _ = app.createLocalPlaylist(name: detailAlertText, adding: track)
        }
        detailAlertText = ""
        detailAlert = nil
    }
}
