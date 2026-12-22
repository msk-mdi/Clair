import Foundation
import SwiftUI
import ClairCore

public enum VideoQualityPreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case p2160 = "2160p"
    case p1440 = "1440p"
    case p1080 = "1080p"
    case p720 = "720p"
    case p480 = "480p"
    case p360 = "360p"
    case audioOnly = "Audio Only"

    public var id: String { rawValue }

    /// Max video height for adaptive stream selection (nil = best available).
    public var maxHeight: Int? {
        switch self {
        case .auto, .audioOnly: return nil
        case .p2160: return 2160
        case .p1440: return 1440
        case .p1080: return 1080
        case .p720: return 720
        case .p480: return 480
        case .p360: return 360
        }
    }
}

extension VideoQualityPreference {
    /// The qualities offered for video downloads.
    static let downloadCases = allCases.filter { $0 != .audioOnly }

    var downloadLabel: String { self == .auto ? "Best Available" : rawValue }
}

@MainActor
@Observable
public final class AppSettings {
    private let defaults: UserDefaults

    public var hideShorts: Bool {
        didSet { defaults.set(hideShorts, forKey: Keys.hideShorts) }
    }

    public var preferredQuality: VideoQualityPreference {
        didSet { defaults.set(preferredQuality.rawValue, forKey: Keys.preferredQuality) }
    }

    public var defaultPlaybackSpeed: Float {
        didSet { defaults.set(defaultPlaybackSpeed, forKey: Keys.defaultPlaybackSpeed) }
    }

    public var autoStartPiP: Bool {
        didSet { defaults.set(autoStartPiP, forKey: Keys.autoStartPiP) }
    }

    /// In fullscreen, zoom the video to fill the screen (crops the edges) instead of showing bars.
    public var fullscreenZoomToFill: Bool {
        didSet { defaults.set(fullscreenZoomToFill, forKey: Keys.fullscreenZoomToFill) }
    }

    public var backgroundAudioEnabled: Bool {
        didSet { defaults.set(backgroundAudioEnabled, forKey: Keys.backgroundAudioEnabled) }
    }

    public var sponsorBlockEnabled: Bool {
        didSet { defaults.set(sponsorBlockEnabled, forKey: Keys.sponsorBlockEnabled) }
    }

    public var sponsorBlockActions: [SponsorCategory: SponsorAction] {
        didSet { saveSponsorActions() }
    }

    public var returnYouTubeDislikeEnabled: Bool {
        didSet { defaults.set(returnYouTubeDislikeEnabled, forKey: Keys.returnYouTubeDislikeEnabled) }
    }

    public var downloadQuality: VideoQualityPreference {
        didSet { defaults.set(downloadQuality.rawValue, forKey: Keys.downloadQuality) }
    }

    /// Language code of the subtitles saved with video downloads; nil for none.
    public var downloadSubtitleLanguage: String? {
        didSet { defaults.set(downloadSubtitleLanguage, forKey: Keys.downloadSubtitleLanguage) }
    }

    public var downloadOverCellular: Bool {
        didSet { defaults.set(downloadOverCellular, forKey: Keys.downloadOverCellular) }
    }

    public var downloadOptions: DownloadOptions {
        DownloadOptions(
            maxQuality: downloadQuality.maxHeight,
            subtitleLanguage: downloadSubtitleLanguage,
            allowsCellular: downloadOverCellular
        )
    }

    public var recentSearches: [String] {
        didSet { defaults.set(recentSearches, forKey: Keys.recentSearches) }
    }

    private enum Keys {
        static let hideShorts = "clair.hideShorts"
        static let preferredQuality = "clair.preferredQuality"
        static let defaultPlaybackSpeed = "clair.defaultPlaybackSpeed"
        static let autoStartPiP = "clair.autoStartPiP"
        static let fullscreenZoomToFill = "clair.fullscreenZoomToFill"
        static let backgroundAudioEnabled = "clair.backgroundAudioEnabled"
        static let sponsorBlockEnabled = "clair.sponsorBlockEnabled"
        static let sponsorBlockActions = "clair.sponsorBlockActions"
        static let returnYouTubeDislikeEnabled = "clair.returnYouTubeDislikeEnabled"
        static let downloadQuality = "clair.downloadQuality"
        static let downloadSubtitleLanguage = "clair.downloadSubtitleLanguage"
        static let downloadOverCellular = "clair.downloadOverCellular"
        static let recentSearches = "clair.recentSearches"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.hideShorts = defaults.object(forKey: Keys.hideShorts) as? Bool ?? true
        self.preferredQuality = (defaults.string(forKey: Keys.preferredQuality).flatMap(VideoQualityPreference.init(rawValue:))) ?? .auto
        let speed = defaults.float(forKey: Keys.defaultPlaybackSpeed)
        self.defaultPlaybackSpeed = speed > 0 ? speed : 1.0
        self.autoStartPiP = defaults.object(forKey: Keys.autoStartPiP) as? Bool ?? true
        self.fullscreenZoomToFill = defaults.object(forKey: Keys.fullscreenZoomToFill) as? Bool ?? true
        self.backgroundAudioEnabled = defaults.object(forKey: Keys.backgroundAudioEnabled) as? Bool ?? true
        self.sponsorBlockEnabled = defaults.object(forKey: Keys.sponsorBlockEnabled) as? Bool ?? true
        self.returnYouTubeDislikeEnabled = defaults.object(forKey: Keys.returnYouTubeDislikeEnabled) as? Bool ?? true
        self.downloadQuality = defaults.string(forKey: Keys.downloadQuality).flatMap(VideoQualityPreference.init(rawValue:)) ?? .p1080
        self.downloadSubtitleLanguage = defaults.string(forKey: Keys.downloadSubtitleLanguage)
        self.downloadOverCellular = defaults.object(forKey: Keys.downloadOverCellular) as? Bool ?? true
        self.recentSearches = defaults.stringArray(forKey: Keys.recentSearches) ?? []

        var actions: [SponsorCategory: SponsorAction] = [:]
        if let rawDict = defaults.dictionary(forKey: Keys.sponsorBlockActions) as? [String: String] {
            for category in SponsorCategory.allCases {
                actions[category] = rawDict[category.rawValue].flatMap(SponsorAction.init(rawValue:)) ?? category.defaultAction
            }
        } else {
            for category in SponsorCategory.allCases {
                actions[category] = category.defaultAction
            }
        }
        self.sponsorBlockActions = actions
    }

    public func action(for category: SponsorCategory) -> SponsorAction {
        sponsorBlockActions[category] ?? category.defaultAction
    }

    public func setAction(_ action: SponsorAction, for category: SponsorCategory) {
        sponsorBlockActions[category] = action
    }

    public var enabledSponsorCategories: [SponsorCategory] {
        guard sponsorBlockEnabled else { return [] }
        return SponsorCategory.allCases.filter { action(for: $0) != .disabled }
    }

    public func recordSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = recentSearches.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        updated.insert(trimmed, at: 0)
        recentSearches = Array(updated.prefix(15))
    }

    public func clearRecentSearches() {
        recentSearches = []
    }

    private func saveSponsorActions() {
        var raw: [String: String] = [:]
        for (cat, act) in sponsorBlockActions {
            raw[cat.rawValue] = act.rawValue
        }
        defaults.set(raw, forKey: Keys.sponsorBlockActions)
    }
}

public extension SponsorCategory {
    var color: Color {
        switch self {
        case .sponsor: return .green
        case .selfpromo: return .yellow
        case .interaction: return .pink
        case .intro: return .cyan
        case .outro: return .blue
        case .preview: return .indigo
        case .musicOfftopic: return .orange
        }
    }
}
