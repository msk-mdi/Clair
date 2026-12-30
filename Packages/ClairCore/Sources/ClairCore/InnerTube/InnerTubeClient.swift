import Foundation
import OSLog

private let innerTubeLogger = Logger(subsystem: "com.clair.Clair", category: "InnerTubeClient")

public actor InnerTubeClient {
    private let session: URLSession
    /// Reads media files. Shared with the player, so its first read reuses the connection of the probe.
    private let streamSession: URLSession
    private var visitorData: String?
    private var visitorDataTask: Task<String?, Never>?

    public init(session: URLSession = .shared, streamSession: URLSession? = nil) {
        self.session = session
        self.streamSession = streamSession ?? session
    }

    /// Gets the visitorData that the first `/player` request needs ahead of time.
    public func prepare() async {
        await ensureVisitorData()
    }

    private typealias Playable = (details: VideoDetails, streams: PlaybackStreams)

    private enum PlayerAttemptOutcome: Sendable {
        case verified(Playable)
        case unverified(Playable)
        case failed(Error)
    }

    public func fetchPlayer(videoId: String) async throws -> (VideoDetails, PlaybackStreams) {
        var lastError: Error = InnerTubeError.unplayable(status: "UNKNOWN", reason: "No playable stream found.")
        var unverifiedFallback: Playable?

        // VISIONOS serves complete streams but only with visitorData. About one fresh
        // visitorData in five is rejected for good (HTTP 400), so replace it several times in that case, else once.
        attempts: for attempt in 0..<5 {
            if attempt == 0 {
                await ensureVisitorData()
            } else {
                await replaceVisitorData()
            }
            switch await attemptPlayer(videoId: videoId, profile: .visionOS) {
            case .verified(let playable):
                return playable
            case .unverified(let playable):
                unverifiedFallback = playable
            case .failed(let error):
                lastError = error
                try Task.checkCancellation()
                if case InnerTubeError.httpError(400) = error { continue attempts }
            }
            try Task.checkCancellation()
            if attempt >= 1 { break }
        }

        // ANDROID includes a fully readable progressive itag=18 in only ~half of its responses (seemingly at random).
        // Batch 2 concurrent ANDROID attempts at a time (up to 5 total) to cut median startup latency before falling back.
        let fallbacks: [(InnerTubeClientProfile, count: Int)] = [
            (.android, 2), (.android, 2), (.android, 1), (.androidVR, 1), (.tvEmbedded, 1), (.ios, 1)
        ]
        for (profile, count) in fallbacks {
            try Task.checkCancellation()
            let verified = await withTaskGroup(of: PlayerAttemptOutcome.self) { group -> Playable? in
                for _ in 0..<count {
                    group.addTask { await self.attemptPlayer(videoId: videoId, profile: profile) }
                }
                for await outcome in group {
                    switch outcome {
                    case .verified(let playable):
                        group.cancelAll()
                        return playable
                    case .unverified(let playable):
                        unverifiedFallback = unverifiedFallback ?? playable
                    case .failed(let error):
                        lastError = error
                    }
                }
                return nil
            }
            if let verified { return verified }
        }

        try Task.checkCancellation()
        if let unverifiedFallback { return unverifiedFallback }
        throw lastError
    }

    private func attemptPlayer(videoId: String, profile: InnerTubeClientProfile) async -> PlayerAttemptOutcome {
        do {
            let root = try await post(
                "player",
                ["videoId": videoId, "contentCheckOk": true, "racyCheckOk": true],
                profile: profile,
                sendsVisitorData: profile.sendsVisitorDataToPlayer
            )
            var (details, streams) = try InnerTubeParsers.parsePlayer(root: root)
            streams.userAgent = profile.userAgent
            innerTubeLogger.notice("Profile \(profile.clientName, privacy: .public) parsed: hls=\(streams.hlsManifestURL != nil) prog=\(streams.progressiveFormats.count) adaptiveVideo=\(streams.adaptiveVideoFormats.count) adaptiveAudio=\(streams.adaptiveAudioFormats.count)")

            if let hls = streams.hlsManifestURL, await isHLSPlayable(manifestURL: hls, userAgent: profile.userAgent) {
                innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) HLS stream")
                return .verified((details, streams))
            }

            let video = streams.adaptiveMP4VideoStream(maxHeight: nil)
            let audio = streams.bestAudioStream
            let progressive = streams.bestProgressiveStream
            // Video and audio are only useful together.
            async let videoOK = isStreamReachable(audio == nil ? nil : video, userAgent: profile.userAgent)
            async let audioOK = isStreamReachable(video == nil ? nil : audio, userAgent: profile.userAgent)
            async let progressiveOK = isStreamReachable(progressive, userAgent: profile.userAgent)

            if await videoOK, await audioOK {
                innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) adaptive streams video itag=\(video?.itag ?? 0) audio itag=\(audio?.itag ?? 0)")
                streams.hlsManifestURL = nil
                return .verified((details, streams))
            }
            if await progressiveOK {
                innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) progressive stream itag=\(progressive?.itag ?? 0) mime=\(progressive?.mimeType ?? "", privacy: .public)")
                // Adaptive streams failed the probe above: drop them so the player doesn't pick a stream that stalls mid-video.
                return .verified((details, PlaybackStreams(progressiveFormats: streams.progressiveFormats, userAgent: profile.userAgent)))
            }

            if streams.hlsManifestURL != nil || progressive != nil || streams.bestAdaptiveMP4VideoStream != nil || audio != nil {
                return .unverified((details, streams))
            }
            return .failed(InnerTubeError.unplayable(status: "UNKNOWN", reason: "No playable stream found."))
        } catch {
            innerTubeLogger.error("Profile \(profile.clientName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return .failed(error)
        }
    }

    private func isStreamReachable(_ stream: MediaStream?, userAgent: String) async -> Bool {
        // Probe exactly like YouTubeResourceLoader fetches: `&range=` query parameter, not the Range header.
        // Probe near the end: URLs lacking a PO token serve the first ~minute of media, then return 403.
        // Without a length only the start could be probed, and that passes even for URLs that are cut off.
        guard let url = stream?.url,
              let length = await StreamChunks.totalLength(of: url, userAgent: userAgent, session: streamSession, timeout: 6),
              length > 0 else { return false }
        let start = length > 131_072 ? length / 100 * 95 : 0
        let probe = StreamChunks.rangeURL(url, start: start, end: min(start + 4_095, length - 1))
        guard let (data, response) = try? await streamSession.data(for: URLRequest(url: probe, userAgent: userAgent, timeout: 6)),
              response.isSuccess, !data.isEmpty else { return false }
        let mime = response.mimeType?.lowercased() ?? ""
        return !mime.contains("text/html") && !mime.contains("webm")
    }

    /// Follows master playlist → variant → last segment. A readable manifest alone proves nothing:
    /// without a PO token some clients get a manifest whose segments return 403.
    private func isHLSPlayable(manifestURL: URL, userAgent: String) async -> Bool {
        func playlistEntries(_ url: URL) async -> [URL] {
            let request = URLRequest(url: url, userAgent: userAgent, timeout: 6)
            guard let (data, response) = try? await session.data(for: request), response.isSuccess else { return [] }
            return InnerTubeParsers.hlsPlaylistURLs(in: String(decoding: data, as: UTF8.self), relativeTo: url)
        }

        guard let variant = await playlistEntries(manifestURL).first,
              let segment = await playlistEntries(variant).last,
              // Only the status matters: stop before downloading the segment.
              let (bytes, response) = try? await session.bytes(for: URLRequest(url: segment, userAgent: userAgent, timeout: 6))
        else { return false }
        bytes.task.cancel()
        return response.isSuccess
    }

    public func fetchNext(videoId: String) async throws -> NextMetadata {
        try InnerTubeParsers.parseNext(root: try await post("next", ["videoId": videoId]))
    }

    public func search(query: String, filter: SearchFilter = .all, continuation: String? = nil) async throws -> SearchPage {
        var body = ["query": query]
        body["params"] = filter.innerTubeParams
        return try InnerTubeParsers.parseSearch(root: try await post("search", continuation.map { ["continuation": $0] } ?? body))
    }

    public func fetchBrowse(browseId: String, params: String? = nil, continuation: String? = nil) async throws -> BrowsePage {
        var body = ["browseId": browseId]
        body["params"] = params
        return try InnerTubeParsers.parseBrowse(root: try await post("browse", continuation.map { ["continuation": $0] } ?? body))
    }

    /// Fetches the Discover feed with resilient fallbacks:
    /// 1. Home feed (`FEwhat_to_watch`)
    /// 2. Explore feed (`FEexplore`)
    /// 3. Popular search fallback if YouTube restricts anonymous browse feeds
    public func fetchDiscoverFeed(continuation: String? = nil) async throws -> BrowsePage {
        if let continuation {
            return try await fetchBrowse(browseId: "FEwhat_to_watch", continuation: continuation)
        }

        // Started right away, since both feeds are usually empty without an account. Returning early cancels it.
        async let fallbackSearch = search(query: "featured documentaries technology science music", filter: .videos)

        for browseId in ["FEwhat_to_watch", "FEexplore"] {
            if let page = try? await fetchBrowse(browseId: browseId), !page.videos.isEmpty {
                return page
            }
        }

        return BrowsePage(videos: try await fallbackSearch.items.compactMap(\.video))
    }

    /// Loads one Discover category. `.home` keeps the home-feed fallbacks; the others browse YouTube's
    /// destination channels (Music, Gaming, News…), whose home tabs are curated shelves of popular videos.
    public func fetchDiscoverCategory(_ category: DiscoverCategory, continuation: String? = nil) async throws -> BrowsePage {
        guard let browseId = category.browseId else {
            return try await fetchDiscoverFeed(continuation: continuation)
        }
        return try await fetchBrowse(browseId: browseId, continuation: continuation)
    }

    /// Loads a page of comments or replies. Pass `VideoDetails.commentsContinuation` for the first page,
    /// then a page's `continuationToken`, a `sortTokens` value, or a comment's `repliesContinuation`.
    public func fetchComments(continuation: String) async throws -> CommentsPage {
        try InnerTubeParsers.parseComments(root: try await post("next", ["continuation": continuation]))
    }

    public func fetchChannelVideos(channelId: String, continuation: String? = nil) async throws -> BrowsePage {
        if let continuation {
            return try await fetchBrowse(browseId: channelId, continuation: continuation)
        }
        // EgZ2aWRlb3PyBgQKAjoA selects the channel's Videos tab
        if let page = try? await fetchBrowse(browseId: channelId, params: "EgZ2aWRlb3PyBgQKAjoA"),
           !page.videos.isEmpty || page.channelHeader != nil {
            return page
        }
        return try await fetchBrowse(browseId: channelId)
    }

    private func post(
        _ endpoint: String,
        _ fields: JSON,
        profile: InnerTubeClientProfile = .web,
        sendsVisitorData: Bool = true
    ) async throws -> JSON {
        let sentVisitorData = sendsVisitorData ? visitorData : nil
        var request = URLRequest(
            url: URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!,
            userAgent: profile.userAgent,
            timeout: 15
        )
        request.httpMethod = "POST"
        for (key, value) in profile.headers(visitorData: sentVisitorData) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // Also keep the session's YouTube visitor cookies off this request.
        if !sendsVisitorData { request.httpShouldHandleCookies = false }
        let context = ["context": profile.contextDictionary(visitorData: sentVisitorData)]
        request.httpBody = try JSONSerialization.data(withJSONObject: fields.merging(context) { $1 })

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !http.isSuccess { throw InnerTubeError.httpError(http.statusCode) }
        let root = try InnerTubeParsers.parseJSONRoot(from: data)
        if visitorData == nil { visitorData = InnerTubeParsers.extractVisitorData(from: root) }
        return root
    }

    private func ensureVisitorData() async {
        guard visitorData == nil else { return }
        let task = visitorDataTask ?? Task { await self.requestVisitorData() }
        visitorDataTask = task
        let fresh = await task.value
        visitorDataTask = nil
        if visitorData == nil { visitorData = fresh }
    }

    private func replaceVisitorData() async {
        if let fresh = await requestVisitorData() { visitorData = fresh }
    }

    private func requestVisitorData() async -> String? {
        (try? await post("visitor_id", [:], sendsVisitorData: false)).flatMap(InnerTubeParsers.extractVisitorData)
    }
}
