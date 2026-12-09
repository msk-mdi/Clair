import Foundation
import OSLog

private let innerTubeLogger = Logger(subsystem: "com.clair.Clair", category: "InnerTubeClient")

public actor InnerTubeClient {
    private let session: URLSession
    private let baseURL = "https://www.youtube.com/youtubei/v1"
    private var visitorData: String?

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchPlayer(videoId: String) async throws -> (VideoDetails, PlaybackStreams) {
        // ANDROID includes a fully readable progressive itag=18 in only ~half of its responses (seemingly at random),
        // so it is retried a few times before falling back to clients whose streams cut off after ~1 minute.
        let profiles: [InnerTubeClientProfile] = Array(repeating: .android, count: 5) + [.androidVR, .tvEmbedded, .ios]
        var lastError: Error = InnerTubeError.unplayable(status: "UNKNOWN", reason: "No playable stream found.")
        var unverifiedFallback: (VideoDetails, PlaybackStreams)?

        for profile in profiles {
            do {
                let playerVisitorData = profile.sendsVisitorDataToPlayer ? visitorData : nil
                let body: [String: Any] = [
                    "context": profile.contextDictionary(visitorData: playerVisitorData),
                    "videoId": videoId,
                    "contentCheckOk": true,
                    "racyCheckOk": true
                ]
                let data = try await post(endpoint: "player", body: body, profile: profile, includeVisitorData: profile.sendsVisitorDataToPlayer)
                captureVisitorData(from: data)
                let (details, rawStreams) = try InnerTubeParsers.parsePlayer(data: data)
                innerTubeLogger.notice("Profile \(profile.clientName, privacy: .public) parsed: hls=\(rawStreams.hlsManifestURL != nil) prog=\(rawStreams.progressiveFormats.count) adaptiveVideo=\(rawStreams.adaptiveVideoFormats.count) adaptiveAudio=\(rawStreams.adaptiveAudioFormats.count)")

                // Verify HLS manifest if present
                if let hls = rawStreams.hlsManifestURL,
                   await isStreamReachable(url: hls, userAgent: profile.userAgent) {
                    innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) HLS stream")
                    return (details, rawStreams.with(hlsManifestURL: hls, userAgent: profile.userAgent))
                }

                // Prefer adaptive H.264 video + M4A audio (played merged) for HD, when it passes the mid-file probe.
                if let video = rawStreams.adaptiveMP4VideoStream(maxHeight: nil),
                   let audio = rawStreams.bestAudioStream,
                   await isStreamReachable(url: video.url, userAgent: profile.userAgent),
                   await isStreamReachable(url: audio.url, userAgent: profile.userAgent) {
                    innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) adaptive streams video itag=\(video.itag) audio itag=\(audio.itag)")
                    return (details, rawStreams.with(hlsManifestURL: nil, userAgent: profile.userAgent))
                }

                // Otherwise verify best progressive MP4 stream
                if let prog = rawStreams.bestProgressiveStream,
                   await isStreamReachable(url: prog.url, userAgent: profile.userAgent) {
                    innerTubeLogger.notice("Selected \(profile.clientName, privacy: .public) progressive stream itag=\(prog.itag) mime=\(prog.mimeType, privacy: .public)")
                    // Adaptive streams failed the probe above: drop them so the player doesn't pick a stream that stalls mid-video.
                    return (details, PlaybackStreams(progressiveFormats: rawStreams.progressiveFormats, userAgent: profile.userAgent))
                }

                // Keep first non-empty result as last-resort fallback if network probe is inconclusive
                if unverifiedFallback == nil && (rawStreams.primaryVideoURL != nil || rawStreams.bestAudioStream != nil) {
                    unverifiedFallback = (details, rawStreams.with(hlsManifestURL: rawStreams.hlsManifestURL, userAgent: profile.userAgent))
                }
            } catch {
                innerTubeLogger.error("Profile \(profile.clientName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                lastError = error
            }
        }

        if let fallback = unverifiedFallback {
            return fallback
        }
        throw lastError
    }

    private func isStreamReachable(url: URL, userAgent: String) async -> Bool {
        var probeURL = url
        let isManifest = url.absoluteString.contains(".m3u8") || url.absoluteString.contains("manifest.googlevideo.com")
        if !isManifest, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            // Probe exactly like YouTubeResourceLoader fetches: `&range=` query parameter, not the Range header.
            // Probe mid-file: URLs lacking a PO token serve the first ~minute of media, then return 403.
            var items = (components.queryItems ?? []).filter { $0.name != "range" }
            let clen = items.first(where: { $0.name == "clen" })?.value.flatMap { Int64($0) } ?? 0
            let start = clen > 131_072 ? clen / 2 : 0
            items.append(URLQueryItem(name: "range", value: "\(start)-\(start + 65_535)"))
            components.queryItems = items
            probeURL = components.url ?? url
        }
        var request = URLRequest(url: probeURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 6
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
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

    public func fetchNext(videoId: String) async throws -> NextMetadata {
        let profile = InnerTubeClientProfile.web
        let body: [String: Any] = [
            "context": profile.contextDictionary(visitorData: visitorData),
            "videoId": videoId
        ]
        let data = try await post(endpoint: "next", body: body, profile: profile)
        captureVisitorData(from: data)
        return try InnerTubeParsers.parseNext(data: data)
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
        captureVisitorData(from: data)
        return try InnerTubeParsers.parseSearch(data: data)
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
        captureVisitorData(from: data)
        return try InnerTubeParsers.parseBrowse(data: data)
    }

    /// Fetches the Discover feed with resilient fallbacks:
    /// 1. Home feed (`FEwhat_to_watch`)
    /// 2. Explore feed (`FEexplore`)
    /// 3. Popular search fallback if YouTube restricts anonymous browse feeds
    public func fetchDiscoverFeed(continuation: String? = nil) async throws -> BrowsePage {
        if let continuation {
            return try await fetchBrowse(browseId: "FEwhat_to_watch", continuation: continuation)
        }

        for browseId in ["FEwhat_to_watch", "FEexplore"] {
            if let page = try? await fetchBrowse(browseId: browseId), !page.videos.isEmpty {
                return page
            }
        }

        let fallbackSearch = try await search(query: "featured documentaries technology science music", filter: .videos)
        let videos = fallbackSearch.items.compactMap { item -> VideoSummary? in
            if case .video(let v) = item { return v }
            return nil
        }
        return BrowsePage(videos: videos, continuationToken: fallbackSearch.continuationToken)
    }

    public func fetchChannelVideos(channelId: String, continuation: String? = nil) async throws -> BrowsePage {
        // EgZ2aWRlb3PyBgQKAjoA selects the channel's Videos tab
        if let page = try? await fetchBrowse(browseId: channelId, params: "EgZ2aWRlb3PyBgQKAjoA", continuation: continuation),
           !page.videos.isEmpty || page.channelHeader != nil {
            return page
        }
        return try await fetchBrowse(browseId: channelId, continuation: continuation)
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

    private func captureVisitorData(from data: Data) {
        guard visitorData == nil,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ctx = root["responseContext"] as? [String: Any],
              let vd = ctx["visitorData"] as? String,
              !vd.isEmpty else {
            return
        }
        self.visitorData = vd
    }
}
