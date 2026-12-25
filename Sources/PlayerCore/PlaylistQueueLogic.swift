import Foundation

/// Pure queue and A–B loop helper logic shared between Player and unit tests.
public enum PlaylistQueueLogic {
    public static let supportedMediaExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "ts", "flv", "wmv", "mpg", "mpeg",
        "mp3", "m4a", "flac", "alac", "wav", "aac", "ogg", "opus", "aiff", "thd", "truehd", "mlp"
    ]

    public static func isSupportedMediaURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return supportedMediaExtensions.contains(url.pathExtension.lowercased())
    }

    /// Scans a directory (shallow, skipping hidden files) and returns supported media URLs sorted naturally.
    public static func mediaURLs(inFolder folderURL: URL) -> [URL] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return contents
            .filter { url in
                let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
                return isRegular && isSupportedMediaURL(url)
            }
            .sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
    }

    /// Computes the next index when playback ends or user skips forward.
    public static func nextIndex(
        currentIndex: Int?,
        count: Int,
        wrapAround: Bool
    ) -> Int? {
        guard count > 0, let current = currentIndex else { return nil }
        if current + 1 < count {
            return current + 1
        }
        return wrapAround ? 0 : nil
    }

    /// Computes the previous index when user skips backward.
    public static func previousIndex(
        currentIndex: Int?,
        count: Int,
        wrapAround: Bool
    ) -> Int? {
        guard count > 0, let current = currentIndex else { return nil }
        if current - 1 >= 0 {
            return current - 1
        }
        return wrapAround ? count - 1 : nil
    }

    /// Validates an A–B loop range, requiring at least 0.2 seconds between A and B.
    public static func validatedABLoopRange(a: Double, b: Double, minimumSpan: Double = 0.2) -> (start: Double, end: Double)? {
        guard a.isFinite, b.isFinite, a >= 0, b >= 0 else { return nil }
        let low = min(a, b)
        let high = max(a, b)
        guard high - low >= minimumSpan else { return nil }
        return (low, high)
    }
}
