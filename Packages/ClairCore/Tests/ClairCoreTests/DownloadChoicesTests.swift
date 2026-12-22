import XCTest
@testable import ClairCore

final class DownloadChoicesTests: XCTestCase {
    func testQualityMatchesYouTubeNames() {
        XCTAssertEqual(VideoQuality.quality(of: CGSize(width: 1920, height: 1080)), 1080)
        XCTAssertEqual(VideoQuality.quality(of: CGSize(width: 1080, height: 1920)), 1080)
        XCTAssertEqual(VideoQuality.quality(of: CGSize(width: 1920, height: 800)), 1080)
        XCTAssertEqual(VideoQuality.quality(of: CGSize(width: 854, height: 480)), 480)
        XCTAssertEqual(VideoQuality.quality(of: CGSize(width: 426, height: 240)), 240)
        XCTAssertEqual(VideoQuality.quality(of: CGSize(width: 320, height: 240)), 240)
    }

    func testDownloadOrder() {
        let p360 = CGSize(width: 640, height: 360), p720 = CGSize(width: 1280, height: 720), p1080 = CGSize(width: 1920, height: 1080)
        let sizes = [p360, p1080, p720, p720]
        XCTAssertEqual(VideoQuality.downloadOrder(sizes, maxQuality: nil), [p1080, p720, p360])
        XCTAssertEqual(VideoQuality.downloadOrder(sizes, maxQuality: 720), [p720, p360])
        XCTAssertEqual(VideoQuality.downloadOrder(sizes, maxQuality: 480), [p360])
        XCTAssertEqual(VideoQuality.downloadOrder([p1080, p720], maxQuality: 360), [p720])
        XCTAssertEqual(VideoQuality.downloadOrder([], maxQuality: 360), [])
    }

    func testSubtitleMatch() {
        let tags = ["ar", "fr-CA", "fr", "pt-BR", "zh-CN", "zh-TW", "iw", "en-GB"]
        XCTAssertEqual(SubtitleLanguages.bestMatch(for: "fr", in: tags), 2)
        XCTAssertEqual(SubtitleLanguages.bestMatch(for: "fr-CA", in: tags), 1)
        XCTAssertEqual(SubtitleLanguages.bestMatch(for: "en", in: tags), 7)
        XCTAssertEqual(SubtitleLanguages.bestMatch(for: "pt", in: tags), 3)
        XCTAssertEqual(SubtitleLanguages.bestMatch(for: "zh-Hant", in: tags), 5)
        XCTAssertEqual(SubtitleLanguages.bestMatch(for: "zh-Hans", in: tags), 4)
        XCTAssertEqual(SubtitleLanguages.bestMatch(for: "he", in: tags), 6)
        XCTAssertNil(SubtitleLanguages.bestMatch(for: "ja", in: tags))
        XCTAssertNil(SubtitleLanguages.bestMatch(for: "zh-Hant", in: ["zh-CN", ""]))
    }

    func testSubtitleChoicesStartWithDeviceLanguages() {
        let choices = SubtitleLanguages.choices(preferred: ["fr-FR", "en-US", "fr-CA"], selected: "da")
        XCTAssertEqual(Array(choices.prefix(3)), ["fr", "en", "es"])
        XCTAssertTrue(choices.contains("da"))
        XCTAssertEqual(Set(choices).count, choices.count)
    }
}
