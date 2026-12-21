import SwiftUI
import CoreImage

struct LoginView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0 // 0 掃描 / 1 網頁 / 2 Cookie
    @State private var message = ""

    // 掃描
    @State private var qrKey = ""
    @State private var qrImage: UIImage?
    @State private var qrStatus = "準備中…"
    @State private var qrTask: Task<Void, Never>?

    // 網頁登入
    @State private var webReload = 0
    @State private var webLoading = true
    @State private var webError: String?
    @State private var webVerifying = false
    @State private var webVerifiedCookie: String?

    // Cookie
    @State private var cookieInput = ""
    @State private var cookieBusy = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("登入方式", selection: $tab) {
                    Text("掃描登入").tag(0)
                    Text("網頁登入").tag(1)
                    Text("Cookie").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 10)
                .padding(.bottom, 6)

                Group {
                    switch tab {
                    case 0: qrTab
                    case 1: webTab
                    default: cookieTab
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(message.contains("失敗") ? Color.red : Color.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                }
            }
            .navigationTitle("登入網易雲")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
            .onDisappear { qrTask?.cancel() }
            .task {
                if tab == 0 { await prepareQR() }
            }
            .onChange(of: tab) { newTab in
                message = ""
                if newTab == 0 {
                    Task { await prepareQR() }
                } else {
                    qrTask?.cancel()
                }
            }
        }
        .swipeBackToDismiss()
    }

    // MARK: - 掃描登入
    private var qrTab: some View {
        VStack(spacing: 14) {
            Text("用手機網易雲音樂 App 掃描登入")
                .font(.headline)
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(.systemBackground))
                    .frame(width: 224, height: 224)
                    .shadow(color: Color.black.opacity(0.08), radius: 8, y: 2)
                if let img = qrImage {
                    Image(uiImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 196, height: 196)
                } else {
                    ProgressView()
                }
            }
            Text(qrStatus)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button("重新整理QR Code") {
                Task { await prepareQR() }
            }
            .buttonStyle(.bordered)
            Text("QR Code登入由網易雲官方介面提供；若提示風控受限，請改用「網頁登入」。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - 網頁登入
    private var webTab: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("在下方網易雲網頁裡用手機號驗證碼登入，成功後自動完成")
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
                NeteaseWebLoginView(
                    reloadToken: webReload,
                    onCookie: { cookie in
                        Task { await verifyWebCookie(cookie) }
                    },
                    isLoading: $webLoading,
                    loadError: $webError
                )
                .opacity(webError == nil ? 1 : 0)

                if webVerifying {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("檢測到登入資訊，正在校驗帳號…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else if webLoading {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("正在開啟網易雲登入頁…")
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
                    Task { await manualCheckWebCookie() }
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

    // MARK: - Cookie 貼上
    private var cookieTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("貼上網易雲 Cookie")
                .font(.headline)
            Text("可貼上完整 Cookie（如 `MUSIC_U=xxx; __csrf=xxx`），也可以只貼上 MUSIC_U 的值。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $cookieInput)
                    .font(.system(.footnote, design: .monospaced))
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .frame(minHeight: 120)
                    .padding(6)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                if cookieInput.isEmpty {
                    Text("MUSIC_U=...")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
            }
            Button {
                Task { await submitCookie() }
            } label: {
                HStack {
                    if cookieBusy { ProgressView().tint(.white) }
                    Text(cookieBusy ? "正在驗證帳號…" : "儲存並登入")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(cookieBusy || cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Text("獲取方式：電腦瀏覽器開啟 music.163.com 登入，在開發者工具 Network 中複製請求頭裡的 Cookie；或在「網頁登入」中用手機驗證碼登入。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding()
    }

    // MARK: - Actions
    private func prepareQR() async {
        qrTask?.cancel()
        qrStatus = "獲取QR Code…"
        qrImage = nil
        do {
            let key = try await app.netease.requestQRCodeKey()
            qrKey = key
            qrImage = generateQR(from: "https://music.163.com/login?codekey=\(key)")
            qrStatus = "請用網易雲音樂 App 掃描QR Code"
            startQRPolling(key: key)
        } catch {
            qrStatus = "獲取QR Code失敗：\(error.localizedDescription)"
        }
    }

    private func startQRPolling(key: String) {
        qrTask = Task {
            for _ in 0..<90 { // 最多約 3 分鐘
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                do {
                    let result = try await app.netease.checkQRCode(key: key)
                    if Task.isCancelled { return }
                    switch result {
                    case .waiting:
                        if qrStatus != "已掃描，請在手機上確認登入" {
                            qrStatus = "等待掃描 / 在手機上確認…"
                        }
                    case .success(let cookie, _, _):
                        qrStatus = "掃描成功，正在校驗帳號…"
                        let ok = await app.netease.loginWithCookie(cookie)
                        if ok {
                            qrStatus = "登入成功"
                            message = "已登入網易雲：\(app.netease.nickname ?? "帳號")"
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            dismiss()
                        } else {
                            qrStatus = "帳號校驗失敗，請重新整理QR Code重試"
                            message = "登入失敗：Cookie 校驗未透過"
                        }
                        return
                    case .expired:
                        qrStatus = "QR Code已過期，請點選「重新整理QR Code」"
                        return
                    case .failed(let msg):
                        qrStatus = msg
                        message = "登入失敗：\(msg)"
                        return
                    }
                } catch {
                    qrStatus = "輪詢失敗：\(error.localizedDescription)"
                }
            }
        }
    }

    private func verifyWebCookie(_ cookie: String) async {
        guard !webVerifying else { return }
        if webVerifiedCookie == cookie { return }
        webVerifying = true
        message = "檢測到登入資訊，正在驗證帳號…"
        let ok = await app.netease.loginWithCookie(cookie)
        webVerifying = false
        if ok {
            webVerifiedCookie = cookie
            message = "登入成功：\(app.netease.nickname ?? "網易雲帳號")"
            try? await Task.sleep(nanoseconds: 500_000_000)
            dismiss()
        } else {
            message = "登入失敗：網頁中的 Cookie 未能透過校驗，請重新登入"
        }
    }

    private func manualCheckWebCookie() async {
        if let cookie = await NeteaseWebCookieReader.readLoginCookie() {
            await verifyWebCookie(cookie)
        } else {
            message = "還沒有檢測到網易雲登入 Cookie，請先在下方網頁完成登入"
        }
    }

    private func submitCookie() async {
        let text = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        cookieBusy = true
        message = "正在驗證帳號…"
        let ok = await app.netease.loginWithCookie(text)
        cookieBusy = false
        if ok {
            message = "登入成功：\(app.netease.nickname ?? "網易雲帳號")"
            try? await Task.sleep(nanoseconds: 500_000_000)
            dismiss()
        } else {
            message = "登入失敗：Cookie 無效或已過期（需要包含有效的 MUSIC_U）"
        }
    }

    /// 用 Core Image 生成QR Code（零第三方依賴）
    private func generateQR(from string: String) -> UIImage? {
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ciImage = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        let context = CIContext()
        guard let cg = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
