import Foundation
import CoreGraphics

/// Maps video sizes to YouTube's quality names (1080 for "1080p").
public enum VideoQuality {
    /// Based on the short side for vertical and 4:3 videos, and on the long side for wide ones: 1920×800 is 1080p.
    public static func quality(of size: CGSize) -> Int {
        let short = min(size.width, size.height)
        let long = max(size.width, size.height)
        return Int(max(short, (long * 9 / 16).rounded(.down)))
    }

    /// The sizes to try for a download, best first: those within `maxQuality`, or only the smallest if none is.
    public static func downloadOrder(_ sizes: [CGSize], maxQuality: Int?) -> [CGSize] {
        var unique: [CGSize] = []
        for size in sizes where size.width > 0 && size.height > 0 && !unique.contains(size) { unique.append(size) }
        let sorted = unique.sorted { ($0.width * $0.height) > ($1.width * $1.height) }
        guard let maxQuality else { return sorted }
        let fitting = sorted.filter { quality(of: $0) <= maxQuality }
        return fitting.isEmpty ? Array(sorted.suffix(1)) : fitting
    }
}

public enum SubtitleLanguages {
    private static let common = [
        "en", "fr", "es", "de", "it", "pt", "nl", "pl", "sv", "tr", "ru", "uk",
        "ar", "he", "hi", "id", "vi", "th", "ja", "ko", "zh-Hans", "zh-Hant"
    ]

    /// Languages to offer in Settings: the device's first, then the common ones. Always includes `selected`.
    public static func choices(preferred: [String], selected: String?) -> [String] {
        var result: [String] = []
        for code in preferred.map(simplified) + common + [selected].compactMap({ $0 }) where !result.contains(code) {
            result.append(code)
        }
        return result
    }

    /// Index of the tag that suits `language` best: the same tag, else the language without a region, else any
    /// region of it. Never another script (Simplified for Traditional Chinese).
    public static func bestMatch(for language: String, in tags: [String]) -> Int? {
        if let exact = tags.firstIndex(where: { $0.caseInsensitiveCompare(language) == .orderedSame }) { return exact }
        let wanted = simplified(language)
        let matches = tags.indices.filter { !tags[$0].isEmpty && simplified(tags[$0]) == wanted }
        return matches.first { !tags[$0].contains("-") } ?? matches.first
    }

    /// Drops the region, but keeps the script for Chinese: "fr-CA" → "fr", "zh-TW" → "zh-Hant".
    private static func simplified(_ tag: String) -> String {
        let language = Locale.Language(identifier: tag)
        let code = language.languageCode?.identifier.lowercased() ?? tag.lowercased()
        // YouTube still uses the old codes.
        switch code {
        case "iw": return "he"
        case "in": return "id"
        case "zh":
            let script = Locale.Language(identifier: language.maximalIdentifier).script?.identifier ?? "Hans"
            return "zh-\(script)"
        default: return code
        }
    }
}
