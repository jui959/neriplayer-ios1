import SwiftUI

/// 網易雲歌曲留言區（播放頁 sheet 入口）。
///
/// - 熱門 / 最新分頁載入（最新以遊標分頁，對齊 upstream）
/// - 換源播放時以網易雲原曲 id 為準（AppCoordinator.currentNeteaseSongIdForComments）；
///   非網易雲歌曲（且無原曲對映）顯示不支援提示，不硬湊搜尋匹配。
/// - 僅瀏覽：點讚/發評需要 upstream 的 checkToken 驗證鏈，本版未做，
///   點讚數唯讀顯示。
struct CommentsView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var sort: NeteaseCommentSort = .hot
    @State private var comments: [NeteaseComment] = []
    @State private var total: Int64?
    @State private var page = 0
    @State private var hasMore = false
    @State private var nextCursor: String?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    /// 載入代次：切歌/切排序後，舊請求回來直接丟棄，避免蓋掉新列表
    @State private var loadGeneration = 0

    private var songId: String? { app.currentNeteaseSongIdForComments }
    private var track: Track? { app.currentTrack }

    var body: some View {
        NavigationStack {
            Group {
                if songId == nil {
                    unsupportedView
                } else if isLoading && comments.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("載入留言中…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, comments.isEmpty {
                    errorView(message: errorMessage)
                } else if comments.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 34))
                            .foregroundStyle(.tertiary)
                        Text("暫無留言")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    commentList
                }
            }
            .navigationTitle(titleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .safeAreaInset(edge: .top) {
                if songId != nil {
                    VStack(spacing: 0) {
                        Picker("排序", selection: $sort) {
                            ForEach(NeteaseCommentSort.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        Divider()
                    }
                    .background(.bar)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // 切歌（含自動下一首）或切排序就重新載入第一頁
        .task(id: "\(songId ?? "none")|\(sort.rawValue)") {
            await reload()
        }
    }

    private var titleText: String {
        if let total, total > 0 {
            return "留言（\(Self.formatCount(total))）"
        }
        return "留言"
    }

    // MARK: - 狀態頁

    private var unsupportedView: some View {
        VStack(spacing: 10) {
            Image(systemName: "text.bubble")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(track == nil ? "還沒有播放歌曲" : "此歌曲不支援留言區")
                .font(.subheadline.weight(.semibold))
            if let track {
                Text("留言區目前僅支援網易雲歌曲；「\(track.name)」來自\(SourceRegistry.displayName(track.channelId))，且沒有對應的網易雲原曲。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重試") {
                Task { await reload() }
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 列表

    private var commentList: some View {
        List {
            if let track {
                Section {
                    HStack(spacing: 10) {
                        if let cover = track.coverUrl, let url = URL(string: cover) {
                            AsyncImage(url: url) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Color.secondary.opacity(0.15)
                            }
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }

            Section {
                ForEach(comments) { comment in
                    CommentRow(comment: comment)
                        .onAppear {
                            if comment.id == comments.last?.id {
                                Task { await loadMore() }
                            }
                        }
                }

                if isLoadingMore {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .listRowSeparator(.hidden)
                } else if let errorMessage {
                    HStack {
                        Spacer()
                        Button("載入失敗，點按重試") {
                            Task { await loadMore() }
                        }
                        .font(.caption)
                        Spacer()
                    }
                    .listRowSeparator(.hidden)
                } else if !hasMore && !comments.isEmpty {
                    HStack {
                        Spacer()
                        Text("已載入全部留言")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .refreshable {
            await reload()
        }
    }

    // MARK: - 載入

    private func reload() async {
        guard let songId else {
            comments = []
            total = nil
            errorMessage = nil
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        errorMessage = nil
        do {
            let result = try await app.netease.songComments(
                songId: songId, sort: sort, page: 1, pageSize: 20, cursor: nil)
            guard generation == loadGeneration else { return }
            comments = result.comments
            total = result.total
            page = 1
            hasMore = result.hasMore
            nextCursor = result.nextCursor
        } catch is CancellationError {
            // task(id:) 切換時舊任務被取消，不顯示錯誤
        } catch {
            guard generation == loadGeneration else { return }
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? "留言載入失敗，請稍後重試"
        }
        if generation == loadGeneration {
            isLoading = false
        }
    }

    private func loadMore() async {
        guard let songId, hasMore, !isLoading, !isLoadingMore else { return }
        let generation = loadGeneration
        let nextPage = page + 1
        isLoadingMore = true
        errorMessage = nil
        do {
            let result = try await app.netease.songComments(
                songId: songId, sort: sort, page: nextPage, pageSize: 20,
                cursor: nextCursor)
            guard generation == loadGeneration else {
                isLoadingMore = false
                return
            }
            // 熱門遊標分頁偶爾與上一頁重疊，去重後再併入
            let existingIds = Set(comments.map(\.id))
            comments.append(contentsOf: result.comments.filter { !existingIds.contains($0.id) })
            if let resultTotal = result.total { total = resultTotal }
            page = nextPage
            hasMore = result.hasMore
            nextCursor = result.nextCursor
        } catch is CancellationError {
            // 忽略取消
        } catch {
            if generation == loadGeneration {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? "留言載入失敗"
            }
        }
        isLoadingMore = false
    }

    static func formatCount(_ count: Int64) -> String {
        if count >= 100_000_000 {
            return String(format: "%.1f億", Double(count) / 100_000_000)
        }
        if count >= 10_000 {
            return String(format: "%.1f萬", Double(count) / 10_000)
        }
        return "\(count)"
    }
}

// MARK: - 單條留言

private struct CommentRow: View {
    let comment: NeteaseComment

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            avatar
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(comment.nickname.isEmpty ? "網易雲使用者" : comment.nickname)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let timeText {
                        Text(timeText)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                    likeLabel
                }
                if !comment.content.isEmpty {
                    Text(comment.content)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(comment.quoted.enumerated()), id: \.offset) { _, quote in
                    Text(quoteText(quote))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.10),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                if !comment.previewReplies.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(comment.previewReplies) { reply in
                            Text(replyText(reply))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                if let replyCount = comment.replyCount, replyCount > 0 {
                    Text("\(CommentsView.formatCount(replyCount)) 條回覆")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var avatar: some View {
        Group {
            if let avatarUrl = comment.avatarUrl, let url = URL(string: avatarUrl) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    avatarPlaceholder
                }
            } else {
                avatarPlaceholder
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(Circle())
    }

    private var avatarPlaceholder: some View {
        ZStack {
            Color.secondary.opacity(0.15)
            Image(systemName: "person.fill")
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
        }
    }

    private var likeLabel: some View {
        HStack(spacing: 3) {
            Image(systemName: comment.isLiked ? "heart.fill" : "heart")
                .foregroundStyle(comment.isLiked ? Color.red : Color.secondary)
            if comment.likeCount > 0 {
                Text(CommentsView.formatCount(comment.likeCount))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .accessibilityLabel("點讚 \(comment.likeCount)")
    }

    private var timeText: String? {
        guard let createTimeMs = comment.createTimeMs else { return nil }
        let date = Date(timeIntervalSince1970: Double(createTimeMs) / 1000)
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return "剛剛" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分鐘前" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小時前" }
        if seconds < 86_400 * 30 { return "\(Int(seconds / 86_400)) 天前" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hant")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func quoteText(_ quote: NeteaseCommentQuote) -> String {
        let name = quote.nickname.isEmpty ? "網易雲使用者" : quote.nickname
        if let content = quote.content, !content.isEmpty {
            return "@\(name)：\(content)"
        }
        return "@\(name)：原留言已刪除"
    }

    private func replyText(_ reply: NeteaseComment) -> String {
        let name = reply.nickname.isEmpty ? "網易雲使用者" : reply.nickname
        return "\(name)：\(reply.content)"
    }
}
