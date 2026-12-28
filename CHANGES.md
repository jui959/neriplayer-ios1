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

## 8. 播放界面愛心「我喜歡的歌單」（新增）

- 播放界面（封面頁歌名下方、歌詞頁標題列）與迷你播放列新增愛心按鈕：
  已喜歡 = 實心紅色，未喜歡 = 空心；點按即時切換，附觸感與彈跳動畫，
  播放頁上方會顯示提示（已加入/已移除/同步失敗）。
- 本地收藏一定存：`likedTracks` 以 JSON 存 UserDefaults
  （`liked_tracks`），重開 App 還在；媒體庫新增「我喜歡的歌單」區，
  可播放全部/點播單首/愛心或左滑移除，Spotify 曲目播放時逐首換源。
- 來源同步（背景進行，失敗只提示、不影響本地收藏）：
  - 網易雲：weapi `/radio/like`（對齊 upstream `likeSong`：
    alg=itembased、trackId、like、time=3），同步到「我喜歡的音樂」；
    未登入時只存本機並提示。
  - Spotify：PUT/DELETE `/me/tracks` 同步到「已按讚的歌曲」。
    **新增 scope `user-library-modify`**：已連結的使用者需到設定頁
    登出 Spotify 後重新登入授權，同步才會成功（本地收藏不受影響）。
  - B站 / YouTube / 本地：只存本地收藏。
- 換源播放以原曲為準：Spotify 換源成網易雲/B站播放時，記錄原曲映射
  （`liked_origin_map` 持久化），愛心狀態、收藏內容與同步都算 Spotify
  原曲；網易雲自動換源到 B站音源時身份仍是網易雲，同步網易雲喜歡。
- 一起聽房間內點愛心只影響自己的收藏，不送任何同步訊息給房間。
- 誠實註明：環境無 Xcode，未經編譯驗證；已逐檔檢查 iOS 16 API
  用法與括號平衡。網易雲/Spotify 同步需使用者帳號實測。

## 9. 首頁歌單推薦擴充 + 收藏歌單（新增）

對照 upstream Android 首頁（繼續播放/每日推薦/私人漫游/雷達/推薦歌單/
熱門榜單/新歌速遞 iOS 版原已有）再補：

- 首頁新增「我喜歡的歌單」入口卡（愛心收藏數、點此播放全部）、
  「收藏歌單」橫向卡片區（有收藏時顯示，點開看曲目播放）、
  「我的歌單」橫向卡片區（網易雲登入後載入帳號歌單，
  `/api/user/playlist`）。推薦歌單改抓 30 個、顯示 20 個橫向卡片
  （封面+名稱+播放量，點進詳情播放）。
- 收藏歌單：網易雲歌單詳情/榜單詳情與 Spotify 歌單頁新增
  「收藏歌單」星標按鈕；收藏後出現在媒體庫「收藏歌單」列表與
  首頁收藏區，可取消收藏（星標/左滑）。本地持久化
  （UserDefaults `favorite_playlists`，跨來源 FavoritePlaylist 模型）。
- 同步（背景進行，失敗只提示、不影響本地收藏）：
  - 網易雲：weapi `/playlist/subscribe`（t=1 收藏、t=2 取消）。
  - Spotify：PUT/DELETE `/playlists/{id}/followers`。
    **新增 scope `playlist-modify-public` / `playlist-modify-private`**
    （連同第 8 節的 `user-library-modify`）：已連結使用者需登出
    Spotify 後重新登入授權，收藏同步才會成功。
- 推薦/收藏/點讚都是本機與個人帳號行為，不同步一起聽房間，
  不改動 LTW 協定。
- 誠實註明：環境無 Xcode，未經編譯驗證；已逐檔檢查 iOS 16 API
  用法與括號平衡。網易雲 subscribe / Spotify follow 需使用者帳號實測。

## 10. 對齊原版 UI/功能（歌手/專輯頁、搜尋歷史、睡眠定時、倍速、本地歌單）

盤點 upstream Android 主要界面對照 iOS 版：首頁（繼續播放/每日推薦/
私人漫游/雷達/推薦歌單/榜單/新歌）、探索搜尋、媒體庫、播放頁+歌詞+
佇列、歌單詳情、一起聽、本地音樂、三平台登入、音質、EQ 設定原已
具備；本次補齊缺口：

- 歌手詳情頁（網易雲）：頭像/簡介/熱門歌曲/專輯列表、播放全部、
  分頁載入更多；專輯詳情頁：封面/曲目/播放全部，歌手↔專輯互跳。
  入口：探索搜尋切「歌手/專輯」分類點結果。端點對齊 upstream：
  `/api/artist/head/info/get`、`/api/v1/artist/songs`、
  `/api/artist/albums/{id}`、`/api/album/{id}`（失敗退 weapi）。
- 搜尋歷史上限 20（去重、單條刪除、清空）；搜尋框空時顯示
  「熱門搜索」前 10（`/api/search/hot/detail`，抓不到不顯示假資料）。
- 睡眠定時（播放頁）：15/30/45/60 分鐘/播完本首停止，到時淡出
  後只暫停本機，不同步一起聽；顯示剩餘時間可取消。
- 播放倍速（播放頁）：0.5–2.0 六檔，偏好持久化，鎖定畫面 rate
  同步；一起聽房間內禁用固定 1.0×（避免位置漂移），離房恢復。
- 本地自建歌單：媒體庫「我的歌單」新建/改名/刪除/排序/播放全部，
  播放頁與各歌曲列長按「加入歌單/下一首播放/加入佇列」。
  UserDefaults JSON 持久化，個人行為不同步房間。

已知差距（原版有、iOS 未做，不假裝）：USB DAC 獨占、DLNA/UPnP 投送、
桌面歌詞懸浮窗、逐字卡拉 OK 高亮/TTML、Subsonic 自建伺服器、
GitHub/WebDAV 同步、離線下載管理、播放統計/聽歌報告、評論區、
網易雲雲盤、CarPlay、桌面小組件。環境無 Xcode，未編譯驗證，
推送後以 GitHub Actions 結果為準。

## 11. 已知差距全補（使用者要求「都要」）

- 離線下載管理：歌曲列長按下載（走既有音源鏈含換源，只下載
  有權播放的完整串流，試聽片段/一起聽共享連結/本地檔拒絕，
  不繞付費牆）；媒體庫「離線下載」列表（進度/取消/重試/刪除/
  儲存空間），已下載優先離線播放，本機 URL 不外洩到一起聽。
  App 被殺後進行中下載不續傳，已下載檔案保留。
- 評論區：播放頁頂部評論按鈕，網易雲熱門/最新分頁瀏覽
  （頭像/暱稱/點讚數/樓中樓預覽），換源以網易雲原曲為準，
  非網易雲顯示不支援。僅瀏覽，點讚/發評未做。
- 逐字卡拉 OK：YRC 逐字時間軸漸進上色（歌詞頁開關，預設開），
  TTML 解析（逐字/翻譯），無逐字資料退回整行高亮。
- CarPlay：CPListTemplate（現在播放/我喜歡/最近播放/我的歌單）。
  限制：實機需 Apple 核准的 carplay-audio entitlement＋付費帳號，
  免費簽名/AltStore 無法啟用；若簽名失敗移除
  NeriPlayer.entitlements 中該 key（檔內有註明），程式碼保留。
- 桌面小組件：WidgetKit extension（正在播放快照/我喜歡深連結，
  App Group group.com.neri.player）。限制：AltStore/免費簽名對
  extension 支援有限，可能被移除或 App Group 被重寫，屆時小組件
  顯示 placeholder，不影響主 App。
- 播放統計/聽歌報告：本地記錄播放次數與實際聆聽時長，媒體庫
  入口，今日/本週/總計、歌手/歌曲排行。Spotify 遠端播放不計。
- 網易雲雲盤：媒體庫入口，登入後容量/列表/分頁/搜尋/播放
  （/weapi/v1/cloud/get，備援明文接口）；上傳/刪除未做。
- Subsonic 自建伺服器：設定頁填伺服器/帳號/密碼（Keychain，
  token auth），專輯瀏覽/搜尋/播放，首頁入口卡。帶 auth 的 URL
  只在播放當下產生，不進佇列/收藏/同步/一起聽；房間內禁用。
  OGG/Opus 需伺服器轉碼；無歌詞。
- GitHub/WebDAV 同步：設定頁手動上傳/下載本地歌單/我喜歡/
  收藏歌單/設定 JSON，覆蓋前確認，憑證 Keychain。整批覆蓋
  不自動合併；建議私有 repo＋最小權限 token。
- DLNA/UPnP 投送：設定頁搜尋區網渲染器並投送當前歌曲，
  播放/暫停/停止/進度控制；一起聽房間內禁用。B站/YouTube
  串流因防盜鏈通常投送失敗，網易雲可能因時效中斷，本地檔/
  Spotify 不可投；投送播完不自動下一首。需允許區網權限。
- 音訊輸出（USB DAC 替代）：設定頁顯示輸出裝置/取樣率/聲道＋
  AVRoutePickerView 路由選擇。誠實註明：iOS 無 USB DAC 獨占
  模式，無法繞過系統混音器或強制 bit-perfect，與安卓獨占不同。
- 即時歌詞（懸浮窗替代）：Live Activity（Dynamic Island/鎖定
  畫面歌詞行）＋畫中畫歌詞（進背景播放中自動開啟）。iOS 不能
  做桌面懸浮窗，此為平台替代方案；Live Activity 依賴 widget
  extension 簽名成功。

以上皆未破壞一起聽/Spotify/愛心/收藏/通話降音量/背景專輯/
歌詞/換源；投送、Subsonic、同步、下載、統計皆個人行為，
不同步房間。環境無 Xcode，未編譯驗證，以 GitHub Actions 為準；
CarPlay/小組件/Live Activity/DLNA/Subsonic/雲盤/評論需實機實測。

## 12. Spotify 最愛同步體驗修正（權限狀態與明確提示）

- 登入/刷新 token 回應的 `scope` 欄位存入 UserDefaults
  （`spotify_granted_scopes`）；設定頁 Spotify 區塊顯示授權狀態：
  缺 `user-library-modify` 或 `playlist-modify-public/private`
  （含舊版登入授權範圍未知）時明顯提示「權限不足，請登出後
  重新登入授權」，並提供「一鍵重新授權 Spotify」按鈕
  （登出舊 token＋重新登入，保留 Client ID；授權頁加
  `show_dialog=true` 強制顯示同意頁，確保新增寫入 scope 被授予）。
  授權完整時顯示可同步已按讚歌曲與收藏歌單。
- 愛心同步成功顯示「已同步到 Spotify 已按讚的歌曲」
  （移除時顯示已移除）；網易雲同步成功同樣顯示同步到
  「我喜歡的音樂」。
- 愛心/收藏歌單同步失敗提示包含實際 HTTP 狀態與 Spotify
  原始 message（403 不再被模糊提示蓋掉）；403 明確寫
  「權限不足，請到設定頁重新授權 Spotify」。
- 非 Spotify 來源歌曲按愛心時提示講清楚同步去向：
  網易雲歌曲同步到網易雲（未登入只存本機）、B站/YouTube/
  本地/Subsonic 只存本機，都不會加入 Spotify 已按讚的歌曲。
- 收藏歌單同步同樣處理成功提示與 403 明確提示；
  本地收藏行為不變，同步失敗不影響本地收藏，不影響一起聽。

## 13. 愛心跨來源同步（取消來源限制）

- 按愛心不再只同步原來源帳號：已連結 Spotify 時，播網易雲/B站/
  YouTube/本地/Subsonic 版按愛心，會以歌名+歌手在 Spotify 搜尋
  （limit=10）匹配同一首歌，加入「已按讚的歌曲」；取消愛心同樣
  匹配後移除。反方向：已登入網易雲時，Spotify 等非網易雲歌曲
  會匹配網易雲歌曲同步「我喜歡的音樂」。本地收藏照舊。
- 匹配評分比照換源邏輯（歌名全等 60/包含 40、歌手命中 30、
  時長接近 20/10、差太多扣 20），門檻 70；Spotify 另要求歌手
  命中或時長差 ≤3 秒。匹配不到/信心不足不亂加，提示
  「Spotify/網易雲找不到對應歌曲，未同步」。歌手搜不到時退回
  只用歌名搜一次。
- 成功匹配結果快取（UserDefaults `like_match_cache`，
  origin stableKey → 對應來源 track id，含反向映射），
  之後按/取消愛心直接命中，不重搜；找不到不快取。
- 提示講清楚同步到哪些帳號（例：「已同步到網易雲「我喜歡的
  音樂」＋Spotify「已按讚的歌曲」」）；Spotify 403 提示重新授權；
  未連結帳號不提示、兩個都未連結只顯示本機收藏。
- 設定頁新增「愛心跨來源同步」開關（預設開啟，
  `like_cross_source_sync`），關閉回到只同步原來源帳號。
- 一起聽不受影響：只動自己的帳號，不送房間同步訊息。
  環境無 Xcode，未編譯驗證，以 GitHub Actions 為準；
  跨來源匹配準確度需實機實測。

## 14. 修「有時候只有音樂沒有歌聲」

排查結論：播放鏈本身是純 AVPlayer——無 MTAudioProcessingTap、無
AVAudioMix、無聲道/單聲道混音處理，不存在左右聲道反相抵消置中人聲；
EQ 的 AVAudioUnitEQ 節點從未 attach 到任何引擎（死代碼，預設關閉、
增益全 0），也不影響輸出。通話降音量/睡眠淡出只改整體音量。
因此人聲消失來自「選到的串流/音軌本身無人聲」，逐一修：

- B 站 DASH 音軌選擇：不再只按帶寬選最高。標準立體聲 AAC
  （id 30280/30232/30216、codecs mp4a）優先；Dolby 全景聲
  （30250、ec-3）/ Hi-Res（30251、fLaC）等多聲道音軌只作兜底，
  避免多聲道 m4s 下混時中置人聲被壓掉。
- 多音軌資產（整段 mp4 含原聲＋伴奏/解說雙音軌）：AudioEngine
  明確以 AVMediaSelection 選原聲/預設音軌，避開伴奏、解說、
  描述音軌，不再依賴 AVPlayer 自動選擇；單音軌不受影響。
- YouTube 多音軌：adaptiveFormats 優先 audioTrack.isDefault 的
  原聲軌，配音軌次之、描述音軌最後，不再只按碼率選。
- 匹配評分加無人聲懲罰（-80）：B 站換源候選/分 P、Spotify 換源
  的 B 站匹配、網易雲匹配（換源/歌詞/愛心同步）、Spotify 愛心
  匹配、本地兜底，標題含伴奏/纯音乐/无人声/instrumental/
  off vocal/karaoke/KTV/BGM 等關鍵字重扣分（原曲本身含相同
  關鍵字時不扣）。伴奏版標題/歌手/時長與原曲一致，裸評分反而
  最高，是換源選錯的主因之一。
- 移除死 EQ 節點並註明：EQ 未接入播放鏈，設定頁只保存參數；
  日後以 MTAudioProcessingTap 接入前須先驗證聲道處理正確。
- 環境無 Xcode，未編譯驗證，以 GitHub Actions 為準；需實機
  回歸：原本無人聲的歌曲、B 站換源、YouTube 播放、多音軌影片。

## 15. 修愛心跨來源同步「Spotify 找不到對應歌曲」匹配太嚴

使用者實測按愛心提示找不到對應歌曲。原匹配只有兩組查詢
（歌名+歌手、只歌名）、門檻 70 且要求歌手命中或時長差 ≤3 秒；
網易雲歌名帶（Live）/feat./Remix 後綴、歌手簡繁或英文名不同、
時長差幾秒就會被判找不到。改進（Spotify 與網易雲反方向共用）：

- 多組查詢依序嘗試並彙整去重後統一評分（上限 6 組）：
  原歌名+歌手、去後綴歌名+歌手、去後綴歌名、原歌名，
  再加簡體/繁體變體（Hans-Hant / Hant-Hans，網易雲多簡體、
  Spotify 台灣曲庫多繁體）。已有 ≥95 分候選時提前停止省 API。
- 歌名正規化：去括號後綴與 feat./ft. 之後、去「- Live/Remix/
  Version/Remaster」等版本尾段得核心歌名；比對正規化含
  簡體→繁體、全形→半形、去重音、大小寫。歌名分：全等 60、
  去後綴全等 55、核心互含 45、全文互含 40。
- 歌手拆分支援 / ／ 、 & ， | · • 與 feat./ft./featuring，
  任一歌手正規化後互含即命中（30 分）。
- 時長容差放寬：差 ≤2 秒 20 分、≤5 秒 15 分、≤8 秒 10 分、
  ≤15 秒 5 分；差 >30 秒扣 10、>45 秒扣 20。
- 門檻 70 → 60（兩方向皆然；換源/歌詞的網易雲匹配維持 50）。
  防誤加保留：Spotify 要求歌名分 ≥45，且歌手命中、時長差
  ≤5 秒、或歌名幾乎全等（≥55）且時長差 ≤10 秒至少其一；
  網易雲要求歌名分 ≥40。伴奏/純音樂懲罰（-80）不變。
- 匹配失敗提示附搜尋歌名：「Spotify找不到對應歌曲
  （搜尋「歌名」），未同步」，方便回報定位。成功快取照舊
  （like_match_cache，含反向映射），找不到不快取。
- 環境無 Xcode，未編譯驗證，以 GitHub Actions 為準；
  需實機回歸先前找不到的那首歌按愛心是否同步成功。

## 15. 音質最高、不壓縮優先

- 網易雲：音質檔位補齊八檔（标准/较高/极高/无损/Hi-Res/
  高清臻音/沉浸环绕声/超清母带），預設改為最高「超清母带」，
  依級聯 jymaster → sky → jyeffect → hires → lossless →
  exhigh → higher → standard 自動降級到帳號可用最高檔。
  舊版預設「极高」一次性遷移升最高（無存值或仍是舊預設
  exhigh 時；`netease_quality_highest_migrated_v1`），遷移後
  使用者在設定頁改的檔位保留不覆寫。无损以上檔位請求改
  `encodeType=flac`（舊版寫死 aac，會把無損壓成有損 m4a）。
- B站：playurl 改 fnval=4048 請求全部音軌格式（舊 272 拿不到
  Hi-Res FLAC）；dash.audio + dolby.audio + flac.audio 全部
  候選一起排序（舊版 flac/dolby 只在 dash.audio 為空時才看，
  Hi-Res 永遠選不到）。排序：立體聲 FLAC（30251/fLaC）>
  標準立體聲 AAC 最高碼率 > 其他 > 多聲道（30250/ec-3）兜底，
  避開多聲道下混壓人聲（第 14 節）。設定頁新增「允许多声道
  音轨（B站）」開關預設關（`bili_allow_multichannel`），開啟後
  多聲道排在立體聲 AAC 之前並說明原因。
- YouTube Music：原聲軌中選最高碼率（mp4/AAC 優先因 iOS
  播不了 Opus/WebM；Premium 256kbps AAC 有回傳時自動選到），
  回傳實際碼率供顯示。
- Spotify 換源與離線下載走同一條最高音質解析鏈，不另設
  下載音質；下載 metadata 新增 qualityLabel（舊檔解碼相容），
  下載頁顯示實際下載音質。Subsonic 預設不轉碼串流原始檔案
  （強制 MP3 開關維持預設關，開啟時標示 320kbps 轉碼）。
- 實際音質顯示：播放頁音質膠囊、迷你播放列徽標、設定頁
  「当前实际音质」，內容以來源實際回傳為準（例：超清母带
  FLAC · 192kHz · 碼率、Hi-Res FLAC 无损 · kbps、AAC · kbps、
  YouTube AAC · kbps、本地/離線檔案）。網易雲實際檔位低於
  請求檔位時標示降級原因（未登入 / 會員或地區限制）。
- 一起聽：音質是本機偏好，房間內也用本機最高音質解析，
  不新增任何房間同步欄位。
- 環境無 Xcode，未編譯驗證，以 GitHub Actions 為準；需實機
  確認：網易雲會員帳號實際回傳檔位與 FLAC 播放、B站
  Hi-Res 影片選軌與人聲、降級提示是否符合帳號狀態。

## 16. Spotify 2026-02 接口變更補修（Premium 誤判）

- Spotify 開發模式變更移除了 /me 的 product（帳號等級）欄位，
  舊程式把 nil 當免費帳號：設定頁誤標「免費帳號」，且
  「在 Spotify 播放」會直接被擋下要求 Premium，Premium
  使用者也用不了。改為只有明確 free/open 才擋，等級未知時
  直接嘗試控制播放，以 Player 接口實際回應為準；設定頁
  未知時顯示「已連結（控制播放需 Premium，以 Spotify
  回應為準）」。
- 歌單曲數欄位 tracks 已改名 items，parsePlaylist 兩者都試，
  歌單列表的「N 首」不再消失。
- 環境無 Xcode，未編譯驗證，以 GitHub Actions 為準。

## 2026-12-27 換源原曲 / 順序播放 / 歌詞卡頓 / 幽靈房間修正

使用者回報：Spotify 換源變鋼琴版、換源後顯示與實際歌曲不同、一起聽
成員聽到正確歌曲但自己聽到別首、Spotify 不照順序變隨機、台語歌歌詞
卡、跳出重開還顯示在舊房間且加不進新房間（member_secret_required）。

### 換源必須是原曲，找不到就失敗
- `AutoSourceSwitch`：變體版本（鋼琴/吉他/小提琴/弦樂/演奏/翻唱/
  acoustic/live/remix/加速慢速/nightcore/串燒/demo/鈴聲/八音盒/伴奏
  純音樂/合唱/交響/女聲版等）與原曲不一致一律硬拒絕；標題須含完整
  歌名、歌手須命中、時長差 ≤15 秒（B站）才可能通過，門檻 80 分。
  繁簡/全半形正規化後比對。
- `AppCoordinator.matchNeteaseSong` / Spotify 交叉配對：歌手命中為
  必要條件、標題須全等或核心全等、時長差 ≤8 秒、變體硬拒絕；搜尋
  全部查詢變體才決定，不再提早以高分封王。舊錯誤配對快取已失效
  （新版 key），收藏本身保留。
- 換源後顯示實際音源身分（播放頁「實際音源：網易雲/B站 · 歌名 -
  歌手」），不再用 Spotify 資訊覆蓋實際歌曲名稱/歌手/專輯/時長；
  一起聽同步的也是實際音訊的曲目欄位與串流連結。找不到原曲會明確
  失敗並提示，不會播變體版充數。
- 播放世代（generation）守衛：快速切歌時舊的換源/解析結果直接丟棄，
  不會載入與顯示不一致的音訊。

### Spotify 照順序播放
- 歌單點歌帶 context_uri + offset 並先關閉 Spotify shuffle；我喜歡/
  搜尋清單送有序 uris + offset。換源播放整份清單照顯示順序從點選
  位置開始，跳過找不到原曲的歌曲會回報數量與歌名，不再默默跳歌。
- App 內隨機只在使用者明確開啟 shuffle 時生效，預設順序；順序模式
  最後一首播完停住（重複全部才回到第一首）。

### 歌詞卡頓
- 位置/當前行只在真的改變時才更新，避免每 0.25 秒全畫面重繪；
  歌詞列表改 LazyVStack。YRC 稀疏（台語歌常見自動逐字）時自動改用
  行數完整的 LRC；異常長行/超多字行降級整行高亮；重複行去重。

### 一起聽幽靈房間 / 加不進新房間
- 冷啟動一律不在任何房間；回到前景先向伺服器驗證成員身分，驗不過
  清除舊房間狀態。重連耗盡、房間關閉也清除身分，不再卡在舊房間。
- 加入/建立新房間前先完整退出舊房間；連線已斷時一起聽頁直接顯示
  加入/建立新房間，不被舊房間擋住。離開房間同步清除本地狀態並
  通知伺服器。
- memberSecret 改為依房間持久化：重加入先前待過的房間會帶上正確
  成員身分；若伺服器仍回 member_secret_required，自動改用新身分
  重新加入一次。錯誤訊息中文化，不再顯示英文錯誤碼。
- 邀請連結必含 secret（roomId、secret、inviter 順序），沒有金鑰時
  不顯示假連結；解析支援 secret/joinSecret/memberSecret 參數名與
  分享文案尾隨標點。

## 2026-12-27 B站換源找不到原曲修正（打上花火 / 閣愛你一擺 / 浪流連）

使用者在 B站明明搜得到原曲、軟體卻找不到。VM 照 App 請求鏈實測
（spi 指紋 → nav wbi 簽名 → 搜尋 → pagelist → playurl fnval=4048 →
音訊串流 Range GET 206）確認鏈本身通，問題在搜尋召回與配對誤殺：

- 官方 MV 比專輯版長 30–122 秒（閣愛你一擺 MV 308s vs 專輯 278s、
  浪流連 MV 375s vs 253s）被時長硬門檻拒絕；唯一被接受的反而是
  「Live现场」版（live 黏著中文時 token 比對漏檢）。修正：現場/
  演唱會/音樂節/同台/生唱/直播等現場關鍵詞硬拒絕，英文變體詞改
  邊界檢查（Live现场命中、alive/discover 不誤傷）；標題明示 MV 且
  較長者降級接受，排在時長吻合的音訊上傳之後。
- 歌名異體字誤殺：閣愛妳一擺 / 閣愛你ㄧ擺 / 擱愛你一擺與
  閣愛你一擺正規化統一（妳→你、ㄧ→一、擱→閣，兩邊都套用）。
- 歌手英文名誤殺：EggPlantEgg、Jay Chou、Jolin Tsai 等與中文名
  對照表展開；歌手只在搜尋結果簡介/標籤時也算命中（舊版丟棄
  簡介/標籤/播放量欄位）。合作歌手 × 分隔也正確拆名。
- 搜尋召回：查詢加簡體變體與歌手別名變體、核心歌名（去英文後綴）；
  pageSize 20→50；網易雲自動換源不再每組查詢都加「無損」（官方
  MV 被擠出第一頁）；時長篩選全被拒絕時改不限時長重搜。同分時
  播放量高者優先；鼓譜/教學/混剪/合唱類降級不硬拒。
- 實測三首驗收歌（Spotify 與網易雲兩條路徑）都找到原曲並完成
  pagelist → playurl → 串流 206；鋼琴/翻唱/伴奏/現場版維持拒絕。

## 2026-12-28 Spotify 點歌改回換源播放（不要跳「找不到裝置」）

使用者裝新版後點 Spotify 收藏歌曲跳「找不到可用的 Spotify 裝置」
對話框，要求從上一版行為修正：12-27 順序播放修正時把點歌預設
改成 Web API 控制 Spotify 裝置（沒開 Spotify App 就被擋），與
上一版「點歌直接換源在本 App 內聽」不一致。

- `SpotifyTrackRow.primaryPlay`（點整列）改回換源播放：照清單
  順序從點的那首播（`playSpotifyListViaAlternateSource`，找不到
  原曲的跳過並回報、只接受原曲、實際音源徽章不變），一起聽
  房間內照常同步。
- 「在 Spotify 播放」（裝置控制、照順序關隨機）只保留在 ⋯ 選單
  明確選時才走；沒裝置的提示只在那條路出現。
- Spotify 登入/Client ID、愛心同步、一起聽協定、匹配嚴格度
  均未更動。

## 2026-12-28 Spotify 換源改懶匹配（點的那首先播）

使用者回報點「換源播放」後整個歌單重新換源匹配中、沒辦法聽，
匹配完又回到同一對話框。根因：`playSpotifyListViaAlternateSource`
逐首匹配整個清單才開播；匹配完播放啟動失敗又回傳狀態訊息，
`SpotifyTrackRow` 把它跳成同一顆對話框，再點換源就整批重匹配。

- 佇列先放 Spotify 佔位曲目保清單順序，只匹配點的那首就開播；
  那首無原曲/串流起不來就跳下一首並明說，不等後面全部匹配。
- 其餘歌曲輪到時才在 `startLocal` 佔位路徑懶匹配，背景預匹配
  接下來 3 首；新點歌以世代守衛取消舊工作，順序不變、只接受
  原曲、實際音源徽章不變。一起聽同步佇列只送已匹配的實際
  音源曲目，佔位不送進房間。
- 成功匹配寫入持久化快取（`spotify_alt_match_cache_v2_exact`），
  重播同一首不重搜。
- 換源失敗的對話框不再提供「換源播放」按鈕（只有明確選
  「在 Spotify 播放」找不到裝置時才提供），杜絕重匹配迴圈；
  已開播/往下一首推進時不回傳訊息、不跳對話框。

<!-- rebuild trigger 2026-12-28: macOS runner capacity cancellation -->
