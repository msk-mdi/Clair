import Foundation

public enum InnerTubeError: Error, LocalizedError, Sendable {
    case invalidURL
    case httpError(Int)
    case unplayable(status: String, reason: String?)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid YouTube endpoint URL."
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

    internal static func parseJSONRoot(from data: Data) throws -> [String: Any] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw InnerTubeError.decodingFailed("Expected root JSON object")
        }
        return root
    }

    internal static func extractVisitorData(from root: [String: Any]) -> String? {
        guard let ctx = root["responseContext"] as? [String: Any],
              let vd = ctx["visitorData"] as? String,
              !vd.isEmpty else {
            return nil
        }
        return vd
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

    internal static func parsePlayer(root: [String: Any]) throws -> (VideoDetails, PlaybackStreams) {

        if let playability = root["playabilityStatus"] as? [String: Any] {
            let status = playability["status"] as? String ?? "UNKNOWN"
            if status != "OK" {
                let reason = playability["reason"] as? String
                    ?? (playability["errorScreen"] as? [String: Any])
                        .flatMap { extractText($0) }
                throw InnerTubeError.unplayable(status: status, reason: reason)
            }
        }

        guard let detailsDict = root["videoDetails"] as? [String: Any] else {
            throw InnerTubeError.decodingFailed("Missing videoDetails")
        }

        let videoId = detailsDict["videoId"] as? String ?? ""
        let title = detailsDict["title"] as? String ?? "Untitled Video"
        let channelId = detailsDict["channelId"] as? String ?? ""
        let author = detailsDict["author"] as? String ?? "Unknown Channel"
        let lengthSeconds = Int(detailsDict["lengthSeconds"] as? String ?? "0") ?? 0
        let viewCount = Int(detailsDict["viewCount"] as? String ?? "")
        let description = detailsDict["shortDescription"] as? String ?? ""
        // Not `isLiveContent`: it stays true once a livestream has ended.
        let isLive = detailsDict["isLive"] as? Bool ?? false
        let thumbnailURL = extractBestThumbnailURL(from: detailsDict["thumbnail"] as? [String: Any])

        // Deliberately ignore root["adPlacements"], root["playerAds"], root["adSlots"]
        let streams = parseStreamingData(root["streamingData"] as? [String: Any])
        let descriptionChapters = extractChaptersFromDescription(description)

        let details = VideoDetails(
            id: videoId,
            title: title,
            channelId: channelId,
            channelName: author,
            thumbnailURL: thumbnailURL,
            durationSeconds: lengthSeconds,
            viewCount: viewCount,
            viewCountText: viewCount.map { NumberFormatterHelper.compact($0) + " views" },
            description: description,
            isLive: isLive,
            chapters: descriptionChapters
        )

        return (details, streams)
    }

    private static func parseStreamingData(_ dict: [String: Any]?) -> PlaybackStreams {
        guard let dict else { return PlaybackStreams() }

        let hlsURL = (dict["hlsManifestUrl"] as? String).flatMap(URL.init(string:))
        var progressive: [MediaStream] = []
        var adaptiveVideo: [MediaStream] = []
        var adaptiveAudio: [MediaStream] = []

        if let formats = dict["formats"] as? [[String: Any]] {
            for item in formats {
                if let stream = parseStream(item) {
                    progressive.append(stream)
                }
            }
        }

        if let adaptive = dict["adaptiveFormats"] as? [[String: Any]] {
            for item in adaptive {
                if let stream = parseStream(item) {
                    if stream.isAudioOnly {
                        adaptiveAudio.append(stream)
                    } else {
                        adaptiveVideo.append(stream)
                    }
                }
            }
        }

        return PlaybackStreams(
            hlsManifestURL: hlsURL,
            progressiveFormats: progressive,
            adaptiveVideoFormats: adaptiveVideo,
            adaptiveAudioFormats: adaptiveAudio
        )
    }

    private static func parseStream(_ item: [String: Any]) -> MediaStream? {
        guard let urlStr = item["url"] as? String, let url = URL(string: urlStr) else {
            return nil
        }
        let itag = item["itag"] as? Int ?? 0
        let mimeType = item["mimeType"] as? String ?? ""
        let qualityLabel = item["qualityLabel"] as? String
        let height = item["height"] as? Int
        let bitrate = item["bitrate"] as? Int
        let isAudio = mimeType.lowercased().hasPrefix("audio/")
        let isDefaultAudio = (item["audioTrack"] as? [String: Any])?["audioIsDefault"] as? Bool

        return MediaStream(
            itag: itag,
            url: url,
            mimeType: mimeType,
            qualityLabel: qualityLabel,
            height: height,
            bitrate: bitrate,
            isAudioOnly: isAudio,
            isDefaultAudio: isDefaultAudio
        )
    }

    // MARK: - /next

    public static func parseNext(data: Data) throws -> NextMetadata {
        try parseNext(root: try parseJSONRoot(from: data))
    }

    internal static func parseNext(root: [String: Any]) throws -> NextMetadata {

        var channelId: String?
        var channelAvatarURL: URL?
        var subscriberCountText: String?
        var viewCountText: String?
        var publishedText: String?
        var chapters: [VideoChapter] = []
        var relatedVideos: [VideoSummary] = []
        var commentsContinuation: String?
        var commentCountText: String?

        // Traverse primary & secondary results
        let twoColumn = ((root["contents"] as? [String: Any])?["twoColumnWatchNextResults"] as? [String: Any])

        if let primaryContents = ((twoColumn?["results"] as? [String: Any])?["results"] as? [String: Any])?["contents"] as? [[String: Any]] {
            for block in primaryContents {
                if let primaryInfo = block["videoPrimaryInfoRenderer"] as? [String: Any] {
                    if let vc = (primaryInfo["viewCount"] as? [String: Any])?["videoViewCountRenderer"] as? [String: Any] {
                        viewCountText = extractText(vc["shortViewCount"]) ?? extractText(vc["viewCount"])
                    }
                    publishedText = extractText(primaryInfo["dateText"]) ?? extractText(primaryInfo["relativeDateText"])
                }
                if let section = block["itemSectionRenderer"] as? [String: Any],
                   section["sectionIdentifier"] as? String == "comment-item-section",
                   let contents = section["contents"] as? [[String: Any]] {
                    commentsContinuation = contents.lazy.compactMap { extractContinuationToken(from: $0) }.first
                }
                if let secondaryInfo = block["videoSecondaryInfoRenderer"] as? [String: Any],
                   let owner = (secondaryInfo["owner"] as? [String: Any])?["videoOwnerRenderer"] as? [String: Any] {
                    channelAvatarURL = extractBestThumbnailURL(from: owner["thumbnail"] as? [String: Any])
                    subscriberCountText = extractText(owner["subscriberCountText"])
                    channelId = (((owner["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any])?["browseId"] as? String)
                }
            }
        }

        if let secondaryResults = ((twoColumn?["secondaryResults"] as? [String: Any])?["secondaryResults"] as? [String: Any])?["results"] as? [[String: Any]] {
            for item in secondaryResults {
                if containsAdRenderer(item) { continue }
                if let compact = item["compactVideoRenderer"] as? [String: Any],
                   let video = parseVideoRenderer(compact) {
                    relatedVideos.append(video)
                } else if let lockup = item["lockupViewModel"] as? [String: Any],
                          let video = parseLockupViewModel(lockup) {
                    relatedVideos.append(video)
                }
            }
        }

        // Chapters from engagementPanels -> macroMarkersListRenderer
        if let panels = root["engagementPanels"] as? [[String: Any]] {
            chapters = extractMacroMarkersChapters(from: panels)
            for panel in panels {
                guard let renderer = panel["engagementPanelSectionListRenderer"] as? [String: Any],
                      renderer["panelIdentifier"] as? String == "engagement-panel-comments-section",
                      let header = (renderer["header"] as? [String: Any])?["engagementPanelTitleHeaderRenderer"] as? [String: Any] else { continue }
                commentCountText = extractText(header["contextualInfo"])
            }
        }

        return NextMetadata(
            channelId: channelId,
            channelAvatarURL: channelAvatarURL,
            subscriberCountText: subscriberCountText,
            viewCountText: viewCountText,
            publishedText: publishedText,
            chapters: chapters,
            relatedVideos: relatedVideos,
            commentsContinuation: commentsContinuation,
            commentCountText: commentCountText
        )
    }

    // MARK: - Comments (/next continuation)

    public static func parseComments(data: Data) throws -> CommentsPage {
        try parseComments(root: try parseJSONRoot(from: data))
    }

    /// Parses a comments page or a replies page. Modern responses carry each comment's content in
    /// `frameworkUpdates` entity mutations, referenced by key from `commentViewModel`; older ones inline a
    /// `commentRenderer`. Both are handled.
    internal static func parseComments(root: [String: Any]) throws -> CommentsPage {
        var entities: [String: [String: Any]] = [:]
        var toolbarStates: [String: [String: Any]] = [:]
        let mutations = ((root["frameworkUpdates"] as? [String: Any])?["entityBatchUpdate"] as? [String: Any])?["mutations"] as? [[String: Any]] ?? []
        for mutation in mutations {
            guard let key = mutation["entityKey"] as? String,
                  let payload = mutation["payload"] as? [String: Any] else { continue }
            if let comment = payload["commentEntityPayload"] as? [String: Any] {
                entities[key] = comment
                if let innerKey = comment["key"] as? String { entities[innerKey] = comment }
            } else if let toolbar = payload["engagementToolbarStateEntityPayload"] as? [String: Any] {
                toolbarStates[key] = toolbar
                if let innerKey = toolbar["key"] as? String { toolbarStates[innerKey] = toolbar }
            }
        }

        var items: [[String: Any]] = []
        let endpoints = (root["onResponseReceivedEndpoints"] as? [[String: Any]] ?? [])
            + (root["onResponseReceivedActions"] as? [[String: Any]] ?? [])
        for endpoint in endpoints {
            for key in ["reloadContinuationItemsCommand", "appendContinuationItemsAction"] {
                if let list = (endpoint[key] as? [String: Any])?["continuationItems"] as? [[String: Any]] {
                    items.append(contentsOf: list)
                }
            }
        }

        var comments: [VideoComment] = []
        var continuation: String?
        var totalCountText: String?
        var sortTokens: [CommentSort: String] = [:]

        for item in items {
            if let header = item["commentsHeaderRenderer"] as? [String: Any] {
                totalCountText = extractText(header["commentsCount"]) ?? extractText(header["countText"])
                let subMenu = ((header["sortMenu"] as? [String: Any])?["sortFilterSubMenuRenderer"] as? [String: Any])?["subMenuItems"] as? [[String: Any]] ?? []
                for (index, entry) in subMenu.enumerated() {
                    guard let token = ((entry["serviceEndpoint"] as? [String: Any])?["continuationCommand"] as? [String: Any])?["token"] as? String else { continue }
                    // Titles are localized; YouTube always lists Top first, then Newest.
                    let sort: CommentSort? = index == 0 ? .top : (index == 1 ? .newest : nil)
                    if let sort { sortTokens[sort] = token }
                }
            } else if let thread = item["commentThreadRenderer"] as? [String: Any] {
                let repliesToken = ((thread["replies"] as? [String: Any])?["commentRepliesRenderer"] as? [String: Any])
                    .flatMap { $0["contents"] as? [[String: Any]] }?
                    .lazy.compactMap { extractContinuationToken(from: $0) }.first
                if let viewModel = (thread["commentViewModel"] as? [String: Any])?["commentViewModel"] as? [String: Any],
                   let comment = parseCommentViewModel(viewModel, entities: entities, toolbarStates: toolbarStates, repliesToken: repliesToken) {
                    comments.append(comment)
                } else if let legacy = (thread["comment"] as? [String: Any])?["commentRenderer"] as? [String: Any],
                          let comment = parseLegacyComment(legacy, repliesToken: repliesToken) {
                    comments.append(comment)
                }
            } else if let viewModel = item["commentViewModel"] as? [String: Any],
                      let comment = parseCommentViewModel(viewModel, entities: entities, toolbarStates: toolbarStates, repliesToken: nil) {
                comments.append(comment)
            } else if let legacy = item["commentRenderer"] as? [String: Any],
                      let comment = parseLegacyComment(legacy, repliesToken: nil) {
                comments.append(comment)
            } else if let token = extractContinuationToken(from: item) {
                continuation = token
            }
        }

        var seen = Set<String>()
        return CommentsPage(
            comments: comments.filter { seen.insert($0.id).inserted },
            continuationToken: continuation,
            totalCountText: totalCountText,
            sortTokens: sortTokens
        )
    }

    private static func parseCommentViewModel(
        _ viewModel: [String: Any],
        entities: [String: [String: Any]],
        toolbarStates: [String: [String: Any]],
        repliesToken: String?
    ) -> VideoComment? {
        guard let key = viewModel["commentKey"] as? String, let entity = entities[key] else { return nil }
        let properties = entity["properties"] as? [String: Any] ?? [:]
        let author = entity["author"] as? [String: Any] ?? [:]
        let toolbar = entity["toolbar"] as? [String: Any] ?? [:]
        guard let id = properties["commentId"] as? String ?? viewModel["commentId"] as? String else { return nil }

        let text = (properties["content"] as? [String: Any])?["content"] as? String ?? ""
        let likes = (toolbar["likeCountNotliked"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        let replies = (toolbar["replyCount"] as? String).flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
        let stateKey = viewModel["toolbarStateKey"] as? String ?? properties["toolbarStateKey"] as? String
        let heartState = stateKey.flatMap { toolbarStates[$0]?["heartState"] as? String }
        let channelId = author["channelId"] as? String

        return VideoComment(
            id: id,
            authorName: author["displayName"] as? String ?? "Unknown",
            authorChannelId: channelId?.isEmpty == false ? channelId : nil,
            authorAvatarURL: (author["avatarThumbnailUrl"] as? String).flatMap(normalizeURL),
            text: text,
            publishedText: properties["publishedTime"] as? String,
            likeCountText: likes,
            replyCountText: replies,
            repliesContinuation: repliesToken,
            isPinned: viewModel["pinnedText"] != nil,
            isCreator: author["isCreator"] as? Bool ?? false,
            isVerified: (author["isVerified"] as? Bool ?? false) || (author["isArtist"] as? Bool ?? false),
            isHearted: heartState == "TOOLBAR_HEART_STATE_HEARTED"
        )
    }

    private static func parseLegacyComment(_ dict: [String: Any], repliesToken: String?) -> VideoComment? {
        guard let id = dict["commentId"] as? String else { return nil }
        let channelId = ((dict["authorEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
        let replyCount = dict["replyCount"] as? Int
        return VideoComment(
            id: id,
            authorName: extractText(dict["authorText"]) ?? "Unknown",
            authorChannelId: channelId,
            authorAvatarURL: extractBestThumbnailURL(from: dict["authorThumbnail"] as? [String: Any]),
            text: extractText(dict["contentText"]) ?? "",
            publishedText: extractText(dict["publishedTimeText"]),
            likeCountText: extractText(dict["voteCount"]),
            replyCountText: replyCount.flatMap { $0 > 0 ? NumberFormatterHelper.compact($0) : nil },
            repliesContinuation: repliesToken,
            isPinned: dict["pinnedCommentBadge"] != nil,
            isCreator: dict["authorIsChannelOwner"] as? Bool ?? false,
            isHearted: dict["creatorHeart"] != nil
        )
    }

    // MARK: - /search

    public static func parseSearch(data: Data) throws -> SearchPage {
        try parseSearch(root: try parseJSONRoot(from: data))
    }

    internal static func parseSearch(root: [String: Any]) throws -> SearchPage {

        var items: [SearchItem] = []
        var continuation: String?

        collectSearchItems(from: root, items: &items, continuation: &continuation)
        return SearchPage(items: deduplicateSearchItems(items), continuationToken: continuation)
    }

    // MARK: - /browse

    public static func parseBrowse(data: Data) throws -> BrowsePage {
        try parseBrowse(root: try parseJSONRoot(from: data))
    }

    internal static func parseBrowse(root: [String: Any]) throws -> BrowsePage {

        var videos: [VideoSummary] = []
        var continuation: String?
        var channelHeader: ChannelSummary?
        var bannerURL: URL?

        if let header = root["header"] as? [String: Any] {
            if let c4 = header["c4TabbedHeaderRenderer"] as? [String: Any] {
                let id = c4["channelId"] as? String ?? ""
                let name = c4["title"] as? String ?? ""
                let handle = extractText(c4["channelHandleText"])
                let subs = extractText(c4["subscriberCountText"])
                let avatar = extractBestThumbnailURL(from: c4["avatar"] as? [String: Any])
                bannerURL = extractBestThumbnailURL(from: c4["banner"] as? [String: Any])
                if !name.isEmpty {
                    channelHeader = ChannelSummary(id: id, name: name, handle: handle, avatarURL: avatar, subscriberCountText: subs)
                }
            } else if let pageHeader = (header["pageHeaderRenderer"] as? [String: Any])?["content"] as? [String: Any],
                      let vm = pageHeader["pageHeaderViewModel"] as? [String: Any] {
                let title = ((vm["title"] as? [String: Any])?["dynamicTextViewModel"] as? [String: Any])
                    .flatMap { ($0["text"] as? [String: Any])?["content"] as? String } ?? ""
                let avatarSources = (((((vm["image"] as? [String: Any])?["decoratedAvatarViewModel"] as? [String: Any])?["avatar"] as? [String: Any])?["avatarViewModel"] as? [String: Any])?["image"] as? [String: Any])?["sources"] as? [[String: Any]]
                let avatar = avatarSources?.last.flatMap { $0["url"] as? String }.flatMap(normalizeURL)
                let bannerSources = ((vm["banner"] as? [String: Any])?["imageBannerViewModel"] as? [String: Any])
                    .flatMap { ($0["image"] as? [String: Any])?["sources"] as? [[String: Any]] }
                bannerURL = bannerSources?.last.flatMap { $0["url"] as? String }.flatMap(normalizeURL)
                let id = (((root["metadata"] as? [String: Any])?["channelMetadataRenderer"] as? [String: Any])?["externalId"] as? String) ?? ""
                var handle: String?
                var subs: String?
                if let rows = ((vm["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any])?["metadataRows"] as? [[String: Any]] {
                    for row in rows {
                        for part in row["metadataParts"] as? [[String: Any]] ?? [] {
                            guard let content = (part["text"] as? [String: Any])?["content"] as? String else { continue }
                            if handle == nil, content.hasPrefix("@") {
                                handle = content
                            } else if subs == nil, content.localizedCaseInsensitiveContains("subscriber") {
                                subs = content
                            }
                        }
                    }
                }
                if !title.isEmpty {
                    channelHeader = ChannelSummary(id: id, name: title, handle: handle, avatarURL: avatar, subscriberCountText: subs)
                }
            }
        }

        collectBrowseVideos(from: root, videos: &videos, continuation: &continuation)
        if let channelHeader {
            videos = videos.map { fillingChannel(of: $0, from: channelHeader) }
        }
        return BrowsePage(
            videos: deduplicateVideos(videos),
            channelHeader: channelHeader,
            bannerURL: bannerURL,
            continuationToken: continuation
        )
    }

    /// Channel pages leave the channel out of each video, so it comes from the page header.
    /// Continuation pages have no header either: callers fill it in from the first page.
    public static func fillingChannel(of video: VideoSummary, from header: ChannelSummary) -> VideoSummary {
        guard video.channelName == unknownChannelName,
              video.channelId.isEmpty || video.channelId == header.id else { return video }
        return VideoSummary(
            id: video.id,
            title: video.title,
            channelId: header.id,
            channelName: header.name,
            channelAvatarURL: video.channelAvatarURL ?? header.avatarURL,
            thumbnailURL: video.thumbnailURL,
            durationSeconds: video.durationSeconds,
            viewCountText: video.viewCountText,
            publishedText: video.publishedText,
            publishedDate: video.publishedDate,
            isShort: video.isShort,
            isLive: video.isLive
        )
    }

    // MARK: - Description Chapters

    public static func extractChaptersFromDescription(_ description: String) -> [VideoChapter] {
        guard let regex = chapterRegex else { return [] }
        let nsRange = NSRange(description.startIndex..<description.endIndex, in: description)
        let matches = regex.matches(in: description, range: nsRange)

        var chapters: [VideoChapter] = []
        for match in matches {
            guard match.numberOfRanges >= 5,
                  let minRange = Range(match.range(at: 2), in: description),
                  let secRange = Range(match.range(at: 3), in: description),
                  let titleRange = Range(match.range(at: 4), in: description),
                  let minutes = Int(description[minRange]),
                  let seconds = Int(description[secRange]) else { continue }

            var hours = 0
            if match.range(at: 1).location != NSNotFound,
               let hourRange = Range(match.range(at: 1), in: description) {
                hours = Int(description[hourRange]) ?? 0
            }
            let totalSeconds = Double(hours * 3600 + minutes * 60 + seconds)
            let title = String(description[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                chapters.append(VideoChapter(title: title, startSeconds: totalSeconds))
            }
        }

        let sorted = chapters.sorted { $0.startSeconds < $1.startSeconds }
        return sorted.count >= 2 ? sorted : []
    }

    // MARK: - Recursive Traversal Helpers

    private static func containsAdRenderer(_ dict: [String: Any]) -> Bool {
        if dict.count < adRendererKeys.count {
            for key in dict.keys {
                if adRendererKeys.contains(key) { return true }
            }
            return false
        }
        for key in adRendererKeys {
            if dict[key] != nil { return true }
        }
        return false
    }

    private static func collectSearchItems(from node: Any, items: inout [SearchItem], continuation: inout String?) {
        if let array = node as? [Any] {
            for element in array {
                collectSearchItems(from: element, items: &items, continuation: &continuation)
            }
            return
        }
        guard let dict = node as? [String: Any] else { return }
        if containsAdRenderer(dict) { return }

        if let videoDict = dict["videoRenderer"] as? [String: Any],
           let video = parseVideoRenderer(videoDict) {
            items.append(.video(video))
            return
        }
        if let lockup = dict["lockupViewModel"] as? [String: Any],
           let video = parseLockupViewModel(lockup) {
            items.append(.video(video))
            return
        }
        if let reelDict = dict["reelItemRenderer"] as? [String: Any],
           let video = parseReelRenderer(reelDict) {
            items.append(.video(video))
            return
        }
        if let shortsVM = dict["shortsLockupViewModel"] as? [String: Any],
           let video = parseShortsLockup(shortsVM) {
            items.append(.video(video))
            return
        }
        if let channelDict = dict["channelRenderer"] as? [String: Any],
           let channel = parseChannelRenderer(channelDict) {
            items.append(.channel(channel))
            return
        }
        if continuation == nil, let token = extractContinuationToken(from: dict) {
            continuation = token
        }

        for (key, value) in dict {
            if adRendererKeys.contains(key) || skippedTraversalKeys.contains(key) { continue }
            collectSearchItems(from: value, items: &items, continuation: &continuation)
        }
    }

    private static func collectBrowseVideos(from node: Any, videos: inout [VideoSummary], continuation: inout String?) {
        if let array = node as? [Any] {
            for element in array {
                collectBrowseVideos(from: element, videos: &videos, continuation: &continuation)
            }
            return
        }
        guard let dict = node as? [String: Any] else { return }
        if containsAdRenderer(dict) { return }

        if let videoDict = dict["videoRenderer"] as? [String: Any]
            ?? dict["gridVideoRenderer"] as? [String: Any]
            ?? dict["videoCardRenderer"] as? [String: Any],
           let video = parseVideoRenderer(videoDict) {
            videos.append(video)
            return
        }
        if let lockup = dict["lockupViewModel"] as? [String: Any],
           let video = parseLockupViewModel(lockup) {
            videos.append(video)
            return
        }
        if let reelDict = dict["reelItemRenderer"] as? [String: Any],
           let video = parseReelRenderer(reelDict) {
            videos.append(video)
            return
        }
        if let shortsVM = dict["shortsLockupViewModel"] as? [String: Any],
           let video = parseShortsLockup(shortsVM) {
            videos.append(video)
            return
        }
        if continuation == nil, let token = extractContinuationToken(from: dict) {
            continuation = token
        }

        for (key, value) in dict {
            if adRendererKeys.contains(key) || skippedTraversalKeys.contains(key) { continue }
            collectBrowseVideos(from: value, videos: &videos, continuation: &continuation)
        }
    }

    private static func parseVideoRenderer(_ dict: [String: Any]) -> VideoSummary? {
        guard let videoId = dict["videoId"] as? String, !videoId.isEmpty else { return nil }
        let title = extractText(dict["title"]) ?? "Untitled"
        let ownerRuns = ((dict["ownerText"] as? [String: Any])?["runs"] as? [[String: Any]])
            ?? ((dict["longBylineText"] as? [String: Any])?["runs"] as? [[String: Any]])
            ?? ((dict["shortBylineText"] as? [String: Any])?["runs"] as? [[String: Any]])
            ?? ((dict["bylineText"] as? [String: Any])?["runs"] as? [[String: Any]])
        let channelName = ownerRuns?.first?["text"] as? String ?? unknownChannelName
        let channelId = (((ownerRuns?.first?["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any])?["browseId"] as? String) ?? ""
        let avatar = extractBestThumbnailURL(from: (((dict["channelThumbnailSupportedRenderers"] as? [String: Any])?["channelThumbnailWithLinkRenderer"] as? [String: Any])?["thumbnail"] as? [String: Any]))
        let thumbnail = extractBestThumbnailURL(from: dict["thumbnail"] as? [String: Any])
        let lengthText = extractText(dict["lengthText"])
        let durationSeconds = lengthText.flatMap(TimeFormatter.parseDuration)
        var viewCountText = extractText(dict["shortViewCountText"]) ?? extractText(dict["viewCountText"])
        var publishedText = extractText(dict["publishedTimeText"])
        // videoCardRenderer (destination channels such as Gaming) packs both into "90M views · 1 month ago".
        if viewCountText == nil, publishedText == nil, let metadata = extractText(dict["metadataText"]) {
            let parts = metadata.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
            viewCountText = parts.first.flatMap { $0.isEmpty ? nil : $0 }
            publishedText = parts.count > 1 ? parts[1] : nil
        }

        var isShort = false
        var isLive = false
        if let webURL = (((dict["navigationEndpoint"] as? [String: Any])?["commandMetadata"] as? [String: Any])?["webCommandMetadata"] as? [String: Any])?["url"] as? String,
           webURL.contains("/shorts/") {
            isShort = true
        }
        if let overlays = dict["thumbnailOverlays"] as? [[String: Any]] {
            for overlay in overlays {
                if let timeStatus = overlay["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
                   let style = timeStatus["style"] as? String {
                    if style == "SHORTS" { isShort = true }
                    if style == "LIVE" { isLive = true }
                }
            }
        }

        return VideoSummary(
            id: videoId,
            title: title,
            channelId: channelId,
            channelName: channelName,
            channelAvatarURL: avatar,
            thumbnailURL: thumbnail,
            durationSeconds: durationSeconds,
            viewCountText: viewCountText,
            publishedText: publishedText,
            isShort: isShort,
            isLive: isLive
        )
    }

    private static func parseLockupViewModel(_ dict: [String: Any]) -> VideoSummary? {
        guard let contentId = dict["contentId"] as? String, !contentId.isEmpty else { return nil }
        let contentType = dict["contentType"] as? String ?? ""
        if !contentType.isEmpty && contentType != "LOCKUP_CONTENT_TYPE_VIDEO" {
            return nil
        }

        let metadataVM = (dict["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
        let title = ((metadataVM?["title"] as? [String: Any])?["content"] as? String) ?? "Untitled"

        var channelName = unknownChannelName
        var viewCountText: String?
        var publishedText: String?
        if let rows = ((metadataVM?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any])?["metadataRows"] as? [[String: Any]] {
            // Rows without text (badges) don't count.
            var textRows = rows
                .map { row in
                    (row["metadataParts"] as? [[String: Any]] ?? [])
                        .compactMap { ($0["text"] as? [String: Any])?["content"] as? String }
                }
                .filter { !$0.isEmpty }
            // Usually [channel], [views, date]. Channel pages only have the second row.
            if textRows.count > 1 || textRows.first.map(isViewsAndDateRow) == false {
                channelName = textRows.removeFirst()[0]
            }
            if let stats = textRows.first {
                if stats.count == 1, isPublishedText(stats[0]) {
                    publishedText = stats[0]
                } else {
                    viewCountText = stats[0]
                    publishedText = stats.count > 1 ? stats[1] : nil
                }
            }
        }

        let thumbSources = (((dict["contentImage"] as? [String: Any])?["thumbnailViewModel"] as? [String: Any])?["image"] as? [String: Any])?["sources"] as? [[String: Any]]
        let thumbnail = thumbSources?.last.flatMap { $0["url"] as? String }.flatMap(normalizeURL)

        let avatarSources = (((((metadataVM?["image"] as? [String: Any])?["decoratedAvatarViewModel"] as? [String: Any])?["avatar"] as? [String: Any])?["avatarViewModel"] as? [String: Any])?["image"] as? [String: Any])?["sources"] as? [[String: Any]]
        let avatar = avatarSources?.last.flatMap { $0["url"] as? String }.flatMap(normalizeURL)

        let channelId = (((((metadataVM?["image"] as? [String: Any])?["decoratedAvatarViewModel"] as? [String: Any])?["rendererContext"] as? [String: Any])?["commandContext"] as? [String: Any])?["onTap"] as? [String: Any])
            .flatMap { ($0["innertubeCommand"] as? [String: Any])?["browseEndpoint"] as? [String: Any] }
            .flatMap { $0["browseId"] as? String } ?? ""

        var durationSeconds: Int?
        var isLive = false
        if let overlays = ((dict["contentImage"] as? [String: Any])?["thumbnailViewModel"] as? [String: Any])?["overlays"] as? [[String: Any]] {
            for overlay in overlays {
                if let badges = (overlay["thumbnailBottomOverlayViewModel"] as? [String: Any])?["badges"] as? [[String: Any]] {
                    for badge in badges {
                        if let text = (badge["thumbnailBadgeViewModel"] as? [String: Any])?["text"] as? String {
                            if text.uppercased() == "LIVE" {
                                isLive = true
                            } else if let secs = TimeFormatter.parseDuration(text) {
                                durationSeconds = secs
                            }
                        }
                    }
                }
            }
        }

        return VideoSummary(
            id: contentId,
            title: title,
            channelId: channelId,
            channelName: channelName,
            channelAvatarURL: avatar,
            thumbnailURL: thumbnail,
            durationSeconds: durationSeconds,
            viewCountText: viewCountText,
            publishedText: publishedText,
            isShort: false,
            isLive: isLive
        )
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

    private static func parseReelRenderer(_ dict: [String: Any]) -> VideoSummary? {
        guard let videoId = dict["videoId"] as? String, !videoId.isEmpty else { return nil }
        let title = extractText(dict["headline"]) ?? "Short"
        let thumbnail = extractBestThumbnailURL(from: dict["thumbnail"] as? [String: Any])
        let viewCountText = extractText(dict["viewCountText"])
        return VideoSummary(
            id: videoId,
            title: title,
            channelId: "",
            channelName: "Shorts",
            thumbnailURL: thumbnail,
            viewCountText: viewCountText,
            isShort: true
        )
    }

    private static func parseShortsLockup(_ dict: [String: Any]) -> VideoSummary? {
        guard let videoId = (((dict["onTap"] as? [String: Any])?["innertubeCommand"] as? [String: Any])?["reelWatchEndpoint"] as? [String: Any])?["videoId"] as? String,
              !videoId.isEmpty else { return nil }
        let title = (((dict["overlayMetadata"] as? [String: Any])?["primaryText"] as? [String: Any])?["content"] as? String) ?? "Short"
        let views = (((dict["overlayMetadata"] as? [String: Any])?["secondaryText"] as? [String: Any])?["content"] as? String)
        let sources = ((dict["thumbnail"] as? [String: Any])?["sources"] as? [[String: Any]])
        let thumbnail = sources?.last.flatMap { $0["url"] as? String }.flatMap(normalizeURL)
        return VideoSummary(
            id: videoId,
            title: title,
            channelId: "",
            channelName: "Shorts",
            thumbnailURL: thumbnail,
            viewCountText: views,
            isShort: true
        )
    }

    private static func parseChannelRenderer(_ dict: [String: Any]) -> ChannelSummary? {
        guard let channelId = dict["channelId"] as? String, !channelId.isEmpty else { return nil }
        let name = extractText(dict["title"]) ?? "Unknown Channel"
        let avatar = extractBestThumbnailURL(from: dict["thumbnail"] as? [String: Any])
        let handle = extractText(dict["subscriberCountText"])
        // YouTube puts the handle in `subscriberCountText` and the subscribers in `videoCountText`, when there are any.
        let subs = extractText(dict["videoCountText"]) ?? (handle?.hasPrefix("@") == true ? nil : handle)
        let snippet = extractText(dict["descriptionSnippet"])
        return ChannelSummary(
            id: channelId,
            name: name,
            handle: handle?.hasPrefix("@") == true ? handle : nil,
            avatarURL: avatar,
            subscriberCountText: subs,
            descriptionSnippet: snippet
        )
    }

    private static func extractMacroMarkersChapters(from panels: [[String: Any]]) -> [VideoChapter] {
        var result: [VideoChapter] = []
        func walk(_ node: Any) {
            if let arr = node as? [Any] { arr.forEach(walk); return }
            guard let dict = node as? [String: Any] else { return }
            if let marker = dict["macroMarkersListItemRenderer"] as? [String: Any] {
                let title = extractText(marker["title"]) ?? ""
                let timeStr = extractText(marker["timeDescription"]) ?? ""
                let thumb = extractBestThumbnailURL(from: marker["thumbnail"] as? [String: Any])
                if !title.isEmpty, let secs = TimeFormatter.parseDuration(timeStr) {
                    result.append(VideoChapter(title: title, startSeconds: Double(secs), thumbnailURL: thumb))
                }
                return
            }
            for (_, v) in dict { walk(v) }
        }
        walk(panels)
        var seenStarts = Set<Int>()
        return result
            .sorted { $0.startSeconds < $1.startSeconds }
            .filter { seenStarts.insert(Int($0.startSeconds)).inserted }
    }

    private static func extractContinuationToken(from dict: [String: Any]) -> String? {
        guard let item = dict["continuationItemRenderer"] as? [String: Any] else { return nil }
        if let token = ((item["continuationEndpoint"] as? [String: Any])?["continuationCommand"] as? [String: Any])?["token"] as? String {
            return token
        }
        // Reply threads page with a "Show more replies" button instead of an endpoint.
        if let token = ((((item["button"] as? [String: Any])?["buttonRenderer"] as? [String: Any])?["command"] as? [String: Any])?["continuationCommand"] as? [String: Any])?["token"] as? String {
            return token
        }
        return nil
    }

    private static func extractText(_ node: Any?) -> String? {
        guard let dict = node as? [String: Any] else { return node as? String }
        if let simple = dict["simpleText"] as? String { return simple }
        if let runs = dict["runs"] as? [[String: Any]] {
            let joined = runs.compactMap { $0["text"] as? String }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    private static func extractBestThumbnailURL(from dict: [String: Any]?) -> URL? {
        guard let thumbnails = dict?["thumbnails"] as? [[String: Any]],
              let best = thumbnails.last,
              let urlStr = best["url"] as? String else { return nil }
        return normalizeURL(urlStr)
    }

    private static func normalizeURL(_ raw: String) -> URL? {
        if raw.hasPrefix("//") {
            return URL(string: "https:" + raw)
        }
        return URL(string: raw)
    }

    private static func deduplicateVideos(_ videos: [VideoSummary]) -> [VideoSummary] {
        var seen = Set<String>()
        return videos.filter { seen.insert($0.id).inserted }
    }

    private static func deduplicateSearchItems(_ items: [SearchItem]) -> [SearchItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }
}
