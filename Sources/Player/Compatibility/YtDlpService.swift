import CoreMedia
import Foundation
import VideoToolbox

public struct ExtractedFormat: Identifiable, Hashable, Sendable {
    public var id: String { formatId }
    public let formatId: String
    public let formatNote: String?
    public let ext: String
    public let resolution: String?
    public let vcodec: String?
    public let acodec: String?
    public let tbr: Double?
    public let url: URL?

    public var isVideoOnly: Bool {
        (vcodec != nil && vcodec != "none") && (acodec == nil || acodec == "none")
    }

    public var isAudioOnly: Bool {
        (acodec != nil && acodec != "none") && (vcodec == nil || vcodec == "none")
    }

    public var isMuxed: Bool {
        (vcodec != nil && vcodec != "none") && (acodec != nil && acodec != "none")
    }

    public var isNativeCompatible: Bool {
        guard let vc = vcodec, let ac = acodec else { return false }
        let videoOk = vc.contains("avc") || vc.contains("h264") || vc.contains("mp4v")
        let audioOk = ac.contains("mp4a") || ac.contains("aac") || ac.contains("mp3")
        let extOk = ext.lowercased() == "mp4" || ext.lowercased() == "m4a"
        return videoOk && audioOk && extOk
    }
}

public struct ExtractedMediaInfo: Sendable {
    public let id: String
    public let title: String
    public let uploader: String?
    public let duration: Double?
    public let thumbnailURL: URL?
    public let webpageURL: URL
    public let formats: [ExtractedFormat]
    public let selectedStreamURL: URL
    public let isDirectlyPlayable: Bool
    public let needsTranscodeOrMux: Bool
    public let needsPipedStream: Bool
    public let resolution: String?
    public let subtitles: [SubtitleTrack]
    public var hlsMasterPlaylist: String? = nil
    public var storyboard: StoryboardSpec? = nil

    public var formattedDuration: String {
        guard let d = duration, d > 0 else { return "Live / Unknown" }
        let total = Int(d)
        let m = (total % 3600) / 60
        let s = total % 60
        let h = total / 3600
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        } else {
            return String(format: "%02d:%02d", m, s)
        }
    }
}

public enum YtDlpError: LocalizedError, Sendable {
    case ytDlpNotFound
    case extractionFailed(String)
    case unparseableResponse
    case noStreamFound

    public var errorDescription: String? {
        switch self {
        case .ytDlpNotFound:
            return "yt-dlp was not found. Use Media Engines & Codecs (⌘,) to install automatically."
        case .extractionFailed(let message):
            return "Failed to extract online media: \(message)"
        case .unparseableResponse:
            return "The extractor returned an unexpected response format."
        case .noStreamFound:
            return "No compatible playback streams could be resolved from this URL."
        }
    }
}

/// Service that utilizes yt-dlp to extract direct media streams, formats, and metadata.
public final class YtDlpService: Sendable {
    public static let shared = YtDlpService()

    private init() {}

    public func extract(url: URL) async throws -> ExtractedMediaInfo {
        guard let ytPath = ToolLocator.shared.path(for: "yt-dlp") else {
            throw YtDlpError.ytDlpNotFound
        }

        var arguments = [
            "-J",
            "--all-subs",
            "--no-check-certificates",
            "--skip-download",
            "--no-warnings",
            "--no-playlist"
        ]

        if FileManager.default.fileExists(atPath: "/opt/homebrew/bin/deno") || FileManager.default.fileExists(atPath: "/opt/homebrew/bin/node") {
            arguments.append(contentsOf: ["--js-runtimes", "deno:/opt/homebrew/bin/deno,node:/opt/homebrew/bin/node"])
        }

        arguments.append(url.absoluteString)

        let result = try await ProcessRunner.run(executablePath: ytPath, arguments: arguments)

        guard result.isSuccess else {
            let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw YtDlpError.extractionFailed(stderr.isEmpty ? "Exit code \(result.exitCode)" : stderr)
        }

        guard let data = result.stdout.data(using: .utf8) else {
            throw YtDlpError.unparseableResponse
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YtDlpError.unparseableResponse
        }

        return try await parseExtractionJSON(json, originalURL: url)
    }

    /// Fetches an official HLS master manifest and drops tiny low-resolution variants while
    /// keeping the top resolutions (so `AVPlayer` starts sharp without blurry ABR ramp-up AND
    /// still has clean fallback tiers if bandwidth dips or a CDN chunk stalls mid-video).
    private func pinHighestVariant(in manifestURL: URL) async -> (playlist: String, resolution: String?)? {
        var req = URLRequest(url: manifestURL)
        req.timeoutInterval = 10.0
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        let lines = text.components(separatedBy: .newlines)
        var headerLines: [String] = []
        var variants: [(inf: String, uri: String, width: Int, height: Int, bandwidth: Int)] = []

        var idx = 0
        while idx < lines.count {
            let line = lines[idx].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let infLine = line
                var uriLine: String? = nil
                var nextIdx = idx + 1
                while nextIdx < lines.count {
                    let candidate = lines[nextIdx].trimmingCharacters(in: .whitespaces)
                    if !candidate.isEmpty && !candidate.hasPrefix("#") {
                        uriLine = candidate
                        idx = nextIdx
                        break
                    }
                    nextIdx += 1
                }
                if let uri = uriLine {
                    let dims = parseDimensions(from: infLine)
                    let bw = parseIntAttribute("BANDWIDTH", from: infLine) ?? 0
                    variants.append((inf: infLine, uri: uri, width: dims.w, height: dims.h, bandwidth: bw))
                }
            } else if !line.isEmpty {
                headerLines.append(line)
            }
            idx += 1
        }

        guard !variants.isEmpty else { return nil }
        // Keep the highest-bitrate variant per resolution, sorted highest to lowest.
        var bestByHeight: [Int: (inf: String, uri: String, width: Int, height: Int, bandwidth: Int)] = [:]
        for v in variants {
            if let existing = bestByHeight[v.height] {
                if v.bandwidth > existing.bandwidth { bestByHeight[v.height] = v }
            } else {
                bestByHeight[v.height] = v
            }
        }
        let sorted = bestByHeight.values.sorted {
            $0.height != $1.height ? $0.height > $1.height : $0.bandwidth > $1.bandwidth
        }
        // Keep top 3 unique resolutions (e.g. 4K, 1440p, 1080p/720p) for sharp start + stall resilience.
        let kept = Array(sorted.prefix(3))
        var outLines = headerLines
        outLines.append("")
        for v in kept {
            outLines.append(v.inf)
            outLines.append(v.uri)
        }
        let top = kept[0]
        let resLabel = (top.width > 0 && top.height > 0) ? "\(top.width)x\(top.height)" : nil
        return (outLines.joined(separator: "\n") + "\n", resLabel)
    }

    private func parseDimensions(from infLine: String) -> (w: Int, h: Int) {
        guard let range = infLine.range(of: "RESOLUTION=") else { return (0, 0) }
        let rest = infLine[range.upperBound...]
        let value = rest.prefix(while: { $0 != "," && $0 != " " })
        let parts = value.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else {
            return (0, 0)
        }
        return (w, h)
    }

    private func parseIntAttribute(_ key: String, from line: String) -> Int? {
        guard let range = line.range(of: "\(key)=") else { return nil }
        let rest = line[range.upperBound...]
        let value = rest.prefix(while: { $0.isNumber })
        return Int(value)
    }

    private func probeURL(_ url: URL) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 10.0
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)", forHTTPHeaderField: "User-Agent")
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse {
                return (200...299).contains(http.statusCode)
            }
            return false
        } catch {
            return false
        }
    }

    private func parseExtractionJSON(_ json: [String: Any], originalURL: URL) async throws -> ExtractedMediaInfo {
        let id = json["id"] as? String ?? UUID().uuidString
        let title = json["title"] as? String ?? "Online Stream (\(id))"
        let uploader = json["uploader"] as? String ?? json["channel"] as? String
        let duration = json["duration"] as? Double
        let thumbString = json["thumbnail"] as? String
        let thumbURL = thumbString.flatMap { URL(string: $0) }

        // Parse Subtitles & Auto-generated Captions
        var parsedSubtitles: [SubtitleTrack] = []

        // 1. Manual / Author-provided Subtitles
        if let subsDict = json["subtitles"] as? [String: [[String: Any]]] {
            for (lang, formats) in subsDict {
                let vttFormat = formats.first(where: { ($0["ext"] as? String) == "vtt" }) ?? formats.first
                guard let urlStr = vttFormat?["url"] as? String, let streamURL = URL(string: urlStr) else { continue }
                let rawName = vttFormat?["name"] as? String
                let langName = Locale.current.localizedString(forLanguageCode: lang) ?? lang.uppercased()
                let displayName = rawName ?? langName
                parsedSubtitles.append(SubtitleTrack(
                    id: "manual_\(lang)",
                    name: displayName,
                    languageCode: lang,
                    isAutoGenerated: false,
                    vttURL: streamURL
                ))
            }
        }

        // 2. Auto-generated Captions
        if let autoDict = json["automatic_captions"] as? [String: [[String: Any]]] {
            for (lang, formats) in autoDict {
                // Ensure we don't duplicate if a manual track already exists
                if parsedSubtitles.contains(where: { $0.languageCode == lang && !$0.isAutoGenerated }) {
                    continue
                }
                let vttFormat = formats.first(where: { ($0["ext"] as? String) == "vtt" }) ?? formats.first
                guard let urlStr = vttFormat?["url"] as? String, let streamURL = URL(string: urlStr) else { continue }
                let rawName = vttFormat?["name"] as? String
                let langName = Locale.current.localizedString(forLanguageCode: lang) ?? lang.uppercased()
                let baseName = rawName ?? langName
                let displayName = "\(baseName) [Auto-generated]"
                parsedSubtitles.append(SubtitleTrack(
                    id: "auto_\(lang)",
                    name: displayName,
                    languageCode: lang,
                    isAutoGenerated: true,
                    vttURL: streamURL
                ))
            }
        }

        // Sort: Manual first, then auto-generated; English and common languages towards the top
        parsedSubtitles.sort { a, b in
            if a.isAutoGenerated != b.isAutoGenerated {
                return !a.isAutoGenerated // manual first
            }
            let aCode = a.languageCode?.lowercased() ?? ""
            let bCode = b.languageCode?.lowercased() ?? ""
            if aCode == "en" { return true }
            if bCode == "en" { return false }
            return a.name < b.name
        }

        var parsedFormats: [ExtractedFormat] = []
        if let rawFormats = json["formats"] as? [[String: Any]] {
            for item in rawFormats {
                guard let fId = item["format_id"] as? String,
                      let urlStr = item["url"] as? String,
                      let streamURL = URL(string: urlStr) else { continue }

                let ext = item["ext"] as? String ?? "mp4"
                let vcodec = item["vcodec"] as? String
                let acodec = item["acodec"] as? String
                let note = item["format_note"] as? String
                let resolution = item["resolution"] as? String
                let tbr = item["tbr"] as? Double

                parsedFormats.append(ExtractedFormat(
                    formatId: fId,
                    formatNote: note,
                    ext: ext,
                    resolution: resolution,
                    vcodec: vcodec,
                    acodec: acodec,
                    tbr: tbr,
                    url: streamURL
                ))
            }
        }

        // 1. Direct native HLS (.m3u8) streams from online hosts (e.g. direct playlist URL)
        if originalURL.pathExtension.lowercased() == "m3u8",
           let m3u8Format = parsedFormats.first(where: { $0.url?.absoluteString.contains(".m3u8") == true }) {
            return ExtractedMediaInfo(
                id: id,
                title: title,
                uploader: uploader,
                duration: duration,
                thumbnailURL: thumbURL,
                webpageURL: originalURL,
                formats: parsedFormats,
                selectedStreamURL: m3u8Format.url!,
                isDirectlyPlayable: true,
                needsTranscodeOrMux: false,
                needsPipedStream: false,
                resolution: m3u8Format.resolution,
                subtitles: parsedSubtitles,
                hlsMasterPlaylist: nil
            )
        }

        // Parse highest-resolution storyboard spritesheet (e.g. YouTube sb0 480x180) for instant HLS preview scrubbing.
        var bestStoryboard: StoryboardSpec? = nil
        if let rawFormats = json["formats"] as? [[String: Any]] {
            var bestArea = 0
            for item in rawFormats {
                let ext = (item["ext"] as? String)?.lowercased() ?? ""
                let fId = (item["format_id"] as? String)?.lowercased() ?? ""
                guard ext == "mhtml" || fId.hasPrefix("sb") else { continue }
                guard let w = item["width"] as? Int, w > 0,
                      let h = item["height"] as? Int, h > 0,
                      let rows = item["rows"] as? Int, rows > 0,
                      let cols = item["columns"] as? Int, cols > 0,
                      let fps = item["fps"] as? Double, fps > 0,
                      let frags = item["fragments"] as? [[String: Any]] else { continue }
                let urls = frags.compactMap { ($0["url"] as? String).flatMap(URL.init(string:)) }
                guard !urls.isEmpty else { continue }
                let area = w * h
                if area > bestArea {
                    bestArea = area
                    bestStoryboard = StoryboardSpec(
                        tileWidth: w,
                        tileHeight: h,
                        rows: rows,
                        columns: cols,
                        fps: fps,
                        fragmentURLs: urls
                    )
                }
            }
        }

        // 1b. Official HLS master manifest (`manifest_url`) provided by the platform (YouTube, Twitch, etc.).
        // AVPlayer streams directly from the platform's RFC-8216 manifest with
        // native segment random access (instant seeking to any timestamp), adaptive quality up to 4K,
        // and zero ffmpeg piping or temp segment files.
        if let rawFormats = json["formats"] as? [[String: Any]] {
            var bestManifestURL: URL? = nil
            var bestManifestHeight = -1
            for item in rawFormats {
                guard let mStr = item["manifest_url"] as? String,
                      let mURL = URL(string: mStr),
                      let scheme = mURL.scheme?.lowercased(),
                      scheme == "https" || scheme == "http" else { continue }
                let proto = (item["protocol"] as? String)?.lowercased() ?? ""
                guard proto.contains("m3u8") || mStr.contains("hls") else { continue }
                let h = item["height"] as? Int ?? 0
                if h > bestManifestHeight {
                    bestManifestHeight = h
                    bestManifestURL = mURL
                }
            }
            if let manifestURL = bestManifestURL {
                let pinned = await pinHighestVariant(in: manifestURL)
                let isGoogleVideo = manifestURL.host?.contains("googlevideo.com") == true
                let manifestLive: Bool
                if pinned != nil || isGoogleVideo {
                    manifestLive = true
                } else {
                    manifestLive = await probeURL(manifestURL)
                }
                if manifestLive {
                    let topRes = pinned?.resolution
                        ?? (bestManifestHeight > 0 ? "\(bestManifestHeight)p" : (json["resolution"] as? String ?? "Auto (Adaptive HLS)"))
                    return ExtractedMediaInfo(
                        id: id,
                        title: title,
                        uploader: uploader,
                        duration: duration,
                        thumbnailURL: thumbURL,
                        webpageURL: originalURL,
                        formats: parsedFormats,
                        selectedStreamURL: manifestURL,
                        isDirectlyPlayable: true,
                        needsTranscodeOrMux: false,
                        needsPipedStream: false,
                        resolution: topRes,
                        subtitles: parsedSubtitles,
                        hlsMasterPlaylist: pinned?.playlist,
                        storyboard: bestStoryboard
                    )
                }
            }
        }

        // 2. For online platforms without an official HLS manifest, fall through to piped fMP4 streaming:
        return ExtractedMediaInfo(
            id: id,
            title: title,
            uploader: uploader,
            duration: duration,
            thumbnailURL: thumbURL,
            webpageURL: originalURL,
            formats: parsedFormats,
            selectedStreamURL: originalURL,
            isDirectlyPlayable: false,
            needsTranscodeOrMux: true,
            needsPipedStream: true,
            resolution: json["resolution"] as? String ?? "Best Available (HD)",
            subtitles: parsedSubtitles,
            hlsMasterPlaylist: nil,
            storyboard: bestStoryboard
        )
    }
}
