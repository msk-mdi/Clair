import Foundation

public enum InnerTubeError: Error, LocalizedError, Sendable {
    case httpError(Int)
    case unplayable(status: String, reason: String?)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .httpError(let code): return "YouTube API returned HTTP \(code)."
        case .unplayable(_, let reason?) where reason.localizedCaseInsensitiveContains("not a bot"):
            // YouTube says "Sign in to confirm you're not a bot", but Clair has no sign-in.
            return "YouTube flagged you as a bot. Remove your VPN and retry."
        case .unplayable(let status, let reason):
            return reason ?? "Video is unplayable (\(status))."
        case .decodingFailed(let detail): return "Failed to parse YouTube response: \(detail)"
        }
    }
}

typealias JSON = [String: Any]

extension JSON {
    /// The value at the end of a chain of nested objects; nil if it is missing or of another type.
    func get<T>(_ path: String..., as type: T.Type = T.self) -> T? {
        path.reduce(self as Any?) { ($0 as? JSON)?[$1] } as? T
    }
}

public enum InnerTubeParsers {
    private static let adRendererKeys: Set<String> = [
        "adSlotRenderer",
        "promotedSparklesWebRenderer",
        "promotedSparklesTextSearchRenderer",
        "promotedVideoRenderer",
        "inFeedAdLayoutRenderer",
        "statementBannerRenderer",
        "brandVideoSingletonRenderer",
        "adPlacements",
        "playerAds"
    ]

    private static let skippedTraversalKeys: Set<String> = [
        "responseContext",
        "topbar",
        "microformat",
        "frameworkUpdates",
        "loggingDirectives",
        "trackingParams",
        "clickTrackingParams",
        "playerConfig",
        "attestation"
    ]

    private static let unknownChannelName = "Unknown Channel"

    private static let chapterRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?m)^\s*(?:(\d{1,2}):)?(\d{1,2}):(\d{2})\s*[-–—:|]?\s+(.+?)\s*$"#
    )

    static func parseJSONRoot(from data: Data) throws -> JSON {
        guard let root = try JSONSerialization.jsonObject(with: data) as? JSON else {
            throw InnerTubeError.decodingFailed("Expected root JSON object")
        }
        return root
    }

    static func extractVisitorData(from root: JSON) -> String? {
        guard let visitorData: String = root.get("responseContext", "visitorData"), !visitorData.isEmpty else { return nil }
        return visitorData
    }

    /// The URI lines (variants or segments) of an HLS playlist, in order.
    static func hlsPlaylistURLs(in playlist: String, relativeTo base: URL) -> [URL] {
        playlist.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            return URL(string: line, relativeTo: base)?.absoluteURL
        }
    }

    // MARK: - /player

    public static func parsePlayer(data: Data) throws -> (VideoDetails, PlaybackStreams) {
        try parsePlayer(root: try parseJSONRoot(from: data))
    }

    static func parsePlayer(root: JSON) throws -> (VideoDetails, PlaybackStreams) {
        if let playability: JSON = root.get("playabilityStatus") {
            let status = playability.get("status") ?? "UNKNOWN"
            if status != "OK" {
                throw InnerTubeError.unplayable(status: status, reason: playability.get("reason") ?? extractText(playability["errorScreen"]))
            }
        }

        guard let video: JSON = root.get("videoDetails") else {
            throw InnerTubeError.decodingFailed("Missing videoDetails")
        }

        let viewCount = Int(video.get("viewCount") ?? "")
        let description = video.get("shortDescription") ?? ""
        let details = VideoDetails(
            id: video.get("videoId") ?? "",
            title: video.get("title") ?? "Untitled Video",
            channelId: video.get("channelId") ?? "",
            channelName: video.get("author") ?? unknownChannelName,
            thumbnailURL: extractImageURL(video["thumbnail"]),
            durationSeconds: Int(video.get("lengthSeconds") ?? "0") ?? 0,
            viewCount: viewCount,
            viewCountText: viewCount.map { NumberFormatterHelper.compact($0) + " views" },
            description: description,
            // Not `isLiveContent`: it stays true once a livestream has ended.
            isLive: video.get("isLive") ?? false,
            chapters: extractChaptersFromDescription(description)
        )
        // Deliberately ignore root["adPlacements"], root["playerAds"], root["adSlots"]
        return (details, parseStreamingData(root.get("streamingData") ?? [:]))
    }

    private static func parseStreamingData(_ dict: JSON) -> PlaybackStreams {
        let progressive: [JSON] = dict.get("formats") ?? []
        let adaptive = (dict.get("adaptiveFormats") ?? [JSON]()).compactMap(parseStream)
        return PlaybackStreams(
            hlsManifestURL: dict.get("hlsManifestUrl").flatMap(URL.init(string:)),
            progressiveFormats: progressive.compactMap(parseStream),
            adaptiveVideoFormats: adaptive.filter { !$0.isAudioOnly },
            adaptiveAudioFormats: adaptive.filter(\.isAudioOnly)
        )
    }

    private static func parseStream(_ item: JSON) -> MediaStream? {
        guard let url = item.get("url").flatMap(URL.init(string:)) else { return nil }
        let mimeType = item.get("mimeType") ?? ""
        return MediaStream(
            itag: item.get("itag") ?? 0,
            url: url,
            mimeType: mimeType,
            qualityLabel: item.get("qualityLabel"),
            height: item.get("height"),
            bitrate: item.get("bitrate"),
            isAudioOnly: mimeType.lowercased().hasPrefix("audio/"),
            isDefaultAudio: item.get("audioTrack", "audioIsDefault")
        )
    }

    // MARK: - /next

    public static func parseNext(data: Data) throws -> NextMetadata {
        try parseNext(root: try parseJSONRoot(from: data))
    }

    static func parseNext(root: JSON) throws -> NextMetadata {
        var next = NextMetadata()
        let primary: [JSON] = root.get("contents", "twoColumnWatchNextResults", "results", "results", "contents") ?? []
        for block in primary {
            if let info: JSON = block.get("videoPrimaryInfoRenderer") {
                if let views: JSON = info.get("viewCount", "videoViewCountRenderer") {
                    next.viewCountText = extractText(views["shortViewCount"]) ?? extractText(views["viewCount"])
                }
                next.publishedText = extractText(info["dateText"]) ?? extractText(info["relativeDateText"])
            }
            if let section: JSON = block.get("itemSectionRenderer"),
               section.get("sectionIdentifier") == "comment-item-section",
               let contents: [JSON] = section.get("contents") {
                next.commentsContinuation = firstContinuationToken(in: contents)
            }
            if let owner: JSON = block.get("videoSecondaryInfoRenderer", "owner", "videoOwnerRenderer") {
                next.channelAvatarURL = extractImageURL(owner["thumbnail"])
                next.subscriberCountText = extractText(owner["subscriberCountText"])
                next.channelId = owner.get("navigationEndpoint", "browseEndpoint", "browseId")
            }
        }

        let secondary: [JSON] = root.get("contents", "twoColumnWatchNextResults", "secondaryResults", "secondaryResults", "results") ?? []
        next.relatedVideos = secondary.filter { !containsAdRenderer($0) }.compactMap { item in
            item.get("compactVideoRenderer").flatMap(parseVideoRenderer) ?? item.get("lockupViewModel").flatMap(parseLockupViewModel)
        }

        // Chapters from engagementPanels -> macroMarkersListRenderer
        let panels: [JSON] = root.get("engagementPanels") ?? []
        next.chapters = extractMacroMarkersChapters(from: panels)
        for panel in panels where panel.get("engagementPanelSectionListRenderer", "panelIdentifier") == "engagement-panel-comments-section" {
            if let header: JSON = panel.get("engagementPanelSectionListRenderer", "header", "engagementPanelTitleHeaderRenderer") {
                next.commentCountText = extractText(header["contextualInfo"])
            }
        }
        return next
    }

    // MARK: - Comments (/next continuation)

    public static func parseComments(data: Data) throws -> CommentsPage {
        try parseComments(root: try parseJSONRoot(from: data))
    }

    /// Parses a comments page or a replies page. Modern responses carry each comment's content in
    /// `frameworkUpdates` entity mutations, referenced by key from `commentViewModel`; older ones inline a
    /// `commentRenderer`. Both are handled.
    static func parseComments(root: JSON) throws -> CommentsPage {
        var entities: [String: JSON] = [:]
        var toolbarStates: [String: JSON] = [:]
        for mutation in root.get("frameworkUpdates", "entityBatchUpdate", "mutations") ?? [JSON]() {
            guard let key: String = mutation.get("entityKey") else { continue }
            if let comment: JSON = mutation.get("payload", "commentEntityPayload") {
                entities[key] = comment
                if let innerKey: String = comment.get("key") { entities[innerKey] = comment }
            } else if let toolbar: JSON = mutation.get("payload", "engagementToolbarStateEntityPayload") {
                toolbarStates[key] = toolbar
                if let innerKey: String = toolbar.get("key") { toolbarStates[innerKey] = toolbar }
            }
        }

        let endpoints = (root.get("onResponseReceivedEndpoints") ?? [JSON]()) + (root.get("onResponseReceivedActions") ?? [])
        let items = endpoints.flatMap { endpoint in
            ["reloadContinuationItemsCommand", "appendContinuationItemsAction"].flatMap { endpoint.get($0, "continuationItems") ?? [JSON]() }
        }

        func parseComment(modern: JSON?, legacy: JSON?, repliesToken: String?) -> VideoComment? {
            modern.flatMap { parseCommentViewModel($0, entities: entities, toolbarStates: toolbarStates, repliesToken: repliesToken) }
                ?? legacy.flatMap { parseLegacyComment($0, repliesToken: repliesToken) }
        }

        var page = CommentsPage(comments: [])
        for item in items {
            if let header: JSON = item.get("commentsHeaderRenderer") {
                page.totalCountText = extractText(header["commentsCount"]) ?? extractText(header["countText"])
                let subMenu: [JSON] = header.get("sortMenu", "sortFilterSubMenuRenderer", "subMenuItems") ?? []
                // Titles are localized; YouTube always lists Top first, then Newest.
                for (sort, entry) in zip([CommentSort.top, .newest], subMenu) {
                    page.sortTokens[sort] = entry.get("serviceEndpoint", "continuationCommand", "token")
                }
            } else if let thread: JSON = item.get("commentThreadRenderer") {
                let comment = parseComment(
                    modern: thread.get("commentViewModel", "commentViewModel"),
                    legacy: thread.get("comment", "commentRenderer"),
                    repliesToken: firstContinuationToken(in: thread.get("replies", "commentRepliesRenderer", "contents") ?? [])
                )
                if let comment { page.comments.append(comment) }
            } else if let comment = parseComment(modern: item.get("commentViewModel"), legacy: item.get("commentRenderer"), repliesToken: nil) {
                page.comments.append(comment)
            } else if let token = extractContinuationToken(from: item) {
                page.continuationToken = token
            }
        }
        page.comments = page.comments.uniqued(by: \.id)
        return page
    }

    private static func parseCommentViewModel(
        _ viewModel: JSON, entities: [String: JSON], toolbarStates: [String: JSON], repliesToken: String?
    ) -> VideoComment? {
        guard let entity = viewModel.get("commentKey").flatMap({ entities[$0] }),
              let id: String = entity.get("properties", "commentId") ?? viewModel.get("commentId") else { return nil }
        func nonEmpty(_ text: String?) -> String? {
            text.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        }
        let replies = nonEmpty(entity.get("toolbar", "replyCount"))
        let stateKey: String? = viewModel.get("toolbarStateKey") ?? entity.get("properties", "toolbarStateKey")

        return VideoComment(
            id: id,
            authorName: entity.get("author", "displayName") ?? "Unknown",
            authorChannelId: nonEmpty(entity.get("author", "channelId")),
            authorAvatarURL: entity.get("author", "avatarThumbnailUrl").flatMap(normalizeURL),
            text: entity.get("properties", "content", "content") ?? "",
            publishedText: entity.get("properties", "publishedTime"),
            likeCountText: nonEmpty(entity.get("toolbar", "likeCountNotliked")),
            replyCountText: replies == "0" ? nil : replies,
            repliesContinuation: repliesToken,
            isPinned: viewModel["pinnedText"] != nil,
            isCreator: entity.get("author", "isCreator") ?? false,
            isVerified: entity.get("author", "isVerified") == true || entity.get("author", "isArtist") == true,
            isHearted: stateKey.flatMap { toolbarStates[$0]?.get("heartState") } == "TOOLBAR_HEART_STATE_HEARTED"
        )
    }

    private static func parseLegacyComment(_ dict: JSON, repliesToken: String?) -> VideoComment? {
        guard let id: String = dict.get("commentId") else { return nil }
        let replyCount = dict.get("replyCount") ?? 0
        return VideoComment(
            id: id,
            authorName: extractText(dict["authorText"]) ?? "Unknown",
            authorChannelId: dict.get("authorEndpoint", "browseEndpoint", "browseId"),
            authorAvatarURL: extractImageURL(dict["authorThumbnail"]),
            text: extractText(dict["contentText"]) ?? "",
            publishedText: extractText(dict["publishedTimeText"]),
            likeCountText: extractText(dict["voteCount"]),
            replyCountText: replyCount > 0 ? NumberFormatterHelper.compact(replyCount) : nil,
            repliesContinuation: repliesToken,
            isPinned: dict["pinnedCommentBadge"] != nil,
            isCreator: dict.get("authorIsChannelOwner") ?? false,
            isHearted: dict["creatorHeart"] != nil
        )
    }

    // MARK: - /search

    public static func parseSearch(data: Data) throws -> SearchPage {
        try parseSearch(root: try parseJSONRoot(from: data))
    }

    static func parseSearch(root: JSON) throws -> SearchPage {
        var page = SearchPage(items: [])
        collectItems(from: root, videoKeys: ["videoRenderer"], into: &page)
        page.items = page.items.uniqued(by: \.id)
        return page
    }

    // MARK: - /browse

    public static func parseBrowse(data: Data) throws -> BrowsePage {
        try parseBrowse(root: try parseJSONRoot(from: data))
    }

    static func parseBrowse(root: JSON) throws -> BrowsePage {
        var channelHeader: ChannelSummary?
        var bannerURL: URL?

        if let c4: JSON = root.get("header", "c4TabbedHeaderRenderer") {
            bannerURL = extractImageURL(c4["banner"])
            channelHeader = ChannelSummary(
                id: c4.get("channelId") ?? "",
                name: c4.get("title") ?? "",
                handle: extractText(c4["channelHandleText"]),
                avatarURL: extractImageURL(c4["avatar"]),
                subscriberCountText: extractText(c4["subscriberCountText"])
            )
        } else if let header: JSON = root.get("header", "pageHeaderRenderer", "content", "pageHeaderViewModel") {
            bannerURL = extractImageURL(header.get("banner", "imageBannerViewModel", "image", as: Any.self))
            let metadata = metadataRows(in: header).flatMap { $0 }
            channelHeader = ChannelSummary(
                id: root.get("metadata", "channelMetadataRenderer", "externalId") ?? "",
                name: header.get("title", "dynamicTextViewModel", "text", "content") ?? "",
                handle: metadata.first { $0.hasPrefix("@") },
                avatarURL: extractImageURL(header.get("image", "decoratedAvatarViewModel", "avatar", "avatarViewModel", "image", as: Any.self)),
                subscriberCountText: metadata.first { !$0.hasPrefix("@") && $0.localizedCaseInsensitiveContains("subscriber") }
            )
        }
        if channelHeader?.name.isEmpty == true { channelHeader = nil }

        var found = SearchPage(items: [])
        collectItems(from: root, videoKeys: ["videoRenderer", "gridVideoRenderer", "videoCardRenderer"], into: &found)
        let videos = found.items.compactMap(\.video)
        return BrowsePage(
            videos: videos.map { video in channelHeader.map { fillingChannel(of: video, from: $0) } ?? video }.uniqued(by: \.id),
            channelHeader: channelHeader,
            bannerURL: bannerURL,
            continuationToken: found.continuationToken
        )
    }

    /// Channel pages leave the channel out of each video, so it comes from the page header.
    /// Continuation pages have no header either: callers fill it in from the first page.
    public static func fillingChannel(of video: VideoSummary, from header: ChannelSummary) -> VideoSummary {
        guard video.channelName == unknownChannelName,
              video.channelId.isEmpty || video.channelId == header.id else { return video }
        var filled = video
        filled.channelId = header.id
        filled.channelName = header.name
        filled.channelAvatarURL = video.channelAvatarURL ?? header.avatarURL
        return filled
    }

    // MARK: - Description Chapters

    public static func extractChaptersFromDescription(_ description: String) -> [VideoChapter] {
        let matches = chapterRegex?.matches(in: description, range: NSRange(description.startIndex..., in: description)) ?? []
        let chapters = matches.compactMap { match -> VideoChapter? in
            func group(_ index: Int) -> String? { Range(match.range(at: index), in: description).map { String(description[$0]) } }
            guard let minutes = group(2).flatMap(Int.init), let seconds = group(3).flatMap(Int.init),
                  let title = group(4)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
            let hours = group(1).flatMap(Int.init) ?? 0
            return VideoChapter(title: title, startSeconds: Double(hours * 3600 + minutes * 60 + seconds))
        }
        return chapters.count >= 2 ? chapters.sorted { $0.startSeconds < $1.startSeconds } : []
    }

    // MARK: - Recursive Traversal Helpers

    private static func containsAdRenderer(_ dict: JSON) -> Bool {
        !adRendererKeys.isDisjoint(with: dict.keys)
    }

    private static func collectItems(from node: Any, videoKeys: [String], into page: inout SearchPage) {
        if let array = node as? [Any] {
            for element in array { collectItems(from: element, videoKeys: videoKeys, into: &page) }
            return
        }
        guard let dict = node as? JSON, !containsAdRenderer(dict) else { return }

        let video = videoKeys.lazy.compactMap { dict[$0] as? JSON }.first.flatMap(parseVideoRenderer)
            ?? dict.get("lockupViewModel").flatMap(parseLockupViewModel)
            ?? dict.get("reelItemRenderer").flatMap(parseReelRenderer)
            ?? dict.get("shortsLockupViewModel").flatMap(parseShortsLockup)
        if let item = video.map(SearchItem.video) ?? dict.get("channelRenderer").flatMap(parseChannelRenderer).map(SearchItem.channel) {
            page.items.append(item)
            return
        }
        if page.continuationToken == nil { page.continuationToken = extractContinuationToken(from: dict) }

        for (key, value) in dict where !skippedTraversalKeys.contains(key) {
            collectItems(from: value, videoKeys: videoKeys, into: &page)
        }
    }

    private static func parseVideoRenderer(_ dict: JSON) -> VideoSummary? {
        guard let videoId: String = dict.get("videoId"), !videoId.isEmpty else { return nil }
        let owner = ["ownerText", "longBylineText", "shortBylineText", "bylineText"].lazy
            .compactMap { dict.get($0, "runs", as: [JSON].self) }.first?.first
        var viewCountText = extractText(dict["shortViewCountText"]) ?? extractText(dict["viewCountText"])
        var publishedText = extractText(dict["publishedTimeText"])
        // videoCardRenderer (destination channels such as Gaming) packs both into "90M views · 1 month ago".
        if viewCountText == nil, publishedText == nil, let metadata = extractText(dict["metadataText"]) {
            let parts = metadata.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
            viewCountText = parts[0].isEmpty ? nil : parts[0]
            publishedText = parts.count > 1 ? parts[1] : nil
        }
        let webURL: String? = dict.get("navigationEndpoint", "commandMetadata", "webCommandMetadata", "url")
        let overlays: [JSON] = dict.get("thumbnailOverlays") ?? []
        let styles = overlays.compactMap { $0.get("thumbnailOverlayTimeStatusRenderer", "style", as: String.self) }

        return VideoSummary(
            id: videoId,
            title: extractText(dict["title"]) ?? "Untitled",
            channelId: owner?.get("navigationEndpoint", "browseEndpoint", "browseId") ?? "",
            channelName: owner?.get("text") ?? unknownChannelName,
            channelAvatarURL: extractImageURL(
                dict.get("channelThumbnailSupportedRenderers", "channelThumbnailWithLinkRenderer", "thumbnail", as: Any.self)
            ),
            thumbnailURL: extractImageURL(dict["thumbnail"]),
            durationSeconds: extractText(dict["lengthText"]).flatMap(TimeFormatter.parseDuration),
            viewCountText: viewCountText,
            publishedText: publishedText,
            isShort: webURL?.contains("/shorts/") == true || styles.contains("SHORTS"),
            isLive: styles.contains("LIVE")
        )
    }

    /// The texts of each row of a view model's metadata. Rows without text (badges) don't count.
    private static func metadataRows(in viewModel: JSON) -> [[String]] {
        let rows: [JSON] = viewModel.get("metadata", "contentMetadataViewModel", "metadataRows") ?? []
        return rows
            .map { ($0.get("metadataParts") ?? [JSON]()).compactMap { $0.get("text", "content") } }
            .filter { !$0.isEmpty }
    }

    private static func parseLockupViewModel(_ dict: JSON) -> VideoSummary? {
        guard let contentId: String = dict.get("contentId"), !contentId.isEmpty,
              ["", "LOCKUP_CONTENT_TYPE_VIDEO"].contains(dict.get("contentType") ?? "") else { return nil }
        let metadata: JSON = dict.get("metadata", "lockupMetadataViewModel") ?? [:]

        var video = VideoSummary(
            id: contentId,
            title: metadata.get("title", "content") ?? "Untitled",
            channelId: metadata.get(
                "image", "decoratedAvatarViewModel", "rendererContext", "commandContext", "onTap",
                "innertubeCommand", "browseEndpoint", "browseId"
            ) ?? "",
            channelName: unknownChannelName,
            channelAvatarURL: extractImageURL(
                metadata.get("image", "decoratedAvatarViewModel", "avatar", "avatarViewModel", "image", as: Any.self)
            ),
            thumbnailURL: extractImageURL(dict.get("contentImage", "thumbnailViewModel", "image", as: Any.self))
        )

        // Usually [channel], [views, date]. Channel pages only have the second row.
        var rows = metadataRows(in: metadata)
        if rows.count > 1 || rows.first.map(isViewsAndDateRow) == false {
            video.channelName = rows.removeFirst()[0]
        }
        if let stats = rows.first {
            if stats.count == 1, isPublishedText(stats[0]) {
                video.publishedText = stats[0]
            } else {
                video.viewCountText = stats[0]
                video.publishedText = stats.count > 1 ? stats[1] : nil
            }
        }

        for overlay in dict.get("contentImage", "thumbnailViewModel", "overlays") ?? [JSON]() {
            for badge in overlay.get("thumbnailBottomOverlayViewModel", "badges") ?? [JSON]() {
                guard let text: String = badge.get("thumbnailBadgeViewModel", "text") else { continue }
                if text.uppercased() == "LIVE" {
                    video.isLive = true
                } else if let seconds = TimeFormatter.parseDuration(text) {
                    video.durationSeconds = seconds
                }
            }
        }
        return video
    }

    /// Tells [views, date] from [channel]. Requests always ask for English (`hl=en`).
    /// Livestreams have a single part: "8.3K watching", or "Streamed 13 years ago" once ended.
    private static func isViewsAndDateRow(_ parts: [String]) -> Bool {
        if parts.count > 1 { return true }
        guard let text = parts.first else { return false }
        return isPublishedText(text)
            || text.range(of: #"^(no|[\d.,]+[KMB]?) (views?|watching|waiting)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func isPublishedText(_ text: String) -> Bool {
        text.range(
            of: #"^((streamed|premiered) )?\d+ (second|minute|hour|day|week|month|year)s? ago$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func parseReelRenderer(_ dict: JSON) -> VideoSummary? {
        makeShort(
            id: dict.get("videoId"), title: extractText(dict["headline"]),
            thumbnail: dict["thumbnail"], views: extractText(dict["viewCountText"])
        )
    }

    private static func parseShortsLockup(_ dict: JSON) -> VideoSummary? {
        makeShort(
            id: dict.get("onTap", "innertubeCommand", "reelWatchEndpoint", "videoId"),
            title: dict.get("overlayMetadata", "primaryText", "content"),
            thumbnail: dict["thumbnail"], views: dict.get("overlayMetadata", "secondaryText", "content")
        )
    }

    private static func makeShort(id: String?, title: String?, thumbnail: Any?, views: String?) -> VideoSummary? {
        guard let id, !id.isEmpty else { return nil }
        return VideoSummary(
            id: id, title: title ?? "Short", channelId: "", channelName: "Shorts",
            thumbnailURL: extractImageURL(thumbnail), viewCountText: views, isShort: true
        )
    }

    private static func parseChannelRenderer(_ dict: JSON) -> ChannelSummary? {
        guard let channelId: String = dict.get("channelId"), !channelId.isEmpty else { return nil }
        // YouTube puts the handle in `subscriberCountText` and the subscribers in `videoCountText`, when there are any.
        let handleOrCount = extractText(dict["subscriberCountText"])
        let isHandle = handleOrCount?.hasPrefix("@") == true
        return ChannelSummary(
            id: channelId,
            name: extractText(dict["title"]) ?? unknownChannelName,
            handle: isHandle ? handleOrCount : nil,
            avatarURL: extractImageURL(dict["thumbnail"]),
            subscriberCountText: extractText(dict["videoCountText"]) ?? (isHandle ? nil : handleOrCount),
            descriptionSnippet: extractText(dict["descriptionSnippet"])
        )
    }

    private static func extractMacroMarkersChapters(from panels: [JSON]) -> [VideoChapter] {
        var result: [VideoChapter] = []
        func walk(_ node: Any) {
            if let array = node as? [Any] { array.forEach(walk); return }
            guard let dict = node as? JSON else { return }
            guard let marker: JSON = dict.get("macroMarkersListItemRenderer") else { dict.values.forEach(walk); return }
            if let title = extractText(marker["title"]), !title.isEmpty,
               let seconds = extractText(marker["timeDescription"]).flatMap(TimeFormatter.parseDuration) {
                result.append(VideoChapter(title: title, startSeconds: Double(seconds), thumbnailURL: extractImageURL(marker["thumbnail"])))
            }
        }
        walk(panels)
        return result.sorted { $0.startSeconds < $1.startSeconds }.uniqued { Int($0.startSeconds) }
    }

    private static func firstContinuationToken(in items: [JSON]) -> String? {
        items.lazy.compactMap(extractContinuationToken).first
    }

    private static func extractContinuationToken(from dict: JSON) -> String? {
        dict.get("continuationItemRenderer", "continuationEndpoint", "continuationCommand", "token")
            // Reply threads page with a "Show more replies" button instead of an endpoint.
            ?? dict.get("continuationItemRenderer", "button", "buttonRenderer", "command", "continuationCommand", "token")
    }

    private static func extractText(_ node: Any?) -> String? {
        guard let dict = node as? JSON else { return node as? String }
        if let simple: String = dict.get("simpleText") { return simple }
        let joined = (dict.get("runs") ?? [JSON]()).compactMap { $0.get("text") }.joined()
        return joined.isEmpty ? nil : joined
    }

    /// The largest image of a `thumbnails` or `sources` list.
    private static func extractImageURL(_ node: Any?) -> URL? {
        guard let dict = node as? JSON, let images: [JSON] = dict.get("thumbnails") ?? dict.get("sources") else { return nil }
        return images.last?.get("url").flatMap(normalizeURL)
    }

    private static func normalizeURL(_ raw: String) -> URL? {
        URL(string: raw.hasPrefix("//") ? "https:" + raw : raw)
    }
}
