import XCTest
@testable import ClairCore

final class OfflineDetailsTests: XCTestCase {
    override func tearDown() {
        MockOfflineURLProtocol.handler = nil
        super.tearDown()
    }

    func testBotCheckAsksToRemoveTheVPN() {
        for reason in ["Sign in to confirm you\u{2019}re not a bot", "Sign in to confirm you're not a bot"] {
            let error = InnerTubeError.unplayable(status: "LOGIN_REQUIRED", reason: reason)
            XCTAssertEqual(error.localizedDescription, "YouTube flagged you as a bot. Remove your VPN and retry.")
        }
    }

    private let saved = OfflineDetails(
        video: VideoDetails(
            id: "vid", title: "T", channelId: "c", channelName: "C", description: "D",
            chapters: [VideoChapter(title: "Intro", startSeconds: 0)],
            relatedVideos: [VideoSummary(id: "r", title: "R", channelId: "c", channelName: "C")],
            commentsContinuation: "token"
        ),
        sponsorSegments: [SponsorSegment(uuid: "u", category: .sponsor, startTime: 1, endTime: 5)],
        dislikeInfo: DislikeInfo(videoId: "vid", likes: 1, dislikes: 2, rating: 3, viewCount: 4)
    )

    func testSavingKeepsChaptersAndSegmentsButNotRelatedVideosOrComments() throws {
        let decoded = try JSONDecoder().decode(OfflineDetails.self, from: JSONEncoder().encode(saved.forSaving))
        XCTAssertEqual(decoded.video.chapters, saved.video.chapters)
        XCTAssertEqual(decoded.video.description, "D")
        XCTAssertEqual(decoded.sponsorSegments, saved.sponsorSegments)
        XCTAssertEqual(decoded.dislikeInfo, saved.dislikeInfo)
        XCTAssertTrue(decoded.video.relatedVideos.isEmpty)
        XCTAssertNil(decoded.video.commentsContinuation)
    }

    func testFetchWithoutNetworkKeepsWhatWasSaved() async {
        MockOfflineURLProtocol.handler = { _ in nil }
        let (details, isComplete) = await makeFetcher().fetch(updating: saved, includeSponsorBlock: true, includeDislikes: true)
        XCTAssertEqual(details, saved)
        XCTAssertFalse(isComplete)
    }

    func testFetchReplacesSegmentsAndSkipsWhatIsTurnedOff() async {
        MockOfflineURLProtocol.handler = { $0.host == "sponsor.ajay.app" ? (404, "") : (200, "{}") }
        let on = await makeFetcher().fetch(updating: saved, includeSponsorBlock: true, includeDislikes: false)
        XCTAssertEqual(on.details.sponsorSegments, [])
        XCTAssertEqual(on.details.video.chapters, saved.video.chapters)
        XCTAssertTrue(on.isComplete)

        MockOfflineURLProtocol.handler = { url in
            XCTAssertEqual(url.host, "www.youtube.com")
            return (200, "{}")
        }
        let off = await makeFetcher().fetch(updating: saved, includeSponsorBlock: false, includeDislikes: false)
        XCTAssertEqual(off.details.sponsorSegments, saved.sponsorSegments)
        XCTAssertTrue(off.isComplete)
    }

    private func makeFetcher() -> OfflineDetailsFetcher {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockOfflineURLProtocol.self]
        let session = URLSession(configuration: config)
        return OfflineDetailsFetcher(
            innerTube: InnerTubeClient(session: session),
            sponsorBlock: SponsorBlockClient(session: session),
            returnDislike: ReturnDislikeClient(session: session)
        )
    }
}

private final class MockOfflineURLProtocol: URLProtocol {
    /// nil answers as if there were no network.
    static var handler: ((URL) -> (Int, String)?)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let (status, body) = Self.handler?(url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
