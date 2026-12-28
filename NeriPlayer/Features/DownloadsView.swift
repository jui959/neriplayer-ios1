import SwiftUI

// MARK: - 下載入口元件（歌曲列 contextMenu / 列尾圖示共用）

/// contextMenu 內的下載專案：依狀態顯示下載 / 進度（可取消）/ 已下載 / 重試。
/// 下載走 AppCoordinator.resolveDownloadStream（既有 resolve 音源鏈），
/// 失敗原因以 statusMessage 提示並保留在離線下載頁。
struct DownloadMenuButton: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject private var downloads = DownloadManager.shared
    let track: Track

    var body: some View {
        if track.channelId == SourceRegistry.localId {
            Label("已在本機", systemImage: "internaldrive")
        } else if downloads.isDownloaded(track) {
            Label("已下載（離線可播）", systemImage: "checkmark.circle.fill")
        } else if let job = downloads.job(for: track), job.isActive {
            Button(role: .destructive) {
                downloads.cancel(track: track)
            } label: {
                Label(progressLabel(job), systemImage: "xmark.circle")
            }
        } else if let job = downloads.job(for: track),
                  case .failed = job.state {
            Button {
                startDownload()
            } label: {
                Label("重新下載", systemImage: "arrow.clockwise.circle")
            }
        } else {
            Button {
                startDownload()
            } label: {
                Label("下載（離線播放）", systemImage: "arrow.down.circle")
            }
        }
    }

    private func progressLabel(_ job: DownloadJob) -> String {
        switch job.state {
        case .resolving:
            return "解析音源中…（點按取消）"
        case .downloading:
            if let progress = job.progress {
                return "下載中 \(Int(progress * 100))%（點按取消）"
            }
            return "下載中…（點按取消）"
        case .failed:
            return "重新下載"
        }
    }

    private func startDownload() {
        let app = self.app
        let track = self.track
        Task { @MainActor in
            do {
                try await DownloadManager.shared.download(track: track) { target in
                    try await app.resolveDownloadStream(for: target)
                }
                app.statusMessage = "已下載「\(track.name)」，可在音樂庫「離線下載」播放"
            } catch is CancellationError {
                app.statusMessage = "已取消下載「\(track.name)」"
            } catch {
                app.statusMessage = "下載失敗：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 離線下載頁

/// 下載列表：儲存空間、進行中進度（可取消）、失敗原因（可重試）、
/// 已下載歌曲離線播放與刪除。入口在音樂庫。
struct DownloadsView: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var showDeleteAllConfirm = false

    private var activeJobs: [DownloadJob] {
        downloads.jobs.values
            .filter { $0.isActive }
            .sorted { $0.track.name < $1.track.name }
    }

    private var failedJobs: [DownloadJob] {
        downloads.jobs.values
            .filter { if case .failed = $0.state { return true }; return false }
            .sorted { $0.track.name < $1.track.name }
    }

    var body: some View {
        List {
            Section("儲存空間") {
                LabeledContent("已下載", value: "\(downloads.downloads.count) 首")
                LabeledContent("佔用空間",
                               value: DownloadManager.formatBytes(downloads.totalDownloadedBytes))
                if let available = downloads.availableCapacityBytes {
                    LabeledContent("裝置可用空間",
                                   value: DownloadManager.formatBytes(available))
                }
                if !downloads.downloads.isEmpty {
                    Button(role: .destructive) {
                        showDeleteAllConfirm = true
                    } label: {
                        Label("刪除全部下載", systemImage: "trash")
                    }
                }
            }

            if !activeJobs.isEmpty {
                Section("下載中") {
                    ForEach(activeJobs) { job in
                        jobRow(job)
                    }
                }
            }

            if !failedJobs.isEmpty {
                Section("下載失敗") {
                    ForEach(failedJobs) { job in
                        failedRow(job)
                    }
                }
            }

            Section("已下載歌曲") {
                if downloads.downloads.isEmpty {
                    Text("還沒有下載的歌曲。在歌曲列長按選「下載（離線播放）」，下載後沒網路也能播。僅能下載你本來就有權播放的完整串流，試聽片段與需付費歌曲無法下載。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        playAll(startAt: 0)
                    } label: {
                        Label("播放全部（\(downloads.downloads.count) 首）",
                              systemImage: "play.fill")
                    }
                    ForEach(Array(downloads.downloads.enumerated()), id: \.element.id) { idx, item in
                        downloadedRow(item)
                            .contentShape(Rectangle())
                            .onTapGesture { playAll(startAt: idx) }
                            .contextMenu {
                                Button {
                                    app.playNext(item.track)
                                } label: {
                                    Label("下一首播放", systemImage: "forward.fill")
                                }
                                Button {
                                    app.enqueue(item.track)
                                } label: {
                                    Label("加入佇列", systemImage: "plus.circle")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    downloads.delete(item)
                                } label: {
                                    Label("刪除下載", systemImage: "trash")
                                }
                            }
                    }
                    .onDelete { offsets in
                        for idx in offsets.sorted(by: >)
                        where idx < downloads.downloads.count {
                            downloads.delete(downloads.downloads[idx])
                        }
                    }
                }
            }
        }
        .navigationTitle("離線下載")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("刪除全部下載？",
                            isPresented: $showDeleteAllConfirm,
                            titleVisibility: .visible) {
            Button("刪除全部", role: .destructive) {
                downloads.deleteAll()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只刪除本機下載檔案，不影響收藏與歌單；之後可重新下載。")
        }
    }

    private func playAll(startAt index: Int) {
        let tracks = downloads.downloads.map { $0.track }
        Task { await app.playTracks(tracks, startAt: index) }
    }

    private func downloadedRow(_ item: DownloadedTrack) -> some View {
        HStack(spacing: 10) {
            AsyncImage(url: URL(string: item.track.coverUrl ?? "")) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ZStack {
                    Color.gray.opacity(0.22)
                    Image(systemName: "arrow.down.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.track.name).lineLimit(1)
                Text(item.track.artist)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(DownloadManager.formatBytes(item.fileSize))
                    .font(.caption2).foregroundStyle(.secondary)
                Text(item.sourceLabel ?? SourceRegistry.displayName(item.track.channelId))
                    .font(.caption2).foregroundStyle(.tertiary)
                if let quality = item.qualityLabel, !quality.isEmpty {
                    Text(quality).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func jobRow(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.track.name).lineLimit(1)
                    Text(job.track.artist)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button(role: .destructive) {
                    downloads.cancel(track: job.track)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("取消下載")
            }
            if job.state == .resolving {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("解析音源中…").font(.caption).foregroundStyle(.secondary)
                }
            } else if let progress = job.progress {
                ProgressView(value: progress)
                Text("\(DownloadManager.formatBytes(job.bytesWritten)) / "
                     + "\(DownloadManager.formatBytes(job.totalBytes))（\(Int(progress * 100))%）")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                ProgressView()
                Text("已下載 \(DownloadManager.formatBytes(job.bytesWritten))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func failedRow(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.track.name).lineLimit(1)
                    if case .failed(let reason) = job.state {
                        Text(reason)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
            }
            HStack(spacing: 12) {
                DownloadMenuButton(track: job.track)
                    .environmentObject(app)
                Button {
                    downloads.dismissFailedJob(track: job.track)
                } label: {
                    Label("忽略", systemImage: "eye.slash")
                }
            }
            .font(.caption)
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
    }
}
