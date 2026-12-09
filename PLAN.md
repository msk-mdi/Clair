# ClearTube — Native Ad-Free YouTube iOS App

## Goal Description

Build **ClearTube**, a native, ad-free YouTube client for iOS written in pure Swift & SwiftUI (`iOS 17.0+`). The app communicates directly with YouTube's internal InnerTube API (`youtubei/v1`) and channel Atom feeds without any intermediary server, plays streams natively via `AVPlayer` with zero ads, and stores all user data (subscriptions, watch history, playlists, offline downloads) locally using SwiftData.

### Core Capabilities (v1)
- **Zero-Ad Native Playback**: Direct `AVPlayer` playback of InnerTube HLS/progressive/adaptive streams, stripping all ad placements and promoted renderers.
- **Background Audio & Picture-in-Picture (PiP)**: Full `AVAudioSession` playback mode, Lock Screen / Control Center (`MPNowPlayingInfoCenter` & `MPRemoteCommandCenter`), and automatic inline PiP (`AVPictureInPictureController`).
- **Player Controls**: Quality selector (Auto, 360p–2160p, Audio-Only), playback speed (0.5x–3.0x), chapter markers on the scrubber + chapter picker sheet, and persistent mini-player.
- **SponsorBlock**: Privacy-preserving SHA-256 prefix lookup (`sponsor.ajay.app`) with color-coded scrubber segments, per-category settings (Auto-Skip / Manual Skip / Off), and an "Undo Skip" toast.
- **Return YouTube Dislike**: Async dislike count & like/dislike ratio bar via `returnyoutubedislikeapi.com`.
- **Hide Shorts & Clean UI**: Global toggle to filter Shorts out of feeds, search results, and channel pages.
- **Offline Downloads**: Background HD video (`AVAssetDownloadURLSession` for HLS) and Audio-Only (`M4A`) downloads with progress tracking and offline playback.
- **Local-Only Library**: SwiftData persistence for subscriptions, watch history (with resume position), Watch Later, custom playlists, plus Google Takeout CSV and OPML subscription import/export.

---

## Architecture Overview

To keep business logic cleanly testable via `swift test` (independent of CoreSimulator) while keeping the iOS app focused on UI, persistence, and media playback, the repository is split into two layers:

1. **`Packages/TubeCore`** (Swift Package): Pure Swift networking, InnerTube API client & parsers, YouTube RSS feed parser, SponsorBlock client, Return YouTube Dislike client, Takeout CSV/OPML parser, and Shorts filter — all covered by fast unit tests.
2. **`ClearTube`** (iOS App Target generated via `XcodeGen`): SwiftUI views, `AVPlayer` + PiP + Now Playing engine, `URLSession` / `AVAssetDownloadURLSession` offline download manager, and SwiftData local storage.

---

## Implementation Plan

### 1. Project Configuration & Workspace Setup

- **`project.yml`**: XcodeGen specification defining target `ClearTube` (`application`, iOS `17.0` deployment target), local Swift Package dependency `Packages/TubeCore`, `Info.plist` entries (`UIBackgroundModes: ["audio"]`, `ITSAppUsesNonExemptEncryption: false`, dark launch screen), and automatic signing.
- **`Packages/TubeCore/Package.swift`**: Swift Package manifest (`platforms: [.iOS(.v17), .macOS(.v14)]`) exposing library `TubeCore` and test target `TubeCoreTests`.

### 2. `TubeCore` — Data Models & Parsers

- **`Packages/TubeCore/Sources/TubeCore/Models/VideoModels.swift`**: Core `Sendable`, `Codable`, `Identifiable`, `Hashable` structs (`VideoSummary`, `VideoDetails`, `VideoChapter`, `PlaybackStreams`, `MediaStream`, `ChannelSummary`, `ChannelDetails`).
- **`Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeClientProfile.swift`**: Isolated client profiles with automatic fallback order for `/player`: `ios` (primary), `androidVR` (fallback), `web` (for `/search`, `/browse`, `/next`).
- **`Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeClient.swift`**: Async/await actor wrapping `URLSession` with `fetchPlayer`, `fetchNext`, `search`, and `fetchBrowse`.
- **`Packages/TubeCore/Sources/TubeCore/InnerTube/InnerTubeParsers.swift`**: Resilient dynamic JSON traversal helpers, ad renderer blocklist, Shorts detection, and chapter extraction (`macroMarkersListRenderer` + description timestamp fallback).
- **`Packages/TubeCore/Sources/TubeCore/Services/ChannelRSSClient.swift`**: Fetches and parses `https://www.youtube.com/feeds/videos.xml?channel_id={id}` concurrently across subscribed channels.
- **`Packages/TubeCore/Sources/TubeCore/Services/SponsorBlockClient.swift`**: Privacy-preserving SHA-256 4-char prefix lookup against `https://sponsor.ajay.app/api/skipSegments/{prefix}`.
- **`Packages/TubeCore/Sources/TubeCore/Services/ReturnDislikeClient.swift`**: Async fetch against `https://returnyoutubedislikeapi.com/votes?videoId={id}` with graceful fallback.
- **`Packages/TubeCore/Sources/TubeCore/Services/TakeoutImporter.swift`**: Google Takeout `subscriptions.csv` parser, OPML XML parser, and OPML exporter.

### 3. `ClearTube` — Persistence (SwiftData) & Settings

- **`ClearTube/Models/PersistenceModels.swift`**: SwiftData `@Model` classes: `SubscribedChannel`, `WatchHistoryEntry`, `LocalPlaylist`, `PlaylistItem`, `DownloadedItem`.
- **`ClearTube/Models/AppSettings.swift`**: `@Observable` settings backed by `UserDefaults` (Hide Shorts, quality preference, default playback speed, auto-PiP, background audio, SponsorBlock per-category actions, Return YouTube Dislike toggle).

### 4. `ClearTube` — Native Player Engine (AVPlayer + PiP + SponsorBlock)

- **`ClearTube/Player/PlayerEngine.swift`**: `@MainActor @Observable` playback engine handling offline-first stream resolution, `AVAudioSession`, `MPNowPlayingInfoCenter`, `MPRemoteCommandCenter`, SponsorBlock auto-skip/manual-skip with Undo toast, background audio layer detachment, and watch history progress saving.
- **`ClearTube/Player/VideoPlayerLayerView.swift`**: `UIViewRepresentable` wrapping `AVPlayerLayer` + `AVPictureInPictureController` with double-tap seek and pinch-to-zoom.
- **`ClearTube/Player/PlayerOverlayView.swift` & `ClearTube/Player/VideoDetailView.swift`**: Custom scrubber with chapter markers and color-coded SponsorBlock segments, quality/speed/chapters menus, RYD ratio bar, download actions, expandable description with tappable timestamps, and related videos.
- **`ClearTube/Player/MiniPlayerBar.swift`**: Persistent floating mini-player bar above the tab bar.

### 5. `ClearTube` — Offline Download Manager

- **`ClearTube/Downloads/DownloadManager.swift`**: `@MainActor @Observable` download coordinator supporting HLS video downloads via `AVAssetDownloadURLSession` and Audio-Only (`M4A`) downloads via background `URLSessionDownloadTask`, persisted in SwiftData `DownloadedItem`.

### 6. `ClearTube` — SwiftUI Tabs & Screens

- **`ClearTube/App/ClearTubeApp.swift` & `MainTabView.swift`**: SwiftData `ModelContainer`, default "Watch Later" playlist setup, 4-tab layout (**Feed**, **Search**, **Library**, **Settings**) with persistent `MiniPlayerBar`.
- **`ClearTube/Features/Feed/FeedView.swift`**: Subscriptions (RSS) & Discover (InnerTube) feeds with Hide Shorts support.
- **`ClearTube/Features/Search/SearchView.swift`**: Search with history, filters, pagination, and Hide Shorts support.
- **`ClearTube/Features/Channel/ChannelDetailView.swift`**: Channel banner/avatar, local Subscribe button, and paginated uploads.
- **`ClearTube/Features/Library/LibraryView.swift`**: Watch History, Offline Downloads, Playlists, and Subscriptions with Takeout CSV/OPML import.
- **`ClearTube/Features/Settings/SettingsView.swift`**: Playback, Content, SponsorBlock, Return YouTube Dislike, and Data/Backup controls.

---

## Verification Plan

1. **Unit Tests (`TubeCoreTests`)**:
   ```bash
   swift test --package-path Packages/TubeCore
   ```
2. **XcodeGen & iOS Simulator Build**:
   ```bash
   xcodegen generate
   xcodebuild -project ClearTube.xcodeproj -scheme ClearTube -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
   ```
