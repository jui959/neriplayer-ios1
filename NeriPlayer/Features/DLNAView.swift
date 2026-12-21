import SwiftUI

// MARK: - DLNA 投送設定區塊（設定頁最小接線）

struct DLNASettingsSection: View {
    @EnvironmentObject var app: AppCoordinator
    @StateObject private var caster = DLNACaster.shared

    var body: some View {
        Section("DLNA 投送") {
            NavigationLink {
                DLNACastView().environmentObject(app)
            } label: {
                HStack {
                    Label("投送到電視 / 音箱", systemImage: "tv.and.hifispeaker.fill")
                    Spacer()
                    if caster.isCasting {
                        Text("投送中").font(.caption).foregroundStyle(.green)
                    }
                }
            }
            Text("透過區網 DLNA/UPnP 把目前歌曲的串流投送到電視或音箱播放（裝置自己抓串流）。一起聽房間內禁用投送。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - 投送控制頁

struct DLNACastView: View {
    @EnvironmentObject var app: AppCoordinator
    @StateObject private var caster = DLNACaster.shared
    @State private var seekValue: Double = 0
    @State private var isSeeking = false

    private var inRoom: Bool { app.ltw.isInRoom }

    var body: some View {
        List {
            if inRoom {
                Section {
                    Label("一起聽房間內禁用 DLNA 投送", systemImage: "person.2.slash")
                        .foregroundStyle(.orange)
                    Text("投送隻影響本機裝置，會讓你與房間成員聽到的進度/來源不一致；請先離開一起聽房間再投送。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("目前歌曲") {
                if let track = app.currentTrack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.name).lineLimit(1)
                        Text(track.artist)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let warning = castWarning(for: track) {
                        Text(warning).font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text("尚未播放任何歌曲，先播一首再投送。")
                        .foregroundStyle(.secondary)
                }
            }

            Section("DLNA 裝置") {
                Button {
                    Task { await caster.searchDevices() }
                } label: {
                    if caster.isSearching {
                        HStack { ProgressView(); Text("搜尋區網裝置中…") }
                    } else {
                        Label("搜尋裝置", systemImage: "magnifyingglass")
                    }
                }
                .disabled(caster.isSearching || inRoom)
                ForEach(Array(caster.devices), id: \.id) { (device: DLNADevice) in
                    DLNADeviceRow(device: device, isSelected: caster.selectedDevice?.id == device.id) {
                        caster.selectedDevice = device
                    }
                }
            }

            Section("投送控制") {
                Button {
                    Task { await castCurrentTrack() }
                } label: {
                    Label("投送目前歌曲到所選裝置", systemImage: "airplayaudio")
                }
                .disabled(inRoom || app.currentTrack == nil || caster.selectedDevice == nil)

                if caster.isCasting {
                    if let title = caster.castingTitle {
                        Text("投送中：\(title)（\(caster.transportState)）")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 28) {
                        Spacer()
                        Button {
                            Task {
                                if caster.isPlayingOnRenderer {
                                    await caster.pause()
                                } else {
                                    await caster.play()
                                }
                            }
                        } label: {
                            Image(systemName: caster.isPlayingOnRenderer
                                  ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 44))
                        }
                        Button(role: .destructive) {
                            Task { await caster.stop() }
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.system(size: 44))
                        }
                        Spacer()
                    }
                    .buttonStyle(.plain)
                    if caster.durationSeconds > 0 {
                        VStack(spacing: 4) {
                            Slider(value: $seekValue,
                                   in: 0...max(1, caster.durationSeconds)) { editing in
                                isSeeking = editing
                                if !editing {
                                    Task { await caster.seek(toSeconds: seekValue) }
                                }
                            }
                            HStack {
                                Text(Self.format(caster.positionSeconds))
                                Spacer()
                                Text(Self.format(caster.durationSeconds))
                            }
                            .font(.caption2).foregroundStyle(.secondary)
                        }
                        .onChange(of: caster.positionSeconds) { value in
                            if !isSeeking { seekValue = value }
                        }
                    }
                }
            }

            if let error = caster.errorMessage {
                Section {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }

            Section {
                Text("說明：投送是把串流 URL 交給電視/音箱自己抓取播放，本機播放會暫停。網易雲/B站/YouTube 的串流連結常有防盜鏈、時效或綁 IP，裝置可能抓不到而投送失敗（上方會顯示裝置回報的原因）；Subsonic 自建伺服器的串流通常可正常投送。本地檔案無法投送（裝置存取不到手機檔案）。首次搜尋會詢問區網存取許可權。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("DLNA 投送")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func format(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 投送前依來源給出可預期的失敗原因（不擋下，讓使用者自己決定）。
    private func castWarning(for track: Track) -> String? {
        switch track.channelId {
        case SourceRegistry.localId:
            return "本地檔案無法投送：電視/音箱存取不到手機內的檔案。"
        case SourceRegistry.bilibiliId:
            return "B站串流需要 Referer 驗證，投送裝置無法提供，通常會投送失敗。"
        case SourceRegistry.youtubeMusicId:
            return "YouTube 串流連結繫結本機 IP，投送裝置通常抓不到。"
        case SourceRegistry.neteaseId:
            return "網易雲串流連結有時效/防盜鏈，投送可能失敗或播到一半中斷。"
        case SourceRegistry.spotifyId:
            return "Spotify 歌曲沒有可投送的完整串流（官方限制），無法投送。"
        case SourceRegistry.subsonicId:
            return nil
        default:
            return nil
        }
    }

    private func castCurrentTrack() async {
        guard !inRoom, let track = app.currentTrack else { return }
        let url: URL?
        var coverURL: URL?
        if track.channelId == SourceRegistry.subsonicId {
            url = SubsonicAPI.shared.streamURL(songId: track.audioId)
            coverURL = SubsonicAPI.shared.coverArtURL(coverArtId: track.subAudioId, size: 400)
        } else if let stream = app.engine.currentStreamURL {
            url = URL(string: stream)
            coverURL = track.coverUrl.flatMap { URL(string: $0) }
        } else {
            url = nil
        }
        guard let url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            caster.errorMessage = track.channelId == SourceRegistry.localId
                ? "本地檔案無法投送：電視/音箱存取不到手機內的檔案。"
                : "目前歌曲沒有可投送的串流連結（請先在本機開始播放）。"
            return
        }
        await caster.cast(url: url, title: track.name, artist: track.artist,
                          album: track.album, coverURL: coverURL)
        // 投送成功後暫停本機，避免雙重聲音（房間內已禁用投送，不影響一起聽）
        if caster.isCasting, app.isPlaying {
            app.togglePlay()
        }
    }
}


private struct DLNADeviceRow: View {
    let device: DLNADevice
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: "hifispeaker.fill")
                Text(device.name).foregroundColor(.primary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundColor(.accentColor)
                }
            }
        }
    }
}
