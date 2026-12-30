import Foundation

/// YouTube's M4A files, and the video-only MP4 files played with them, can declare twice their real duration.
public enum AudioDuration {
    /// The real length in seconds of a file that declares `declared`, given the video's rounded length.
    public static func corrected(declared: Double, videoSeconds: Int) -> Double {
        let expected = Double(videoSeconds)
        // The margin keeps very short videos, whose rounded length can be far off in proportion.
        guard expected > 0, declared > expected * 1.5, declared - expected > 2 else { return declared }
        let half = declared / 2
        // One more second keeps the ending, since `videoSeconds` is rounded.
        return abs(half - expected) <= 2 ? half : expected + 1
    }
}
