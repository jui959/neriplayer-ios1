import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject var app: AppCoordinator
    @State private var showImporter = false
    @State private var selectedFavoriteNetease: Playlist?
    @State private var selectedFavoriteSpotify: SpotifyPlaylistItem?

    var body: some View {
        NavigationStack {
            List {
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
                                        .foregroundStyle(Color.orange)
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
                        .foregroundStyle(Color.orange)
                }

                Section("当前队列") {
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
                    }
                    .onDelete { indexSet in
                        app.queue.remove(atOffsets: indexSet)
                    }
                }

                Section("本地音乐") {
                    ForEach(app.local.tracks) { track in
                        HStack {
                            Image(systemName: "music.note")
                            VStack(alignment: .leading) {
                                Text(track.name).lineLimit(1)
                                Text(track.artist).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                app.queue.append(track)
                            } label: {
                                Image(systemName: "plus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label("从「文件」导入音乐", systemImage: "folder.badge.plus")
                    }
                }
            }
            .navigationTitle("音乐库")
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
                    app.statusMessage = "导入失败：\(error.localizedDescription)"
                }
            }
        }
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
