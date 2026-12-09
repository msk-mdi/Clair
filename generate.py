import os
import textwrap

def write_file(path, content):
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    with open(path, 'w') as f:
        f.write(textwrap.dedent(content).strip() + '\n')

# project.yml
write_file('project.yml', """
name: ClearTube
options:
  bundleIdPrefix: com.cleartube
targets:
  ClearTube:
    type: application
    platform: iOS
    deploymentTarget: "17.0"
    sources: [ClearTube]
    info:
      path: ClearTube/Info.plist
      properties:
        UIBackgroundModes: ["audio"]
        ITSAppUsesNonExemptEncryption: false
        UILaunchScreen: {}
    dependencies:
      - package: TubeCore
packages:
  TubeCore:
    path: Packages/TubeCore
""")

# Info.plist
write_file('ClearTube/Info.plist', """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict/>
</plist>
""")

# Package.swift
write_file('Packages/TubeCore/Package.swift', """
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TubeCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "TubeCore", targets: ["TubeCore"]),
    ],
    targets: [
        .target(name: "TubeCore"),
        .testTarget(name: "TubeCoreTests", dependencies: ["TubeCore"]),
    ]
)
""")

# TubeCore Models
write_file('Packages/TubeCore/Sources/TubeCore/Models/VideoModels.swift', """
import Foundation

public struct VideoSummary: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}
public struct VideoDetails: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}
public struct VideoChapter: Sendable, Codable, Identifiable, Hashable {
    public let id = UUID()
    public let title: String
    public let time: TimeInterval
    public init(title: String, time: TimeInterval) { self.title = title; self.time = time }
}
public struct PlaybackStreams: Sendable, Codable, Hashable {
    public init() {}
}
public struct MediaStream: Sendable, Codable, Hashable {
    public init() {}
}
public struct ChannelSummary: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public init(id: String) { self.id = id }
}
public struct ChannelDetails: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public init(id: String) { self.id = id }
}
""")

# TubeCore InnerTube
write_file('Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeClientProfile.swift', """
public enum InnerTubeClientProfile: String, Sendable {
    case ios, androidVR, web
}
""")

write_file('Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeClient.swift', """
import Foundation

public actor InnerTubeClient {
    public init() {}
    public func fetchPlayer(videoId: String) async throws -> VideoDetails {
        return VideoDetails(id: videoId, title: "Video")
    }
    public func fetchNext() async throws {}
    public func search(query: String) async throws -> [VideoSummary] { return [] }
    public func fetchBrowse() async throws {}
}
""")

write_file('Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeParsers.swift', """
public struct InnerTubeParsers {
    public init() {}
}
""")

# TubeCore Services
write_file('Packages/TubeCore/Sources/TubeCore/Services/ChannelRSSClient.swift', """
public actor ChannelRSSClient {
    public init() {}
    public func fetchFeeds() async throws {}
}
""")

write_file('Packages/TubeCore/Sources/TubeCore/Services/SponsorBlockClient.swift', """
public actor SponsorBlockClient {
    public init() {}
    public func fetchSegments() async throws {}
}
""")

write_file('Packages/TubeCore/Sources/TubeCore/Services/ReturnDislikeClient.swift', """
public actor ReturnDislikeClient {
    public init() {}
    public func fetchDislikes() async throws {}
}
""")

write_file('Packages/TubeCore/Sources/TubeCore/Services/TakeoutImporter.swift', """
public struct TakeoutImporter {
    public init() {}
    public func importCSV() {}
}
""")

# TubeCore Tests
write_file('Packages/TubeCore/Tests/TubeCoreTests/TubeCoreTests.swift', """
import XCTest
@testable import TubeCore

final class TubeCoreTests: XCTestCase {
    func testExample() throws {
        let client = InnerTubeClient()
        XCTAssertNotNil(client)
    }
}
""")

# ClearTube App Models
write_file('ClearTube/Models/PersistenceModels.swift', """
import Foundation
import SwiftData

@Model
public class SubscribedChannel {
    public var id: String
    public init(id: String) { self.id = id }
}

@Model
public class WatchHistoryEntry {
    public var id: String
    public init(id: String) { self.id = id }
}

@Model
public class LocalPlaylist {
    public var id: String
    public init(id: String) { self.id = id }
}

@Model
public class PlaylistItem {
    public var id: String
    public init(id: String) { self.id = id }
}

@Model
public class DownloadedItem {
    public var id: String
    public init(id: String) { self.id = id }
}
""")

write_file('ClearTube/Models/AppSettings.swift', """
import SwiftUI

@Observable
public class AppSettings {
    public var hideShorts = false
    public init() {}
}
""")

# ClearTube Player
write_file('ClearTube/Player/PlayerEngine.swift', """
import SwiftUI
import AVFoundation

@MainActor
@Observable
public class PlayerEngine {
    public init() {}
}
""")

write_file('ClearTube/Player/VideoPlayerLayerView.swift', """
import SwiftUI
import AVFoundation

public struct VideoPlayerLayerView: UIViewRepresentable {
    public init() {}
    public func makeUIView(context: Context) -> UIView { return UIView() }
    public func updateUIView(_ uiView: UIView, context: Context) {}
}
""")

write_file('ClearTube/Player/PlayerViews.swift', """
import SwiftUI

public struct PlayerOverlayView: View {
    public init() {}
    public var body: some View { Text("Overlay") }
}

public struct VideoDetailView: View {
    public init() {}
    public var body: some View { Text("Detail") }
}

public struct MiniPlayerBar: View {
    public init() {}
    public var body: some View { Text("MiniPlayer") }
}
""")

# ClearTube Downloads
write_file('ClearTube/Downloads/DownloadManager.swift', """
import SwiftUI

@MainActor
@Observable
public class DownloadManager {
    public init() {}
}
""")

# ClearTube App
write_file('ClearTube/App/ClearTubeApp.swift', """
import SwiftUI
import SwiftData

@main
struct ClearTubeApp: App {
    var body: some Scene {
        WindowGroup {
            MainTabView()
        }
        .modelContainer(for: [SubscribedChannel.self, WatchHistoryEntry.self, LocalPlaylist.self, PlaylistItem.self, DownloadedItem.self])
    }
}

struct MainTabView: View {
    var body: some View {
        TabView {
            FeedView().tabItem { Label("Feed", systemImage: "play") }
            SearchView().tabItem { Label("Search", systemImage: "magnifyingglass") }
            LibraryView().tabItem { Label("Library", systemImage: "folder") }
            SettingsView().tabItem { Label("Settings", systemImage: "gear") }
        }
    }
}
""")

# ClearTube Features
write_file('ClearTube/Features/Feed/FeedView.swift', """
import SwiftUI

public struct FeedView: View {
    public init() {}
    public var body: some View { Text("Feed") }
}
""")

write_file('ClearTube/Features/Search/SearchView.swift', """
import SwiftUI

public struct SearchView: View {
    public init() {}
    public var body: some View { Text("Search") }
}
""")

write_file('ClearTube/Features/Channel/ChannelDetailView.swift', """
import SwiftUI

public struct ChannelDetailView: View {
    public init() {}
    public var body: some View { Text("Channel") }
}
""")

write_file('ClearTube/Features/Library/LibraryView.swift', """
import SwiftUI

public struct LibraryView: View {
    public init() {}
    public var body: some View { Text("Library") }
}
""")

write_file('ClearTube/Features/Settings/SettingsView.swift', """
import SwiftUI

public struct SettingsView: View {
    public init() {}
    public var body: some View { Text("Settings") }
}
""")

print("Code generated successfully.")
