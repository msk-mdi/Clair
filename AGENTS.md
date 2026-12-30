# AGENTS.md — Clair (Native Ad-Free YouTube iOS App)

## Overview

**Clair** is a native, ad-free YouTube client for iOS (`iOS 17.0+`) built with SwiftUI, `AVPlayer`, SwiftData, and a standalone Swift Package (`ClairCore`). It communicates directly with YouTube's InnerTube API (`youtubei/v1`), YouTube Atom RSS feeds, SponsorBlock, and Return YouTube Dislike with zero intermediary servers and local-only persistence.

---

## Repository Structure

```
ytb-noads-ios/
├── project.yml                         # XcodeGen spec (source of truth for Clair.xcodeproj)
├── Clair.xcodeproj                     # Generated via `xcodegen generate`
├── PLAN.md                             # Original architecture & feature plan
├── source.json                         # SideStore/AltStore source (updated by CI on each v* tag)
├── scripts/update_source.py            # Adds a release to source.json
├── Packages/ClairCore/                 # Pure Swift package (iOS 17+ & macOS 14+ for fast `swift test`)
│   ├── Package.swift
│   ├── Sources/ClairCore/
│   │   ├── Models/VideoModels.swift    # Sendable/Codable models, stream selection, formatters
│   │   ├── InnerTube/
│   │   │   ├── InnerTubeClientProfile.swift  # VISIONOS, ANDROID, ANDROID_VR, IOS, TVHTML5, WEB client configs
│   │   │   ├── InnerTubeClient.swift         # /player, /next, /search, /browse + visitorData + fallbacks
│   │   │   └── InnerTubeParsers.swift        # Ad stripping, Shorts tagging, lockupViewModel, chapters
│   │   ├── Sync/
│   │   │   ├── SyncDocument.swift            # Records, deletion dates and merge rules
│   │   │   └── SyncFolder.swift              # Per-device JSON files, iCloud download handling
│   │   └── Services/
│   │       ├── ChannelRSSClient.swift        # Concurrent Atom XML subscription feed aggregator
│   │       ├── SponsorBlockClient.swift      # CryptoKit SHA-256 4-char prefix lookup
│   │       ├── ReturnDislikeClient.swift     # Return YouTube Dislike API client
│   │       ├── OfflineDetails.swift          # Chapters, segments and votes saved with a download
│   │       ├── DownloadChoices.swift         # Download quality order, subtitle language matching
│   │       ├── StreamChunks.swift            # Splits file downloads into full-speed `&range=` chunks
│       └── TakeoutImporter.swift         # Google Takeout CSV + OPML import/export
│   └── Tests/ClairCoreTests/ClairCoreTests.swift
└── Clair/                              # iOS App Target (SwiftUI + AVFoundation + SwiftData)
    ├── Assets.xcassets                 # AppIcon (Light/Dark/Tinted) & AccentColor
    ├── App/ClairApp.swift              # ModelContainer, Watch Later bootstrap, MainTabView
    ├── App/AppNavigator.swift          # Selected tab, channels opened from the player (new screens need `.playerChannelDestination()`)
    ├── Models/
    │   ├── PersistenceModels.swift     # SwiftData @Model classes
    │   └── AppSettings.swift           # @Observable UserDefaults-backed settings
    ├── Player/
    │   ├── PlayerEngine.swift          # AVPlayer, Now Playing, Remote Commands, SponsorBlock, RYD
    │   ├── YouTubeResourceLoader.swift # AVAssetResourceLoaderDelegate (2 MB &range= chunking)
    │   ├── VideoPlayerLayerView.swift  # AVPlayerLayer + AVPictureInPictureController + gestures
    │   └── PlayerViews.swift           # Scrubber, PlayerOverlayView, VideoDetailView, MiniPlayerBar
    ├── Sync/SyncManager.swift          # Folder bookmark, SwiftData capture/apply, sync triggers
    ├── Downloads/DownloadManager.swift # Background AVAssetDownloadURLSession & URLSession downloads
    └── Features/
        ├── Feed/FeedView.swift         # Subscriptions (RSS) & Discover (InnerTube)
        ├── Search/SearchView.swift     # Search, history, filters, pagination
        ├── Channel/ChannelDetailView.swift
        ├── Library/LibraryView.swift   # History, Downloads, Playlists, Subscriptions + Takeout import
        └── Settings/                   # SettingsView, SyncSettingsSection
```

---

## Common Commands

### Run Unit Tests (`ClairCore`)
`ClairCore` targets both `iOS 17` and `macOS 14`, so tests run natively on macOS without needing a simulator:
```bash
swift test --package-path Packages/ClairCore
```

### Regenerate Xcode Project
Run this whenever you add, remove, or rename files under `Clair/` or change `project.yml`:
```bash
xcodegen generate
```

### Build for iOS Simulator
```bash
xcodebuild -project Clair.xcodeproj -scheme Clair -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
```

### Install & Launch on Simulator
```bash
# Find an available simulator UDID
xcrun simctl list devices available

# Boot, install, and launch
xcrun simctl boot <UDID>
xcrun simctl install <UDID> <DerivedData>/Build/Products/Debug-iphonesimulator/Clair.app
xcrun simctl launch --terminate-running-process <UDID> com.clair.Clair
```

### Inspect App Logs on Simulator
All structured logging uses `os.Logger` under subsystem `com.clair.Clair`:
```bash
xcrun simctl spawn <UDID> log show --last 2m --predicate 'subsystem == "com.clair.Clair"' --style compact
```

---

## Critical Domain Knowledge & Gotchas

Do **not** regress these hard-won YouTube InnerTube and `AVPlayer` fixes:

1. **YouTube `googlevideo.com` 403s on `AVPlayer`**:
   - `AVPlayer` requests the entire file in one `Range` read (e.g., `bytes=0-54130535`) and drops/ignores custom `User-Agent` headers in `FigAssetCreateWithURL`, which triggers `HTTP 403` (`err=-12660`).
   - `googlevideo.com` also rejects HTTP `Range: bytes=...` headers for non-zero offsets.
   - **Solution**: Non-HLS streams are routed through `YouTubeResourceLoader` (`AVAssetResourceLoaderDelegate` with custom scheme `clair-stream://`), which fetches 2 MB chunks via the **`&range=start-end`** URL query parameter, reads total size from the `clen` query parameter, and attaches the exact InnerTube client `User-Agent`.

2. **InnerTube `/player` Client Profiles**:
   - Order: `VISIONOS` → `ANDROID` → `ANDROID_VR` → `TVHTML5_SIMPLY_EMBEDDED_PLAYER` → `IOS`.
   - `VISIONOS` serves HLS and adaptive streams that read to the end without a PO token. It **requires** visitorData (otherwise "Sign in to confirm you're not a bot" or HTTP 400), so `fetchPlayer` gets one from `/visitor_id` first and replaces it if the request fails. About 1 in 5 fresh tokens is a permanent dud (HTTP 400 every time), hence up to 5 tries.
   - **PO-token cutoff (Dec 2026)**: googlevideo URLs without a GVS PO token serve only the first ~minute of media, then return `HTTP 403`. The first chunk succeeding proves nothing: that cutoff gave a black, frozen player. `ANDROID` progressive `itag=18` still loads end to end, and so does its adaptive stream for some videos. Two caveats. `ANDROID` includes itag 18 in only about half its responses, at random, so `fetchPlayer` tries it 5 times. It also drops itag 18 whenever visitorData is sent, so `ANDROID` `/player` requests carry no visitorData and no cookies (`sendsVisitorDataToPlayer: false`). Its itag 18 URL sometimes lacks `clen`. `&range=` replies carry no `Content-Range` total, so `YouTubeResourceLoader` gets the file size with a `HEAD` request; without it, AVPlayer fails with "Cannot Open". `fetchPlayer` therefore probes **near the end** (`&range=` at 95% of the size, from `clen` or a `HEAD` request) and, for HLS, the last segment of a variant. When only progressive passes, it drops the adaptive formats.
   - Adaptive (video-only H.264 + M4A) plays as an `AVMutableComposition` of two resource-loader-backed assets (`PlayerEngine.makeMergedComposition`).
   - A composition **hides loading errors**: after a 403 the item never fails, `timeControlStatus` stays `.playing` and the clock advances over a black or frozen picture. So `YouTubeResourceLoader` reports failed chunks through `onChunkFailure`, and `PlayerEngine` fetches new streams before the playhead gets there. Stalls over 15 s and failed items recover the same way, 3 times at most before showing an error.
   - **Download throttling**: a plain GET, or a single range well over 10 MB, runs at ~32 KB/s. `DownloadManager` therefore fetches files as 10 MB `&range=` chunks (`StreamChunks`) and joins them. YouTube's M4A files also declare twice their real duration, so audio downloads are re-wrapped (`repairDuration`). When streaming them, `PlayerEngine.playableDuration` corrects the length (`AudioDuration`) and ends playback there: never use an audio-only item's `duration` directly. Video-only MP4 files can declare twice their duration too, so `makeMergedComposition` trims both tracks with the same correction.
   - **HLS downloads stay where iOS puts them**: Apple forbids moving the `.movpkg`. `localRelativePath` stores them as `~/...`. Unfinished downloads are in `ClairDownloads/pending.json` and are reconnected at launch. HLS downloads fail in unsigned simulator builds: use `CODE_SIGN_IDENTITY=-` instead of `CODE_SIGNING_ALLOWED=NO`.
   - **HLS download choices** (quality, subtitles) go through `AVAssetDownloadConfiguration`. Variants are picked with size and bitrate predicates, not by passing the variant: iOS then skips the VP9 ones a device can't play. Select the default audio track explicitly, since the player uses it and iOS would save the device's language instead. Subtitles only exist in HLS streams, not in the progressive fallback.
   - **HLS rate limit**: googlevideo answers `HTTP 401` (`CoreMediaErrorDomain -16840`) after ~100 segments of a stream in quick succession, and `AVAssetDownloadTask` can't be slowed down. So videos over a few minutes get interrupted. `resumeHLS` starts a new task on the partial `.movpkg` and gives up only after 3 rounds in a row that saved nothing new.
   - Never fall back from video to audio-only: it looks like a black screen. For the same reason, an audio-only download only plays from the Downloads list.
   - **Details saved with downloads**: `DownloadedItem.detailsData` holds an `OfflineDetails` (chapters, description, segments of every SponsorBlock category, votes). It is fetched when the download starts, again at the end if that failed, and refreshed on playback when there is a network. A failed request must return nil, not an empty list, or it would erase what was saved.
   - Dubbed videos list one audio track per language: use `isDefaultAudio` (`bestAudioStream` does).
   - Live now is `videoDetails.isLive`; `isLiveContent` stays true after a livestream ends.
   - `ANDROID_VR` **requires** `"androidSdkVersion": 32` in `context.client`; omitting it causes YouTube to return an unplayable response.
   - Do **not** send `Origin` / `Referer` headers on native (`IOS`, `ANDROID_VR`) client requests — only on `WEB` clients.
   - `IOS` HLS streams often return `403` without a GVS Proof-of-Origin (PO) token.

3. **InnerTube `/browse` & Modern Renderers**:
   - `FEtrending` is retired by YouTube (returns HTTP 400). `fetchDiscoverFeed()` uses `FEwhat_to_watch` → `FEexplore` → `/search` fallback.
   - YouTube serves both legacy (`videoRenderer`, `compactVideoRenderer`, `gridVideoRenderer`) and modern (`lockupViewModel`, `shortsLockupViewModel`) renderers — keep both parsers maintained in `InnerTubeParsers.swift`.
   - Always strip ad renderers (`adPlacements`, `playerAds`, `adSlotRenderer`, `promotedSparklesWebRenderer`, etc.).

4. **AVFoundation & SwiftUI Rules**:
   - `AVPlayer` cannot decode `video/webm` (`AVFoundationErrorDomain -11828 / -12847`). Always filter `PlaybackStreams` strictly to HLS or `video/mp4` (`avc1`).
   - Configure `AVAudioSession` off `@MainActor` (e.g., `DispatchQueue.global(qos: .userInitiated).async`) to avoid main-thread hang warnings. Activate it only when playback starts: it stops other apps' audio.
   - `pause()` / `play()` set `isPlaying` first. Saving the history refreshes every `@Query` list on the main thread, so `pause()` does it 300 ms later: otherwise the button changes late.
   - Comments open in a panel below the video (or in the iPad sidebar), never in a sheet: a sheet covers the video.
   - `PlayerEngine` must not save progress before `canSaveProgress`, nor trust the player's clock while `pendingSeekTime` is set: both would overwrite the resume position with 0.
   - Deduplicate chapters extracted from `engagementPanels` by start time (`Int(startSeconds)`) because YouTube includes chapter lists multiple times in `/next` responses.

5. **Performance Rules**:
   - The watch history is never trimmed and changes during playback. Never put an unlimited `@Query` of `WatchHistoryEntry` in a tab (tabs stay mounted under the player): use a `fetchLimit`, `fetchCount`, or a query per card like `WatchProgressBar`. Only the full history list loads everything.
   - `VideoDetailView.body` runs on every frame of a drag. Whatever reads the library or download progress goes in its own view (`VideoActionBar`, `SubscribeButton`), which must not receive closures.
   - `PlayerEngine.load` applies `/next`, SponsorBlock, votes and artwork each on arrival. Don't await them together: one slow server would hold back the rest.
   - Append to or remove from a SwiftData relationship in one go. Item by item is quadratic.
   - `YouTubeResourceLoader.streamingSession` is shared with the stream probes of `InnerTubeClient`, so playback reuses their connections.

6. **Folder Sync (iCloud Drive)**:
   - CloudKit needs a paid developer account, so sync uses a folder picked in Files (security-scoped bookmark). Don't add an iCloud entitlement: free SideStore signing can't grant it.
   - Each device writes only its own `clair-sync-<deviceId>.json`, holding the full merged library. All files are read and merged; the newest record wins.
   - Deletions need no code where they happen: anything in the last sync result (`ClairSyncBase.json`) but missing from SwiftData is recorded as deleted. Never prune deletion dates, since a retired device's file would bring the items back.
   - `SyncManager.runOnce` must not suspend between capturing the library and saving the base. The base is loaded before that, off the main thread, and written only if its records changed.
   - Sync runs when the app comes back from the background, not on every `.active`: Control Center and alerts trigger that too.
   - Settings sync one by one, as strings, each with the date it was last changed (`AppSettings.syncedFields`). A setting never changed has no date and isn't shared, so a new device's defaults can't win. Add new settings to that list.
   - When adding a synced field, make it optional in `SyncDocument`, or older files stop decoding.

---

## Development Conventions

- **Keep `ClairCore` UI-free**: All networking, JSON/XML/CSV parsing, and business logic belong in `Packages/ClairCore` with deterministic fixture-based unit tests in `ClairCoreTests`.
- **Swift Concurrency & Observation**: Use SwiftData `@Model`, `@Observable`, and `@MainActor` for app state; keep `ClairCore` types `Sendable` and clients as `actor`s.
- **Project Generation**: Never edit `Clair.xcodeproj/project.pbxproj` by hand — edit `project.yml` and run `xcodegen generate`.
