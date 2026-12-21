import Foundation
import Combine
import Darwin

// MARK: - DLNA / UPnP 投送（MediaRenderer）
//
// - SSDP M-SEARCH（239.255.255.250:1900，ST: MediaRenderer）發現區網裝置，
//   再抓裝置描述 XML 找 AVTransport 服務的 controlURL。
// - AVTransport SOAP：SetAVTransportURI / Play / Pause / Stop / Seek /
//   GetTransportInfo / GetPositionInfo。
// - 只投送「串流 URL」給 renderer 自己去抓：renderer 抓不到的來源會失敗，
//   失敗原因顯示給使用者（B站需 Referer、YouTube 連結綁 IP、網易雲連結
//   有時效/防盜鏈、本地檔案 renderer 無法存取）。
// - 一起聽房間內禁用投送（UI 層擋下並註明只投本機），避免本機與房間不同步。
// - 需 Info.plist 的 NSLocalNetworkUsageDescription；首次搜尋會跳區網許可權詢問。

struct DLNADevice: Identifiable, Equatable {
    let id: String          // UDN
    let name: String
    let controlURL: URL
    let location: URL
}

struct DLNAError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class DLNACaster: ObservableObject {
    static let shared = DLNACaster()

    @Published private(set) var devices: [DLNADevice] = []
    @Published var selectedDevice: DLNADevice?
    @Published private(set) var isSearching = false
    @Published private(set) var isCasting = false
    @Published private(set) var castingTitle: String?
    @Published private(set) var transportState: String = "STOPPED"
    @Published private(set) var positionSeconds: Double = 0
    @Published private(set) var durationSeconds: Double = 0
    @Published var errorMessage: String?

    private var pollTask: Task<Void, Never>?
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        session = URLSession(configuration: config)
    }

    var isPlayingOnRenderer: Bool { transportState == "PLAYING" }

    // MARK: - SSDP 發現

    func searchDevices() async {
        guard !isSearching else { return }
        isSearching = true
        errorMessage = nil
        defer { isSearching = false }
        let locations = await Self.ssdpSearch()
        var found: [DLNADevice] = []
        for location in locations {
            if let device = await fetchDeviceDescription(location: location),
               !found.contains(where: { $0.id == device.id }) {
                found.append(device)
            }
        }
        devices = found.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        if selectedDevice == nil || !devices.contains(where: { $0.id == selectedDevice?.id }) {
            selectedDevice = devices.first
        }
        if devices.isEmpty {
            errorMessage = "找不到 DLNA 裝置：請確認電視/音箱與手機在同一 Wi-Fi、已開啟 DLNA/UPnP，且已允許 App 存取區網（設定 → 隱私權 → 區網）"
        }
    }

    /// UDP M-SEARCH，收集約 3 秒內的回應 LOCATION。用 POSIX socket：
    /// NWConnection 對 multicast 傳送 + unicast 回應接收不穩定。
    private nonisolated static func ssdpSearch() async -> [URL] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: ssdpSearchBlocking())
            }
        }
    }

    private nonisolated static func ssdpSearchBlocking() -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var ttl: Int32 = 2
        setsockopt(fd, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl,
                   socklen_t(MemoryLayout<Int32>.size))

        var dest = sockaddr_in()
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = in_port_t(1900).bigEndian
        dest.sin_addr.s_addr = inet_addr("239.255.255.250")

        let message = [
            "M-SEARCH * HTTP/1.1",
            "HOST: 239.255.255.250:1900",
            "MAN: \"ssdp:discover\"",
            "MX: 2",
            "ST: urn:schemas-upnp-org:device:MediaRenderer:1",
            "", ""
        ].joined(separator: "\r\n")
        let bytes = Array(message.utf8)
        // 連送兩次，提高發現率（UDP 不保證送達）
        for _ in 0..<2 {
            withUnsafePointer(to: &dest) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = sendto(fd, bytes, bytes.count, 0, sa,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var locations: [URL] = []
        let deadline = Date().addingTimeInterval(3.0)
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            var readSet = fd_set()
            fdZero(&readSet)
            fdSet(fd, &readSet)
            var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
            let ready = select(fd + 1, &readSet, nil, nil, &timeout)
            if ready <= 0 { continue }
            let received = recv(fd, &buffer, buffer.count, 0)
            guard received > 0 else { continue }
            let text = String(decoding: buffer[..<received], as: UTF8.self)
            for line in text.components(separatedBy: "\r\n") {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2,
                      parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "location",
                      let url = URL(string: parts[1].trimmingCharacters(in: .whitespaces)),
                      !locations.contains(url) else { continue }
                locations.append(url)
            }
        }
        return locations
    }

    // MARK: - 裝置描述 XML

    private func fetchDeviceDescription(location: URL) async -> DLNADevice? {
        guard let (data, response) = try? await session.data(from: location),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false
        else { return nil }
        let parser = DeviceDescriptionParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse(), let controlPath = parser.avTransportControlURL else { return nil }
        let base = parser.urlBase.flatMap { URL(string: $0) } ?? location
        guard let controlURL = URL(string: controlPath, relativeTo: base)?.absoluteURL else {
            return nil
        }
        return DLNADevice(
            id: parser.udn ?? location.absoluteString,
            name: parser.friendlyName ?? location.host ?? "DLNA 裝置",
            controlURL: controlURL,
            location: location
        )
    }

    // MARK: - 投送控制

    /// 投送一首歌的串流 URL 到選定裝置並開始播放。
    /// metadata 用 DIDL-Lite（標題/歌手/專輯/封面）。
    func cast(url: URL, title: String, artist: String, album: String?,
              coverURL: URL?) async {
        guard let device = selectedDevice else {
            errorMessage = "請先搜尋並選擇 DLNA 裝置"
            return
        }
        errorMessage = nil
        let metadata = Self.didlLite(url: url, title: title, artist: artist,
                                     album: album, coverURL: coverURL)
        do {
            _ = try await soap(device: device, action: "SetAVTransportURI", arguments: [
                ("InstanceID", "0"),
                ("CurrentURI", url.absoluteString),
                ("CurrentURIMetaData", metadata)
            ])
            _ = try await soap(device: device, action: "Play", arguments: [
                ("InstanceID", "0"), ("Speed", "1")
            ])
            isCasting = true
            castingTitle = title
            transportState = "PLAYING"
            positionSeconds = 0
            durationSeconds = 0
            startPolling(device: device)
        } catch {
            isCasting = false
            errorMessage = "投送失敗：\(error.localizedDescription)。常見原因：串流連結有防盜鏈/時效（網易雲、B站、YouTube 連結 renderer 常抓不到）、裝置不支援此音訊格式、或不在同一區網。Subsonic 自建伺服器的串流通常可正常投送。"
        }
    }

    func play() async { await simpleAction("Play", extra: [("Speed", "1")]) }
    func pause() async { await simpleAction("Pause") }
    func stop() async {
        await simpleAction("Stop")
        isCasting = false
        castingTitle = nil
        transportState = "STOPPED"
        pollTask?.cancel()
        pollTask = nil
    }

    func seek(toSeconds seconds: Double) async {
        guard let device = selectedDevice else { return }
        do {
            _ = try await soap(device: device, action: "Seek", arguments: [
                ("InstanceID", "0"),
                ("Unit", "REL_TIME"),
                ("Target", Self.formatTime(seconds))
            ])
            positionSeconds = seconds
        } catch {
            errorMessage = "投送裝置不支援拖動進度或 Seek 失敗：\(error.localizedDescription)"
        }
    }

    private func simpleAction(_ action: String, extra: [(String, String)] = []) async {
        guard let device = selectedDevice else {
            errorMessage = "請先搜尋並選擇 DLNA 裝置"
            return
        }
        do {
            _ = try await soap(device: device, action: action,
                               arguments: [("InstanceID", "0")] + extra)
            errorMessage = nil
            await refreshState(device: device)
        } catch {
            errorMessage = "DLNA \(action) 失敗：\(error.localizedDescription)"
        }
    }

    private func startPolling(device: DLNADevice) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.isCasting else { return }
                await self.refreshState(device: device)
            }
        }
    }

    private func refreshState(device: DLNADevice) async {
        if let info = try? await soap(device: device, action: "GetTransportInfo",
                                      arguments: [("InstanceID", "0")]),
           let state = Self.xmlValue(info, tag: "CurrentTransportState") {
            transportState = state
            if state == "STOPPED" || state == "NO_MEDIA_PRESENT" {
                // renderer 自己播完/停了：保留 isCasting 讓使用者可重播，
                // 但停止輪詢避免無謂請求；按 Play 會再重新整理。
                if positionSeconds > 0, durationSeconds > 0,
                   positionSeconds >= durationSeconds - 2 {
                    pollTask?.cancel()
                    pollTask = nil
                }
            }
        }
        if let pos = try? await soap(device: device, action: "GetPositionInfo",
                                     arguments: [("InstanceID", "0")]) {
            if let rel = Self.xmlValue(pos, tag: "RelTime") {
                positionSeconds = Self.parseTime(rel)
            }
            if let dur = Self.xmlValue(pos, tag: "TrackDuration") {
                durationSeconds = Self.parseTime(dur)
            }
        }
    }

    // MARK: - SOAP

    private func soap(device: DLNADevice, action: String,
                      arguments: [(String, String)]) async throws -> String {
        let argsXML = arguments
            .map { "<\($0.0)>\(Self.xmlEscape($0.1))</\($0.0)>" }
            .joined()
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body><u:\(action) xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">\(argsXML)</u:\(action)></s:Body>
        </s:Envelope>
        """
        var request = URLRequest(url: device.controlURL)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"",
                         forHTTPHeaderField: "SOAPACTION")
        request.httpBody = Data(body.utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DLNAError(message: "連不上投送裝置（\(device.name)）：\(error.localizedDescription)")
        }
        let text = String(decoding: data, as: UTF8.self)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if let desc = Self.xmlValue(text, tag: "errorDescription") {
                throw DLNAError(message: "裝置回報錯誤：\(desc)（HTTP \(http.statusCode)）")
            }
            throw DLNAError(message: "裝置回應 HTTP \(http.statusCode)")
        }
        if text.contains("<s:Fault") || text.contains(":Fault>") {
            let desc = Self.xmlValue(text, tag: "errorDescription") ?? "裝置拒絕此操作"
            throw DLNAError(message: desc)
        }
        return text
    }

    // MARK: - XML helpers

    private static func xmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func didlLite(url: URL, title: String, artist: String,
                                 album: String?, coverURL: URL?) -> String {
        var item = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <item id="0" parentID="-1" restricted="1">
        <dc:title>\(xmlEscape(title))</dc:title>
        <dc:creator>\(xmlEscape(artist))</dc:creator>
        <upnp:artist>\(xmlEscape(artist))</upnp:artist>
        """
        if let album, !album.isEmpty {
            item += "<upnp:album>\(xmlEscape(album))</upnp:album>"
        }
        if let coverURL {
            item += "<upnp:albumArtURI>\(xmlEscape(coverURL.absoluteString))</upnp:albumArtURI>"
        }
        item += """
        <upnp:class>object.item.audioItem.musicTrack</upnp:class>
        <res protocolInfo="http-get:*:audio/*:*">\(xmlEscape(url.absoluteString))</res>
        </item></DIDL-Lite>
        """
        return item
    }

    private static func xmlValue(_ xml: String, tag: String) -> String? {
        // 容忍名稱空間字首：找 <...:tag> 或 <tag>
        guard let openRange = xml.range(of: ":\(tag)>") ?? xml.range(of: "<\(tag)>") else {
            return nil
        }
        let rest = xml[openRange.upperBound...]
        guard let closeRange = rest.range(of: "</") else { return nil }
        let value = String(rest[..<closeRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private static func parseTime(_ text: String) -> Double {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return 0 }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }
}

// MARK: - fd_set helpers（Darwin 沒有直接暴露 FD_ZERO / FD_SET 巨集）

private func fdZero(_ set: inout fd_set) {
    set = fd_set()
    withUnsafeMutableBytes(of: &set) { raw in
        for i in raw.indices { raw[i] = 0 }
    }
}

private func fdSet(_ fd: Int32, _ set: inout fd_set) {
    let intOffset = Int(fd) / 32
    let bitOffset = Int(fd) % 32
    withUnsafeMutableBytes(of: &set) { raw in
        let ints = raw.bindMemory(to: Int32.self)
        ints[intOffset] |= Int32(1) << Int32(bitOffset)
    }
}

// MARK: - 裝置描述解析

private final class DeviceDescriptionParser: NSObject, XMLParserDelegate {
    var friendlyName: String?
    var udn: String?
    var urlBase: String?
    var avTransportControlURL: String?

    private var currentElement = ""
    private var currentText = ""
    private var inService = false
    private var serviceType = ""
    private var controlURL = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        currentText = ""
        if elementName == "service" {
            inService = true
            serviceType = ""
            controlURL = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "friendlyName":
            if friendlyName == nil, !text.isEmpty { friendlyName = text }
        case "UDN":
            if udn == nil, !text.isEmpty { udn = text }
        case "URLBase":
            if !text.isEmpty { urlBase = text }
        case "serviceType" where inService:
            serviceType = text
        case "controlURL" where inService:
            controlURL = text
        case "service":
            if serviceType.contains("AVTransport"), !controlURL.isEmpty {
                avTransportControlURL = controlURL
            }
            inService = false
        default:
            break
        }
        currentText = ""
    }
}
