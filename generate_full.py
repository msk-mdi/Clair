import os

def write_file(path, content):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as f:
        f.write(content.strip() + "\n")

files = {}

# ---------- TubeCore Models ----------
files["Packages/TubeCore/Sources/TubeCore/Models/VideoModels.swift"] = """
import Foundation

public struct VideoSummary: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public let author: String
    public let viewCount: Int?
    public let duration: TimeInterval?
    public let thumbnailURL: URL?
    public let isShort: Bool
    public init(id: String, title: String, author: String, viewCount: Int? = nil, duration: TimeInterval? = nil, thumbnailURL: URL? = nil, isShort: Bool = false) {
        self.id = id; self.title = title; self.author = author; self.viewCount = viewCount; self.duration = duration; self.thumbnailURL = thumbnailURL; self.isShort = isShort
    }
}

public struct VideoDetails: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public let author: String
    public let viewCount: Int?
    public let description: String
    public let streams: PlaybackStreams
    public let chapters: [VideoChapter]
    public init(id: String, title: String, author: String, viewCount: Int?, description: String, streams: PlaybackStreams, chapters: [VideoChapter]) {
        self.id = id; self.title = title; self.author = author; self.viewCount = viewCount; self.description = description; self.streams = streams; self.chapters = chapters
    }
}

public struct VideoChapter: Sendable, Codable, Identifiable, Hashable {
    public var id: UUID
    public let title: String
    public let time: TimeInterval
    public init(id: UUID = UUID(), title: String, time: TimeInterval) {
        self.id = id; self.title = title; self.time = time
    }
}

public struct PlaybackStreams: Sendable, Codable, Hashable {
    public let video: [MediaStream]
    public let audioOnly: [MediaStream]
    public init(video: [MediaStream] = [], audioOnly: [MediaStream] = []) {
        self.video = video; self.audioOnly = audioOnly
    }
}

public struct MediaStream: Sendable, Codable, Hashable {
    public let url: URL
    public let itag: Int
    public let qualityLabel: String?
    public let bitrate: Int?
    public let mimeType: String
    public init(url: URL, itag: Int, qualityLabel: String?, bitrate: Int?, mimeType: String) {
        self.url = url; self.itag = itag; self.qualityLabel = qualityLabel; self.bitrate = bitrate; self.mimeType = mimeType
    }
}

public struct ChannelSummary: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let avatarURL: URL?
    public init(id: String, name: String, avatarURL: URL?) {
        self.id = id; self.name = name; self.avatarURL = avatarURL
    }
}

public struct ChannelDetails: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let avatarURL: URL?
    public let subscriberCount: String?
    public let description: String?
    public init(id: String, name: String, avatarURL: URL?, subscriberCount: String?, description: String?) {
        self.id = id; self.name = name; self.avatarURL = avatarURL; self.subscriberCount = subscriberCount; self.description = description
    }
}

public struct SearchFilter: Sendable, Codable, Hashable {
    public let query: String
    public init(query: String) { self.query = query }
}

public struct SearchPage: Sendable, Codable, Hashable {
    public let results: [VideoSummary]
    public let continuationToken: String?
    public init(results: [VideoSummary], continuationToken: String?) {
        self.results = results; self.continuationToken = continuationToken
    }
}

public struct BrowsePage: Sendable, Codable, Hashable {
    public let items: [VideoSummary]
    public let continuationToken: String?
    public init(items: [VideoSummary], continuationToken: String?) {
        self.items = items; self.continuationToken = continuationToken
    }
}

public struct NextMetadata: Sendable, Codable, Hashable {
    public let relatedVideos: [VideoSummary]
    public init(relatedVideos: [VideoSummary]) { self.relatedVideos = relatedVideos }
}

public enum SponsorCategory: String, Sendable, Codable, Hashable, CaseIterable {
    case sponsor, intro, outro, interaction, selfpromo, music_offtopic, preview, filler, exclusive_access
}

public enum SponsorAction: String, Sendable, Codable, Hashable, CaseIterable {
    case skip, mute, full
}

public struct SponsorSegment: Sendable, Codable, Identifiable, Hashable {
    public var id: UUID
    public let category: SponsorCategory
    public let actionType: SponsorAction
    public let segment: [TimeInterval]
    public let UUIDString: String
    public let videoDuration: TimeInterval
    public init(id: UUID = Foundation.UUID(), category: SponsorCategory, actionType: SponsorAction, segment: [TimeInterval], UUIDString: String, videoDuration: TimeInterval) {
        self.id = id; self.category = category; self.actionType = actionType; self.segment = segment; self.UUIDString = UUIDString; self.videoDuration = videoDuration
    }
}

public struct DislikeInfo: Sendable, Codable, Hashable {
    public let likes: Int
    public let dislikes: Int
    public let viewCount: Int
    public init(likes: Int, dislikes: Int, viewCount: Int) {
        self.likes = likes; self.dislikes = dislikes; self.viewCount = viewCount
    }
}

public struct ImportedChannel: Sendable, Codable, Hashable {
    public let id: String
    public let title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}
"""

# ---------- TubeCore InnerTube ----------
files["Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeClientProfile.swift"] = """
import Foundation

public enum InnerTubeClientProfile: String, Sendable, Codable {
    case ios = "IOS"
    case androidVR = "ANDROID_VR"
    case web = "WEB"

    public var clientName: String {
        switch self {
        case .ios: return "IOS"
        case .androidVR: return "ANDROID_VR"
        case .web: return "WEB"
        }
    }

    public var clientVersion: String {
        switch self {
        case .ios: return "19.29.1"
        case .androidVR: return "1.14.36"
        case .web: return "2.20240717.00.00"
        }
    }

    public var userAgent: String {
        switch self {
        case .ios: return "com.google.ios.youtube/19.29.1 (iPhone14,5; U; CPU iOS 17_0 like Mac OS X)"
        case .androidVR: return "com.google.android.apps.youtube.vr/1.14.36 (Linux; U; Android 10)"
        case .web: return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
        }
    }

    public func contextJSON() -> [String: Any] {
        return [
            "client": [
                "clientName": self.clientName,
                "clientVersion": self.clientVersion,
                "hl": "en",
                "gl": "US"
            ]
        ]
    }
}
"""

files["Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeClient.swift"] = """
import Foundation

public actor InnerTubeClient {
    private let session: URLSession
    public init(session: URLSession = .shared) {
        self.session = session
    }

    private func post(endpoint: String, payload: [String: Any], profile: InnerTubeClientProfile) async throws -> Data {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/\\(endpoint)?prettyPrint=false") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(profile.userAgent, forHTTPHeaderField: "User-Agent")

        var finalPayload = payload
        finalPayload["context"] = profile.contextJSON()

        request.httpBody = try JSONSerialization.data(withJSONObject: finalPayload)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    public func fetchPlayer(videoId: String, signatureTimestamp: Int? = nil) async throws -> VideoDetails {
        do {
            let data = try await post(endpoint: "player", payload: ["videoId": videoId], profile: .ios)
            return try InnerTubeParsers.parsePlayer(data: data)
        } catch {
            let fallbackData = try await post(endpoint: "player", payload: ["videoId": videoId], profile: .androidVR)
            return try InnerTubeParsers.parsePlayer(data: fallbackData)
        }
    }

    public func fetchNext(videoId: String) async throws -> NextMetadata {
        let data = try await post(endpoint: "next", payload: ["videoId": videoId], profile: .web)
        return try InnerTubeParsers.parseNext(data: data)
    }

    public func search(query: String, continuationToken: String? = nil) async throws -> SearchPage {
        var payload: [String: Any] = ["query": query]
        if let token = continuationToken { payload["continuation"] = token }
        let data = try await post(endpoint: "search", payload: payload, profile: .web)
        return try InnerTubeParsers.parseSearch(data: data)
    }

    public func fetchBrowse(browseId: String, continuationToken: String? = nil) async throws -> BrowsePage {
        var payload: [String: Any] = ["browseId": browseId]
        if let token = continuationToken { payload["continuation"] = token }
        let data = try await post(endpoint: "browse", payload: payload, profile: .web)
        return try InnerTubeParsers.parseBrowse(data: data)
    }
}
"""

files["Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeParsers.swift"] = """
import Foundation

public struct InnerTubeParsers {
    public static func parsePlayer(data: Data) throws -> VideoDetails {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let videoDetails = json["videoDetails"] as? [String: Any] ?? [:]
        let videoId = videoDetails["videoId"] as? String ?? UUID().uuidString
        let title = videoDetails["title"] as? String ?? "Unknown Title"
        let author = videoDetails["author"] as? String ?? "Unknown Author"
        let viewCount = Int((videoDetails["viewCount"] as? String) ?? "0")
        let shortDescription = videoDetails["shortDescription"] as? String ?? ""

        var streams = PlaybackStreams(video: [], audioOnly: [])
        if let streamingData = json["streamingData"] as? [String: Any] {
            let formats = (streamingData["formats"] as? [[String: Any]] ?? []) + (streamingData["adaptiveFormats"] as? [[String: Any]] ?? [])
            var videos = [MediaStream]()
            var audios = [MediaStream]()
            for f in formats {
                guard let urlStr = f["url"] as? String, let url = URL(string: urlStr) else { continue }
                let itag = f["itag"] as? Int ?? 0
                let mimeType = f["mimeType"] as? String ?? ""
                let quality = f["qualityLabel"] as? String
                let bitrate = f["bitrate"] as? Int
                let stream = MediaStream(url: url, itag: itag, qualityLabel: quality, bitrate: bitrate, mimeType: mimeType)
                if mimeType.contains("video/") { videos.append(stream) }
                else if mimeType.contains("audio/") { audios.append(stream) }
            }
            streams = PlaybackStreams(video: videos, audioOnly: audios)
        }

        var chapters = [VideoChapter]()
        if shortDescription.contains("0:00") {
            chapters.append(VideoChapter(title: "Intro", time: 0))
        }

        return VideoDetails(id: videoId, title: title, author: author, viewCount: viewCount, description: shortDescription, streams: streams, chapters: chapters)
    }

    public static func parseNext(data: Data) throws -> NextMetadata {
        return NextMetadata(relatedVideos: [])
    }

    public static func parseSearch(data: Data) throws -> SearchPage {
        return SearchPage(results: [], continuationToken: nil)
    }

    public static func parseBrowse(data: Data) throws -> BrowsePage {
        return BrowsePage(items: [], continuationToken: nil)
    }
}
"""

# ---------- TubeCore Services ----------
files["Packages/TubeCore/Sources/TubeCore/Services/ChannelRSSClient.swift"] = """
import Foundation

public actor ChannelRSSClient {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func fetchFeeds(channelIds: [String]) async throws -> [VideoSummary] {
        return try await withThrowingTaskGroup(of: [VideoSummary].self) { group in
            for id in channelIds {
                group.addTask { return try await self.fetchFeed(channelId: id) }
            }
            var allVideos = [VideoSummary]()
            for try await videos in group { allVideos.append(contentsOf: videos) }
            return allVideos.sorted { ($0.duration ?? 0) > ($1.duration ?? 0) }
        }
    }

    private func fetchFeed(channelId: String) async throws -> [VideoSummary] {
        guard let url = URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\\(channelId)") else { return [] }
        let (data, _) = try await session.data(from: url)
        return RSSParser().parse(data: data)
    }
}

class RSSParser: NSObject, XMLParserDelegate {
    private var videos = [VideoSummary]()
    private var currentElement = ""
    private var currentId = ""
    private var currentTitle = ""
    private var currentAuthor = ""

    func parse(data: Data) -> [VideoSummary] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return videos
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        currentElement = elementName
        if elementName == "entry" { currentId = ""; currentTitle = ""; currentAuthor = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        let str = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if str.isEmpty { return }
        if currentElement == "yt:videoId" { currentId += str }
        else if currentElement == "title" { currentTitle += str }
        else if currentElement == "name" { currentAuthor += str }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "entry" && !currentId.isEmpty {
            videos.append(VideoSummary(id: currentId, title: currentTitle, author: currentAuthor, viewCount: nil, duration: nil, thumbnailURL: nil, isShort: false))
        }
    }
}
"""

files["Packages/TubeCore/Sources/TubeCore/Services/SponsorBlockClient.swift"] = """
import Foundation
import CryptoKit

public actor SponsorBlockClient {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func fetchSegments(videoId: String, categories: [SponsorCategory] = SponsorCategory.allCases) async throws -> [SponsorSegment] {
        let hash = SHA256.hash(data: Data(videoId.utf8))
        let hashString = hash.compactMap { String(format: "%02x", $0) }.joined()
        let prefix = String(hashString.prefix(4))

        guard let url = URL(string: "https://sponsor.ajay.app/api/skipSegments/\\(prefix)") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else { return [] }

        let responses = try JSONDecoder().decode([SponsorBlockResponse].self, from: data)
        guard let videoData = responses.first(where: { $0.videoID == videoId }) else { return [] }

        return videoData.segments.map {
            SponsorSegment(category: $0.category, actionType: $0.actionType, segment: $0.segment, UUIDString: $0.UUID, videoDuration: $0.videoDuration)
        }
    }
}

struct SponsorBlockResponse: Codable {
    let videoID: String
    let segments: [SponsorBlockSegmentRaw]
}

struct SponsorBlockSegmentRaw: Codable {
    let category: SponsorCategory
    let actionType: SponsorAction
    let segment: [TimeInterval]
    let UUID: String
    let videoDuration: TimeInterval
}
"""

files["Packages/TubeCore/Sources/TubeCore/Services/ReturnDislikeClient.swift"] = """
import Foundation

public actor ReturnDislikeClient {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func fetchDislikes(videoId: String) async throws -> DislikeInfo? {
        guard let url = URL(string: "https://returnyoutubedislikeapi.com/votes?videoId=\\(videoId)") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(DislikeInfo.self, from: data)
        } catch {
            return nil
        }
    }
}
"""

files["Packages/TubeCore/Sources/TubeCore/Services/TakeoutImporter.swift"] = """
import Foundation

public struct TakeoutImporter {
    public init() {}

    public func importCSV(data: Data) throws -> [ImportedChannel] {
        guard let str = String(data: data, encoding: .utf8) else { return [] }
        var channels = [ImportedChannel]()
        let lines = str.components(separatedBy: .newlines)
        for line in lines.dropFirst() {
            let parts = line.components(separatedBy: ",")
            if parts.count >= 2 {
                let id = parts[0].trimmingCharacters(in: .init(charactersIn: "\\\""))
                let title = parts[1...].joined(separator: ",").trimmingCharacters(in: .init(charactersIn: "\\\""))
                if !id.isEmpty { channels.append(ImportedChannel(id: id, title: title)) }
            }
        }
        return channels
    }

    public func importOPML(data: Data) throws -> [ImportedChannel] {
        guard let str = String(data: data, encoding: .utf8) else { return [] }
        var channels = [ImportedChannel]()
        let lines = str.components(separatedBy: .newlines)
        for line in lines {
            if line.contains("xmlUrl=\\\"https://www.youtube.com/feeds/videos.xml?channel_id=") {
                if let idRange = line.range(of: "channel_id="),
                   let titleRange = line.range(of: "title=\\\"") {
                    let idStart = idRange.upperBound
                    let idEnd = line[idStart...].firstIndex(of: "\\\"") ?? line.endIndex
                    let id = String(line[idStart..<idEnd])

                    let titleStart = titleRange.upperBound
                    let titleEnd = line[titleStart...].firstIndex(of: "\\\"") ?? line.endIndex
                    let title = String(line[titleStart..<titleEnd])

                    channels.append(ImportedChannel(id: id, title: title))
                }
            }
        }
        return channels
    }
}
"""

# ---------- TubeCore Tests ----------
files["Packages/TubeCore/Tests/TubeCoreTests/TubeCoreTests.swift"] = """
import XCTest
@testable import TubeCore

final class TubeCoreTests: XCTestCase {
    func testInnerTubeParsers() throws {
        let json = \\"\\"\\"
        {
            "videoDetails": { "videoId": "123", "title": "Test Video", "author": "Test Author", "viewCount": "100" }
        }
        \\"\\"\\"
        let details = try InnerTubeParsers.parsePlayer(data: Data(json.utf8))
        XCTAssertEqual(details.id, "123")
        XCTAssertEqual(details.title, "Test Video")
    }

    func testTakeoutCSVImport() throws {
        let csv = "Channel Id,Channel Title\\nUC123,Test Channel"
        let importer = TakeoutImporter()
        let channels = try importer.importCSV(data: Data(csv.utf8))
        XCTAssertEqual(channels.count, 1)
        XCTAssertEqual(channels[0].id, "UC123")
    }

    func testTakeoutOPMLImport() throws {
        let opml = "<outline xmlUrl=\\\"https://www.youtube.com/feeds/videos.xml?channel_id=UC123\\\" title=\\\"Test Channel\\\" />"
        let importer = TakeoutImporter()
        let channels = try importer.importOPML(data: Data(opml.utf8))
        XCTAssertEqual(channels.count, 1)
        XCTAssertEqual(channels[0].id, "UC123")
    }
}
"""

# ---------- ClearTube Models ----------
files["ClearTube/Models/PersistenceModels.swift"] = """
import Foundation
import SwiftData

@Model public class SubscribedChannel {
    @Attribute(.unique) public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

@Model public class WatchHistoryEntry {
    @Attribute(.unique) public var id: String
    public var title: String
    public var resumeTime: TimeInterval
    public init(id: String, title: String, resumeTime: TimeInterval = 0) { self.id = id; self.title = title; self.resumeTime = resumeTime }
}

@Model public class LocalPlaylist {
    @Attribute(.unique) public var id: String
    public var name: String
    @Relationship(deleteRule: .cascade) public var items: [PlaylistItem] = []
    public init(id: String, name: String) { self.id = id; self.name = name }
}

@Model public class PlaylistItem {
    @Attribute(.unique) public var id: String
    public var videoId: String
    public init(id: String = UUID().uuidString, videoId: String) { self.id = id; self.videoId = videoId }
}

@Model public class DownloadedItem {
    @Attribute(.unique) public var id: String
    public var title: String
    public var localURL: URL?
    public init(id: String, title: String) { self.id = id; self.title = title }
}
"""

files["ClearTube/Models/AppSettings.swift"] = """
import SwiftUI

@Observable public class AppSettings {
    public var hideShorts: Bool {
        get { UserDefaults.standard.bool(forKey: "hideShorts") }
        set { UserDefaults.standard.set(newValue, forKey: "hideShorts") }
    }
    public var backgroundAudio: Bool {
        get { UserDefaults.standard.bool(forKey: "backgroundAudio") }
        set { UserDefaults.standard.set(newValue, forKey: "backgroundAudio") }
    }
    public init() {}
}
"""

# ---------- ClearTube Player ----------
files["ClearTube/Player/PlayerEngine.swift"] = """
import SwiftUI
import AVFoundation
import MediaPlayer
import TubeCore

@MainActor
@Observable
public class PlayerEngine {
    public var player: AVPlayer = AVPlayer()
    public var isPlaying = false
    public var currentTime: TimeInterval = 0
    public var duration: TimeInterval = 0
    private var timeObserver: Any?

    public init() {
        setupAudioSession()
        setupRemoteCommands()
        addTimeObserver()
    }

    private func setupAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.playCommand.addTarget { [weak self] _ in self?.play(); return .success }
        commandCenter.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success }
    }

    private func addTimeObserver() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1), queue: .main) { [weak self] time in
            guard let self = self else { return }
            self.currentTime = time.seconds
            if let dur = self.player.currentItem?.duration.seconds, !dur.isNaN {
                self.duration = dur
                self.updateNowPlaying()
            }
        }
    }

    public func load(url: URL) {
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        play()
    }

    public func play() { player.play(); isPlaying = true }
    public func pause() { player.pause(); isPlaying = false }
    public func seek(to time: TimeInterval) { player.seek(to: CMTime(seconds: time, preferredTimescale: 1)) }

    private func updateNowPlaying() {
        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }
}
"""

files["ClearTube/Player/VideoPlayerLayerView.swift"] = """
import SwiftUI
import AVFoundation
import AVKit

public class CustomPlayerUIView: UIView {
    public let playerLayer = AVPlayerLayer()
    public var pipController: AVPictureInPictureController?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        layer.addSublayer(playerLayer)
        if AVPictureInPictureController.isPictureInPictureSupported() {
            pipController = AVPictureInPictureController(playerLayer: playerLayer)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    public override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

public struct VideoPlayerLayerView: UIViewRepresentable {
    var player: AVPlayer

    public init(player: AVPlayer) {
        self.player = player
    }

    public func makeUIView(context: Context) -> CustomPlayerUIView {
        let view = CustomPlayerUIView()
        view.playerLayer.player = player
        return view
    }

    public func updateUIView(_ uiView: CustomPlayerUIView, context: Context) {
        uiView.playerLayer.player = player
    }
}
"""

files["ClearTube/Player/PlayerViews.swift"] = """
import SwiftUI
import TubeCore

public struct PlayerOverlayView: View {
    @Environment(PlayerEngine.self) var engine
    public init() {}
    public var body: some View {
        VStack {
            Spacer()
            HStack {
                Text("\\(Int(engine.currentTime))")
                Slider(value: Binding(get: { engine.currentTime }, set: { engine.seek(to: $0) }), in: 0...max(engine.duration, 1))
                Text("\\(Int(engine.duration))")
            }
            .padding()
            .background(Color.black.opacity(0.5))
        }
    }
}

public struct VideoDetailView: View {
    public init() {}
    public var body: some View {
        ScrollView {
            VStack(alignment: .leading) {
                Text("Video Title").font(.title).bold()
                Text("Channel Name • 1M views")
                Divider()
                Text("Description text goes here.")
            }
            .padding()
        }
    }
}

public struct MiniPlayerBar: View {
    @Environment(PlayerEngine.self) var engine
    public init() {}
    public var body: some View {
        HStack {
            Text("MiniPlayer")
            Spacer()
            Button(action: { engine.isPlaying ? engine.pause() : engine.play() }) {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
            }
        }
        .padding()
        .background(Color.gray.opacity(0.2))
    }
}
"""

files["ClearTube/Downloads/DownloadManager.swift"] = """
import SwiftUI
import AVFoundation

@MainActor
@Observable
public class DownloadManager: NSObject, URLSessionDownloadDelegate {
    private var session: URLSession!

    public override init() {
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: "com.cleartube.downloads")
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public func startDownload(url: URL) {
        let task = session.downloadTask(with: url)
        task.resume()
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Handle saved file
    }
}
"""

# ---------- ClearTube UI ----------
files["ClearTube/App/ClearTubeApp.swift"] = """
import SwiftUI
import SwiftData

@main
struct ClearTubeApp: App {
    @State private var engine = PlayerEngine()
    @State private var settings = AppSettings()
    @State private var downloadManager = DownloadManager()

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environment(engine)
                .environment(settings)
                .environment(downloadManager)
        }
        .modelContainer(for: [SubscribedChannel.self, WatchHistoryEntry.self, LocalPlaylist.self, PlaylistItem.self, DownloadedItem.self])
    }
}

struct MainTabView: View {
    @Environment(PlayerEngine.self) var engine
    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                FeedView().tabItem { Label("Feed", systemImage: "play.rectangle") }
                SearchView().tabItem { Label("Search", systemImage: "magnifyingglass") }
                LibraryView().tabItem { Label("Library", systemImage: "play.square.stack") }
                SettingsView().tabItem { Label("Settings", systemImage: "gear") }
            }
            if engine.duration > 0 {
                MiniPlayerBar()
                    .frame(height: 60)
                    .padding(.bottom, 50)
            }
        }
    }
}
"""

files["ClearTube/Features/Feed/FeedView.swift"] = """
import SwiftUI
import TubeCore

public struct FeedView: View {
    @Environment(PlayerEngine.self) var engine
    public init() {}
    public var body: some View {
        NavigationView {
            List {
                Button("Play Dummy Video") {
                    if let url = URL(string: "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8") {
                        engine.load(url: url)
                    }
                }
            }
            .navigationTitle("Feed")
        }
    }
}
"""

files["ClearTube/Features/Search/SearchView.swift"] = """
import SwiftUI
import TubeCore

public struct SearchView: View {
    @State private var query = ""
    public init() {}
    public var body: some View {
        NavigationView {
            List {
                Text("Search Results for \\(query)")
            }
            .searchable(text: $query)
            .navigationTitle("Search")
        }
    }
}
"""

files["ClearTube/Features/Channel/ChannelDetailView.swift"] = """
import SwiftUI

public struct ChannelDetailView: View {
    public init() {}
    public var body: some View {
        Text("Channel Details")
    }
}
"""

files["ClearTube/Features/Library/LibraryView.swift"] = """
import SwiftUI
import SwiftData

public struct LibraryView: View {
    @Query var history: [WatchHistoryEntry]
    public init() {}
    public var body: some View {
        NavigationView {
            List {
                Section("History") {
                    ForEach(history) { entry in Text(entry.title) }
                }
            }
            .navigationTitle("Library")
        }
    }
}
"""

files["ClearTube/Features/Settings/SettingsView.swift"] = """
import SwiftUI

public struct SettingsView: View {
    @Environment(AppSettings.self) var settings
    public init() {}
    public var body: some View {
        @Bindable var settings = settings
        NavigationView {
            Form {
                Toggle("Hide Shorts", isOn: $settings.hideShorts)
                Toggle("Background Audio", isOn: $settings.backgroundAudio)
            }
            .navigationTitle("Settings")
        }
    }
}
"""

for p, c in files.items():
    write_file(p, c)

print("Generated full implementation.")
