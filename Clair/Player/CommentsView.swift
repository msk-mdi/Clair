import SwiftUI
import ClairCore

// MARK: - Teaser card on the video page

/// Compact "Comments · 2.4M" card with the top comment. Tapping it opens the full comments sheet.
struct CommentsTeaser: View {
    let video: VideoDetails

    @Environment(PlayerEngine.self) private var engine
    @State private var firstPage: CommentsPage?
    @State private var loadFailed = false
    @State private var showSheet = false

    private var countText: String? { video.commentCountText ?? firstPage?.totalCountText }

    var body: some View {
        Button {
            if firstPage == nil && loadFailed {
                Task { await loadFirstPage() }
            } else {
                showSheet = true
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Comments")
                        .font(.subheadline.weight(.semibold))
                    if let countText {
                        Text(countText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if video.commentsContinuation != nil {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                preview
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(video.commentsContinuation == nil)
        .task(id: video.commentsContinuation) {
            firstPage = nil
            loadFailed = false
            await loadFirstPage()
        }
        .sheet(isPresented: $showSheet) {
            if let token = video.commentsContinuation {
                CommentsSheet(firstPageToken: token, initialPage: firstPage, countText: countText)
                    .environment(engine)
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if video.commentsContinuation == nil {
            Text(engine.isLoadingNext ? "Loading comments…" : "Comments are turned off or unavailable.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if let comment = firstPage?.comments.first {
            HStack(alignment: .top, spacing: 8) {
                CommentAvatar(url: comment.authorAvatarURL, size: 24)
                Text(comment.text)
                    .font(.caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        } else if firstPage != nil {
            Text("No comments yet.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if loadFailed {
            Text("Couldn't load comments. Tap to retry.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Text("Loading comments…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func loadFirstPage() async {
        guard let token = video.commentsContinuation else { return }
        loadFailed = false
        do {
            firstPage = try await engine.innerTube.fetchComments(continuation: token)
        } catch {
            if !Task.isCancelled { loadFailed = true }
        }
    }
}

// MARK: - Full comments sheet

struct CommentsSheet: View {
    let firstPageToken: String
    let countText: String?

    @Environment(PlayerEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss

    @State private var comments: [VideoComment]
    @State private var nextToken: String?
    @State private var sortTokens: [CommentSort: String]
    @State private var sort: CommentSort = .top
    @State private var isLoading = false
    @State private var errorMessage: String?

    init(firstPageToken: String, initialPage: CommentsPage?, countText: String?) {
        self.firstPageToken = firstPageToken
        self.countText = countText ?? initialPage?.totalCountText
        _comments = State(initialValue: initialPage?.comments ?? [])
        _nextToken = State(initialValue: initialPage?.continuationToken)
        _sortTokens = State(initialValue: initialPage?.sortTokens ?? [:])
    }

    var body: some View {
        NavigationStack {
            List {
                if sortTokens.count > 1 {
                    Picker("Sort", selection: $sort) {
                        ForEach(CommentSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowSeparator(.hidden)
                }

                ForEach(comments) { comment in
                    CommentThreadRow(comment: comment)
                        .onAppear {
                            if comment.id == comments.last?.id { Task { await loadMore() } }
                        }
                }

                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                } else if let errorMessage {
                    VStack(spacing: 8) {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Retry") {
                            Task { comments.isEmpty ? await reload(token: currentFirstToken) : await loadMore() }
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                } else if comments.isEmpty {
                    Text("No comments yet.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .navigationTitle(countText.map { "Comments · \($0)" } ?? "Comments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .environment(\.openURL, OpenURLAction { url in
                // Timestamps in comments seek the player; everything else opens normally.
                if url.scheme == CommentText.seekScheme, let seconds = Double(url.host() ?? "") {
                    engine.seek(to: seconds)
                    return .handled
                }
                return .systemAction
            })
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .task {
            if comments.isEmpty && nextToken == nil { await reload(token: firstPageToken) }
        }
        .onChange(of: sort) { _, newSort in
            guard let token = sortTokens[newSort] else { return }
            Task { await reload(token: token) }
        }
    }

    private var currentFirstToken: String { sortTokens[sort] ?? firstPageToken }

    private func reload(token: String) async {
        comments = []
        nextToken = nil
        errorMessage = nil
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await engine.innerTube.fetchComments(continuation: token)
            comments = page.comments
            nextToken = page.continuationToken
            if !page.sortTokens.isEmpty { sortTokens = page.sortTokens }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadMore() async {
        guard !isLoading, let token = nextToken else { return }
        errorMessage = nil
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await engine.innerTube.fetchComments(continuation: token)
            let known = Set(comments.map(\.id))
            comments += page.comments.filter { !known.contains($0.id) }
            nextToken = page.continuationToken
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Rows

private struct CommentThreadRow: View {
    let comment: VideoComment

    @Environment(PlayerEngine.self) private var engine
    @State private var replies: [VideoComment] = []
    @State private var repliesToken: String?
    @State private var showReplies = false
    @State private var isLoadingReplies = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CommentRow(comment: comment, avatarSize: 32)

            if let replyCount = comment.replyCountText, comment.repliesContinuation != nil {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showReplies.toggle() }
                    if showReplies && replies.isEmpty {
                        Task { await loadReplies(token: comment.repliesContinuation) }
                    }
                } label: {
                    Label(
                        showReplies ? "Hide replies" : "\(replyCount) \(replyCount == "1" ? "reply" : "replies")",
                        systemImage: showReplies ? "chevron.up" : "chevron.down"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .padding(.leading, 42)
            }

            if showReplies {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(replies) { reply in
                        CommentRow(comment: reply, avatarSize: 24)
                    }
                    if isLoadingReplies {
                        ProgressView()
                    } else if let repliesToken {
                        Button("Show more replies") {
                            Task { await loadReplies(token: repliesToken) }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.leading, 42)
            }
        }
        .padding(.vertical, 4)
    }

    private func loadReplies(token: String?) async {
        guard let token, !isLoadingReplies else { return }
        isLoadingReplies = true
        defer { isLoadingReplies = false }
        guard let page = try? await engine.innerTube.fetchComments(continuation: token) else { return }
        let known = Set(replies.map(\.id))
        replies += page.comments.filter { !known.contains($0.id) }
        repliesToken = page.continuationToken
    }
}

private struct CommentRow: View {
    let comment: VideoComment
    let avatarSize: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            CommentAvatar(url: comment.authorAvatarURL, size: avatarSize)
            VStack(alignment: .leading, spacing: 4) {
                if comment.isPinned {
                    Label("Pinned", systemImage: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Text(comment.authorName)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, comment.isCreator ? 6 : 0)
                        .padding(.vertical, comment.isCreator ? 2 : 0)
                        .background(comment.isCreator ? Color(.tertiarySystemFill) : .clear, in: Capsule())
                    if comment.isVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let published = comment.publishedText {
                        Text("· \(published)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !comment.text.isEmpty {
                    Text(CommentText.attributed(comment.text))
                        .font(.subheadline)
                        .textSelection(.enabled)
                }
                HStack(spacing: 14) {
                    Label(comment.likeCountText ?? "0", systemImage: "hand.thumbsup")
                    if comment.isHearted {
                        Image(systemName: "heart.fill")
                            .foregroundStyle(.red)
                            .accessibilityLabel("Hearted by creator")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            }
        }
    }
}

private struct CommentAvatar: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        CachedAsyncImage(url: url, targetPixelSize: size * 3) {
            Circle().fill(Color(.tertiarySystemFill))
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

// MARK: - Text with tappable timestamps and links

enum CommentText {
    static let seekScheme = "clair-seek"

    private static let timestampRegex = try? NSRegularExpression(pattern: #"(?<![\d:])(?:(\d{1,2}):)?(\d{1,2}):(\d{2})(?![\d:])"#)
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func attributed(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        func apply(_ range: NSRange, url: URL) {
            guard let stringRange = Range(range, in: text),
                  let lower = AttributedString.Index(stringRange.lowerBound, within: result),
                  let upper = AttributedString.Index(stringRange.upperBound, within: result) else { return }
            result[lower..<upper].link = url
        }

        linkDetector?.enumerateMatches(in: text, range: fullRange) { match, _, _ in
            if let match, let url = match.url { apply(match.range, url: url) }
        }
        timestampRegex?.enumerateMatches(in: text, range: fullRange) { match, _, _ in
            guard let match else { return }
            let hours = match.range(at: 1).location == NSNotFound ? 0 : Int(ns.substring(with: match.range(at: 1))) ?? 0
            let minutes = Int(ns.substring(with: match.range(at: 2))) ?? 0
            let seconds = Int(ns.substring(with: match.range(at: 3))) ?? 0
            guard seconds < 60, let url = URL(string: "\(seekScheme)://\(hours * 3600 + minutes * 60 + seconds)") else { return }
            apply(match.range, url: url)
        }
        return result
    }
}
