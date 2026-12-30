<p align="center">
  <img src="Clair/Assets.xcassets/AppIcon.appiconset/AppIcon-Light.png" width="128" alt="Clair app icon">
</p>

<h1 align="center">Clair</h1>

<p align="center">A native, ad-free YouTube client for iPhone and iPad.</p>

Clair is built with SwiftUI and `AVPlayer`. It talks to YouTube directly, with no account and no server in between, and keeps your library on your device.

## Features

- **Playback**: no ads, Picture in Picture, background audio, fullscreen, mini player, chapters, subtitles when available, and quality and speed controls
- **SponsorBlock**: skip sponsored segments, intros and promos, with a setting for each category
- **Return YouTube Dislike**: see dislike counts and the like ratio
- **Feed**: new videos from your subscriptions, plus a Discover feed
- **Hide Shorts**: remove them with one setting
- **Comments**: read comments and replies while the video keeps playing
- **Downloads**: save video (with a choice of quality and subtitles) or audio only
- **Library**: watch history with resume, Watch Later, playlists and subscriptions
- **Import and export**: bring in subscriptions from Google Takeout (CSV) or OPML, and export them as OPML
- **Sync**: share history, playlists and subscriptions between devices through an iCloud Drive folder

## Install

Clair requires iOS or iPadOS 17 or later. It is not on the App Store, so you need to sideload it.

**With SideStore**: add this source to get the app and its updates:

```
https://raw.githubusercontent.com/msk-mdi/clair/main/source.json
```

**Manually**: download `Clair.ipa` from the [latest release](https://github.com/msk-mdi/clair/releases/latest), then sign and install it with your sideloading tool. The IPA is unsigned.

## Sync between devices

In **Settings → Sync**, choose the same iCloud Drive folder on each device. Clair syncs when you open or leave the app. Downloads and settings are not synced.

## Privacy

Clair has no server of its own. The app contacts:

- **YouTube**, for videos, search, feeds and comments
- **SponsorBlock**, using only the first 4 characters of the video ID's SHA-256 hash
- **Return YouTube Dislike**, using the video ID

SponsorBlock and Return YouTube Dislike can each be turned off in Settings.

## Build from source

You need a Mac with Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
git clone https://github.com/msk-mdi/clair.git
cd clair
xcodegen generate
open Clair.xcodeproj
```

To run on a device, select your development team under **Signing & Capabilities** in Xcode. `xcodegen generate` resets this choice.

To build for the simulator from the command line:

```bash
xcodebuild -project Clair.xcodeproj -scheme Clair -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
```

Use `CODE_SIGN_IDENTITY=-` instead of `CODE_SIGNING_ALLOWED=NO` if you want to test HLS downloads, which fail in unsigned builds.

### Tests

The core package also runs on macOS, so its tests don't need a simulator:

```bash
swift test --package-path Packages/ClairCore
```

## Project structure

| Path | Contents |
| --- | --- |
| `Clair/` | The iOS app: interface, player, downloads, sync and SwiftData storage |
| `Packages/ClairCore/` | Networking, parsing and sync logic, with no UI code |
| `project.yml` | XcodeGen spec, the source of truth for `Clair.xcodeproj` |
| `source.json` | SideStore source, updated automatically on each release |

Edit `project.yml` rather than the Xcode project, and run `xcodegen generate` after adding, removing or renaming files. [AGENTS.md](AGENTS.md) covers the architecture and the YouTube and `AVPlayer` pitfalls to know before changing the player.

## Releasing

1. Update `CFBundleShortVersionString` and `CFBundleVersion` in `project.yml`, run `xcodegen generate`, and commit.
2. Push a matching tag, such as `v1.4.0`.

GitHub Actions then runs the tests, builds the IPA, publishes the release and updates `source.json`.

## Disclaimer

Clair is an unofficial project, not affiliated with or endorsed by YouTube or Google. It relies on private YouTube APIs that can change or stop working at any time. Using it may be against YouTube's Terms of Service.

## License

[Apache License 2.0](LICENSE)
