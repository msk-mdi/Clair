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
        didSet { save(hideShorts, forKey: Keys.hideShorts, changed: hideShorts != oldValue) }
    }

    public var preferredQuality: VideoQualityPreference {
        didSet { save(preferredQuality.rawValue, forKey: Keys.preferredQuality, changed: preferredQuality != oldValue) }
    }

    public var defaultPlaybackSpeed: Float {
        didSet { save(defaultPlaybackSpeed, forKey: Keys.defaultPlaybackSpeed, changed: defaultPlaybackSpeed != oldValue) }
    }

    public var autoStartPiP: Bool {
        didSet { save(autoStartPiP, forKey: Keys.autoStartPiP, changed: autoStartPiP != oldValue) }
    }

    /// In fullscreen, zoom the video to fill the screen (crops the edges) instead of showing bars.
    public var fullscreenZoomToFill: Bool {
        didSet { save(fullscreenZoomToFill, forKey: Keys.fullscreenZoomToFill, changed: fullscreenZoomToFill != oldValue) }
    }

    public var backgroundAudioEnabled: Bool {
        didSet { save(backgroundAudioEnabled, forKey: Keys.backgroundAudioEnabled, changed: backgroundAudioEnabled != oldValue) }
    }

    public var sponsorBlockEnabled: Bool {
        didSet { save(sponsorBlockEnabled, forKey: Keys.sponsorBlockEnabled, changed: sponsorBlockEnabled != oldValue) }
    }

    public var sponsorBlockActions: [SponsorCategory: SponsorAction] {
        didSet {
            saveSponsorActions()
            for category in SponsorCategory.allCases where sponsorBlockActions[category] != oldValue[category] {
                modificationDates[Keys.sponsorAction(category)] = Date()
            }
        }
    }

    public var returnYouTubeDislikeEnabled: Bool {
        didSet { save(returnYouTubeDislikeEnabled, forKey: Keys.returnYouTubeDislikeEnabled, changed: returnYouTubeDislikeEnabled != oldValue) }
    }

    public var downloadQuality: VideoQualityPreference {
        didSet { save(downloadQuality.rawValue, forKey: Keys.downloadQuality, changed: downloadQuality != oldValue) }
    }

    /// Language code of the subtitles saved with video downloads; nil for none.
    public var downloadSubtitleLanguage: String? {
        didSet { save(downloadSubtitleLanguage, forKey: Keys.downloadSubtitleLanguage, changed: downloadSubtitleLanguage != oldValue) }
    }

    public var downloadOverCellular: Bool {
        didSet { save(downloadOverCellular, forKey: Keys.downloadOverCellular, changed: downloadOverCellular != oldValue) }
    }

    public var downloadOptions: DownloadOptions {
        DownloadOptions(
            maxQuality: downloadQuality.maxHeight,
            subtitleLanguage: downloadSubtitleLanguage,
            allowsCellular: downloadOverCellular,
            includeSponsorBlock: sponsorBlockEnabled,
            includeDislikes: returnYouTubeDislikeEnabled
        )
    }

    public var recentSearches: [String] {
        didSet { defaults.set(recentSearches, forKey: Keys.recentSearches) }
    }

    /// When each setting was last changed, by key: on sync, the newest value wins.
    /// Settings never changed have no date and aren't shared, so a new device can't reset the others.
    @ObservationIgnored private var modificationDates: [String: Date] {
        didSet { defaults.set(modificationDates, forKey: Keys.modificationDates) }
    }

    private enum Keys {
        static let modificationDates = "clair.settingsModifiedAt"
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

        static func sponsorAction(_ category: SponsorCategory) -> String { "\(sponsorBlockActions).\(category.rawValue)" }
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

        if let dates = defaults.dictionary(forKey: Keys.modificationDates) as? [String: Date] {
            self.modificationDates = dates
        } else {
            // First launch since settings are synced: share those already chosen, but let any later change win.
            var keys = Self.syncedFields.map(\.key).filter { defaults.object(forKey: $0) != nil }
            keys += SponsorCategory.allCases.filter { actions[$0] != $0.defaultAction }.map(Keys.sponsorAction)
            let dates = Dictionary(uniqueKeysWithValues: keys.map { ($0, Date.distantPast) })
            self.modificationDates = dates
            defaults.set(dates, forKey: Keys.modificationDates)
        }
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

    private func save(_ value: Any?, forKey key: String, changed: Bool) {
        guard changed else { return }
        defaults.set(value, forKey: key)
        modificationDates[key] = Date()
    }

    // MARK: - Sync

    /// How a setting is written to and read from the sync files. Values this version doesn't know are ignored.
    private struct SyncedField {
        let key: String
        let read: @MainActor (AppSettings) -> String
        let write: @MainActor (AppSettings, String) -> Void
    }

    private static func field<Value: LosslessStringConvertible>(
        _ key: String, _ path: ReferenceWritableKeyPath<AppSettings, Value>
    ) -> SyncedField {
        SyncedField(key: key, read: { $0[keyPath: path].description }, write: { settings, text in
            if let value = Value(text) { settings[keyPath: path] = value }
        })
    }

    private static func qualityField(
        _ key: String, _ path: ReferenceWritableKeyPath<AppSettings, VideoQualityPreference>
    ) -> SyncedField {
        SyncedField(key: key, read: { $0[keyPath: path].rawValue }, write: { settings, text in
            if let value = VideoQualityPreference(rawValue: text) { settings[keyPath: path] = value }
        })
    }

    /// The SponsorBlock actions are synced one category at a time.
    private static let syncedFields: [SyncedField] = [
        field(Keys.hideShorts, \.hideShorts),
        qualityField(Keys.preferredQuality, \.preferredQuality),
        field(Keys.defaultPlaybackSpeed, \.defaultPlaybackSpeed),
        field(Keys.autoStartPiP, \.autoStartPiP),
        field(Keys.fullscreenZoomToFill, \.fullscreenZoomToFill),
        field(Keys.backgroundAudioEnabled, \.backgroundAudioEnabled),
        field(Keys.sponsorBlockEnabled, \.sponsorBlockEnabled),
        field(Keys.returnYouTubeDislikeEnabled, \.returnYouTubeDislikeEnabled),
        qualityField(Keys.downloadQuality, \.downloadQuality),
        // Empty for no subtitles.
        SyncedField(
            key: Keys.downloadSubtitleLanguage,
            read: { $0.downloadSubtitleLanguage ?? "" },
            write: { $0.downloadSubtitleLanguage = $1.isEmpty ? nil : $1 }
        ),
        field(Keys.downloadOverCellular, \.downloadOverCellular)
    ] + SponsorCategory.allCases.map { category in
        SyncedField(
            key: Keys.sponsorAction(category),
            read: { $0.action(for: category).rawValue },
            write: { settings, text in
                if let action = SponsorAction(rawValue: text) { settings.setAction(action, for: category) }
            }
        )
    }

    var syncRecords: [SyncedSetting] {
        Self.syncedFields.compactMap { field in
            modificationDates[field.key].map { SyncedSetting(key: field.key, value: field.read(self), modifiedAt: $0) }
        }
    }

    func apply(_ records: [String: SyncedSetting]) {
        for field in Self.syncedFields {
            guard let record = records[field.key] else { continue }
            if field.read(self) != record.value { field.write(self, record.value) }
            // Left alone if the value wasn't understood, so the local one isn't passed off as the newest.
            if field.read(self) == record.value, modificationDates[field.key] != record.modifiedAt {
                modificationDates[field.key] = record.modifiedAt
            }
        }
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
