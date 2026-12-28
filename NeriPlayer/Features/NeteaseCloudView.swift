import SwiftUI

// MARK: - 網易雲雲端硬碟（我的雲端硬碟）

/// 登入後顯示雲端硬碟歌曲列表與容量，點曲以一般網易雲曲目播放（既有 resolve 鏈，
/// 一起聽同步方式相同）。未登入顯示提示並可直接開啟登入頁。
/// 端點 / 解析對照 upstream，見 NeteaseAPI.cloudSongs 與 NeteaseCloudParser。
struct NeteaseCloudView: View {
    @EnvironmentObject var app: AppCoordinator

    @State private var songs: [NeteaseSong] = []
    @State private var totalCount = 0
    @State private var usedBytes: Int64 = 0
    @State private var maxBytes: Int64 = 0
    @State private var hasMore = false
    @State private var nextOffset = 0
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var loginRequired = false
    @State private var showLogin = false
    @State private var searchText = ""

    private static let pageSize = 200

    private var filteredSongs: [NeteaseSong] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return songs }
        return songs.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.artistText.localizedCaseInsensitiveContains(query)
                || ($0.album ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        Group {
            if !app.netease.isLoggedIn || loginRequired {
                loginPrompt
            } else if isLoading && songs.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("載入雲端硬碟歌曲…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, songs.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle).foregroundStyle(.orange)
                    Text(errorMessage)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重試") { Task { await loadFirstPage() } }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                songList
            }
        }
        .navigationTitle("網易雲雲端硬碟")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLogin) {
            LoginView().environmentObject(app)
        }
        .task {
            if app.netease.isLoggedIn, songs.isEmpty, !isLoading {
                await loadFirstPage()
            }
        }
        .onChange(of: app.netease.isLoggedIn) { loggedIn in
            if loggedIn {
                loginRequired = false
                Task { await loadFirstPage() }
            } else {
                songs = []
                totalCount = 0
                hasMore = false
                nextOffset = 0
            }
        }
    }

    private var loginPrompt: some View {
        VStack(spacing: 14) {
            Image(systemName: "icloud.and.arrow.up")
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
            Text(loginRequired ? "網易雲登入已失效" : "尚未登入網易雲")
                .font(.headline)
            Text("雲端硬碟是你上傳到網易雲帳號的歌曲，登入後即可在這裡瀏覽與播放。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                showLogin = true
            } label: {
                Label("登入網易雲", systemImage: "person.crop.circle")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var songList: some View {
        List {
            Section {
                if maxBytes > 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("雲端硬碟容量", systemImage: "icloud.fill")
                            Spacer()
                            Text("\(DownloadManager.formatBytes(usedBytes)) / "
                                 + "\(DownloadManager.formatBytes(maxBytes))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ProgressView(value: min(1, Double(usedBytes) / Double(maxBytes)))
                    }
                    .padding(.vertical, 2)
                }
                LabeledContent("歌曲總數", value: "\(max(totalCount, songs.count)) 首")
                if !songs.isEmpty {
                    Button {
                        Task { await app.play(songs: songs, startAt: 0) }
                    } label: {
                        Label("播放全部（已載入 \(songs.count) 首）", systemImage: "play.fill")
                    }
                }
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            Section {
                if filteredSongs.isEmpty {
                    Text(searchText.isEmpty
                         ? "雲端硬碟裡還沒有歌曲"
                         : "已載入的歌曲中找不到「\(searchText)」")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(filteredSongs.enumerated()), id: \.element.id) { _, song in
                        songRow(song)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                // 以完整已載入列表為佇列，從點選的歌開始播。
                                if let idx = songs.firstIndex(where: { $0.id == song.id }) {
                                    Task { await app.play(songs: songs, startAt: idx) }
                                }
                            }
                            .contextMenu {
                                Button {
                                    app.playNext(song.track)
                                } label: {
                                    Label("下一首播放", systemImage: "forward.fill")
                                }
                                Button {
                                    app.enqueue(song.track)
                                } label: {
                                    Label("加入佇列", systemImage: "plus.circle")
                                }
                                DownloadMenuButton(track: song.track)
                                    .environmentObject(app)
                            }
                    }
                }
            }

            if hasMore {
                Section {
                    Button {
                        Task { await loadMore() }
                    } label: {
                        if isLoadingMore {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("載入中…")
                            }
                        } else {
                            Label("載入更多（已載入 \(songs.count) / \(totalCount)）",
                                  systemImage: "arrow.down.circle")
                        }
                    }
                    .disabled(isLoadingMore)
                }
            }
        }
        .searchable(text: $searchText, prompt: "搜尋已載入的雲端硬碟歌曲")
        .refreshable {
            await loadFirstPage()
        }
    }

    private func songRow(_ song: NeteaseSong) -> some View {
        HStack(spacing: 10) {
            AsyncImage(url: URL(string: song.coverUrl ?? "")) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ZStack {
                    Color.gray.opacity(0.22)
                    Image(systemName: "icloud")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(song.name).lineLimit(1)
                Text([song.artistText.isEmpty ? nil : song.artistText, song.album]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let durationMs = song.durationMs, durationMs > 0 {
                Text(Self.formatDuration(durationMs))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - 載入（分頁；重複頁保護對照 upstream ViewModel）

    private func loadFirstPage() async {
        guard app.netease.isLoggedIn else {
            loginRequired = false
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let page = try await app.netease.cloudSongs(offset: 0, limit: Self.pageSize)
            songs = deduped(page.songs, existing: [])
            totalCount = max(page.totalCount, songs.count)
            usedBytes = page.usedBytes
            maxBytes = page.maxBytes
            nextOffset = page.consumed
            hasMore = page.hasMore && page.consumed > 0
            loginRequired = false
        } catch let error as NeteaseError {
            if case .notLoggedIn = error {
                loginRequired = true
            } else {
                errorMessage = "雲端硬碟載入失敗：\(error.localizedDescription)"
            }
        } catch {
            errorMessage = "雲端硬碟載入失敗：\(error.localizedDescription)"
        }
    }

    private func loadMore() async {
        guard hasMore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await app.netease.cloudSongs(offset: nextOffset,
                                                        limit: Self.pageSize)
            let merged = deduped(page.songs, existing: songs)
            // 伺服器忽略 offset 重複回同一頁時停止翻頁，避免無限載入。
            let addedNew = merged.count > songs.count
            songs = merged
            totalCount = max(page.totalCount, songs.count)
            usedBytes = page.usedBytes
            maxBytes = page.maxBytes
            nextOffset += page.consumed
            hasMore = page.hasMore && page.consumed > 0 && addedNew
                && (totalCount == 0 || nextOffset < totalCount)
            errorMessage = nil
        } catch let error as NeteaseError {
            if case .notLoggedIn = error {
                loginRequired = true
            } else {
                errorMessage = "載入更多失敗：\(error.localizedDescription)"
            }
        } catch {
            errorMessage = "載入更多失敗：\(error.localizedDescription)"
        }
    }

    private func deduped(_ incoming: [NeteaseSong], existing: [NeteaseSong]) -> [NeteaseSong] {
        var seen = Set(existing.map { $0.id })
        var result = existing
        for song in incoming where seen.insert(song.id).inserted {
            result.append(song)
        }
        return result
    }

    private static func formatDuration(_ ms: Int) -> String {
        let seconds = ms / 1000
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
