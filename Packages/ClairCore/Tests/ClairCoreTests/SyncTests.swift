import XCTest
@testable import ClairCore

final class SyncTests: XCTestCase {
    private func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

    private func watched(_ id: String, seconds: Double = 10, at time: Double) -> SyncedHistoryEntry {
        SyncedHistoryEntry(videoId: id, title: id, channelId: "c", channelName: "C", thumbnailURL: nil, durationSeconds: 100, watchedSeconds: seconds, lastWatchedAt: date(time))
    }

    private func document(_ device: String, history: [SyncedHistoryEntry] = []) -> SyncDocument {
        SyncDocument(deviceId: device, deviceName: device, savedAt: date(0), history: history)
    }

    func testMostRecentWatchWinsInEitherOrder() {
        let phone = document("phone", history: [watched("a", seconds: 90, at: 1), watched("b", at: 1)])
        let pad = document("pad", history: [watched("a", seconds: 20, at: 2), watched("c", at: 1)])

        let merged = phone.merged(with: pad)
        XCTAssertEqual(merged.history.live["a"]?.watchedSeconds, 20)
        XCTAssertEqual(Set(merged.history.live.keys), ["a", "b", "c"])
        XCTAssertTrue(merged.hasSameRecords(as: pad.merged(with: phone)))
        XCTAssertEqual(merged.deviceId, "phone")
    }

    func testDeletionIsNotUndoneByAnotherDevicesCopy() {
        let synced = document("phone", history: [watched("a", at: 1), watched("b", at: 1)])
        let phone = document("phone", history: [watched("b", at: 1)]).recordingDeletions(since: synced, now: date(5))
        let pad = document("pad", history: [watched("a", at: 1), watched("b", at: 1)])

        let merged = pad.merged(with: phone)
        XCTAssertEqual(Set(merged.history.live.keys), ["b"])
        XCTAssertEqual(merged.history.deleted["a"], date(5))

        // Still deleted on the phone's following sync, when "a" is no longer in its last result.
        let next = document("phone", history: [watched("b", at: 1)]).recordingDeletions(since: merged, now: date(9))
        XCTAssertEqual(next.merged(with: pad).history.deleted["a"], date(5))
    }

    func testAddingAgainAfterDeletionBringsRecordBack() {
        let synced = document("phone", history: [watched("a", at: 1)])
        let phone = document("phone").recordingDeletions(since: synced, now: date(5))
        let pad = document("pad", history: [watched("a", at: 8)])

        let merged = phone.merged(with: pad)
        XCTAssertNotNil(merged.history.live["a"])
        XCTAssertTrue(merged.history.deleted.isEmpty)
    }

    func testFreshInstallRestoresInsteadOfDeleting() {
        let old = document("old", history: [watched("a", at: 1)])
        let fresh = document("new").recordingDeletions(since: nil, now: date(5))
        XCTAssertNotNil(fresh.merged(with: old).history.live["a"])
    }

    func testNewerSubscriptionKeepsAvatarFromOlderCopy() {
        let older = SyncedSubscription(channelId: "c", name: "C", handle: "@c", avatarURL: "https://a", subscribedAt: date(1))
        let newer = SyncedSubscription(channelId: "c", name: "C2", handle: nil, avatarURL: nil, subscribedAt: date(2))
        let merged = SyncCollection([newer]).merged(with: SyncCollection([older]))
        XCTAssertEqual(merged.live["c"]?.name, "C2")
        XCTAssertEqual(merged.live["c"]?.avatarURL, "https://a")
    }

    private func setting(_ key: String, _ value: String, at time: Double) -> SyncedSetting {
        SyncedSetting(key: key, value: value, modifiedAt: date(time))
    }

    func testSettingsMergeOneByOne() {
        var phone = document("phone")
        phone.settings = SyncCollection([setting("quality", "720p", at: 5), setting("speed", "1.0", at: 1)])
        var pad = document("pad")
        // "new" comes from a later version of Clair, and must survive a sync by this one.
        pad.settings = SyncCollection([setting("quality", "1080p", at: 2), setting("speed", "2.0", at: 3), setting("new", "x", at: 1)])

        let merged = phone.recordingDeletions(since: pad, now: date(9)).merged(with: pad)
        XCTAssertEqual(merged.settings?.live.mapValues(\.value), ["quality": "720p", "speed": "2.0", "new": "x"])
        XCTAssertTrue(merged.hasSameRecords(as: pad.merged(with: phone)))
    }

    func testUndatedSettingsConvergeAndLoseToARealChange() {
        let a = SyncCollection([SyncedSetting(key: "q", value: "720p", modifiedAt: .distantPast)])
        let b = SyncCollection([SyncedSetting(key: "q", value: "1080p", modifiedAt: .distantPast)])
        XCTAssertEqual(a.merged(with: b), b.merged(with: a))
        let changed = SyncCollection([setting("q", "360p", at: 1)])
        XCTAssertEqual(a.merged(with: b).merged(with: changed).live["q"]?.value, "360p")
    }

    func testFilesWithoutSettingsStillDecodeAndKeepOurs() throws {
        let old = try JSONDecoder().decode(SyncDocument.self, from: JSONEncoder().encode(document("old")))
        XCTAssertNil(old.settings)
        var phone = document("phone")
        phone.settings = SyncCollection([setting("q", "720p", at: 1)])
        XCTAssertEqual(phone.merged(with: old).settings, phone.settings)
        XCTAssertEqual(old.merged(with: phone).settings, phone.settings)
    }

    func testFolderRoundTripAndUnreadableFiles() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let folder = SyncFolder(url: dir)
        var phone = document("phone", history: [watched("a", at: 1.123456789)])
        phone.history = phone.recordingDeletions(since: document("phone", history: [watched("z", at: 1)]), now: date(3)).history
        try folder.write(phone)
        try folder.write(document("pad"))
        try Data("{".utf8).write(to: dir.appendingPathComponent("clair-sync-broken.json"))
        try Data("hi".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        var future = document("future")
        future.version = SyncDocument.currentVersion + 1
        try folder.write(future)
        // iCloud placeholder for a file that isn't on this device yet.
        try Data().write(to: dir.appendingPathComponent(".clair-sync-remote.json.icloud"))

        let contents = try await folder.read(timeout: 0)
        XCTAssertEqual(contents.documents.count, 2)
        XCTAssertTrue(contents.documents.contains(phone))
        XCTAssertEqual(contents.unreadableCount, 2)
        XCTAssertEqual(contents.pendingCount, 1)
    }
}
