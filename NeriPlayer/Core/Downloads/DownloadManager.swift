import Foundation
import Combine

// MARK: - 離線下載
//
// 設計原則：
// - 只下載「現有 resolve 音源鏈」解析出的串流（AppCoordinator.resolveDownloadStream），
//   試聽片段 / 需付費 / 無版權一律拒絕，不繞付費牆；解析不到就把原因顯示給使用者。
// - 檔案存 Documents/Downloads，metadata 存同目錄 downloads.json（不存串流 URL、
//   不存任何憑證；B 站串流所需的 Cookie 只在下載請求當下帶入，不寫入檔案或 log）。
// - 下載是個人行為：不送一起聽同步訊息；離線播放時佇列裡的曲目身份不變，
//   本機檔案 URL 不會被共享到房間（見 AppCoordinator.applyResolution）。
// - 曲目以 stableKey 為主鍵比對，並容忍 B 站 cid 補全前後 stableKey 變化
//   （channelId + audioId 相同且 subAudioId 相容即視為同一首）。

/// resolve 音源鏈回傳給下載器的串流資訊（由 AppCoordinator 組裝）。
struct DownloadStreamInfo: Sendable {
    let url: String
    /// 實際音源標籤（如「B站音源」換源）；原音源為 nil。
    let sourceLabel: String?
    /// 實際下載音質標籤（最高音質鏈解析結果，如「超清母帶 FLAC」）。
    let qualityLabel: String?
    /// 試聽片段不可下載完整版，下載器會拒絕。
    let isPreview: Bool
}

enum DownloadFailure: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// 一首已下載歌曲的 metadata（downloads.json 的一筆）。
struct DownloadedTrack: Codable, Identifiable, Hashable {
    /// 原曲目身份（streamUrl/streamUrls 已清除，不儲存會過期的串流地址）。
    var track: Track
    /// Documents/Downloads 內的檔名（不含路徑）。
    var fileName: String
    var fileSize: Int64
    var downloadedAtMs: Int64
    /// 實際下載音源標籤（換源時非 nil，如「B站音源」）。
    var sourceLabel: String?
    /// 實際下載音質標籤（舊版 metadata 無此欄位，解碼為 nil）。
    var qualityLabel: String?

    var id: String { track.stableKey }
}

/// 進行中 / 失敗的下載工作（僅記憶體狀態，App 重啟後不保留）。
struct DownloadJob: Identifiable {
    enum State: Equatable {
        case resolving          // 解析串流地址中
        case downloading
        case failed(String)     // 失敗原因（顯示給使用者，可重試）
    }

    var track: Track
    var state: State
    /// 實際音源標籤（換源下載時記錄，如「B站音源」）。
    var sourceLabel: String?
    /// 實際下載音質標籤。
    var qualityLabel: String?
    var bytesWritten: Int64 = 0
    /// -1 表示伺服器未提供總大小（進度不確定）。
    var totalBytes: Int64 = -1

    var id: String { track.stableKey }

    /// 0...1；總大小未知時為 nil（UI 顯示不確定進度）。
    var progress: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1, max(0, Double(bytesWritten) / Double(totalBytes)))
    }

    var isActive: Bool {
        switch state {
        case .resolving, .downloading: return true
        case .failed: return false
        }
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    /// 已下載歌曲（新到舊）。
    @Published private(set) var downloads: [DownloadedTrack] = []
    /// 進行中 / 失敗的工作，key = track.stableKey。
    @Published private(set) var jobs: [String: DownloadJob] = [:]

    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var continuations: [String: CheckedContinuation<Void, Error>] = [:]
    private var cancelledKeys: Set<String> = []
    private let delegate = DownloadSessionDelegate()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 30 * 60
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()

    private init() {
        delegate.onProgress = { [weak self] taskId, written, total in
            Task { @MainActor in self?.handleProgress(taskId: taskId, written: written, total: total) }
        }
        delegate.onFinished = { [weak self] taskId, fileURL, fileSize in
            Task { @MainActor in self?.handleFinished(taskId: taskId, fileURL: fileURL, fileSize: fileSize) }
        }
        delegate.onFailed = { [weak self] taskId, message in
            Task { @MainActor in self?.handleFailed(taskId: taskId, message: message) }
        }
        loadMetadata()
    }

    // MARK: - 路徑

    nonisolated static var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("Downloads", isDirectory: true)
    }

    private var metadataURL: URL {
        Self.downloadsDirectory.appendingPathComponent("downloads.json")
    }

    private func ensureDirectory() {
        let dir = Self.downloadsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 下載檔可重新取得，不佔 iCloud 備份空間。
        var mutableDir = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(values)
    }

    // MARK: - 查詢

    /// 兩首 Track 是否視為同一首（容忍 B 站 cid 補全前後 stableKey 不同）。
    nonisolated static func matches(_ a: Track, _ b: Track) -> Bool {
        if a.stableKey == b.stableKey { return true }
        guard a.channelId == b.channelId, a.audioId == b.audioId else { return false }
        let subA = a.subAudioId ?? ""
        let subB = b.subAudioId ?? ""
        return subA.isEmpty || subB.isEmpty || subA == subB
    }

    func downloadedTrack(for track: Track) -> DownloadedTrack? {
        downloads.first { Self.matches($0.track, track) }
    }

    func isDownloaded(_ track: Track) -> Bool {
        downloadedTrack(for: track) != nil
    }

    func job(for track: Track) -> DownloadJob? {
        if let exact = jobs[track.stableKey] { return exact }
        return jobs.values.first { Self.matches($0.track, track) }
    }

    /// 離線播放用的本機檔案 URL；未下載或檔案遺失時為 nil（播放自動走線上解析）。
    func localFileURL(for track: Track) -> URL? {
        guard let item = downloadedTrack(for: track) else { return nil }
        let url = Self.downloadsDirectory.appendingPathComponent(item.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var totalDownloadedBytes: Int64 {
        downloads.reduce(0) { $0 + max(0, $1.fileSize) }
    }

    var activeJobCount: Int {
        jobs.values.filter { $0.isActive }.count
    }

    /// 裝置可用空間（重要用途容量）；讀不到時為 nil。
    var availableCapacityBytes: Int64? {
        let values = try? Self.downloadsDirectory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    // MARK: - 下載

    /// 下載一首歌：先用呼叫端提供的 resolve 鏈取得串流 URL，再以 URLSession 下載。
    /// 成功返回、失敗丟出帶原因的錯誤（同時保留 failed job 供下載頁顯示與重試）；
    /// 使用者取消時丟出 CancellationError 並移除 job。
    func download(track: Track,
                  resolve: @MainActor (Track) async throws -> DownloadStreamInfo) async throws {
        let key = track.stableKey
        if isDownloaded(track) {
            throw DownloadFailure.message("「\(track.name)」已下載，可在離線下載頁播放")
        }
        if let existing = job(for: track), existing.isActive {
            throw DownloadFailure.message("「\(track.name)」正在下載中")
        }
        guard track.channelId != SourceRegistry.localId else {
            throw DownloadFailure.message("本地音樂已在本機，不需下載")
        }

        cancelledKeys.remove(key)
        jobs[key] = DownloadJob(track: track, state: .resolving)

        let info: DownloadStreamInfo
        do {
            info = try await resolve(track)
        } catch {
            failJob(key: key, message: error.localizedDescription)
            throw error
        }

        if cancelledKeys.contains(key) {
            jobs[key] = nil
            cancelledKeys.remove(key)
            throw CancellationError()
        }
        guard !info.isPreview else {
            let message = "僅有試聽片段，無法下載完整歌曲"
            failJob(key: key, message: message)
            throw DownloadFailure.message(message)
        }
        guard let url = URL(string: info.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            let message = "解析到的不是可下載的線上串流（可能已匹配到本地檔案）"
            failJob(key: key, message: message)
            throw DownloadFailure.message(message)
        }

        ensureDirectory()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 60)
        // 與播放相同的 CDN 請求頭（B 站 / YouTube 串流會校驗 Referer / UA）。
        // Cookie 僅在請求當下帶入，不寫入 metadata 或 log。
        if PlaybackHTTP.isBilibiliStream(url: url) {
            request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Referer")
            request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
            request.setValue(PlaybackHTTP.browserUA, forHTTPHeaderField: "User-Agent")
            if let cookie = BilibiliAPI.shared.auth.cookieHeader, !cookie.isEmpty,
               !PlaybackHTTP.isBilibiliAkamaiHost(url.host) {
                request.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
        } else if PlaybackHTTP.isYouTubeStream(url: url) {
            request.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
            request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
            request.setValue(PlaybackHTTP.browserUA, forHTTPHeaderField: "User-Agent")
        }

        let baseName = Self.sanitizedBaseName(for: track)
        jobs[key]?.state = .downloading
        jobs[key]?.sourceLabel = info.sourceLabel
        jobs[key]?.qualityLabel = info.qualityLabel

        // 等 delegate 回報完成 / 失敗 / 取消；continuation 只 resume 一次（取出即移除）。
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            continuations[key] = continuation
            let task = session.downloadTask(with: request)
            tasks[key] = task
            delegate.register(taskId: task.taskIdentifier,
                              key: key,
                              directory: Self.downloadsDirectory,
                              baseName: baseName,
                              sourceURL: url)
            task.resume()
        }
        // 成功路徑：handleFinished 已寫入 metadata 並移除 job。
    }

    /// 取消進行中的下載（解析階段取消會在解析返回後生效）。
    func cancel(track: Track) {
        let key = track.stableKey
        cancelledKeys.insert(key)
        if let task = tasks[key] {
            task.cancel()
        } else if jobs[key]?.state == .resolving {
            // 解析中尚無 task：先移除 job，download() 解析返回後會丟 CancellationError。
            jobs[key] = nil
        }
    }

    /// 移除失敗 job（下載頁「忽略」）。
    func dismissFailedJob(track: Track) {
        if case .failed = jobs[track.stableKey]?.state {
            jobs[track.stableKey] = nil
        }
    }

    // MARK: - 刪除

    func delete(_ item: DownloadedTrack) {
        let url = Self.downloadsDirectory.appendingPathComponent(item.fileName)
        try? FileManager.default.removeItem(at: url)
        downloads.removeAll { $0.id == item.id }
        persistMetadata()
    }

    func delete(track: Track) {
        if let item = downloadedTrack(for: track) { delete(item) }
    }

    func deleteAll() {
        for item in downloads {
            let url = Self.downloadsDirectory.appendingPathComponent(item.fileName)
            try? FileManager.default.removeItem(at: url)
        }
        downloads = []
        persistMetadata()
    }

    // MARK: - Delegate 回報（已切回 MainActor）

    private func key(forTaskId taskId: Int) -> String? {
        tasks.first { $0.value.taskIdentifier == taskId }?.key
    }

    private func handleProgress(taskId: Int, written: Int64, total: Int64) {
        guard let key = key(forTaskId: taskId), let job = jobs[key] else { return }
        // 節流：進度變化不到 1%（或 256KB）不發布，避免下載頁頻繁重繪。
        let threshold = total > 0 ? max(256 * 1024, total / 100) : 256 * 1024
        guard written - job.bytesWritten >= threshold
                || (total > 0 && written >= total) else { return }
        jobs[key]?.bytesWritten = written
        jobs[key]?.totalBytes = total
    }

    private func handleFinished(taskId: Int, fileURL: URL, fileSize: Int64) {
        guard let key = key(forTaskId: taskId), let job = jobs[key] else {
            // job 已被取消移除：清掉剛落地的檔案，不留孤兒。
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        tasks[key] = nil
        jobs[key] = nil

        var savedTrack = job.track
        savedTrack.streamUrl = nil
        savedTrack.streamUrls = nil
        let item = DownloadedTrack(
            track: savedTrack,
            fileName: fileURL.lastPathComponent,
            fileSize: fileSize,
            downloadedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            sourceLabel: job.sourceLabel,
            qualityLabel: job.qualityLabel)
        downloads.removeAll { Self.matches($0.track, savedTrack) }
        downloads.insert(item, at: 0)
        persistMetadata()
        resumeContinuation(key: key, with: .success(()))
    }

    private func handleFailed(taskId: Int, message: String) {
        guard let key = key(forTaskId: taskId) else { return }
        tasks[key] = nil
        if cancelledKeys.contains(key) {
            cancelledKeys.remove(key)
            jobs[key] = nil
            resumeContinuation(key: key, with: .failure(CancellationError()))
            return
        }
        failJob(key: key, message: message)
        resumeContinuation(key: key, with: .failure(DownloadFailure.message(message)))
    }

    private func failJob(key: String, message: String) {
        guard jobs[key] != nil else { return }
        jobs[key]?.state = .failed(message)
    }

    private func resumeContinuation(key: String, with result: Result<Void, Error>) {
        guard let continuation = continuations.removeValue(forKey: key) else { return }
        continuation.resume(with: result)
    }

    // MARK: - Metadata 持久化

    private func loadMetadata() {
        ensureDirectory()
        guard let data = try? Data(contentsOf: metadataURL),
              let items = try? JSONDecoder().decode([DownloadedTrack].self, from: data) else {
            downloads = []
            return
        }
        // 檔案遺失的紀錄直接剔除，避免下載頁顯示播不了的歌。
        downloads = items.filter {
            FileManager.default.fileExists(
                atPath: Self.downloadsDirectory.appendingPathComponent($0.fileName).path)
        }.sorted { $0.downloadedAtMs > $1.downloadedAtMs }
        if downloads.count != items.count { persistMetadata() }
    }

    private func persistMetadata() {
        ensureDirectory()
        guard let data = try? JSONEncoder().encode(downloads) else { return }
        try? data.write(to: metadataURL, options: [.atomic])
    }

    // MARK: - 檔名

    /// 檔名基底：stableKey 消毒（冒號等換成底線），同名覆寫由 delegate 處理。
    nonisolated static func sanitizedBaseName(for track: Track) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = track.stableKey.unicodeScalars.map {
            allowed.contains($0) ? Character($0) : "_"
        }
        let base = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if !base.isEmpty { return base }
        return "track-\(track.channelId)-\(track.audioId)"
            .replacingOccurrences(of: "/", with: "_")
    }

    /// 依串流 URL 副檔名 / MIME 決定落地副檔名；B 站 .m4s 實際是 MP4 音訊，改 .m4a 讓 AVPlayer 認得。
    nonisolated static func fileExtension(sourceURL: URL, mimeType: String?) -> String {
        let ext = sourceURL.pathExtension.lowercased()
        switch ext {
        case "mp3", "m4a", "aac", "flac", "ogg", "opus", "wav":
            return ext
        case "m4s", "mp4":
            return "m4a"
        default:
            break
        }
        switch (mimeType ?? "").lowercased() {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "video/mp4": return "m4a"
        case "audio/aac", "audio/x-aac": return "aac"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "audio/wav", "audio/x-wav": return "wav"
        default: return "m4a"
        }
    }
}

// MARK: - URLSession 下載 delegate
//
// delegate 回呼在背景佇列執行；didFinishDownloadingTo 的暫存檔必須在回呼返回前
// 同步搬走，因此目的地在建立 task 時就註冊進來，搬檔在 delegate 內完成，
// 再以 closure 通知 MainActor 上的 DownloadManager 更新狀態。
// 本類別不記錄任何 URL / Cookie 到 log。

private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Pending {
        let key: String
        let directory: URL
        let baseName: String
        let sourceURL: URL
    }

    var onProgress: (@Sendable (Int, Int64, Int64) -> Void)?
    var onFinished: (@Sendable (Int, URL, Int64) -> Void)?
    var onFailed: (@Sendable (Int, String) -> Void)?

    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var finishedTaskIds: Set<Int> = []

    func register(taskId: Int, key: String, directory: URL, baseName: String, sourceURL: URL) {
        lock.lock()
        pending[taskId] = Pending(key: key, directory: directory,
                                  baseName: baseName, sourceURL: sourceURL)
        lock.unlock()
    }

    private func takePending(taskId: Int) -> Pending? {
        lock.lock()
        defer { lock.unlock() }
        return pending.removeValue(forKey: taskId)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress?(downloadTask.taskIdentifier, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let taskId = downloadTask.taskIdentifier
        guard let item = takePending(taskId: taskId) else { return }

        // HTTP 狀態 / 內容型別檢查：錯誤頁（HTML/JSON）不當音訊存。
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            reportFailure(taskId: taskId, message: "下載失敗：伺服器回應 HTTP \(http.statusCode)")
            return
        }
        let mime = downloadTask.response?.mimeType?.lowercased() ?? ""
        if mime.hasPrefix("text/") || mime == "application/json" {
            reportFailure(taskId: taskId, message: "下載失敗：伺服器回傳的不是音訊內容")
            return
        }

        let ext = DownloadManager.fileExtension(sourceURL: item.sourceURL, mimeType: mime)
        let destination = item.directory
            .appendingPathComponent(item.baseName)
            .appendingPathExtension(ext)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size]
                as? NSNumber)?.int64Value ?? 0
            guard size > 0 else {
                try? FileManager.default.removeItem(at: destination)
                reportFailure(taskId: taskId, message: "下載失敗：取得的檔案是空的")
                return
            }
            lock.lock()
            finishedTaskIds.insert(taskId)
            lock.unlock()
            onFinished?(taskId, destination, size)
        } catch {
            reportFailure(taskId: taskId,
                          message: "下載失敗：無法儲存檔案（\(error.localizedDescription)）")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskId = task.taskIdentifier
        lock.lock()
        let alreadyFinished = finishedTaskIds.remove(taskId) != nil
        lock.unlock()
        if alreadyFinished { return }
        // didFinishDownloadingTo 已回報失敗時 pending 已被取走，這裡不要重複回報。
        guard takePending(taskId: taskId) != nil else { return }
        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                reportFailure(taskId: taskId, message: "已取消")
            } else {
                reportFailure(taskId: taskId, message: "下載失敗：\(error.localizedDescription)")
            }
        } else {
            reportFailure(taskId: taskId, message: "下載失敗：未取得檔案")
        }
    }

    private func reportFailure(taskId: Int, message: String) {
        onFailed?(taskId, message)
    }
}
