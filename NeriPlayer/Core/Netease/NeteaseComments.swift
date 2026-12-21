import Foundation

// MARK: - 留言模型（對齊 upstream SongComment / CommentPage 的網易雲子集）

struct NeteaseComment: Identifiable, Equatable {
    let id: String
    let userId: String?
    let nickname: String
    let avatarUrl: String?
    let content: String
    let likeCount: Int64
    let replyCount: Int64?
    /// 發布時間（Unix 毫秒，網易雲原始值）
    let createTimeMs: Int64?
    let isLiked: Bool
    /// 被回覆的引用（beReplied）
    let quoted: [NeteaseCommentQuote]
    /// 樓中樓預覽（showFloorComment.comments）
    let previewReplies: [NeteaseComment]
}

struct NeteaseCommentQuote: Equatable {
    let nickname: String
    /// nil = 原留言已刪除（status -5）
    let content: String?
}

struct NeteaseCommentPage {
    let comments: [NeteaseComment]
    let total: Int64?
    let hasMore: Bool
    /// 下一頁遊標（最新排序必須用它，不能用 offset 代替時間邊界）
    let nextCursor: String?
}

enum NeteaseCommentSort: String, CaseIterable, Identifiable {
    case hot
    case newest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hot: return "熱門"
        case .newest: return "最新"
        }
    }

    /// upstream sortType：HOT=2、NEWEST=3（RECOMMENDED=99 本版未做）
    var sortType: Int {
        switch self {
        case .hot: return 2
        case .newest: return 3
        }
    }
}

// MARK: - 留言 API

extension NeteaseAPI {

    /// 歌曲留言（對齊 upstream NeteaseClient.getSongCommentsCancellable）：
    /// 明文 POST `/api/v2/resource/comments`，threadId = `R_SO_4_{songId}`。
    /// - 熱門：cursor = `normalHot#{offset}`
    /// - 最新：第 1 頁 cursor = "0"，之後必須帶上一頁回傳的 cursor
    /// v2 失敗（風控/地區）時退回舊版 GET `/api/v1/resource/comments/R_SO_4_{id}`，
    /// 熱門取 hotComments（僅首頁）、最新取 comments 以 offset/beforeTime 分頁。
    func songComments(songId: String,
                      sort: NeteaseCommentSort,
                      page: Int,
                      pageSize: Int = 20,
                      cursor: String? = nil) async throws -> NeteaseCommentPage {
        guard let id = Int64(songId), id > 0 else { throw NeteaseError.noResult }
        let safePage = max(1, page)
        let safePageSize = min(max(1, pageSize), 100)
        let offset = (safePage - 1) * safePageSize
        let requestCursor: String
        switch sort {
        case .hot:
            requestCursor = "normalHot#\(offset)"
        case .newest:
            requestCursor = safePage == 1 ? "0" : (cursor ?? "0")
        }

        do {
            let data = try await apiPostForm("/api/v2/resource/comments", params: [
                "threadId": "R_SO_4_\(id)",
                "pageNo": String(safePage),
                "pageSize": String(safePageSize),
                "sortType": String(sort.sortType),
                "cursor": requestCursor,
                "showInner": "true"
            ])
            return try Self.parseCommentPage(data, sort: sort, page: safePage, pageSize: safePageSize)
        } catch {
            // v2 不可用時走 v1 備援；v1 也失敗才把錯誤往上拋給 UI 顯示重試
            return try await songCommentsV1(songId: id, sort: sort,
                                            page: safePage, pageSize: safePageSize,
                                            cursor: cursor)
        }
    }

    private func songCommentsV1(songId: Int64,
                                sort: NeteaseCommentSort,
                                page: Int,
                                pageSize: Int,
                                cursor: String?) async throws -> NeteaseCommentPage {
        let offset = (page - 1) * pageSize
        var query = [
            "limit": String(pageSize),
            "offset": String(offset)
        ]
        if sort == .newest, page > 1, let cursor, !cursor.isEmpty {
            query["beforeTime"] = cursor
        }
        let data = try await apiGet("/api/v1/resource/comments/R_SO_4_\(songId)", query: query)
        let code = Self.commentInt(data["code"]) ?? -1
        guard code == 200 else {
            throw NeteaseError.apiError(code, (data["message"] as? String) ?? (data["msg"] as? String))
        }
        let total = Self.commentInt64(data["total"])
        switch sort {
        case .hot:
            // v1 的 hotComments 只回首批熱門，沒有後續分頁
            let hot = (data["hotComments"] as? [[String: Any]] ?? [])
                .compactMap { Self.parseComment($0, includePreview: true) }
            return NeteaseCommentPage(comments: hot, total: total,
                                      hasMore: false, nextCursor: nil)
        case .newest:
            let comments = (data["comments"] as? [[String: Any]] ?? [])
                .compactMap { Self.parseComment($0, includePreview: true) }
            let more = (data["more"] as? Bool)
                ?? total.map { Int64(page * pageSize) < $0 }
                ?? (comments.count >= pageSize)
            return NeteaseCommentPage(
                comments: comments,
                total: total,
                hasMore: more && !comments.isEmpty,
                nextCursor: comments.last?.createTimeMs.map(String.init)
            )
        }
    }

    // MARK: - 解析（對齊 upstream NeteaseCommentMapper）

    private static func parseCommentPage(_ root: [String: Any],
                                         sort: NeteaseCommentSort,
                                         page: Int,
                                         pageSize: Int) throws -> NeteaseCommentPage {
        let code = commentInt(root["code"]) ?? -1
        guard code == 200 else {
            throw NeteaseError.apiError(code, (root["message"] as? String) ?? (root["msg"] as? String))
        }
        // 新版包在 data 裡；舊形態直接在根層
        let data: [String: Any]
        if let nested = root["data"] as? [String: Any], nested["comments"] != nil {
            data = nested
        } else if root["comments"] != nil {
            data = root
        } else {
            throw NeteaseError.badResponse
        }
        let comments = (data["comments"] as? [[String: Any]] ?? [])
            .compactMap { parseComment($0, includePreview: true) }
        let total = commentInt64(data["totalCount"]) ?? commentInt64(data["total"])
        let hasMore: Bool
        if let value = data["hasMore"] as? Bool {
            hasMore = value
        } else if let value = data["more"] as? Bool {
            hasMore = value
        } else if let total {
            hasMore = Int64(page * pageSize) < total
        } else {
            hasMore = comments.count >= pageSize
        }
        let cursor = (data["cursor"] as? String).flatMap {
            $0.isEmpty || $0 == "null" ? nil : $0
        } ?? comments.last?.createTimeMs.map(String.init)
        // 分頁不能原地踏步：hasMore 卻沒資料/沒遊標時視為到底，避免 UI 無限載入
        let canAdvance = !comments.isEmpty && (sort == .hot || cursor != nil)
        return NeteaseCommentPage(
            comments: comments,
            total: total,
            hasMore: hasMore && canAdvance,
            nextCursor: cursor
        )
    }

    private static func parseComment(_ item: [String: Any],
                                     includePreview: Bool) -> NeteaseComment? {
        let user = item["user"] as? [String: Any] ?? [:]
        let content = item["content"] as? String ?? ""
        let nickname = user["nickname"] as? String ?? ""
        // 內容與暱稱都空的殼資料直接丟棄，不要在列表留空白列
        guard !content.isEmpty || !nickname.isEmpty else { return nil }
        let commentId = commentInt64(item["commentId"]) ?? 0
        let quoted = (item["beReplied"] as? [[String: Any]] ?? []).map { quote in
            let quoteUser = quote["user"] as? [String: Any] ?? [:]
            let deleted = (commentInt(quote["status"]) ?? 0) == -5 || quote["content"] is NSNull
            return NeteaseCommentQuote(
                nickname: quoteUser["nickname"] as? String ?? "",
                content: deleted ? nil : (quote["content"] as? String)
            )
        }
        let floor = item["showFloorComment"] as? [String: Any]
        let preview = includePreview
            ? (floor?["comments"] as? [[String: Any]] ?? [])
                .compactMap { parseComment($0, includePreview: false) }
            : []
        // 回覆數位置隨介面形態而變：頂層 replyCount 或 showFloorComment.replyCount；
        // 兩處都沒有回 nil（UI 隱藏），不能回 0 誤示「0 條回覆」
        let replyCount = commentInt64(item["replyCount"])
            ?? floor.flatMap { commentInt64($0["replyCount"]) }
        return NeteaseComment(
            id: String(commentId),
            userId: commentInt64(user["userId"]).flatMap { $0 > 0 ? String($0) : nil },
            nickname: nickname,
            avatarUrl: httpsUrl(user["avatarUrl"] as? String),
            content: content,
            likeCount: commentInt64(item["likedCount"]) ?? 0,
            replyCount: replyCount,
            createTimeMs: commentInt64(item["time"]).flatMap { $0 > 0 ? $0 : nil },
            isLiked: (item["liked"] as? Bool) ?? false,
            quoted: quoted,
            previewReplies: preview
        )
    }

    private static func httpsUrl(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") {
            return "https://" + raw.dropFirst("http://".count)
        }
        return raw
    }

    private static func commentInt64(_ any: Any?) -> Int64? {
        if let number = any as? NSNumber { return number.int64Value }
        if let string = any as? String { return Int64(string) }
        return nil
    }

    private static func commentInt(_ any: Any?) -> Int? {
        commentInt64(any).map { Int(clamping: $0) }
    }
}
