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

    /// Fetches an official HLS master manifest and returns a filtered copy keeping all
    /// `#EXT-X-MEDIA` (audio/subtitle) lines verbatim plus only the highest-resolution
    /// `#EXT-X-STREAM-INF` variant (breaking ties by bandwidth) so `AVPlayer` starts at
    /// maximum quality from frame 1 with zero blurry ABR ramp-up.
    private func pinHighestVariant(in manifestURL: URL) async -> (playlist: String, resolution: String?)? {
        var req = URLRequest(url: manifestURL)
        req.timeoutInterval = 5.0
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        let lines = text.components(separatedBy: .newlines)
        var headerLines: [String] = []
        var bestEntry: (inf: String, uri: String, area: Int, bandwidth: Int, resLabel: String?)? = nil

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
                    let (area, resLabel) = parseResolution(from: infLine)
                    let bw = parseIntAttribute("BANDWIDTH", from: infLine) ?? 0
                    let isBetter = bestEntry.map { area > $0.area || (area == $0.area && bw > $0.bandwidth) } ?? true
                    if isBetter {
                        bestEntry = (inf: infLine, uri: uri, area: area, bandwidth: bw, resLabel: resLabel)
                    }
                }
            } else if !line.isEmpty {
                headerLines.append(line)
            }
            idx += 1
        }

        guard let best = bestEntry else { return nil }
        let pinned = (headerLines + ["", best.inf, best.uri]).joined(separator: "\n") + "\n"
        return (pinned, best.resLabel)
    }

    private func parseResolution(from infLine: String) -> (area: Int, label: String?) {
        guard let range = infLine.range(of: "RESOLUTION=") else { return (0, nil) }
        let rest = infLine[range.upperBound...]
        let value = rest.prefix(while: { $0 != "," && $0 != " " })
        let parts = value.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else {
            return (0, nil)
        }
        return (w * h, "\(w)x\(h)")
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
        req.timeoutInterval = 3.5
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
                let manifestLive = (pinned != nil) ? true : await probeURL(manifestURL)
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

        // Determine the highest video resolution available across ALL extracted formats
        // (including DASH VP9/AV1 1440p/4K/8K streams) so we never downgrade to a lower HLS variant.
        var maxAvailableHeight = 0
        if let rawFormats = json["formats"] as? [[String: Any]] {
            for item in rawFormats {
                let vcodec = item["vcodec"] as? String ?? "none"
                guard vcodec != "none" else { continue }
                if let h = item["height"] as? Int, h > maxAvailableHeight {
                    maxAvailableHeight = h
                }
            }
        }

        // 2. Multi-variant HLS formats available (YouTube, Vimeo, Twitch, etc.)
        // By compiling a master playlist combining native Apple-compatible video variants
        // and native AAC audio tracks, AVPlayer can stream directly from CDN nodes with full line speed,
        // adaptive bitrate, zero CPU transcode overhead, and instant timeline scrubbing anywhere.
        var videoVariants: [(width: Int, height: Int, bandwidth: Int, vcodec: String, url: URL)] = []
        var audioVariants: [(id: String, name: String, language: String?, isDefault: Bool, url: URL)] = []

        if let rawFormats = json["formats"] as? [[String: Any]] {
            for item in rawFormats {
                guard let proto = item["protocol"] as? String, proto.contains("m3u8"),
                      let urlStr = item["url"] as? String,
                      let streamURL = URL(string: urlStr) else { continue }

                let vcodec = item["vcodec"] as? String ?? "none"
                let acodec = item["acodec"] as? String ?? "none"
                let fId = item["format_id"] as? String ?? ""

                // Restrict direct HLS master playlists to H.264 / HEVC.
                // YouTube's VP9 HLS uses multi-range `/slices=` fMP4 URLs that stall AVPlayer after segment 0;
                // higher-res VP9/AV1 streams fall through to FFmpegPipeline's clean local fMP4 HLS remux instead.
                if vcodec != "none" && (vcodec.contains("avc") || vcodec.contains("h264") || vcodec.contains("hev") || vcodec.contains("hvc")) {
                    let w = item["width"] as? Int ?? 1920
                    let h = item["height"] as? Int ?? 1080
                    let tbr = item["tbr"] as? Double ?? 2500.0
                    let bw = Int(tbr * 1000)
                    // Keep the highest bitrate variant for each resolution.
                    if let existingIdx = videoVariants.firstIndex(where: { $0.height == h }) {
                        if bw > videoVariants[existingIdx].bandwidth {
                            videoVariants[existingIdx] = (width: w, height: h, bandwidth: bw, vcodec: vcodec, url: streamURL)
                        }
                    } else {
                        videoVariants.append((width: w, height: h, bandwidth: bw, vcodec: vcodec, url: streamURL))
                    }
                } else if vcodec == "none" || (acodec != "none" && !acodec.isEmpty) {
                    let lang = item["language"] as? String
                    let note = item["format_note"] as? String ?? ""
                    let isOriginal = note.lowercased().contains("original") || lang == "en-US" || lang == "en"
                    let name = note.isEmpty ? (lang ?? "Audio") : note
                    // Filter duplicates by URL
                    if !audioVariants.contains(where: { $0.url == streamURL }) {
                        audioVariants.append((id: fId, name: name, language: lang, isDefault: isOriginal, url: streamURL))
                    }
                }
            }
        }

        if !videoVariants.isEmpty && !audioVariants.isEmpty {
            // Sort video tracks highest resolution to lowest
            videoVariants.sort { $0.height > $1.height }
            let topHLSHeight = videoVariants[0].height

            // Only take the direct HLS fast path if it matches the highest resolution available.
            // If higher-resolution DASH formats (e.g. 1440p/4K/8K VP9/AV1) exist, fall through to
            // the yt-dlp piped pipeline so the user always gets the highest quality possible.
            if topHLSHeight >= maxAvailableHeight {

            // Strictly select one audio track as default (RFC 8216 compliance)
            let defaultIdx = audioVariants.firstIndex(where: { $0.isDefault }) ?? 0
            for i in 0..<audioVariants.count {
                audioVariants[i].isDefault = (i == defaultIdx)
            }

            // Pre-flight probe top video variant and default audio variant to verify CDN endpoints are live
            let topVideo = videoVariants[0]
            let defaultAudio = audioVariants[defaultIdx]

            async let videoValid = probeURL(topVideo.url)
            async let audioValid = probeURL(defaultAudio.url)
            let (isVidOk, isAudOk) = await (videoValid, audioValid)

            if isVidOk && isAudOk {
                // Use HLS version 7 so fMP4 VP9/AV1 variants are accepted by AVPlayer, and advertise
                // only the highest-resolution variant so AVPlayer never downgrades to a lower H.264 stream.
                var m3u8 = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n\n"
                for a in audioVariants {
                    let defStr = a.isDefault ? "YES" : "NO"
                    let langStr = a.language != nil ? ",LANGUAGE=\"\(a.language!)\"" : ""
                    m3u8 += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"\(a.name)\",DEFAULT=\(defStr),AUTOSELECT=YES\(langStr),URI=\"\(a.url.absoluteString)\"\n"
                }
                m3u8 += "\n"
                m3u8 += "#EXT-X-STREAM-INF:BANDWIDTH=\(topVideo.bandwidth),RESOLUTION=\(topVideo.width)x\(topVideo.height),CODECS=\"\(topVideo.vcodec),mp4a.40.2\",AUDIO=\"audio\"\n"
                m3u8 += "\(topVideo.url.absoluteString)\n"

                let topRes = "\(topVideo.width)x\(topVideo.height)"
                return ExtractedMediaInfo(
                    id: id,
                    title: title,
                    uploader: uploader,
                    duration: duration,
                    thumbnailURL: thumbURL,
                    webpageURL: originalURL,
                    formats: parsedFormats,
                    selectedStreamURL: originalURL,
                    isDirectlyPlayable: true,
                    needsTranscodeOrMux: false,
                    needsPipedStream: false,
                    resolution: topRes,
                    subtitles: parsedSubtitles,
                    hlsMasterPlaylist: m3u8,
                    storyboard: bestStoryboard
                )
            }
            }
            // If probe returned 404/failure (as on newly uploaded YouTube videos with unpopulated visionOS HLS CDN edges),
            // gracefully fall through to piped streaming pipeline with live DASH streams!
        }

        // 3. For online platforms requiring piped streaming or remuxing:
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
