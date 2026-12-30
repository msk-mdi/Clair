import Foundation
import OSLog

private let innerTubeLogger = Logger(subsystem: "com.clair.Clair", category: "InnerTubeClient")

public actor InnerTubeClient {
    private let session: URLSession
    /// Reads media files. Shared with the player, so its first read reuses the connection of the probe.
    private let streamSession: URLSession
    private let baseURL = "https://www.youtube.com/youtubei/v1"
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

    private enum PlayerAttemptOutcome: Sendable {
        case verified(VideoDetails, PlaybackStreams)
        case unverified(VideoDetails, PlaybackStreams)
        case failed(Error)
    }

    public func fetchPlayer(videoId: String) async throws -> (VideoDetails, PlaybackStreams) {
        var lastError: Error = InnerTubeError.unplayable(status: "UNKNOWN", reason: "No playable stream found.")
        var unverifiedFallback: (VideoDetails, PlaybackStreams)?

        // VISIONOS serves complete streams but only with visitorData. About one fresh
        // visitorData in five is rejected for good (HTTP 400), so replace it several times in that case, else once.
        attempts: for attempt in 0..<5 {
            if attempt == 0 {
                await ensureVisitorData()
            } else {
                await replaceVisitorData()
            }
            switch await attemptPlayer(videoId: videoId, profile: .visionOS) {
            case .verified(let details, let streams):
                return (details, streams)
            case .unverified(let details, let streams):
                unverifiedFallback = (details, streams)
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
        let androidBatches = [2, 2, 1]
        for batchSize in androidBatches {
            try Task.checkCancellation()
            if let verified = await runParallelPlayerBatch(
                videoId: videoId,
                profile: .android,
                count: batchSize,
                unverifiedFallback: &unverifiedFallback,
                lastError: &lastError
            ) {
                return verified
            }
            try Task.checkCancellation()
        }

        for profile in [InnerTubeClientProfile.androidVR, .tvEmbedded, .ios] {
            try Task.checkCancellation()
            switch await attemptPlayer(videoId: videoId, profile: profile) {
            case .verified(let details, let streams):
                return (details, streams)
            case .unverified(let details, let streams):
                if unverifiedFallback == nil {
                    unverifiedFallback = (details, streams)
                }
            case .failed(let error):
                lastError = error
            }
            try Task.checkCancellation()
        }

        try Task.checkCancellation()
        if let fallback = unverifiedFallback {
            return fallback
        }
        throw lastError
    }

    private func runParallelPlayerBatch(
        videoId: String,
        profile: InnerTubeClientProfile,
        count: Int,
        unverifiedFallback: inout (VideoDetails, PlaybackStreams)?,
        lastError: inout Error
    ) async -> (VideoDetails, PlaybackStreams)? {
        if count <= 1 {
            switch await attemptPlayer(videoId: videoId, profile: profile) {
            case .verified(let details, let streams):
                return (details, streams)
            case .unverified(let details, let streams):
                if unverifiedFallback == nil { unverifiedFallback = (details, streams) }
            case .failed(let error):
                lastError = error
            }
            return nil
        }

        return await withTaskGroup(of: PlayerAttemptOutcome.self) { group in
            for _ in 0..<count {
                group.addTask {
                    await self.attemptPlayer(videoId: videoId, profile: profile)
                }
            }
            while let outcome = await group.next() {
                switch outcome {
                case .verified(let details, let streams):
                    group.cancelAll()
                    return (details, streams)
                case .unverified(let details, let streams):
                    if unverifiedFallback == nil {
                        unverifiedFallback = (details, streams)
                    }
                case .failed(let error):
                    lastError = error
                }
            }
            return nil
        }
    }

    private func attemptPlayer(videoId: String, profile: InnerTubeClientProfile) async -> PlayerAttemptOutcome {
        do {
            let playerVisitorData = profile.sendsVisitorDataToPlayer ? visitorData : nil
            let body: [String: Any] = [
                "context": profile.contextDictionary(visitorData: playerVisitorData),
                "videoId": videoId,
                "contentCheckOk": true,
                "racyCheckOk": true
            ]
            let data = try await post(endpoint: "player", body: body, profile: profile, includeVisitorData: profile.sendsVisitorDataToPlayer)
            let root = try InnerTubeParsers.parseJSONRoot(from: data)
            captureVisitorData(from: root)
            let (details, rawStreams) = try InnerTubeParsers.parsePlayer(root: root)
            innerTubeLogger.notice("Profile \(profile.clientName, privacy: .public) parsed: hls=\(rawStreams.hlsManifestURL != nil) prog=\(rawStreams.progressiveFormats.count) adaptiveVideo=\(rawStreams.adaptiveVideoFormats.count) adaptiveAudio=\(rawStreams.adaptiveAudioFormats.count)")

            // Verify HLS manifest if present
            if let hls = rawStreams.hlsManifestURL,
               await isHLSPlayable(manifestURL: hls, userAgent: profile.userAgent) {
                innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) HLS stream")
                return .verified(details, rawStreams.with(hlsManifestURL: hls, userAgent: profile.userAgent))
            }

            // Probe adaptive video + audio concurrently (and progressive concurrently if available)
            let adaptiveVideo = rawStreams.adaptiveMP4VideoStream(maxHeight: nil)
            let adaptiveAudio = rawStreams.bestAudioStream
            let progressive = rawStreams.bestProgressiveStream

            if let video = adaptiveVideo, let audio = adaptiveAudio {
                async let videoOK = isStreamReachable(url: video.url, userAgent: profile.userAgent)
                async let audioOK = isStreamReachable(url: audio.url, userAgent: profile.userAgent)
                async let progOK: Bool = {
                    guard let prog = progressive else { return false }
                    return await self.isStreamReachable(url: prog.url, userAgent: profile.userAgent)
                }()

                let (vReachable, aReachable) = await (videoOK, audioOK)
                if vReachable && aReachable {
                    innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) adaptive streams video itag=\(video.itag) audio itag=\(audio.itag)")
                    return .verified(details, rawStreams.with(hlsManifestURL: nil, userAgent: profile.userAgent))
                }
                if let prog = progressive, await progOK {
                    innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) progressive stream itag=\(prog.itag) mime=\(prog.mimeType, privacy: .public)")
                    // Adaptive streams failed the probe above: drop them so the player doesn't pick a stream that stalls mid-video.
                    return .verified(details, PlaybackStreams(progressiveFormats: rawStreams.progressiveFormats, userAgent: profile.userAgent))
                }
            } else if let prog = progressive,
                      await isStreamReachable(url: prog.url, userAgent: profile.userAgent) {
                innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) progressive stream itag=\(prog.itag) mime=\(prog.mimeType, privacy: .public)")
                return .verified(details, PlaybackStreams(progressiveFormats: rawStreams.progressiveFormats, userAgent: profile.userAgent))
            }

            if rawStreams.primaryVideoURL != nil || rawStreams.bestAudioStream != nil {
                return .unverified(details, rawStreams.with(hlsManifestURL: rawStreams.hlsManifestURL, userAgent: profile.userAgent))
            }
            return .failed(InnerTubeError.unplayable(status: "UNKNOWN", reason: "No playable stream found."))
        } catch {
            innerTubeLogger.error("Profile \(profile.clientName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return .failed(error)
        }
    }

    private func isStreamReachable(url: URL, userAgent: String) async -> Bool {
        // Probe exactly like YouTubeResourceLoader fetches: `&range=` query parameter, not the Range header.
        // Probe near the end: URLs lacking a PO token serve the first ~minute of media, then return 403.
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        var items = (components.queryItems ?? []).filter { $0.name != "range" }
        var length = items.first(where: { $0.name == "clen" })?.value.flatMap { Int64($0) }
        if length == nil {
            length = await contentLength(url: url, userAgent: userAgent)
        }
        // Without a length only the start could be probed, and that passes even for URLs that are cut off.
        guard let length, length > 0 else { return false }
        let start = length > 131_072 ? length / 100 * 95 : 0
        let end = min(start + 4_095, length - 1)
        items.append(URLQueryItem(name: "range", value: "\(start)-\(end)"))
        components.queryItems = items
        guard let probeURL = components.url else { return false }

        var request = URLRequest(url: probeURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 6
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await streamSession.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !data.isEmpty else {
                return false
            }
            if let mime = http.mimeType?.lowercased(), mime.contains("text/html") || mime.contains("webm") {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    private func contentLength(url: URL, userAgent: String) async -> Int64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 6
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await streamSession.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.expectedContentLength > 0 else { return nil }
        return http.expectedContentLength
    }

    /// Follows master playlist → variant → last segment. A readable manifest alone proves nothing:
    /// without a PO token some clients get a manifest whose segments return 403.
    private func isHLSPlayable(manifestURL: URL, userAgent: String) async -> Bool {
        func playlistEntries(_ url: URL) async -> [URL] {
            var request = URLRequest(url: url)
            request.timeoutInterval = 6
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else { return [] }
            return InnerTubeParsers.hlsPlaylistURLs(in: String(decoding: data, as: UTF8.self), relativeTo: url)
        }

        guard let variant = await playlistEntries(manifestURL).first,
              let segment = await playlistEntries(variant).last else { return false }
        var request = URLRequest(url: segment)
        request.timeoutInterval = 6
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        // Only the status matters: stop before downloading the segment.
        guard let (bytes, response) = try? await session.bytes(for: request) else { return false }
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { return false }
        return (200...299).contains(http.statusCode)
    }

    public func fetchNext(videoId: String) async throws -> NextMetadata {
        let profile = InnerTubeClientProfile.web
        let body: [String: Any] = [
            "context": profile.contextDictionary(visitorData: visitorData),
            "videoId": videoId
        ]
        let data = try await post(endpoint: "next", body: body, profile: profile)
        let root = try InnerTubeParsers.parseJSONRoot(from: data)
        captureVisitorData(from: root)
        return try InnerTubeParsers.parseNext(root: root)
    }

    public func search(
        query: String,
        filter: SearchFilter = .all,
        continuation: String? = nil
    ) async throws -> SearchPage {
        let profile = InnerTubeClientProfile.web
        var body: [String: Any] = [
            "context": profile.contextDictionary(visitorData: visitorData)
        ]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["query"] = query
            if let params = filter.innerTubeParams {
                body["params"] = params
            }
        }
        let data = try await post(endpoint: "search", body: body, profile: profile)
        let root = try InnerTubeParsers.parseJSONRoot(from: data)
        captureVisitorData(from: root)
        return try InnerTubeParsers.parseSearch(root: root)
    }

    public func fetchBrowse(
        browseId: String,
        params: String? = nil,
        continuation: String? = nil
    ) async throws -> BrowsePage {
        let profile = InnerTubeClientProfile.web
        var body: [String: Any] = [
            "context": profile.contextDictionary(visitorData: visitorData)
        ]
        if let continuation {
            body["continuation"] = continuation
        } else {
            body["browseId"] = browseId
            if let params { body["params"] = params }
        }
        let data = try await post(endpoint: "browse", body: body, profile: profile)
        let root = try InnerTubeParsers.parseJSONRoot(from: data)
        captureVisitorData(from: root)
        return try InnerTubeParsers.parseBrowse(root: root)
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

        let videos = try await fallbackSearch.items.compactMap { item -> VideoSummary? in
            if case .video(let v) = item { return v }
            return nil
        }
        return BrowsePage(videos: videos, continuationToken: nil)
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
        let profile = InnerTubeClientProfile.web
        let body: [String: Any] = [
            "context": profile.contextDictionary(visitorData: visitorData),
            "continuation": continuation
        ]
        let data = try await post(endpoint: "next", body: body, profile: profile)
        let root = try InnerTubeParsers.parseJSONRoot(from: data)
        captureVisitorData(from: root)
        return try InnerTubeParsers.parseComments(root: root)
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

    private func post(endpoint: String, body: [String: Any], profile: InnerTubeClientProfile, includeVisitorData: Bool = true) async throws -> Data {
        guard let url = URL(string: "\(baseURL)/\(endpoint)?prettyPrint=false") else {
            throw InnerTubeError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        for (key, value) in profile.headers(visitorData: includeVisitorData ? visitorData : nil) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if !includeVisitorData {
            // Also keep the session's YouTube visitor cookies off this request.
            request.httpShouldHandleCookies = false
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw InnerTubeError.httpError(http.statusCode)
        }
        return data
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
        let profile = InnerTubeClientProfile.web
        guard let data = try? await post(
            endpoint: "visitor_id",
            body: ["context": profile.contextDictionary()],
            profile: profile,
            includeVisitorData: false
        ), let root = try? InnerTubeParsers.parseJSONRoot(from: data) else { return nil }
        return InnerTubeParsers.extractVisitorData(from: root)
    }

    private func captureVisitorData(from root: [String: Any]) {
        guard visitorData == nil,
              let vd = InnerTubeParsers.extractVisitorData(from: root) else {
            return
        }
        self.visitorData = vd
    }
}
