import SwiftUI

// MARK: - GitHub / WebDAV 同步設定區塊（設定頁最小接線）

struct LibrarySyncSettingsSection: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject private var sync = LibrarySyncService.shared
    @State private var githubTokenInput = ""
    @State private var webdavPasswordInput = ""
    @State private var confirmUpload = false
    @State private var confirmDownload = false

    var body: some View {
        Section("同步（GitHub / WebDAV）") {
            Picker("同步方式", selection: $sync.backend) {
                ForEach(LibrarySyncService.Backend.allCases) { backend in
                    Text(backend.label).tag(backend)
                }
            }
            .pickerStyle(.segmented)

            if sync.backend == .github {
                TextField("GitHub owner（帳號或組織）", text: $sync.githubOwner)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Repo 名稱（建議私有 repo）", text: $sync.githubRepo)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("分支（預設 main）", text: $sync.githubBranch)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("檔案路徑", text: $sync.githubPath)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField(sync.hasGithubToken ? "GitHub token（已存 Keychain，輸入可更換）"
                                                : "GitHub token（需 Contents 讀寫許可權）",
                            text: $githubTokenInput)
                if !githubTokenInput.isEmpty {
                    Button("儲存 token 到 Keychain") {
                        sync.setGithubToken(githubTokenInput)
                        githubTokenInput = ""
                        app.statusMessage = "已儲存 GitHub token（Keychain）"
                    }
                }
            } else {
                TextField("WebDAV 檔案 URL（如 https://dav.example.com/neriplayer-sync.json）",
                          text: $sync.webdavURLString)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("WebDAV 帳號", text: $sync.webdavUsername)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField(sync.hasWebdavPassword ? "WebDAV 密碼（已存 Keychain，輸入可更換）"
                                                   : "WebDAV 密碼",
                            text: $webdavPasswordInput)
                if !webdavPasswordInput.isEmpty {
                    Button("儲存密碼到 Keychain") {
                        sync.setWebdavPassword(webdavPasswordInput)
                        webdavPasswordInput = ""
                        app.statusMessage = "已儲存 WebDAV 密碼（Keychain）"
                    }
                }
            }

            HStack {
                Button {
                    confirmUpload = true
                } label: {
                    Label("上傳覆蓋遠端", systemImage: "arrow.up.circle")
                }
                .disabled(!sync.isConfigured || sync.isBusy)
                Spacer()
                Button {
                    confirmDownload = true
                } label: {
                    Label("下載覆蓋本機", systemImage: "arrow.down.circle")
                }
                .disabled(!sync.isConfigured || sync.isBusy)
                if sync.isBusy { ProgressView() }
            }

            if let last = sync.lastSyncAt {
                Text("上次同步：\(last.formatted(date: .abbreviated, time: .shortened))（\(sync.lastSyncDirection ?? "")）")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("尚未同步過")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Text("同步內容：本地歌單、我喜歡、收藏歌單與部分設定（音源/音質/自動換源/通話降音量/暱稱/倍速），包成一份 JSON 存到你自己的 \(sync.backend.label)。不含任何帳號密碼、串流連結或本地檔案；token/密碼只存 Keychain。手動上傳/下載、整批覆蓋不自動合併，衝突以你按的按鈕為準。GitHub 建議用私有 repo 並給 token 最小許可權（Contents 讀寫）。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog("上傳覆蓋遠端同步檔案？",
                            isPresented: $confirmUpload, titleVisibility: .visible) {
            Button("上傳覆蓋", role: .destructive) { runUpload() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("遠端（\(sync.backend.label)）現有的同步檔案會被這臺裝置的歌單與設定取代。")
        }
        .confirmationDialog("下載覆蓋本機歌單與設定？",
                            isPresented: $confirmDownload, titleVisibility: .visible) {
            Button("下載覆蓋", role: .destructive) { runDownload() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("這臺裝置的本地歌單、我喜歡、收藏歌單與部分設定會被遠端（\(sync.backend.label)）檔案取代，此操作無法復原。")
        }
    }

    private func runUpload() {
        Task {
            do {
                app.statusMessage = try await sync.upload(app: app)
            } catch {
                app.statusMessage = error.localizedDescription
            }
        }
    }

    private func runDownload() {
        Task {
            do {
                app.statusMessage = try await sync.download(app: app)
            } catch {
                app.statusMessage = error.localizedDescription
            }
        }
    }
}
