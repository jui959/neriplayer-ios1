# Upstream 核對（cwuom/NeriPlayer Android 版 vs 本 iOS 版）

核對日期：2026-12-20。Upstream 版本：clone 當下 HEAD `c20c971`
（feat(lyrics): generate word-timed lyrics on the device）。

## 結論摘要

- iOS 版核心（網易雲 / B站 / YouTube Music / 本地 / 一起聽 / 換源兜底 /
  LRC+YRC 歌詞）與 upstream 行為對齊，欄位與協定相容。
- **Spotify 是 iOS 版新增功能，upstream 沒有 Spotify 來源**
  （upstream 原始碼搜尋 `spotify` 僅出現在測試的未知來源字串）。
  設計沿用 upstream 的「換源」概念：Spotify 歌曲換源到網易雲/B站本機播放。
- 前一輪三個修正（背景專輯、歌詞、版權換源觸發）與 upstream 預期一致，
  且未被 Spotify 改動影響（見下）。

## 已對齊項目

### 音樂來源
- 網易雲（搜尋/歌單/排行榜/登入/音質級聯）、B站（wbi 搜尋、DASH 音訊、
  分 P）、YouTube Music（InnerTube 搜尋、多客戶端 player）、本地檔案：
  與 upstream 相同的來源集合（upstream 另有自建音樂伺服器/Subsonic 類來源，
  iOS 版未移植，見落差）。
- 播放佇列共用同一佇列、曲目保持原平台身份、實際音源可替代
  （upstream 多源共用佇列架構）。

### 換源 / 兜底
- upstream：`neteaseAutoSourceSwitchEnabled`（B站自動換源）+
  `neteaseLocalSourceFallbackEnabled`（本地匹配），失敗分類
  `NO_PERMISSION → DEFINITIVE`、`NO_PLAY_URL → UNCONFIRMED`，
  `shouldRetryNeteaseWithLowerQuality` 涵蓋 NO_PERMISSION 與 NO_PLAY_URL。
- iOS 版：相同開關與順序（音質降級 → 本地 → 共享音源 → B站評分匹配）。
  前一輪修正把「空 URL（.noPlayUrl）/ 需要登入」也納入換源觸發，
  與 upstream 對 NO_PLAY_URL 的處理方向一致（台灣版權限制常見空 URL）。

### 歌詞 LRC / YRC
- upstream `modules/lyrics/.../LyricParser.kt`：
  YRC 行首格式 `[startMs,durationMs](start,dur,flag)字`
  （`NeteaseYrcLineRegex = \[\d+,\s*\d+]\(\d+,`）；
  LRC 小數按位數換算（1 位 ×100、2 位 ×10、3 位 ×1）。
- iOS 版前一輪修正後與上述完全一致（舊版 YRC 格式假設錯誤、LRC 小數
  一律 ×10，已修）。iOS 為逐行高亮；upstream 有逐字卡拉 OK 高亮（落差）。
- B站 CC 字幕當歌詞、本地內嵌歌詞：upstream 亦有對應功能，iOS 已接上。

### 一起聽協定
- upstream `modules/listentogether`：channelId 只有
  netease / bilibili / youtubeMusic / local；
  `DefaultListenTogetherSongMapper.toSongItem()` 對未知 channel
  一律當網易雲處理（`else -> toNeteaseSong()`）。
- 因此 Spotify 曲目**不能**直接以 `channelId=spotify` 同步進房間
  （安卓/桌面成員會把它當網易雲非數字 id，播不了）。
  iOS 版做法：房間內 Spotify 歌曲一律換源成網易雲/B站曲目再用既有
  `sendSetTrack` 同步（歌名/歌手/專輯/封面/時長完整，封面用 Spotify 的），
  不改 LTW 協定與既有同步路徑，成員用既有解析/自動換源即可播放。
  這與 upstream 換源概念一致，也是唯一相容的做法。
- Track 欄位（stableKey/channelId/audioId/subAudioId/playlistContextId/
  mediaUri/streamUrl(s)/name/artist/album/durationMs/coverUrl）
  與 upstream `ListenTogetherTrack` 對齊。

### 背景專輯 / 歌詞（使用者再次強調，確認保留）
- 背景專輯：`NowPlayingController`（MPNowPlayingInfoCenter 封面/歌名/
  歌手/專輯/時長/進度/速率 + MPRemoteCommandCenter 播放/暫停/切歌/拖進度）
  完整保留，Spotify 改動未觸碰此檔；本機播放（含 Spotify 換源播放，
  封面用 Spotify 封面）都會走 `applyResolution → refreshNowPlaying`。
  只有「在 Spotify 播放」（控制 Spotify App）時清掉本機 Now Playing，
  改由 Spotify App 提供鎖定畫面資訊，避免顯示錯誤曲目。
- 歌詞：播放頁歌詞（網易雲 LRC/YRC、B站 CC、本地內嵌）完整保留；
  Spotify 換源播放時曲目身份為網易雲，歌詞抓原曲；Spotify 試聽曲目
  也會以歌名+歌手匹配網易雲抓歌詞。Spotify 改動未觸碰 LyricParser/
  PlayerView 歌詞頁。

## 已知落差（只記錄，未擴大範圍）

- Spotify：upstream 無此來源，iOS 新增（Web API + PKCE、控制播放需
  Premium、換源本機播放、一起聽換源同步）。
- 逐字卡拉 OK 高亮、TTML 歌詞、裝置端逐字歌詞生成：upstream 有，iOS 逐行。
- 自建音樂伺服器/Subsonic、GitHub/WebDAV 同步、DLNA/USB 獨占、
  CarPlay/懸浮歌詞、EQ 實際音訊處理鏈：upstream 有（或部分有），iOS 未移植
  （README 已註明砍掉項目）。
- iOS 換源評分門檻與 upstream 參數不保證逐項相同（概念與順序對齊）。

## 本次核對順手修正

- 無需額外修正：核對未發現 iOS 版與 upstream 明顯不一致且可順手修的 bug；
  Spotify 同步做法已依 upstream mapper 行為設計（換源後同步）。
