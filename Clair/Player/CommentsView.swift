import SwiftUI
import ClairCore

// MARK: - Teaser card on the video page

/// Compact "Comments · 2.4M" card with the top comment. Tapping it opens the full comments panel.
struct CommentsTeaser: View {
    let video: VideoDetails
    let onOpen: (OpenComments) -> Void

    @Environment(PlayerEngine.self) private var engine
    @State private var firstPage: CommentsPage?
    @State private var loadFailed = false

    private var countText: String? { video.commentCountText ?? firstPage?.totalCountText }

    var body: some View {
        Button {
            if firstPage == nil && loadFailed {
                Task { await loadFirstPage() }
            } else if let token = video.commentsContinuation {
                onOpen(OpenComments(token: token, firstPage: firstPage, countText: countText))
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
    }

    @ViewBuilder
    private var preview: some View {
        if video.commentsContinuation != nil, let comment = firstPage?.comments.first {
            HStack(alignment: .top, spacing: 8) {
                AvatarImage(url: comment.authorAvatarURL, size: 24)
                Text(comment.text)
                    .font(.caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        } else {
            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        if video.commentsContinuation == nil, !engine.isLoadingNext { return "Comments are turned off or unavailable." }
        if video.commentsContinuation != nil, firstPage != nil { return "No comments yet." }
        return loadFailed ? "Couldn't load comments. Tap to retry." : "Loading comments…"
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

// MARK: - Full comments panel

/// What the comments panel starts from.
struct OpenComments {
    let token: String
    let firstPage: CommentsPage?
    let countText: String?
}

/// All comments. Part of the video page rather than a sheet, so it never covers the video.
struct CommentsPanel: View {
    let firstPageToken: String
    let countText: String?
    let onClose: () -> Void

    @Environment(PlayerEngine.self) private var engine

    @State private var comments: [VideoComment]
    @State private var nextToken: String?
    @State private var sortTokens: [CommentSort: String]
    @State private var sort: CommentSort = .top
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var loadTask: Task<Void, Never>?
    /// Reply threads pushed on top of the comment list.
    @State private var path: [VideoComment] = []
    /// How far the panel has been pulled down by its grabber.
    @State private var pull: CGFloat = 0

    init(_ comments: OpenComments, onClose: @escaping () -> Void) {
        let initialPage = comments.firstPage
        self.firstPageToken = comments.token
        self.countText = comments.countText ?? initialPage?.totalCountText
        self.onClose = onClose
        _comments = State(initialValue: initialPage?.comments ?? [])
        _nextToken = State(initialValue: initialPage?.continuationToken)
        _sortTokens = State(initialValue: initialPage?.sortTokens ?? [:])
    }

    var body: some View {
        VStack(spacing: 0) {
            CommentsGrabber(pull: $pull, onClose: onClose)
            commentList
        }
        .background(Color(.systemBackground))
        .offset(y: pull)
    }

    private var commentList: some View {
        NavigationStack(path: $path) {
            List {
                if sortTokens.count > 1 {
                    Picker("Sort", selection: $sort) {
                        ForEach(CommentSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowSeparator(.hidden)
                }

                ForEach(comments) { comment in
                    CommentThreadRow(comment: comment) { path.append(comment) }
                        .onAppear {
                            if comment.id == comments.last?.id { startLoadMore() }
                        }
                }

                CommentsStatusRow(isLoading: isLoading, errorMessage: errorMessage, emptyText: comments.isEmpty ? "No comments yet." : nil) {
                    comments.isEmpty ? startReload(token: sortTokens[sort] ?? firstPageToken) : startLoadMore()
                }
            }
            .listStyle(.plain)
            .navigationTitle(countText.map { "Comments · \($0)" } ?? "Comments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CloseCommentsButton(action: onClose)
                }
            }
            .navigationDestination(for: VideoComment.self) { parent in
                CommentRepliesView(parent: parent, onClose: onClose)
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
        .task {
            if comments.isEmpty && nextToken == nil { startReload(token: firstPageToken) }
        }
        .onChange(of: sort) { _, newSort in
            guard let token = sortTokens[newSort] else { return }
            startReload(token: token)
        }
        .onDisappear {
            loadTask?.cancel()
        }
    }

    private func startReload(token: String) {
        comments = []
        nextToken = nil
        load(token: token)
    }

    private func startLoadMore() {
        guard !isLoading, let nextToken else { return }
        load(token: nextToken)
    }

    /// Replaces any load still running, and adds the page to `comments`.
    private func load(token: String) {
        loadTask?.cancel()
        errorMessage = nil
        isLoading = true
        loadTask = Task {
            defer { if !Task.isCancelled { isLoading = false } }
            do {
                let page = try await engine.innerTube.fetchComments(continuation: token)
                guard !Task.isCancelled else { return }
                let known = Set(comments.map(\.id))
                comments += page.comments.filter { !known.contains($0.id) }
                nextToken = page.continuationToken
                if !page.sortTokens.isEmpty { sortTokens = page.sortTokens }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }
}

/// The last row of a comment list: loading, failed or empty.
private struct CommentsStatusRow: View {
    let isLoading: Bool
    let errorMessage: String?
    /// Set when there is nothing to show.
    let emptyText: String?
    let onRetry: () -> Void

    var body: some View {
        if isLoading || errorMessage != nil || emptyText != nil {
            VStack(spacing: 8) {
                if isLoading {
                    ProgressView()
                } else if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Retry", action: onRetry)
                        .buttonStyle(.bordered)
                } else if let emptyText {
                    Text(emptyText)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .listRowSeparator(.hidden)
        }
    }
}

/// The bar at the top of the panel: pull it down, or tap it, to close the comments.
private struct CommentsGrabber: View {
    @Binding var pull: CGFloat
    let onClose: () -> Void

    var body: some View {
        Capsule()
            .fill(Color(.tertiaryLabel))
            .frame(width: 40, height: 5)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .contentShape(Rectangle())
            .onTapGesture(perform: onClose)
            .gesture(
                // Global: the grabber moves with the finger.
                DragGesture(minimumDistance: 5, coordinateSpace: .global)
                    .onChanged { pull = max(0, $0.translation.height) }
                    .onEnded { value in
                        if value.translation.height > 100 || (value.velocity.height > 500 && value.translation.height > 10) {
                            onClose()
                        } else {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { pull = 0 }
                        }
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("Close comments")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, onClose)
    }
}

private struct CloseCommentsButton: View {
    let action: () -> Void

    var body: some View {
        Button("Close comments", systemImage: "xmark", action: action)
            .labelStyle(.iconOnly)
    }
}

// MARK: - Rows

private func repliesLabel(_ count: String) -> String { "\(count) \(count == "1" ? "reply" : "replies")" }

/// A top-level comment with a "N replies" button that opens its thread.
private struct CommentThreadRow: View {
    let comment: VideoComment
    let onOpenReplies: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CommentRow(comment: comment, avatarSize: 32)

            if let replyCount = comment.replyCountText, comment.repliesContinuation != nil {
                Button(action: onOpenReplies) {
                    HStack(spacing: 4) {
                        Text(repliesLabel(replyCount))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.borderless)
                .padding(.leading, 42)
            }
        }
        .padding(.vertical, 4)
    }
}

/// One reply thread: the parent comment on top, then its replies, loading more as you scroll.
private struct CommentRepliesView: View {
    let parent: VideoComment
    let onClose: () -> Void

    @Environment(PlayerEngine.self) private var engine
    @State private var replies: [VideoComment] = []
    @State private var nextToken: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var didLoadFirstPage = false

    var body: some View {
        List {
            Section {
                CommentRow(comment: parent, avatarSize: 32)
                    .padding(.vertical, 4)
                    .listRowBackground(Color(.secondarySystemBackground))
            }

            Section {
                ForEach(replies) { reply in
                    CommentRow(comment: reply, avatarSize: 26)
                        .padding(.vertical, 2)
                        .padding(.leading, 16)
                        .onAppear {
                            if reply.id == replies.last?.id { Task { await loadMore() } }
                        }
                }

                CommentsStatusRow(
                    isLoading: isLoading, errorMessage: errorMessage,
                    emptyText: didLoadFirstPage && replies.isEmpty ? "No replies." : nil
                ) {
                    Task { didLoadFirstPage ? await loadMore() : await loadFirstPage() }
                }
            } header: {
                if let count = parent.replyCountText {
                    Text(repliesLabel(count))
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Replies")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                CloseCommentsButton(action: onClose)
            }
        }
        .task {
            if !didLoadFirstPage { await loadFirstPage() }
        }
    }

    private func loadFirstPage() async {
        guard let token = parent.repliesContinuation else {
            didLoadFirstPage = true
            return
        }
        await load(token: token)
    }

    private func loadMore() async {
        guard let token = nextToken else { return }
        await load(token: token)
    }

    private func load(token: String) async {
        guard !isLoading else { return }
        errorMessage = nil
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await engine.innerTube.fetchComments(continuation: token)
            let known = Set(replies.map(\.id))
            replies += page.comments.filter { !known.contains($0.id) }
            nextToken = page.continuationToken
            didLoadFirstPage = true
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }
}

private struct CommentRow: View {
    let comment: VideoComment
    let avatarSize: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarImage(url: comment.authorAvatarURL, size: avatarSize)
            VStack(alignment: .leading, spacing: 4) {
                if comment.isPinned {
                    // Not a `Label`: in a list, its icon takes a wide fixed column.
                    HStack(spacing: 4) {
                        Image(systemName: "pin.fill")
                        Text("Pinned")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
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
                    HStack(spacing: 4) {
                        Image(systemName: "hand.thumbsup")
                        Text(comment.likeCountText ?? "0")
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(comment.likeCountText ?? "0") likes")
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

// MARK: - Text with tappable timestamps and links

enum CommentText {
    static let seekScheme = "clair-seek"

    private static let timestampRegex = try? NSRegularExpression(pattern: #"(?<![\d:])(?:(\d{1,2}):)?(\d{1,2}):(\d{2})(?![\d:])"#)
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func attributed(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let fullRange = NSRange(text.startIndex..., in: text)

        func apply(_ range: NSRange, url: URL) {
            guard let stringRange = Range(range, in: text),
                  let lower = AttributedString.Index(stringRange.lowerBound, within: result),
                  let upper = AttributedString.Index(stringRange.upperBound, within: result) else { return }
            result[lower..<upper].link = url
        }

        var linkRanges: [NSRange] = []
        linkDetector?.enumerateMatches(in: text, range: fullRange) { match, _, _ in
            if let match, let url = match.url {
                linkRanges.append(match.range)
                apply(match.range, url: url)
            }
        }
        timestampRegex?.enumerateMatches(in: text, range: fullRange) { match, _, _ in
            guard let match else { return }
            guard !linkRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { return }
            let parts = (1...3).map { Range(match.range(at: $0), in: text).flatMap { Int(text[$0]) } ?? 0 }
            let (hours, minutes, seconds) = (parts[0], parts[1], parts[2])
            guard seconds < 60, hours == 0 || minutes < 60,
                  let url = URL(string: "\(seekScheme)://\(hours * 3600 + minutes * 60 + seconds)") else { return }
            apply(match.range, url: url)
        }
        return result
    }
}
