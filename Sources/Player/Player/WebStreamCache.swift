import CryptoKit
import Foundation

/// Quiet background cache for online streams (YouTube / direct MP4 URLs).
/// Downloads a local copy in the background while `AVPlayer` streams normally; once ready,
/// playback swaps seamlessly to the local file so `2.5×`–`4×` speeds and instant keyframe
/// scrubbing work without extra UI clutter.
public final class WebStreamCache: @unchecked Sendable {
    public static let shared = WebStreamCache()

    private static let maxCacheBytes: Int64 = 2 * 1024 * 1024 * 1024 // 2 GB LRU cap
    private static let maxAgeSeconds: TimeInterval = 7 * 24 * 3600    // 7 days

    private let cacheDir: URL
    private let queue = DispatchQueue(label: "player.webcache", qos: .utility)
    private var activeProcess: Process?
    private var activeURLTask: URLSessionDownloadTask?
    private var activePageKey: String?

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.cacheDir = caches.appendingPathComponent("PlayerWebCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    private func cacheKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func cachedFileURL(for pageURL: URL) -> URL {
        cacheDir.appendingPathComponent("\(cacheKey(for: pageURL)).mp4")
    }

    /// Returns a completed cached local file if present, touching its modification date for LRU ordering.
    public func hit(for pageURL: URL) -> URL? {
        let file = cachedFileURL(for: pageURL)
        guard FileManager.default.fileExists(atPath: file.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? Int64, size > 64 * 1024 else {
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    /// Cancels any in-flight background download.
    public func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            if let proc = self.activeProcess, proc.isRunning {
                proc.terminate()
            }
            self.activeProcess = nil
            self.activeURLTask?.cancel()
            self.activeURLTask = nil
            self.activePageKey = nil
        }
    }

    /// Starts quietly downloading `pageURL` in the background. Invokes `onReady` on the main actor
    /// with the completed local `.mp4` URL if the download succeeds before being cancelled.
    public func prefetch(
        pageURL: URL,
        directURL: URL? = nil,
        onReady: @escaping @MainActor (URL) -> Void
    ) {
        if let existing = hit(for: pageURL) {
            Task { @MainActor in onReady(existing) }
            return
        }

        let key = cacheKey(for: pageURL)
        let dest = cachedFileURL(for: pageURL)
        let tempDest = cacheDir.appendingPathComponent("\(key).part.mp4")

        queue.async { [weak self] in
            guard let self else { return }
            if self.activePageKey == key { return }
            self.cancelSync()
            self.pruneSync(keeping: dest)
            self.activePageKey = key
            try? FileManager.default.removeItem(at: tempDest)

            // Direct HTTP MP4/MOV/M4V download via URLSession (pure Apple SDK).
            if let direct = directURL,
               ["mp4", "m4v", "mov"].contains(direct.pathExtension.lowercased()) {
                let task = URLSession.shared.downloadTask(with: direct) { [weak self] tmpURL, response, _ in
                    guard let self else { return }
                    self.queue.async {
                        guard self.activePageKey == key else { return }
                        self.activeURLTask = nil
                        self.activePageKey = nil
                        guard let tmpURL,
                              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                            return
                        }
                        try? FileManager.default.removeItem(at: dest)
                        if (try? FileManager.default.moveItem(at: tmpURL, to: dest)) != nil {
                            self.pruneSync(keeping: dest)
                            Task { @MainActor in onReady(dest) }
                        }
                    }
                }
                self.activeURLTask = task
                task.resume()
                return
            }

            // Web page URL (YouTube, etc.) via optional yt-dlp helper into a local MP4.
            guard let ytPath = ToolLocator.shared.path(for: "yt-dlp") else {
                self.activePageKey = nil
                return
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ytPath)
            var args = [
                "--no-playlist",
                "--no-warnings",
                "--no-part",
                "-f", "bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/b",
                "--merge-output-format", "mp4",
                "-o", tempDest.path
            ]
            if let ffPath = ToolLocator.shared.path(for: "ffmpeg") {
                args.append(contentsOf: ["--ffmpeg-location", ffPath])
            }
            args.append(contentsOf: ["--", pageURL.absoluteString])
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            proc.terminationHandler = { [weak self] finished in
                guard let self else { return }
                self.queue.async {
                    guard self.activePageKey == key else {
                        try? FileManager.default.removeItem(at: tempDest)
                        return
                    }
                    self.activeProcess = nil
                    self.activePageKey = nil
                    guard finished.terminationStatus == 0,
                          FileManager.default.fileExists(atPath: tempDest.path) else {
                        try? FileManager.default.removeItem(at: tempDest)
                        return
                    }
                    try? FileManager.default.removeItem(at: dest)
                    if (try? FileManager.default.moveItem(at: tempDest, to: dest)) != nil {
                        self.pruneSync(keeping: dest)
                        Task { @MainActor in onReady(dest) }
                    }
                }
            }

            do {
                try proc.run()
                self.activeProcess = proc
            } catch {
                self.activePageKey = nil
            }
        }
    }

    private func cancelSync() {
        if let proc = activeProcess, proc.isRunning {
            proc.terminate()
        }
        activeProcess = nil
        activeURLTask?.cancel()
        activeURLTask = nil
        activePageKey = nil
    }

    private func pruneSync(keeping: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return }

        let now = Date()
        var entries: [(url: URL, size: Int64, date: Date)] = []
        var totalSize: Int64 = 0

        for url in urls {
            guard url != keeping,
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
                continue
            }
            let size = Int64(values.fileSize ?? 0)
            let date = values.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(date) > Self.maxAgeSeconds || url.lastPathComponent.contains(".part.") {
                try? fm.removeItem(at: url)
                continue
            }
            totalSize += size
            entries.append((url: url, size: size, date: date))
        }

        for entry in entries.sorted(by: { $0.date < $1.date }) {
            guard totalSize > Self.maxCacheBytes else { break }
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }
}
