import SwiftUI
import WebKit

// MARK: - YouTube / Google 網頁登入（WKWebView 抓 Cookie）
/// 開啟 Google 登入頁（登入後跳回 music.youtube.com），輪詢 WKWebsiteDataStore 中的
/// youtube.com / google.com Cookie，收集 SAPISID / __Secure-3PSID 等登入欄位回傳給 App。
struct YouTubeWebLoginView: UIViewRepresentable {
    var reloadToken: Int = 0
    var onCookie: ([String: String]) -> Void
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    static let loginURLString = "https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https%3A%2F%2Fmusic.youtube.com%2F&hl=zh-CN"
    static let webUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    static let keepCookieNames: Set<String> = [
        "SID", "HSID", "SSID", "APISID", "SAPISID",
        "__Secure-1PSID", "__Secure-3PSID", "__Secure-1PAPISID", "__Secure-3PAPISID",
        "__Secure-1PSIDTS", "__Secure-3PSIDTS", "LOGIN_INFO",
        "VISITOR_INFO1_LIVE", "VISITOR_INFO1_LIVE__", "VISITOR_PRIVACY_METADATA",
        "__Secure-YNID", "PREF", "SOCS"
    ]

    static let authMarkerNames: Set<String> = [
        "SAPISID", "__Secure-3PAPISID", "__Secure-1PSID", "__Secure-3PSID", "SID", "__Secure-1PAPISID"
    ]

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.customUserAgent = Self.webUA
        web.backgroundColor = .clear
        web.isOpaque = false
        context.coordinator.attach(webView: web)
        context.coordinator.startPolling()
        context.coordinator.loadLogin(in: web)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            context.coordinator.loadLogin(in: uiView)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: YouTubeWebLoginView
        weak var webView: WKWebView?
        var lastReloadToken = 0
        private var timer: Timer?
        private var reportedSignature = ""

        init(_ parent: YouTubeWebLoginView) {
            self.parent = parent
            self.lastReloadToken = parent.reloadToken
        }

        func attach(webView: WKWebView) {
            self.webView = webView
        }

        func startPolling() {
            timer?.invalidate()
            let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
                self?.checkCookies()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        func loadLogin(in webView: WKWebView) {
            parent.isLoading = true
            parent.loadError = nil
            guard let url = URL(string: YouTubeWebLoginView.loginURLString) else { return }
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
        }

        func checkCookies() {
            guard let web = webView else { return }
            let store = web.configuration.websiteDataStore.httpCookieStore
            store.getAllCookies { [weak self] cookies in
                guard let self else { return }
                guard let map = Self.buildLoginCookies(from: cookies) else { return }
                let signature = map.keys.sorted().map { "\($0)=\(map[$0] ?? "")" }.joined(separator: ";")
                DispatchQueue.main.async {
                    guard self.reportedSignature != signature else { return }
                    self.reportedSignature = signature
                    self.parent.onCookie(map)
                }
            }
        }

        /// 從 WKWebView Cookie 中挑選 YouTube / Google 登入相關欄位；沒有登入標記時返回 nil。
        static func buildLoginCookies(from cookies: [HTTPCookie]) -> [String: String]? {
            var map: [String: String] = [:]
            var fromYouTube = Set<String>()
            for c in cookies {
                let domain = c.domain.lowercased()
                guard domain.contains("youtube.com") || domain.contains("google.com") else { continue }
                guard YouTubeWebLoginView.keepCookieNames.contains(c.name),
                      !c.value.isEmpty else { continue }
                let isYT = domain.contains("youtube.com")
                if map[c.name] == nil || (isYT && !fromYouTube.contains(c.name)) {
                    map[c.name] = c.value
                    if isYT { fromYouTube.insert(c.name) }
                }
            }
            let hasAuth = map.contains { YouTubeWebLoginView.authMarkerNames.contains($0.key) && !$0.value.isEmpty }
            return hasAuth ? map : nil
        }

        func checkNow() {
            checkCookies()
        }

        // MARK: WKNavigationDelegate
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.parent.isLoading = true
                self.parent.loadError = nil
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.parent.isLoading = false
            }
            checkCookies()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            reportLoadFailure(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            reportLoadFailure(error)
        }

        private func reportLoadFailure(_ error: Error) {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain
                && (ns.code == NSURLErrorCancelled || ns.code == NSURLErrorUnsupportedURL
                    || ns.code == NSURLErrorHTTPTooManyRedirects) {
                DispatchQueue.main.async { self.parent.isLoading = false }
                return
            }
            DispatchQueue.main.async {
                self.parent.isLoading = false
                self.parent.loadError = "網頁載入失敗：\(error.localizedDescription)"
            }
        }

        // MARK: WKUIDelegate
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}

// MARK: - Cookie reader
enum YouTubeWebCookieReader {
    /// 讀取 WKWebView 中現有的 YouTube/Google 登入 Cookie
    static func readLoginCookies() async -> [String: String]? {
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: YouTubeWebLoginView.Coordinator.buildLoginCookies(from: cookies))
            }
        }
    }

    /// 只清除 WKWebView 中 youtube.com / google.com 的網頁資料，不影響網易雲網頁登入態。
    static func clearWebLoginData(completion: @escaping () -> Void = {}) {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
            let targets = records.filter {
                let name = $0.displayName.lowercased()
                return name.contains("youtube") || name.contains("google")
            }
            store.removeData(ofTypes: types, for: targets) {
                DispatchQueue.main.async { completion() }
            }
        }
    }
}

// MARK: - Login UI
struct YouTubeLoginView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0 // 0 網頁 1 Cookie
    @State private var message = ""
    @State private var cookieInput = ""
    @State private var cookieBusy = false

    @State private var webReload = 0
    @State private var webLoading = true
    @State private var webError: String?
    @State private var webVerifying = false
    @State private var lastImportedSignature = ""

    private var api: YouTubeMusicAPI { app.youtube }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if api.isLoggedIn {
                    loggedInCard
                } else {
                    Picker("登入方式", selection: $tab) {
                        Text("網頁登入").tag(0)
                        Text("貼上 Cookie").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
                    Group {
                        if tab == 0 { webTab } else { cookieTab }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(message.contains("失敗") || message.contains("缺少") ? Color.red : Color.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                }
            }
            .navigationTitle("登入 YouTube Music")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("關閉") { dismiss() }
                }
            }
            .swipeBackToDismiss()
        }
    }

    private var loggedInCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: 48))
                .foregroundStyle(.red)
            Text("已登入 YouTube 帳號")
                .font(.headline)
            Text("已儲存 \(api.savedCookieCount) 個 Cookie 欄位（含 SAPISID 等授權欄位）")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text("播放請求會攜帶 Cookie 與 SAPISIDHASH 授權頭，降低人機驗證機率；未登入時仍可搜尋並播放公開內容。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button {
                api.logout()
                YouTubeWebCookieReader.clearWebLoginData()
                app.statusMessage = "已退出 YouTube 帳號"
                message = "已退出登入"
            } label: {
                Label("退出登入", systemImage: "rectangle.portrait.and.arrow.right")
            }
            .buttonStyle(.bordered)
            .tint(.red)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var webTab: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("在下方 Google 登入頁用 YouTube / Google 帳號登入，成功後自動匯入 Cookie")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("重新載入") { webReload += 1 }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal)
            .padding(.vertical, 6)

            ZStack {
                YouTubeWebLoginView(
                    reloadToken: webReload,
                    onCookie: { cookies in
                        Task { await importWebCookies(cookies) }
                    },
                    isLoading: $webLoading,
                    loadError: $webError
                )
                .opacity(webError == nil ? 1 : 0)

                if webVerifying {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("檢測到登入 Cookie，正在匯入…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else if webLoading {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("正在開啟 Google 登入頁…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .allowsHitTesting(false)
                }

                if let err = webError {
                    VStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.title2)
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Text("若 Google 攔截內嵌網頁登入，請改用「貼上 Cookie」。")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                        Button("重新載入") {
                            webError = nil
                            webReload += 1
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(20)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Button {
                    Task {
                        if let cookies = await YouTubeWebCookieReader.readLoginCookies() {
                            await importWebCookies(cookies)
                        } else {
                            message = "還沒有檢測到 YouTube 登入 Cookie，請先在網頁完成登入"
                        }
                    }
                } label: {
                    Label("已登入？點此檢測", systemImage: "checkmark.circle")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(12)
            }
        }
    }

    private var cookieTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("貼上 YouTube / Google Cookie")
                .font(.headline)
            Text("在瀏覽器登入 music.youtube.com，從開發者工具複製任意請求的 Cookie 請求頭（需包含 SAPISID 或 __Secure-3PSID 等登入欄位），也支援貼上 JSON。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ZStack(alignment: .topLeading) {
                if cookieInput.isEmpty {
                    Text("SAPISID=...; __Secure-3PAPISID=...; SID=...; HSID=...")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $cookieInput)
                    .font(.system(.footnote, design: .monospaced))
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .frame(minHeight: 120)
                    .padding(6)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            Button {
                importManualCookie()
            } label: {
                HStack {
                    if cookieBusy { ProgressView().tint(.white) }
                    Text(cookieBusy ? "正在匯入…" : "儲存並登入")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(cookieBusy || cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            HStack(spacing: 10) {
                Button {
                    if let s = UIPasteboard.general.string, !s.isEmpty {
                        cookieInput = s
                    }
                } label: {
                    Label("從剪貼簿貼上", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)
                if !cookieInput.isEmpty {
                    Button {
                        cookieInput = ""
                    } label: {
                        Label("清空", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.bordered)
                }
            }
            Text("提示：Google 可能限制內嵌網頁登入；若網頁登入失敗，可在電腦瀏覽器登入後複製 Cookie。遊客狀態下也可搜尋並嘗試播放公開內容。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding()
    }

    private func importWebCookies(_ cookies: [String: String]) async {
        guard !webVerifying else { return }
        let signature = cookies.keys.sorted().map { "\($0)=\(cookies[$0] ?? "")" }.joined(separator: ";")
        if signature == lastImportedSignature && api.isLoggedIn { return }
        webVerifying = true
        message = "檢測到登入 Cookie，正在匯入…"
        let err = api.importRaw(cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; "))
        webVerifying = false
        if let err {
            message = "登入失敗：\(err)"
        } else {
            lastImportedSignature = signature
            message = "登入成功：已匯入 YouTube 登入 Cookie"
            app.statusMessage = "YouTube Music 登入 Cookie 已匯入"
            try? await Task.sleep(nanoseconds: 600_000_000)
            dismiss()
        }
    }

    private func importManualCookie() {
        guard !cookieBusy else { return }
        let raw = cookieInput
        cookieBusy = true
        message = "正在校驗 Cookie…"
        let err = api.importRaw(raw)
        cookieBusy = false
        if let err {
            message = "登入失敗：\(err)"
        } else {
            cookieInput = ""
            message = "登入成功：已匯入 YouTube 登入 Cookie"
            app.statusMessage = "YouTube Music 登入 Cookie 已匯入"
            dismiss()
        }
    }
}
