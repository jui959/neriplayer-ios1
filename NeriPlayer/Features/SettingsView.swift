import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var app: AppCoordinator
    @EnvironmentObject var theme: ThemeStore
    @State private var cookieInput = ""
    @State private var nickname = UserDefaults.standard.string(forKey: "ltw_nickname") ?? ""
    @State private var eqEnabled = false
    @State private var showLogin = false
    @State private var showBiliLogin = false
    @State private var showYouTubeLogin = false
    @State private var spotifyClientIdInput = ""
    @State private var spotifyBusy = false

    var body: some View {
        NavigationStack {
            Form {
                // MARK: 主題色
                Section("主題色") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(ThemeStore.presets) { preset in
                                Button {
                                    theme.select(preset)
                                } label: {
                                    ZStack {
                                        Circle()
                                            .fill(preset.color)
                                            .frame(width: 40, height: 40)
                                        if theme.hex == preset.hex {
                                            Image(systemName: "checkmark")
                                                .font(.body.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    .overlay(
                                        Circle().strokeBorder(
                                            theme.hex == preset.hex
                                                ? Color.primary.opacity(0.55)
                                                : Color.secondary.opacity(0.25),
                                            lineWidth: theme.hex == preset.hex ? 2.5 : 1)
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("主題色 \(preset.name)")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    ColorPicker(
                        "自訂顏色",
                        selection: Binding(
                            get: { theme.color },
                            set: { theme.setColor($0) }
                        ),
                        supportsOpacity: false
                    )
                    HStack {
                        Text("目前顏色")
                        Spacer()
                        Circle()
                            .fill(theme.color)
                            .frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1))
                        Text("#\(theme.hex)")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if !theme.isDefault {
                        Button("恢復預設主題色") {
                            theme.resetToDefault()
                        }
                    }
                    Text("主題色會套用到按鈕、頁籤選中色、播放頁膠囊與歌詞高亮，選擇後立即生效並自動儲存。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: 音源
                Section("音源") {
                    Picker("當前音源", selection: Binding(
                        get: { app.activeSource },
                        set: { app.activeSource = $0 }
                    )) {
                        Text("網易雲音樂").tag(SourceRegistry.neteaseId)
                        Text("嗶哩嗶哩").tag(SourceRegistry.bilibiliId)
                        Text("YouTube Music").tag(SourceRegistry.youtubeMusicId)
                        Text("Spotify").tag(SourceRegistry.spotifyId)
                        Text("本地音樂").tag(SourceRegistry.localId)
                    }
                    Text("對齊音理音理：已接入網易雲、嗶哩嗶哩、YouTube Music 與本地音樂。網易雲為線上主音源（登入 / 每日推薦 / 私人漫遊 / 雷達歌單 / 歌單 / 排行榜 / 分類歌單 / 逐字歌詞）；B站與 YouTube Music 在「探索」頁切換到對應音源即可搜尋並播放音訊流（均支援網頁登入 / 貼上 Cookie 登入）；本地音樂用「音樂庫」匯入。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: 自動換源
                Section("多源備援") {
                    Toggle(isOn: Binding(
                        get: { app.autoBiliSourceEnabled },
                        set: { app.autoBiliSourceEnabled = $0 }
                    )) {
                        Label("網易雲無完整音源時自動切換 B 站音源", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Toggle(isOn: Binding(
                        get: { app.autoLocalSourceEnabled },
                        set: { app.autoLocalSourceEnabled = $0 }
                    )) {
                        Label("網易雲無法播放時優先匹配本地曲庫", systemImage: "internaldrive")
                    }
                    Text("對齊安卓原版的多源備援策略：① 先從所選音質逐級降級（最高 → 標準）嘗試，僅試聽片段也繼續降級找完整版；② 仍無完整音源（無版權 / 會員 / 僅試聽）時，先匹配本地曲庫（時長相差 ≤ 8 秒且歌名/歌手一致），再自動到 B 站按「歌名 歌手 / 歌手 歌名 / 歌名 + 無損」搜尋，按標題命中 55 分、歌手命中 25 分、時長接近 30/22/12 分打分（總分 ≥ 70 才採用），並自動選擇最匹配的分 P；主候選外最多再快取 2 個備用流。③ 佇列裡的歌曲保持網易雲身份不變，歌詞/封面/一起聽身份不受影響，僅音訊來自替代源，播放欄顯示「B站音源 / 本地音源」標記。④ B站音訊流（bilivideo.com / bilivideo.cn / mountaintoys.cn / upos akamai）會按原版注入 Referer + 瀏覽器 UA（登入後含 Cookie）並宣告 MP4 MIME，避免 CDN 403；多個 CDN 候選地址按 upos → bilivideo → mountaintoys 排序依次備援。⑤ 網路等瞬時失敗按 250ms×n 退避最多重試 5 次；播放中斷會先用備用流或重新解析地址從未播完的位置續播；徹底無法播放時自動下一首，連續失敗 10 次才停止。⑥ 換源提速：首選音質只請求一次（無版權時其餘音質併發降級）；3 組 B 站查詢併發搜尋；候選最多 3 路併發解析並用明文 pagelist 快路徑替代 wbi/view；已解析候選與音訊流短時快取複用；啟動時預熱 wbi mixinKey 與裝置指紋。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: 愛心跨來源同步
                Section("愛心同步") {
                    Toggle(isOn: Binding(
                        get: { app.crossSourceLikeSyncEnabled },
                        set: { app.crossSourceLikeSyncEnabled = $0 }
                    )) {
                        Label("愛心跨來源同步", systemImage: "heart.fill")
                    }
                    Text("開啟時按愛心除了原來源帳號，也會自動以歌名+歌手匹配同一首歌，同步到另一個已連結帳號：播網易雲版也會加入 Spotify「已按讚的歌曲」，播 Spotify 版也會加入網易雲「我喜歡的音樂」；B站/YouTube/本地/Subsonic 歌曲兩個帳號都會匹配。匹配不到或信心不足不會亂加。關閉則只同步原來源帳號。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: 網易雲帳號
                Section("網易雲帳號") {
                    if app.netease.isLoggedIn {
                        HStack {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            VStack(alignment: .leading) {
                                Text(app.netease.nickname ?? "已登入").font(.body)
                                if let uid = app.netease.uid {
                                    Text("UID \(uid)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("退出登入", role: .destructive) {
                            app.netease.clearCookie()
                            NeteaseWebCookieReader.clearWebLoginData()
                            app.statusMessage = "已退出網易雲"
                        }
                    } else {
                        Button {
                            showLogin = true
                        } label: {
                            Label("登入網易雲（掃描 / 網頁登入）", systemImage: "person.circle")
                        }
                        DisclosureGroup("高階：手動貼上 Cookie") {
                            SecureField("貼上完整 Cookie 或 MUSIC_U", text: $cookieInput)
                                .autocapitalization(.none)
                            Button("儲存 Cookie") {
                                let input = cookieInput
                                cookieInput = ""
                                Task {
                                    let ok = await app.netease.loginWithCookie(input)
                                    app.statusMessage = ok ? "登入成功：\(app.netease.nickname ?? "網易雲帳號")" : "登入失敗：Cookie 無效或已過期"
                                }
                            }
                            Text("在瀏覽器登入 music.163.com，從開發者工具複製完整 Cookie 或 MUSIC_U。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                // MARK: 嗶哩嗶哩帳號
                Section("嗶哩嗶哩帳號（B站音源）") {
                    if app.bilibili.auth.isLoggedIn {
                        Button {
                            showBiliLogin = true
                        } label: {
                            HStack(spacing: 10) {
                                AsyncImage(url: URL(string: app.bilibili.auth.faceUrl ?? "")) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Circle().fill(Color.pink.opacity(0.15))
                                }
                                .frame(width: 40, height: 40)
                                .clipShape(Circle())
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.bilibili.auth.uname ?? "B站帳號")
                                        .foregroundStyle(.primary)
                                    if let mid = app.bilibili.auth.mid {
                                        Text("UID \(mid)").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                        }
                    } else {
                        Button {
                            showBiliLogin = true
                        } label: {
                            Label("登入嗶哩嗶哩（掃描 / 貼上 Cookie）", systemImage: "person.crop.circle.badge.plus")
                        }
                    }
                    Text("B站音源未登入也能搜尋並播放大部分影片音訊；登入後可獲得更高音質與更穩定的解析。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: YouTube Music 帳號
                Section("YouTube Music 帳號（YouTube 音源）") {
                    if app.youtube.isLoggedIn {
                        Button {
                            showYouTubeLogin = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "play.rectangle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.red)
                                    .frame(width: 36, height: 36)
                                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("已登入 YouTube Music").foregroundStyle(.primary)
                                    Text("已儲存 \(app.youtube.savedCookieCount) 個 Cookie 欄位")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                        }
                    } else {
                        Button {
                            showYouTubeLogin = true
                        } label: {
                            Label("登入 YouTube Music（網頁 / 貼上 Cookie）", systemImage: "play.rectangle")
                        }
                    }
                    Text("遊客可搜尋並嘗試播放公開內容；若播放時提示「需要登入 / 人機驗證」，請登入 YouTube 帳號（匯入包含 SAPISID / __Secure-3PSID 的 Cookie）。InnerTube 請求會自動攜帶 Cookie、SAPISIDHASH 授權頭與 visitorData，並依次嘗試 iOS / Android VR / Web Remix 等多客戶端獲取音訊流（優先 m4a/AAC）。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: Spotify 帳號
                Section("Spotify 帳號") {
                    if app.spotify.isConnected {
                        HStack(spacing: 10) {
                            AsyncImage(url: URL(string: app.spotify.profile?.avatarUrl ?? "")) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Circle().fill(Color.green.opacity(0.15))
                            }
                            .frame(width: 40, height: 40)
                            .clipShape(Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.spotify.profile?.displayName ?? "已連結 Spotify")
                                // Spotify 新版介面不再回傳帳號等級（product），
                                // 未知時不誤標免費，控制播放以實際回應為準。
                                Text(app.spotify.profile?.isPremium == true
                                     ? "Premium（可控制 Spotify 播放）"
                                     : (app.spotify.profile?.isKnownFree == true
                                        ? "免費帳號（控制播放需 Premium，可用換源播放）"
                                        : "已連結（控制播放需 Premium，以 Spotify 回應為準）"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        if app.spotify.hasCompleteModifyScopes {
                            Label("授權完整：愛心可同步到 Spotify 已按讚的歌曲，歌單可同步收藏",
                                  systemImage: "checkmark.seal.fill")
                                .font(.caption).foregroundStyle(.green)
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("許可權不足，請登出後重新登入授權",
                                      systemImage: "exclamationmark.triangle.fill")
                                    .font(.subheadline.bold()).foregroundStyle(.orange)
                                Text(app.spotify.grantedScopes.isEmpty
                                     ? "目前是舊版登入授權，無法確認收藏同步許可權；按愛心可能只存本機、進不了 Spotify 已按讚的歌曲。重新授權後即可同步（Client ID 會保留）。"
                                     : "缺少許可權：\(app.spotify.missingModifyScopes.joined(separator: ", "))。按愛心／收藏歌單可能只存本機、同步不到 Spotify。重新授權後即可同步（Client ID 會保留）。")
                                    .font(.caption).foregroundStyle(.secondary)
                                Button {
                                    spotifyBusy = true
                                    Task {
                                        do {
                                            try await app.spotify.reauthorize()
                                            app.statusMessage = app.spotify.hasCompleteModifyScopes
                                                ? "Spotify 重新授權完成，愛心可同步到已按讚的歌曲"
                                                : "Spotify 已重新登入，但許可權仍不完整，請再試一次重新授權"
                                        } catch {
                                            app.statusMessage = "Spotify 重新授權失敗：\(error.localizedDescription)"
                                        }
                                        spotifyBusy = false
                                    }
                                } label: {
                                    if spotifyBusy {
                                        ProgressView()
                                    } else {
                                        Label("一鍵重新授權 Spotify", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                }
                                .disabled(spotifyBusy)
                            }
                        }
                        Button {
                            app.resyncLikedToSpotify()
                        } label: {
                            if app.isResyncingLikedToSpotify {
                                HStack {
                                    ProgressView()
                                    Text("同步本地最愛到 Spotify 中…")
                                }
                            } else {
                                Label("重新同步本地最愛到 Spotify（\(app.likedTracks.count) 首）",
                                      systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .disabled(app.isResyncingLikedToSpotify || app.likedTracks.isEmpty)
                        Text("之前按過愛心、但當時只存本機沒進 Spotify 的歌，用這個補同步；不要再按一次愛心，那會取消收藏。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("登出 Spotify", role: .destructive) {
                            app.spotify.disconnect()
                            app.statusMessage = "已登出 Spotify"
                        }
                    } else {
                        TextField("Spotify Client ID", text: $spotifyClientIdInput)
                            .textInputAutocapitalization(.none)
                            .autocorrectionDisabled()
                        Button("儲存 Client ID") {
                            app.spotify.clientId = spotifyClientIdInput
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            spotifyClientIdInput = ""
                            app.statusMessage = "已儲存 Spotify Client ID"
                        }
                        .disabled(spotifyClientIdInput
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if app.spotify.hasClientId {
                            Button {
                                spotifyBusy = true
                                Task {
                                    do {
                                        try await app.spotify.connect()
                                        app.statusMessage = "已連結 Spotify：\(app.spotify.profile?.displayName ?? "")"
                                    } catch {
                                        app.statusMessage = error.localizedDescription
                                    }
                                    spotifyBusy = false
                                }
                            } label: {
                                if spotifyBusy {
                                    ProgressView()
                                } else {
                                    Label("登入 Spotify", systemImage: "person.crop.circle.badge.plus")
                                }
                            }
                            .disabled(spotifyBusy)
                        }
                    }
                    Text("設定步驟：到 developer.spotify.com/dashboard 建立 App，Redirect URI 填 \(SpotifyAPI.redirectURI)，把 Client ID 貼到上方儲存後登入。Client ID 存本機 UserDefaults，登入 token 存 Keychain。官方限制：完整歌曲不能在本 App 內串流——「在 Spotify 播放」是控制你自己的 Spotify（需 Premium + 先開啟 Spotify App）；想在本 App 內聽請用「換源播放」（網易雲/B站找同一首），一起聽房間內也會自動走換源同步給成員。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: 音質（最高、不壓縮優先）
                Section("播放音質") {
                    Picker("網易雲音質", selection: Binding(
                        get: { app.netease.quality },
                        set: { app.netease.quality = $0 }
                    )) {
                        ForEach(StreamQuality.allCases) { q in
                            Text("\(q.label) · \(q.detail)").tag(q)
                        }
                    }
                    Toggle(isOn: Binding(
                        get: { app.bilibili.allowMultichannelAudio },
                        set: { app.bilibili.allowMultichannelAudio = $0 }
                    )) {
                        Label("允許多聲道音軌（B站）", systemImage: "hifispeaker.2.fill")
                    }
                    if let quality = app.activeQualityLabel, !quality.isEmpty {
                        HStack {
                            Text("當前實際音質").foregroundStyle(.secondary)
                            Spacer()
                            Text(quality).font(.caption).foregroundStyle(.secondary)
                        }
                        if let reason = app.activeQualityDowngradeReason, !reason.isEmpty {
                            Text(reason).font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Text("預設最高音質、不壓縮優先：網易雲預設超清母帶（無損以上要求 FLAC 編碼），會員/地區不足時自動降級到可用最高檔並在播放頁標示；B站選最高位元速率立體聲音軌（Hi-Res FLAC 立體聲可直接選），YouTube 選最高位元速率原聲軌，離線下載同走最高音質鏈。多聲道音軌（Dolby 全景聲）下混到立體聲可能壓掉人聲，預設不選，開啟上方開關才允許。音質是本機偏好，一起聽房內也用本機最高音質解析，不同步給其他成員。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: 一起聽身份
                Section("一起聽身份") {
                    TextField("暱稱（1-24 字，中文/字母/數字）", text: $nickname)
                        .onChange(of: nickname) { v in
                            UserDefaults.standard.set(v, forKey: "ltw_nickname")
                            try? app.ltw.updateNickname(v)
                        }
                    Text("暱稱僅支援中文/字母/數字，最多 24 位；建房或入房時生效。留空或無效時會自動回退到上一個有效暱稱。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Text("一起聽伺服器").foregroundStyle(.secondary)
                        Spacer()
                        Text(app.ltw.serverDisplayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                // MARK: 通話降音量
                Section("通話") {
                    Toggle(isOn: Binding(
                        get: { app.engine.duckOnCallEnabled },
                        set: { app.engine.duckOnCallEnabled = $0 }
                    )) {
                        Label("通話時降低音量", systemImage: "phone.fill")
                    }
                    Text("講電話（或 Siri、鬧鐘等中斷）期間自動把音樂降到約 20% 音量，結束後恢復原本音量並自動續播。純本機行為，不會影響一起聽房間其他成員。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: 音訊輸出 / DLNA / Subsonic / 同步（獨立檔案，見各 View）
                AudioOutputSettingsSection()
                DLNASettingsSection()
                SubsonicSettingsSection()
                LibrarySyncSettingsSection()

                // MARK: 音效
                Section("音效 / 10 段均衡器") {
                    Toggle("啟用均衡器", isOn: $eqEnabled)
                        .onChange(of: eqEnabled) { v in app.engine.setEQEnabled(v) }
                    if eqEnabled {
                        EQView(bands: Binding(
                            get: { app.engine.eqBands },
                            set: { app.engine.eqBands = $0 }
                        ))
                        Button("重置") { app.engine.resetEQ() }
                    }
                    Text("均衡器引數可調可存；音訊處理連結入需後續版本。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                // MARK: 關於
                Section("關於") {
                    Text("音理 iOS · 0.3.4").foregroundStyle(.secondary)
                    Text("手勢：播放頁下滑收起、封面雙擊播放/暫停；迷你播放欄左右滑切歌、上滑展開；彈窗/登入頁左邊緣右滑關閉；播放佇列等面板支援下滑關閉。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("已移除：懸浮窗歌詞 / 狀態列歌詞、卡拉 OK 人聲分離。iOS 無 USB DAC 獨佔模式（系統限制，見「音訊輸出」說明）；DLNA 投送、Subsonic 自建伺服器、GitHub/WebDAV 同步見上方各區塊。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("一起聽對接 NeriPlayer-LTW 官方協議，可與安卓端、桌面端互通。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
            .sheet(isPresented: $showLogin) {
                LoginView().environmentObject(app)
            }
            .sheet(isPresented: $showBiliLogin) {
                BiliLoginView().environmentObject(app)
            }
            .sheet(isPresented: $showYouTubeLogin) {
                YouTubeLoginView().environmentObject(app)
            }
        }
    }
}

struct EQView: View {
    @Binding var bands: [Float]
    private let labels = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]

    private func bandBinding(_ index: Int) -> Binding<Float> {
        Binding(get: { bands[index] }, set: { bands[index] = $0 })
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(0..<10, id: \.self) { i in
                    VStack {
                        Text(labels[i]).font(.caption2)
                        Slider(value: bandBinding(i), in: -12...12).frame(width: 90)
                    }
                }
            }
        }
    }
}
