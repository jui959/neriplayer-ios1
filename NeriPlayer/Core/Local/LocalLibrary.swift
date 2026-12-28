import Foundation
import AVFoundation

/// Local audio file support. No full-device scan (iOS sandbox) — user imports
/// files via the Files app / document picker and we keep security-scoped bookmarks.
@MainActor
final class LocalLibrary: ObservableObject {
    @Published private(set) var tracks: [Track] = []

    private let storeKey = "local_tracks_v1"

    init() { load() }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let decoded = try? JSONDecoder().decode([Track].self, from: data) else { return }
        tracks = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(tracks) else { return }
        UserDefaults.standard.set(data, forKey: storeKey)
    }

    /// Add a local file URL. We persist the URL string; playback works while the
    /// app owns the security scope. Note: local tracks cannot be shared in a room
    /// (the server rejects channelId "local").
    func add(url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        var t = Track(
            stableKey: "local:\(url.lastPathComponent):\(Int(Date().timeIntervalSince1970))",
            channelId: "local",
            audioId: url.lastPathComponent,
            name: name,
            artist: "本地音樂"
        )
        t.mediaUri = url.absoluteString
        guard !tracks.contains(where: { $0.mediaUri == t.mediaUri }) else { return }
        tracks.append(t)
        save()
    }

    func remove(_ track: Track) {
        tracks.removeAll { $0.stableKey == track.stableKey }
        save()
    }

    var playableURLs: [String: URL] {
        Dictionary(uniqueKeysWithValues: tracks.compactMap { t in
            guard let s = t.mediaUri, let u = URL(string: s) else { return nil }
            return (t.stableKey, u)
        })
    }

    /// 讀本地檔案內嵌歌詞（ID3 USLT / iTunes ©lyr 等 metadata）。
    /// 內嵌文字若是 LRC 格式就按時間軸解析；純文字則整段當一行顯示，
    /// 不要讓歌詞頁空白。讀不到回傳空陣列。
    func embeddedLyrics(for track: Track) async -> [LyricLine] {
        guard let uri = track.mediaUri, let url = URL(string: uri) else { return [] }
        let asset = AVURLAsset(url: url)
        let metadata: [AVMetadataItem]
        do {
            metadata = try await asset.load(.commonMetadata)
        } catch {
            return []
        }
        var text: String?
        for item in metadata {
            let isLyrics = item.commonKey == .commonKeyDescription
                || item.identifier == .iTunesMetadataLyrics
                || item.identifier?.rawValue.lowercased().contains("lyric") == true
            guard isLyrics else { continue }
            if let value = try? await item.load(.stringValue), !value.isEmpty {
                text = value
                break
            }
        }
        // commonMetadata 沒拿到時再掃全部格式的 metadata
        if text == nil {
            let formats = (try? await asset.load(.availableMetadataFormats)) ?? []
            for format in formats {
                let items = (try? await asset.loadMetadata(for: format)) ?? []
                for item in items {
                    let keyText = (item.key.map { String(describing: $0) } ?? "").lowercased()
                    let idText = item.identifier?.rawValue.lowercased() ?? ""
                    guard keyText.contains("lyric") || keyText.contains("uslt")
                            || idText.contains("lyric") else { continue }
                    if let value = try? await item.load(.stringValue), !value.isEmpty {
                        text = value
                        break
                    }
                }
                if text != nil { break }
            }
        }
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return [] }
        // 內嵌歌詞可能是 TTML / YRC 逐字或 LRC，統一自動辨識
        let parsed = LyricParser.parseAuto(raw)
        if !parsed.isEmpty { return parsed }
        return raw.split(separator: "\n").enumerated().compactMap { index, line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil
                : LyricLine(timeMs: Int64(index) * 1000, text: t, translation: nil)
        }
    }
}
