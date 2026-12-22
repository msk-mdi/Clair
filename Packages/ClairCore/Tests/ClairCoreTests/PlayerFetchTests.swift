import XCTest
@testable import ClairCore

final class PlayerFetchTests: XCTestCase {
    override func tearDown() {
        MockPlayerURLProtocol.handler = nil
        super.tearDown()
    }

    func testHLSPlaylistURLsSkipsTagsAndResolvesRelativeLines() {
        let base = URL(string: "https://example.com/a/master.m3u8")!
        let playlist = "#EXTM3U\r\n#EXTINF:5,\r\nseg1.ts\r\n\r\nhttps://cdn.example.com/seg2.ts\r\n"
        XCTAssertEqual(
            InnerTubeParsers.hlsPlaylistURLs(in: playlist, relativeTo: base).map(\.absoluteString),
            ["https://example.com/a/seg1.ts", "https://cdn.example.com/seg2.ts"]
        )
    }

    func testFetchPlayerGetsVisitorDataBeforeAskingForVisionOSHLS() async throws {
        MockPlayerURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("/visitor_id") { return (200, #"{"responseContext":{"visitorData":"VD1"}}"#) }
            if url.contains("/player") {
                guard request.value(forHTTPHeaderField: "X-YouTube-Client-Name") == "101",
                      request.value(forHTTPHeaderField: "X-Goog-Visitor-Id") == "VD1" else { return (400, "") }
                return (200, Self.player(#""hlsManifestUrl":"https://hls.test/master.m3u8""#))
            }
            if url.hasSuffix("master.m3u8") { return (200, "#EXTM3U\nvariant.m3u8") }
            if url.hasSuffix("variant.m3u8") { return (200, "#EXTM3U\nfirst.ts\nlast.ts") }
            return (200, "data")
        }
        let (_, streams) = try await makeClient().fetchPlayer(videoId: "vid")
        XCTAssertEqual(streams.hlsManifestURL?.absoluteString, "https://hls.test/master.m3u8")
        XCTAssertEqual(streams.userAgent, InnerTubeClientProfile.visionOS.userAgent)
    }

    func testFetchPlayerReplacesRejectedVisitorData() async throws {
        let counter = Counter()
        MockPlayerURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("/visitor_id") {
                return (200, #"{"responseContext":{"visitorData":"VD\#(counter.next())"}}"#)
            }
            if url.contains("/player") {
                guard request.value(forHTTPHeaderField: "X-Goog-Visitor-Id") == "VD4" else { return (400, "") }
                return (200, Self.player(#""hlsManifestUrl":"https://hls.test/master.m3u8""#))
            }
            return (200, "#EXTM3U\nnext.m3u8")
        }
        let (_, streams) = try await makeClient().fetchPlayer(videoId: "vid")
        XCTAssertNotNil(streams.hlsManifestURL)
    }

    /// Unreadable last HLS segment, and a progressive file without `clen` that is cut off after its start:
    /// neither may be selected over the ANDROID stream that reads to the end.
    func testFetchPlayerRejectsStreamsThatOnlyServeTheirStart() async throws {
        MockPlayerURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("/visitor_id") { return (200, #"{"responseContext":{"visitorData":"VD"}}"#) }
            if url.contains("/player") {
                if request.value(forHTTPHeaderField: "X-YouTube-Client-Name") == "3" {
                    return (200, Self.player(Self.progressive("https://good.test/v?clen=1000000")))
                }
                return (200, Self.player(#""hlsManifestUrl":"https://hls.test/master.m3u8","# + Self.progressive("https://cut.test/v?a=1")))
            }
            if url.hasSuffix(".m3u8") { return (200, "#EXTM3U\nlast.ts") }
            if url.hasSuffix("last.ts") { return (403, "") }
            if url.contains("cut.test") {
                if request.httpMethod == "HEAD" { return (200, String(repeating: "x", count: 1_000_000)) }
                return url.contains("range=0-") ? (200, "data") : (403, "")
            }
            return (200, "data")
        }
        let (_, streams) = try await makeClient().fetchPlayer(videoId: "vid")
        XCTAssertNil(streams.hlsManifestURL)
        XCTAssertEqual(streams.bestProgressiveStream?.url.host, "good.test")
    }

    func testStreamChunksCoverTheWholeFileAndReplaceRange() {
        let url = URL(string: "https://g.test/v?clen=25&range=0-1&n=a")!
        let chunks = StreamChunks.chunks(for: url, totalLength: 25, chunkSize: 10)
        XCTAssertEqual(chunks.map(\.length), [10, 10, 5])
        XCTAssertEqual(chunks.map(\.url.absoluteString), [
            "https://g.test/v?clen=25&n=a&range=0-9",
            "https://g.test/v?clen=25&n=a&range=10-19",
            "https://g.test/v?clen=25&n=a&range=20-24"
        ])
        XCTAssertTrue(StreamChunks.chunks(for: url, totalLength: 0).isEmpty)
    }

    func testFetchPlayerStopsPromptlyWhenCancelledDuringFallbacks() async {
        let requestCount = Counter()
        let taskHolder = TaskHolder()
        MockPlayerURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("/visitor_id") { return (200, #"{"responseContext":{"visitorData":"VD1"}}"#) }
            if url.contains("/player") {
                if requestCount.next() == 1 {
                    taskHolder.cancel()
                }
                return (200, #"{"playabilityStatus":{"status":"UNPLAYABLE","reason":"Nope"}}"#)
            }
            return (404, "")
        }

        let client = makeClient()
        let task = Task { try await client.fetchPlayer(videoId: "vid") }
        taskHolder.set(task)

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertLessThanOrEqual(requestCount.current, 2, "Cancelled fetchPlayer must not exhaust fallback profiles")
    }

    func testFetchChannelVideosContinuationIssuesOnlyOneRequest() async throws {
        let requestCount = Counter()
        MockPlayerURLProtocol.handler = { _ in
            _ = requestCount.next()
            return (200, #"{"contents":{}}"#)
        }
        let page = try await makeClient().fetchChannelVideos(channelId: "UCtest", continuation: "CONT_1")
        XCTAssertTrue(page.videos.isEmpty)
        XCTAssertEqual(requestCount.current, 1)

        MockPlayerURLProtocol.handler = { _ in
            _ = requestCount.next()
            return (500, "")
        }
        do {
            _ = try await makeClient().fetchChannelVideos(channelId: "UCtest", continuation: "CONT_2")
            XCTFail("Expected error")
        } catch {
            XCTAssertEqual(requestCount.current, 2)
        }
    }

    func testFetchDiscoverFeedSearchFallbackDropsSearchContinuationToken() async throws {
        MockPlayerURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("/browse") { return (400, "") }
            if url.contains("/search") {
                return (200, #"{"contents":{"twoColumnSearchResultsRenderer":{"primaryContents":{"sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[{"videoRenderer":{"videoId":"v1","title":{"simpleText":"Doc"}}},{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"SEARCH_TOKEN"}}}}]}}]}}}}}"#)
            }
            return (404, "")
        }
        let page = try await makeClient().fetchDiscoverFeed()
        XCTAssertEqual(page.videos.map(\.id), ["v1"])
        XCTAssertNil(page.continuationToken)
    }

    // MARK: - Helpers

    private func makeClient() -> InnerTubeClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockPlayerURLProtocol.self]
        return InnerTubeClient(session: URLSession(configuration: config))
    }

    private static func progressive(_ url: String) -> String {
        #""formats":[{"itag":18,"height":360,"mimeType":"video/mp4; codecs=\"avc1.42001E\"","url":"\#(url)"}]"#
    }

    private static func player(_ streamingData: String) -> String {
        #"{"playabilityStatus":{"status":"OK"},"videoDetails":{"videoId":"vid","title":"T","lengthSeconds":"600"},"streamingData":{\#(streamingData)}}"#
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}

private final class TaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<(VideoDetails, PlaybackStreams), Error>?
    private var cancelled = false

    func set(_ task: Task<(VideoDetails, PlaybackStreams), Error>) {
        lock.lock()
        self.task = task
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let target = task
        lock.unlock()
        target?.cancel()
    }
}

private final class MockPlayerURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let (status, body) = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let data = Data(body.utf8)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Length": "\(data.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if request.httpMethod != "HEAD" { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
