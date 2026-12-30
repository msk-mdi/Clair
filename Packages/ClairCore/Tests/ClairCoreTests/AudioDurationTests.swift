import XCTest
@testable import ClairCore

final class AudioDurationTests: XCTestCase {
    func testDoubledDurationIsHalved() {
        XCTAssertEqual(AudioDuration.corrected(declared: 999.8, videoSeconds: 500), 499.9, accuracy: 0.001)
    }

    func testRightDurationIsKept() {
        XCTAssertEqual(AudioDuration.corrected(declared: 500.4, videoSeconds: 500), 500.4)
        XCTAssertEqual(AudioDuration.corrected(declared: 1.6, videoSeconds: 1), 1.6)
    }

    func testUnknownVideoLengthKeepsTheDeclaredDuration() {
        XCTAssertEqual(AudioDuration.corrected(declared: 999.8, videoSeconds: 0), 999.8)
    }

    func testOtherwiseTooLongFallsBackToTheVideoLength() {
        XCTAssertEqual(AudioDuration.corrected(declared: 2000, videoSeconds: 500), 501)
    }
}
