# 修正說明（背景專輯 / 歌詞 / 版權換源）

把這包 zip 解壓後全選覆蓋上傳到 GitHub repo（sky1483140308/NeriPlayer-iOS），
push 到 main 後 Actions 會自動編譯未簽名 IPA，再用 AltStore 安裝。

## 1. 背景播放不顯示專輯（鎖定畫面 / 控制中心）

根因：全專案沒有 `import MediaPlayer`，沒有寫 `MPNowPlayingInfoCenter` /
`MPRemoteCommandCenter`。背景能播（Info.plist 已有 `UIBackgroundModes: audio`），
但系統不知道正在播什麼，所以不顯示封面、歌名，也無法用耳機/控制中心控制。

修正：
- 新增 `NeriPlayer/Core/Playback/NowPlayingController.swift`
  - `MPNowPlayingInfoCenter`：歌名 / 歌手 / 專輯 / 封面（`MPMediaItemArtwork`，
    從 track 封面 URL 非同步下載，http/`//` 自動轉 https，B 站封面帶 Referer）
    / 總時長 / 已播時間 / 播放速率；切歌、播放、暫停、seek、封面下載完成、
    實際時長確定（readyToPlay）時即時更新。
  - `MPRemoteCommandCenter`：播放 / 暫停 / 切換 / 上一首 / 下一首 / 拖動進度，
    佇列只有一首時自動停用上下首；不支援的快進快退明確停用。
- `AppCoordinator`：遠端控制回呼接回既有 `togglePlay` / `skipNext` /
  `skipPrevious` / `seek`，一起聽同步訊息照常送出，不繞過房主/聽眾規則；
  播放、暫停、seek、切歌、遠端狀態套用、房間關閉時同步刷新鎖定畫面。

## 2. 沒有歌詞

根因（多個疊加）：
- `loadLyrics` 只載網易雲：B 站 / YouTube / 本地曲目一律直接空白。
- 網易雲歌詞 API 沒帶 `yv=-1`，逐字 YRC 永遠不回傳。
- YRC 解析格式寫錯：假設行首 `[t:ms]`、字在括號內 `(字,offset,duration)`；
  真實格式是 `[startMs,duration](start,dur,flag)字`，每一行都被濾掉，解析出 0 行。
- LRC 時間小數一律 ×10：網易雲常見 `[00:28.950]`（毫秒）被算成 +9.5 秒，
  整首時間軸延後、高亮對不上。
- 歌詞接口失敗直接吞掉錯誤、無備援接口；載入中與「真的沒歌詞」畫面無區別。

修正：
- `LyricParser`：YRC 按真實格式解析；LRC 小數按位數換算（2 位 ×10、3 位 ×1）；
  一行多個時間標籤也支援。
- `NeteaseAPI.lyrics`：補 `yv=-1&kv=-1`；舊接口回空時改打 `/api/song/lyric/v1` 備援。
- `AppCoordinator.loadLyrics`：全來源載入——網易雲抓原曲歌詞（自動換源到
  B 站音源時身份仍是網易雲，歌詞照常）、B 站接 CC 字幕、本地讀內嵌歌詞
  （USLT / ©lyr，LRC 格式按時間軸、純文字整段顯示）、YouTube 顯示「暫無歌詞」；
  加切歌競態保護與 `lyricsLoading` 狀態。
- `BilibiliAPI.subtitleLyrics`：`/x/player/v2` 取 CC 字幕（優先中文）當歌詞。
- `LocalLibrary.embeddedLyrics`：讀本地檔案內嵌歌詞 metadata。
- `PlayerView`：載入中顯示「載入歌詞中…」；封面頁新增「已换源」標示
  （MiniPlayer 原本已有）。

## 3. 版權 / 地區限制在台灣聽不到

根因：自動換源（AutoSourceSwitch / resolveAlternateSource）本身完整，
但觸發條件只涵蓋「試聽片段」與「明確無版權（.noPermission）」。
台灣版權限制常見回傳是空 URL，被分類為 `.noPlayUrl` 後直接跳過換源，
整首播不了；需要登入（.requiresLogin）也不觸發換源。

修正：
- `AppCoordinator.resolveNeteaseOnce`：空 URL（.noPlayUrl）與需要登入
  也觸發換源（本地曲庫 → 共享音源 → B 站自動匹配，順序不變）。
- 換源成功沿用既有標示（狀態訊息 + MiniPlayer 徽標），播放頁新增
  「已换源：B站音源」標籤；換源也失敗時錯誤訊息明說已嘗試換源，不無聲失敗。
- 未做任何繞過 DRM / 付費牆的手段，只是換到另一個公開來源播放同一首歌。

## 改動檔案

- 新增：`NeriPlayer/Core/Playback/NowPlayingController.swift`（XcodeGen
  `sources: NeriPlayer` 會自動包含，不需改 project.yml）
- 修改：`AppCoordinator.swift`、`LyricParser.swift`、`NeteaseAPI.swift`、
  `BilibiliAPI.swift`、`LocalLibrary.swift`、`PlayerView.swift`
- Info.plist 已有背景 audio 宣告，未修改。

## 誠實註明

修正環境無 Xcode，未經編譯驗證；已逐檔檢查 API 用法（iOS 16 目標）與括號平衡。
第一次 Actions 編譯若有錯誤，把 log 貼回來即可修正。

## 4. 新增：連結 Spotify（不影響一起聽，一起聽也能聽 Spotify 的歌）

新增檔案：
- `NeriPlayer/Core/Spotify/SpotifyAPI.swift`：OAuth 2.0 PKCE 登入
  （ASWebAuthenticationSession，Redirect URI `neriplayer://spotify-callback`）、
  Client ID 存 UserDefaults、access/refresh token 存 Keychain 並自動 refresh、
  搜尋 / 我的歌單 / 歌單曲目 / 收藏歌曲 / 帳號資訊（/v1/me）、
  Web API Player 控制（播放/暫停/恢復/下一首/上一首/裝置/目前狀態）。
- `NeriPlayer/Features/SpotifyView.swift`：探索頁 Spotify 來源
  （搜尋/歌單/收藏分段、歌單曲目頁、「正在 Spotify 播放」遠端控制列、
  未登入連結面板）。

修改檔案：
- `Models.swift`：`SourceRegistry.spotifyId`、`Track.spotify(...)` 工廠
  （歌名/歌手/專輯/封面/時長欄位完整）。
- `AppCoordinator.swift`：Spotify 播放/換源邏輯（見下）；本機播放開始時
  暫停 Spotify 遠端、控制 Spotify 時暫停本機，避免雙重聲音。
- `SearchView.swift`：音源切換加 Spotify。`SettingsView.swift`：Spotify 帳號區
  （填 Client ID、登入/登出、顯示帳號與 Premium 狀態）。
  `ContentView.swift`：啟動時刷新 Spotify 帳號/播放狀態。
  `MiniPlayer.swift`：Spotify 試聽徽標。
- `Info.plist`：加 URL scheme `neriplayer`（OAuth 回呼）與
  `LSApplicationQueriesSchemes: spotify`。

播放限制（官方規定，不做違規串流）：Web API 不能把完整歌曲串流給
第三方 App。「在 Spotify 播放」是控制使用者自己的 Spotify 裝置
（需 Premium + 可用裝置，完整歌曲由 Spotify App 播）；無 Premium/無裝置
時顯示清楚提示並提供「在 Spotify 開啟」與「換源播放」。30 秒 preview
僅在 API 有回傳時作明確標示的試聽備援。

一起聽如何處理 Spotify 歌曲（重要）：
- 不改動 LTW 協定、房間與既有同步路徑（sendSetTrack 等照舊）。
- 房間內點 Spotify 歌曲（含歌單「全部換源播放」）一律走換源播放：
  歌名+歌手匹配網易雲（優先）/ B站，佇列與同步的是換源後曲目
  （channelId 為 netease/bilibili，歌名/歌手/專輯/封面/時長完整，
  封面用 Spotify 的），其他成員（含安卓/桌面端）收到後用既有解析/
  自動換源路徑即可播放，歌詞抓網易雲原曲。
- 不直接把 spotify channel 曲目同步進房間（成員播不了完整版）；
  `playTrack` 在房間內收到 Spotify 曲目會自動轉換源同步；
  當前曲目是 Spotify 試聽時建房會提示先換源播放。
- 不在房間時才提供 Web API 控制自己 Spotify 的播放選項。

使用者設定步驟：
1. 到 https://developer.spotify.com/dashboard 建立 App。
2. Redirect URI 填 `neriplayer://spotify-callback`（原樣）。
3. 把 Client ID 貼到 App 設定頁「Spotify 账号」儲存，再登入。
4. 控制播放需 Premium，並先在手機/電腦打開 Spotify App 隨意播一首歌。

誠實註明：環境無 Xcode，未經編譯驗證；已逐檔檢查 iOS 16 API 用法與括號平衡。
第一次 Actions 編譯若有錯誤，把 log 貼回來即可修正。

## 5. 背景專輯與歌詞（再次確認，完整保留）

- **背景播放顯示專輯**：鎖定畫面 / 控制中心顯示封面 + 歌名 + 歌手 +
  專輯 + 總時長/已播進度，耳機/控制中心可播放、暫停、切歌、拖進度
  （NowPlayingController，Spotify 改動未觸碰）。Spotify 換源播放時
  封面用 Spotify 封面、資訊照常顯示；只有「在 Spotify 播放」控制
  Spotify App 時，鎖定畫面改由 Spotify App 提供。
- **歌詞**：App 內播放頁歌詞正常顯示——網易雲 LRC/YRC（含翻譯）、
  B站 CC 字幕、本地內嵌歌詞；Spotify 換源播放抓網易雲原曲歌詞，
  Spotify 試聽也會匹配網易雲歌詞。載入中與無歌詞有不同提示。
- Upstream 核對結果見 `UPSTREAM-CHECK.md`：核心功能與
  cwuom/NeriPlayer 對齊；Spotify 為 iOS 版新增（upstream 無此來源），
  設計沿用 upstream 換源概念；已知落差（逐字高亮、Subsonic/同步等）
  已記錄，未擴大範圍。

## 6. 通話時降低音量（新增）

- 講電話期間音樂自動降到使用者音量的約 20%，通話結束恢復原音量；
  用 CallKit `CXCallObserver` 偵測通話開始/結束，配合
  `AVAudioSession.interruptionNotification`（Siri/鬧鐘等中斷）與
  `secondaryAudioShouldBeSilencedHint`。
- 使用者音量與實際輸出音量分開：降音量只乘倍率，不覆蓋使用者設定；
  音量變化有平滑 ramp，切歌/手動調音量都以有效音量為準。
- 系統中斷把播放器暫停時，結束且 `shouldResume`（或通話結束）且原本
  在播，會自動恢復本機播放。
- 純本機行為：不觸發一起聽暫停/播放同步，房間其他成員不受影響。
- 設定頁新增「通話」區開關「通話時降低音量」，預設開啟
  （UserDefaults `duck_on_call_enabled`）。
- 說明：`.duckOthers` 是讓其他 App 降音量，不適用於本 App 被電話
  中斷的情況，故採 CXCallObserver + 中斷通知實作。
- 誠實註明：環境無 Xcode，未經編譯驗證；已檢查 iOS 16 API 與括號平衡。

## 7. 播放鏈接核驗（2026-12-21）

實際打公開 API 核驗整條播放鏈（搜尋 → 取得播放 URL → 串流 Range 請求）：

- **網易雲**：`cloudsearch/pc` 搜尋正常（200、30 首）；`enhance/player/url/v1`
  可播歌曲回傳 m4a URL，串流 Range 請求 206 正常；版權/地區受限歌曲回傳
  空 url + data code 404，程式正確分類為無版權並觸發 B 站自動換源。
- **Bilibili**：WBI 簽名（nav mixinKey）→ 搜尋 → pagelist → playurl
  （fnval=272）全通，DASH 音軌 3 條（audio/mp4、m4s）；串流帶
  Referer+UA 時 Range 請求 206，不帶 headers 回 403——AudioEngine 已正確
  注入 Referer/Origin/UA/Cookie 並宣告 MP4 MIME。
- **Spotify**：搜尋 limit 上限 10（2026-02 開發模式變更）已修；
  本次再修歌單曲目接口：`/playlists/{id}/tracks` 改名為
  `/playlists/{id}/items`（舊路徑回 403，即使用者看到的官方歌單 403
  部分原因），limit 由 100 降為 50（避免 400 Invalid limit），
  先打新接口、失敗退回舊接口，項目欄位相容 track/item。
  我的歌單（50）、收藏歌曲（50）limit 均在現行上限內。
- 未能在此驗證（需使用者帳號）：Spotify 登入後搜尋/歌單/遠端播放、
  網易雲 VIP 歌曲完整音源、B 站大會員音質。
