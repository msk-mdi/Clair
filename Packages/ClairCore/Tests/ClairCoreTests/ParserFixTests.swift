import XCTest
@testable import ClairCore

final class ParserFixTests: XCTestCase {

    // MARK: - Live flag

    func testFinishedLivestreamIsNotLive() throws {
        XCTAssertFalse(try parsePlayer(details: #""isLiveContent": true"#).0.isLive)
        XCTAssertFalse(try parsePlayer(details: #""isLiveContent": true, "isLive": false"#).0.isLive)
    }

    func testOngoingLivestreamIsLive() throws {
        XCTAssertTrue(try parsePlayer(details: #""isLiveContent": true, "isLive": true"#).0.isLive)
    }

    // MARK: - Lockup metadata rows

    func testChannelPageLockupsReadViewsAndDateAndTakeChannelFromHeader() throws {
        let page = try browse(rows: [
            [["5.4M views", "3 days ago"]],
            [["8.3K watching"]],
            [["Streamed 13 years ago"]],
            [["Marques Brownlee and The Studio"], ["5.4M views", "3 weeks ago"]]
        ], header: true)

        XCTAssertEqual(page.videos.map(\.viewCountText), ["5.4M views", "8.3K watching", nil, "5.4M views"])
        XCTAssertEqual(page.videos.map(\.publishedText), ["3 days ago", nil, "Streamed 13 years ago", "3 weeks ago"])
        XCTAssertEqual(page.videos.map(\.channelName), [
            "Marques Brownlee", "Marques Brownlee", "Marques Brownlee", "Marques Brownlee and The Studio"
        ])
        XCTAssertEqual(page.videos.prefix(3).map(\.channelId), Array(repeating: Self.channelId, count: 3))
        XCTAssertEqual(page.videos[3].channelId, "", "A video that names its own channel must not get the page's id")
    }

    func testContinuationVideosCanBeFilledFromTheChannel() throws {
        let page = try browse(rows: [[["5.1M views", "5 months ago"]]], header: false)
        let filled = InnerTubeParsers.fillingChannel(of: page.videos[0], from: ChannelSummary(id: Self.channelId, name: "MKBHD"))
        XCTAssertEqual(filled.channelName, "MKBHD")
        XCTAssertEqual(filled.channelId, Self.channelId)
    }

    func testLockupsWithoutHeaderKeepTheirOwnChannel() throws {
        let page = try browse(rows: [
            [["5.1M views", "5 months ago"]],
            [["Lofi Girl"]],
            [["Lofi Girl"], ["14K watching"]]
        ], header: false)

        XCTAssertEqual(page.videos.map(\.channelName), ["Unknown Channel", "Lofi Girl", "Lofi Girl"])
        XCTAssertEqual(page.videos.map(\.viewCountText), ["5.1M views", nil, "14K watching"])
        XCTAssertEqual(page.videos.map(\.publishedText), ["5 months ago", nil, nil])
    }

    // MARK: - Default audio track

    func testBestAudioPrefersDefaultTrackThenBitrate() throws {
        let streams = try parsePlayer(formats: """
        { "itag": 1, "url": "https://a.test/dub", "mimeType": "audio/mp4", "bitrate": 200000, "audioTrack": { "audioIsDefault": false } },
        { "itag": 2, "url": "https://a.test/low", "mimeType": "audio/mp4", "bitrate": 48000, "audioTrack": { "audioIsDefault": true } },
        { "itag": 3, "url": "https://a.test/high", "mimeType": "audio/mp4", "bitrate": 128000, "audioTrack": { "audioIsDefault": true } }
        """).1

        XCTAssertEqual(streams.adaptiveAudioFormats.map(\.isDefaultAudio), [false, true, true])
        XCTAssertEqual(streams.bestAudioStream?.itag, 3)
    }

    func testBestAudioUsesBitrateWithoutTrackInfo() throws {
        let streams = try parsePlayer(formats: """
        { "itag": 1, "url": "https://a.test/high", "mimeType": "audio/mp4", "bitrate": 128000 },
        { "itag": 2, "url": "https://a.test/low", "mimeType": "audio/mp4", "bitrate": 48000 }
        """).1

        XCTAssertEqual(streams.adaptiveAudioFormats.map(\.isDefaultAudio), [nil, nil])
        XCTAssertEqual(streams.bestAudioStream?.itag, 1)
    }

    // MARK: - Takeout CSV

    func testCSVSkipsLocalizedHeaderAndInvalidIds() {
        let csv = """
        ID des chaînes,URL des chaînes,Titres des chaînes
        UCBJycsmduvYEL83R_U4JriQ,http://www.youtube.com/channel/UCBJycsmduvYEL83R_U4JriQ,Marques Brownlee
        UCtooShort,http://www.youtube.com/channel/UCtooShort,Short
        UCBJycsmduvYEL83R_U4JriQQ,http://www.youtube.com/channel/x,Long
        """
        XCTAssertEqual(
            TakeoutImporter.parseCSV(text: csv),
            [ImportedChannel(id: "UCBJycsmduvYEL83R_U4JriQ", name: "Marques Brownlee")]
        )
    }

    // MARK: - Fixtures

    private static let channelId = "UCBJycsmduvYEL83R_U4JriQ"

    private func parsePlayer(details: String = #""isLive": false"#, formats: String = "") throws -> (VideoDetails, PlaybackStreams) {
        let json = """
        {
          "playabilityStatus": { "status": "OK" },
          "videoDetails": { "videoId": "vid", "title": "Title", \(details) },
          "streamingData": { "adaptiveFormats": [\(formats)] }
        }
        """
        return try InnerTubeParsers.parsePlayer(data: Data(json.utf8))
    }

    /// One video per element of `rows`, each given as its metadata rows.
    private func browse(rows: [[[String]]], header: Bool) throws -> BrowsePage {
        let lockups = rows.enumerated().map { index, metadataRows in
            ["lockupViewModel": [
                "contentId": "video\(index)",
                "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                "metadata": ["lockupMetadataViewModel": [
                    "title": ["content": "Video \(index)"],
                    "metadata": ["contentMetadataViewModel": [
                        "metadataRows": metadataRows.map { parts in
                            ["metadataParts": parts.map { ["text": ["content": $0]] }]
                        } + [["badges": [String]()]]
                    ]]
                ] as [String: Any]]
            ] as [String: Any]]
        }
        var root: [String: Any] = ["contents": lockups]
        if header {
            root["header"] = ["pageHeaderRenderer": ["content": ["pageHeaderViewModel": [
                "title": ["dynamicTextViewModel": ["text": ["content": "Marques Brownlee"]]]
            ]]]]
            root["metadata"] = ["channelMetadataRenderer": ["externalId": Self.channelId]]
        }
        return try InnerTubeParsers.parseBrowse(root: root)
    }
}
