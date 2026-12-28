import SwiftUI
import UIKit
import CoreImage

/// B站帳號登入頁，對齊原版 BiliQrLoginActivity / BiliAuthViewModel：
/// - 掃描登入：passport-login/web/qrcode/generate → 輪詢 poll（86101 未掃 / 86090 已掃 / 86038 過期 / 0 成功）
/// - 貼上 Cookie：支援 JSON、`k=v; k2=v2` 完整 Cookie 頭，或僅 SESSDATA
/// - 登入後呼叫 nav 校驗並顯示暱稱 / UID / 頭像
struct BiliLoginView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var tab = 0

    // 掃描
    @State private var qrImage: UIImage?
    @State private var statusText = "正在準備QR Code…"
    @State private var qrError: String?
    @State private var qrExpired = false
    @State private var isLoadingQR = false
    @State private var pollTask: Task<Void, Never>?

    // Cookie
    @State private var cookieText = ""
    @State private var cookieError: String?
    @State private var cookieBusy = false

    private var auth: BilibiliAuth { app.bilibili.auth }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if auth.isLoggedIn && auth.hasSession {
                        loggedInCard
                    } else {
                        Picker("登入方式", selection: $tab) {
                            Text("掃描登入").tag(0)
                            Text("貼上 Cookie").tag(1)
                        }
                        .pickerStyle(.segmented)

                        if tab == 0 {
                            qrCard
                        } else {
                            cookieCard
                        }
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("嗶哩嗶哩帳號")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("關閉") { dismiss() }
                }
            }
            .onAppear {
                if !auth.isLoggedIn && tab == 0 && pollTask == nil {
                    startQRLogin()
                }
            }
            .onDisappear {
                pollTask?.cancel()
                pollTask = nil
            }
            .onChange(of: tab) { newTab in
                if newTab == 0 {
                    if !auth.isLoggedIn && (qrImage == nil || qrExpired) {
                        startQRLogin()
                    }
                } else {
                    pollTask?.cancel()
                    pollTask = nil
                    isLoadingQR = false
                }
            }
            .onChange(of: auth.isLoggedIn) { loggedIn in
                if !loggedIn && tab == 0 {
                    startQRLogin()
                }
            }
        }
        .swipeBackToDismiss()
    }

    // MARK: - Logged in

    private var loggedInCard: some View {
        VStack(spacing: 14) {
            AsyncImage(url: URL(string: auth.faceUrl ?? "")) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Circle()
                    .fill(Color.pink.opacity(0.15))
                    .overlay(Image(systemName: "person.fill").font(.title).foregroundStyle(.pink))
            }
            .frame(width: 80, height: 80)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Color.pink.opacity(0.35), lineWidth: 2))

            Text(auth.uname ?? "B站帳號")
                .font(.title3.weight(.semibold))
            if let mid = auth.mid {
                Text("UID \(mid)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                Text("已登入，B站音源請求會攜帶帳號 Cookie")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in
                        await auth.refreshProfile()
                        app.statusMessage = auth.isLoggedIn ? "帳號資訊已重新整理" : "Cookie 已失效，請重新登入"
                    }
                } label: {
                    Label("重新整理資訊", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)

                Button {
                    auth.logout()
                    app.statusMessage = "已退出 B站帳號"
                    cookieText = ""
                    qrImage = nil
                    qrExpired = false
                } label: {
                    Label("退出登入", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .buttonStyle(.bordered)
                .tint(.red)
            }

            Text("已儲存 \(auth.savedCookieCount) 個 Cookie 欄位（含 SESSDATA）。退出登入只清除本機儲存的 Cookie。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    // MARK: - QR login

    private var qrCard: some View {
        VStack(spacing: 14) {
            Text("使用手機「嗶哩嗶哩」App 掃一掃")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white)
                if let img = qrImage {
                    Image(uiImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(14)
                        .opacity(qrExpired ? 0.22 : 1)
                } else if isLoadingQR {
                    ProgressView()
                } else {
                    Image(systemName: "qrcode")
                        .font(.system(size: 52))
                        .foregroundStyle(.secondary)
                }
                if qrExpired {
                    Button {
                        startQRLogin()
                    } label: {
                        Label("重新整理QR Code", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 220, height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: Color.black.opacity(0.08), radius: 8, x: 0, y: 2)

            HStack(spacing: 6) {
                if isLoadingQR || (!qrExpired && qrError == nil && qrImage != nil) {
                    ProgressView().controlSize(.small)
                }
                Text(statusText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if let err = qrError {
                errorLabel(err)
            }

            Button {
                startQRLogin()
            } label: {
                Label("重新整理QR Code", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(isLoadingQR)

            Text("掃描由 B站官方 passport 介面完成，App 不接觸帳號密碼。登入後可獲得高音質音訊流與更穩定的解析；未登入也可以搜尋並播放大部分影片的音訊。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func startQRLogin() {
        pollTask?.cancel()
        qrImage = nil
        qrError = nil
        qrExpired = false
        isLoadingQR = true
        statusText = "正在獲取QR Code…"

        let client = BiliQRLoginClient()
        pollTask = Task { @MainActor in
            do {
                let session = try await client.generate()
                guard !Task.isCancelled else { return }
                qrImage = Self.makeQRImage(from: session.url)
                isLoadingQR = false
                statusText = "請用「嗶哩嗶哩」App 掃描登入"
                if qrImage == nil {
                    qrError = "QR Code生成失敗，請點選重新整理重試"
                    return
                }
                await pollQRLogin(client: client, key: session.key)
            } catch {
                isLoadingQR = false
                qrError = error.localizedDescription
                statusText = "獲取QR Code失敗"
            }
        }
    }

    private func pollQRLogin(client: BiliQRLoginClient, key: String) async {
        let deadline = Date().addingTimeInterval(180)
        var networkFailures = 0

        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }

            do {
                let state = try await client.poll(key: key)
                networkFailures = 0
                switch state {
                case .waitingScan:
                    statusText = "等待掃描…"
                case .scanned:
                    statusText = "已掃描，請在手機上確認登入"
                case .expired:
                    statusText = "QR Code已過期，請點選重新整理"
                    qrExpired = true
                    return
                case .success(let cookies):
                    statusText = "登入成功，正在校驗帳號…"
                    let err = await auth.applyLoginCookies(cookies)
                    if let err {
                        qrError = err
                        statusText = "登入校驗失敗"
                    } else {
                        qrExpired = false
                        app.statusMessage = "B站登入成功：\(auth.uname ?? "B站帳號")"
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        dismiss()
                    }
                    return
                case .failed(let message):
                    qrError = message
                    statusText = "登入失敗"
                    qrExpired = true
                    return
                }
            } catch {
                networkFailures += 1
                if networkFailures >= 4 {
                    qrError = "網路異常：\(error.localizedDescription)"
                    statusText = "輪詢失敗，請重新整理QR Code"
                    qrExpired = true
                    return
                }
                statusText = "網路波動，正在重試…"
            }
        }

        if !Task.isCancelled, !qrExpired, qrError == nil, !auth.isLoggedIn {
            statusText = "QR Code已超時，請點選重新整理"
            qrExpired = true
        }
    }

    private static func makeQRImage(from string: String) -> UIImage? {
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Cookie login

    private var cookieCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("在瀏覽器登入 bilibili.com，從開發者工具複製任意請求的 Cookie 請求頭（需包含 SESSDATA），或直接貼上 SESSDATA 的值。也支援貼上 JSON。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ZStack(alignment: .topLeading) {
                if cookieText.isEmpty {
                    Text("SESSDATA=...; bili_jct=...; DedeUserID=...")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $cookieText)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(height: 120)
                    .scrollContentBackground(.hidden)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .padding(4)
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))

            if let err = cookieError {
                errorLabel(err)
            }

            Button {
                importCookie()
            } label: {
                HStack(spacing: 8) {
                    if cookieBusy { ProgressView().controlSize(.small).tint(.white) }
                    Text(cookieBusy ? "正在校驗 Cookie…" : "匯入並登入")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.pink)
            .disabled(cookieBusy || cookieText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            HStack(spacing: 10) {
                Button {
                    if let s = UIPasteboard.general.string, !s.isEmpty {
                        cookieText = s
                        cookieError = nil
                    }
                } label: {
                    Label("從剪貼簿貼上", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)

                if !cookieText.isEmpty {
                    Button {
                        cookieText = ""
                        cookieError = nil
                    } label: {
                        Label("清空", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private func importCookie() {
        guard !cookieBusy else { return }
        let raw = cookieText
        cookieBusy = true
        cookieError = nil
        Task { @MainActor in
            defer { cookieBusy = false }
            if let err = auth.importRaw(raw) {
                cookieError = err
                return
            }
            await auth.ensureFingerprintCookies()
            await auth.refreshProfile()
            if auth.isLoggedIn {
                cookieText = ""
                app.statusMessage = "B站登入成功：\(auth.uname ?? "B站帳號")"
                dismiss()
            } else {
                auth.logout()
                cookieError = "Cookie 校驗失敗：SESSDATA 可能已過期，或缺少 bili_jct 等欄位"
            }
        }
    }

    private func errorLabel(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}
