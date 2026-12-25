import Foundation
import Combine
import AppKit

public enum CoordinatorState: Equatable, Sendable {
    case idle
    case probing(String)
    case extractingOnline(String)
    case preparingStream(String)
    case ready(PlaybackStrategy)
    case error(String)
}

public struct CoordinatorLogItem: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let level: LogLevel
    public let message: String

    public enum LogLevel: String, Sendable {
        case info = "INFO"
        case success = "SUCCESS"
        case warning = "WARN"
        case error = "ERROR"
        case transcode = "TRANSCODE"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    public var formattedTime: String {
        Self.timeFormatter.string(from: timestamp)
    }
}

/// The central Media Coordinator orchestrating source detection, extraction, probing, and playback strategy.
@MainActor
public final class MediaCoordinator: ObservableObject {
    public static let shared = MediaCoordinator()

    @Published public private(set) var state: CoordinatorState = .idle
    @Published public private(set) var currentSource: MediaSource?
    @Published public private(set) var probeResult: MediaProbeResult?
    @Published public private(set) var extractedOnlineInfo: ExtractedMediaInfo?
    @Published public private(set) var activeStrategy: PlaybackStrategy?
    @Published public private(set) var activePlayableURL: URL?
    @Published public private(set) var pipelineStats: PipelineStats?
    @Published public private(set) var currentArtwork: NSImage?
    @Published public private(set) var logs: [CoordinatorLogItem] = []
    @Published public var pendingInitialTime: Double? = nil

    @Published public var isInspectorPresented: Bool = false

    public var knownDuration: Double? {
        if let p = probeResult, p.duration > 0 {
            return p.duration
        }
        if let o = extractedOnlineInfo, let d = o.duration, d > 0 {
            return d
        }
        return nil
    }

    public var isAudioMode: Bool {
        probeResult?.isAudioOnly == true || currentSource?.isAudioTrack == true
    }

    private let ffmpegPipeline = FFmpegPipeline()
    private var loadTask: Task<Void, Never>?

    public init() {
        setupPipelineCallbacks()
        log("Media Coordinator initialized. Ready for local files & online URLs.", level: .info)
    }

    private func setupPipelineCallbacks() {
        ffmpegPipeline.onStatsUpdated = { [weak self] stats in
            Task { @MainActor [weak self] in
                self?.pipelineStats = stats
            }
        }

        ffmpegPipeline.onLogLine = { [weak self] line in
            Task { @MainActor [weak self] in
                self?.log(line, level: .transcode)
            }
        }
    }

    public func log(_ message: String, level: CoordinatorLogItem.LogLevel = .info) {
        let item = CoordinatorLogItem(timestamp: Date(), level: level, message: message)
        logs.append(item)
        if logs.count > 1000 {
            logs.removeFirst(100)
        }
    }

    // MARK: - Main Coordination Workflow

    public func openSource(_ source: MediaSource) {
        if case .local(let url) = source {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                PlaylistManager.shared.openFolder(url)
                return
            }
        }
        loadTask?.cancel()
        ffmpegPipeline.stop()
        pipelineStats = nil
        AudioManager.shared.reset()
        WindowManager.shared.resetInitialMediaSize()

        currentSource = source
        PlaylistManager.shared.syncExternalOpen(source: source)
        currentArtwork = nil
        probeResult = nil
        extractedOnlineInfo = nil
        activeStrategy = nil
        activePlayableURL = nil

        log("📂 Ingesting media source: [\(source.displayName)]", level: .info)

        if source.isAudioTrack {
            Task { @MainActor in
                WindowManager.shared.transitionToMedia(isAudio: true)
            }
        }

        loadTask = Task { [weak self] in
            guard let self = self else { return }
            await self.processSource(source)
        }
    }

    private var lastOpenedLocalURL: URL?
    private var lastOpenedLocalAt: Date = .distantPast

    public func openLocalFile(url: URL) {
        let now = Date()
        if lastOpenedLocalURL == url && now.timeIntervalSince(lastOpenedLocalAt) < 1.0 {
            return
        }
        lastOpenedLocalURL = url
        lastOpenedLocalAt = now
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            PlaylistManager.shared.openFolder(url)
            return
        }
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        openSource(.local(url))
    }

    public func openOnlineURL(string: String, initialTime: Double? = nil) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            state = .error("Invalid URL format.")
            log("Invalid URL provided: \(string)", level: .error)
            return
        }

        var targetTime = initialTime
        if targetTime == nil || targetTime == 0 {
            targetTime = extractTimeParameter(from: url)
        }
        self.pendingInitialTime = targetTime

        if let t = targetTime, t > 0 {
            log("⏱️ Initial playback timestamp requested: \(formatSeconds(t))", level: .info)
        }

        openSource(.online(url: url, originalInput: trimmed))
    }

    private func extractTimeParameter(from url: URL) -> Double? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if let tStr = components.queryItems?.first(where: {
            let n = $0.name.lowercased()
            return n == "t" || n == "start" || n == "time_continue"
        })?.value {
            return parseTimeQueryString(tStr)
        }
        return nil
    }

    private func parseTimeQueryString(_ timeStr: String) -> Double? {
        let trimmed = timeStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let directSec = Double(trimmed) {
            return directSec
        }
        var total: Double = 0
        var currentNum = ""
        for char in trimmed {
            if char.isNumber || char == "." {
                currentNum.append(char)
            } else if char == "h" {
                if let val = Double(currentNum) { total += val * 3600 }
                currentNum = ""
            } else if char == "m" {
                if let val = Double(currentNum) { total += val * 60 }
                currentNum = ""
            } else if char == "s" {
                if let val = Double(currentNum) { total += val }
                currentNum = ""
            }
        }
        if let remaining = Double(currentNum), total == 0 {
            return remaining
        }
        return total > 0 ? total : nil
    }

    private func processSource(_ source: MediaSource) async {
        switch source {
        case .local(let fileURL):
            await processLocalFile(fileURL)
        case .online(let webURL, let originalInput):
            await processOnlineURL(webURL: webURL, originalInput: originalInput)
        }
    }

    private func processLocalFile(_ fileURL: URL) async {
        // Cleanroom Apple-SDK-only fast path for local Matroska / WebM:
        // Parse EBML in-process and decode via VideoToolbox / CoreMedia without spawning ffprobe or ffmpeg.
        let ext = fileURL.pathExtension.lowercased()
        if ext == "mkv" || ext == "webm" {
            let parsedReader = await Task.detached(priority: .userInitiated) {
                MatroskaReader(url: fileURL)
            }.value
            if let reader = parsedReader, PlayerController.shared.loadNativeMKV(reader: reader) {
                let dur = reader.durationSeconds
                if dur > 0 {
                    PlayerController.shared.setKnownDuration(dur)
                }
                let sidecarTracks = findSidecarSubtitles(for: fileURL)
                SubtitleManager.shared.setAvailableTracks(sidecarTracks)
                if let initial = sidecarTracks.first(where: { $0.isDefault }) ?? sidecarTracks.first {
                    SubtitleManager.shared.selectTrack(initial)
                }
                let nativeAudioTracks = reader.audioTracks.map { a -> AudioTrack in
                    let lang = (a.language == "und" || a.language.isEmpty) ? nil : a.language
                    let langDisplay = lang.flatMap { Locale.current.localizedString(forLanguageCode: $0) ?? $0.uppercased() }
                    let chStr = a.channels == 1 ? "Mono" : (a.channels == 2 ? "Stereo" : (a.channels == 6 ? "5.1 Surround" : (a.channels == 8 ? "7.1 Surround" : "\(a.channels) ch")))
                    let baseName = !a.name.isEmpty ? a.name : (langDisplay ?? "Track \(a.number)")
                    return AudioTrack(
                        id: "audio_\(a.number)",
                        streamIndex: a.number,
                        name: "\(baseName) (\(chStr))",
                        languageCode: lang,
                        codecName: a.codecID,
                        channels: a.channels,
                        channelLayout: nil,
                        sampleRate: Int(a.sampleRate),
                        isDefault: a.isDefault
                    )
                }
                AudioManager.shared.setAvailableTracks(nativeAudioTracks)

                let strategy = PlaybackStrategy.directNative(
                    playableURL: fileURL,
                    reason: "Native in-process Matroska/WebM + VideoToolbox"
                )
                self.activeStrategy = strategy
                self.activePlayableURL = fileURL
                self.state = .ready(strategy)
                Task { @MainActor in
                    WindowManager.shared.transitionToMedia(isAudio: false)
                }
                log("⚡️ Native in-process MKV/WebM playback started (zero ffprobe/ffmpeg subprocesses).", level: .success)
                return
            }
        }

        state = .probing("Inspecting container & codecs with FFprobe...")
        log("🔍 Running FFprobe deep container analysis on \(fileURL.lastPathComponent)", level: .info)

        var probe: MediaProbeResult? = nil
        do {
            probe = try await FFprobeService.shared.probe(url: fileURL)
            self.probeResult = probe
            if let p = probe {
                if p.duration > 0 {
                    PlayerController.shared.setKnownDuration(p.duration)
                }
                log("📊 Container: \(p.containerFormat.friendlyName) | Duration: \(p.formattedDuration) | Bitrate: \(p.formattedBitrate)", level: .success)
                if let v = p.primaryVideo {
                    log("🎥 Video Stream #\(v.index): \(v.codecLongName) (\(v.videoCodec?.description ?? v.codecName)) \(v.resolutionString ?? "") @ \(v.fpsString ?? "")", level: .info)
                }
                if let a = p.primaryAudio {
                    log("🔊 Audio Stream #\(a.index): \(a.codecLongName) (\(a.audioCodec?.description ?? a.codecName)) [\(a.audioDetailsString ?? "")]", level: .info)
                }

                // Populate Subtitles (Auto-detect sidecars + container tracks)
                let sidecarTracks = findSidecarSubtitles(for: fileURL)
                let localSubTracks = p.subtitles.filter { $0.isTextBasedSubtitle }.map { sub -> SubtitleTrack in
                    let name = sub.title ?? (sub.language != nil ? (Locale.current.localizedString(forLanguageCode: sub.language!) ?? sub.language!.uppercased()) : "Track \(sub.index)")
                    return SubtitleTrack(
                        id: "stream_\(sub.index)",
                        name: name,
                        languageCode: sub.language,
                        isAutoGenerated: false,
                        vttURL: nil,
                        streamIndex: sub.index,
                        sourceURL: fileURL,
                        isDefault: sub.isDefault
                    )
                }

                let allSubTracks = sidecarTracks + localSubTracks
                SubtitleManager.shared.setAvailableTracks(allSubTracks)

                let preferredLang = Locale.current.language.languageCode?.identifier.lowercased()
                if let initial = allSubTracks.first(where: { $0.isDefault })
                    ?? (preferredLang != nil ? allSubTracks.first(where: { $0.languageCode?.lowercased() == preferredLang }) : nil)
                    ?? allSubTracks.first(where: { $0.languageCode?.lowercased() == "en" || $0.languageCode?.lowercased() == "eng" })
                    ?? allSubTracks.first {
                    SubtitleManager.shared.selectTrack(initial)
                }

                if !sidecarTracks.isEmpty {
                    log("💬 Found \(sidecarTracks.count) external sidecar subtitle file(s).", level: .info)
                }
                if !localSubTracks.isEmpty {
                    log("💬 Detected \(localSubTracks.count) text subtitle tracks in container.", level: .info)
                }

                // Populate Audio Tracks
                let localAudioTracks = p.audioStreams.map { a -> AudioTrack in
                    let lang = a.language
                    let langDisplay = lang != nil ? (Locale.current.localizedString(forLanguageCode: lang!) ?? lang!.uppercased()) : nil
                    let title = a.title
                    var name = title ?? langDisplay ?? "Track \(a.index)"
                    if let ch = a.channels {
                        let chStr = ch == 1 ? "Mono" : (ch == 2 ? "Stereo" : (ch == 6 ? "5.1 Surround" : (ch == 8 ? "7.1 Surround" : "\(ch) ch")))
                        name += " (\(chStr))"
                    }
                    return AudioTrack(
                        id: "audio_\(a.index)",
                        streamIndex: a.index,
                        name: name,
                        languageCode: lang,
                        codecName: a.codecName,
                        channels: a.channels,
                        channelLayout: a.channelLayout,
                        sampleRate: a.sampleRate,
                        isDefault: a.isDefault
                    )
                }
                AudioManager.shared.setAvailableTracks(localAudioTracks)
                if !localAudioTracks.isEmpty {
                    log("🔊 Detected \(localAudioTracks.count) audio track(s) in container.", level: .info)
                }
                if !p.chapters.isEmpty {
                    PlayerController.shared.setChapters(p.chapters)
                    log("📑 Detected \(p.chapters.count) chapter marker(s).", level: .info)
                }
            }
        } catch {
            log("FFprobe inspection warning: \(error.localizedDescription). Proceeding with extension heuristics.", level: .warning)
        }

        // Determine Strategy
        let strategy = CompatibilityMatrix.evaluate(source: .local(fileURL), probe: probe, onlineInfo: nil)
        self.activeStrategy = strategy
        log("💡 Evaluated Strategy: [\(strategy.badgeLabel)] - \(strategy.strategyTitle)", level: .success)
        log("ℹ️ Rationale: \(strategy.explanation)", level: .info)

        let isAudioOnly = probe?.isAudioOnly == true || self.currentSource?.isAudioTrack == true || MediaSource.local(fileURL).isAudioTrack
        Task { @MainActor in
            WindowManager.shared.transitionToMedia(isAudio: isAudioOnly)
        }

        // Asynchronously extract embedded album/cover artwork
        Task.detached(priority: .userInitiated) { [weak self] in
            if let art = await ArtworkExtractor.extractArtwork(from: fileURL) {
                await MainActor.run { [weak self] in
                    self?.currentArtwork = art
                    NowPlayingManager.shared.updateArtwork(art)
                }
            }
        }

        let selectedAudioIndex = AudioManager.shared.selectedTrack?.streamIndex

        // Execute Strategy
        switch strategy {
        case .directNative(let url, _):
            self.activePlayableURL = url
            self.state = .ready(strategy)
            log("⚡️ AVPlayer direct native hardware playback started.", level: .success)

        case .remuxOnly(let inputURL, _, _):
            state = .preparingStream("Fast Remuxing into local stream...")
            log("⚙️ Starting zero-reencode HLS remux pipeline...", level: .info)
            do {
                let isHEVC = (probe?.primaryVideo?.videoCodec == .hevc)
                let session = try await ffmpegPipeline.startSession(inputURL: inputURL, mode: .remuxCopy, audioStreamIndex: selectedAudioIndex, isHEVC: isHEVC)
                self.activePlayableURL = session.url
                self.state = .ready(strategy)
                log("✨ Live remux stream connected to AVPlayer.", level: .success)
            } catch {
                if case .ffmpegNotFound = (error as? FFmpegPipelineError) {
                    NotificationCenter.default.post(name: .openPrerequisitesSheetNotification, object: nil)
                }
                state = .error("Remux pipeline failed: \(error.localizedDescription)")
                log("❌ Remux failed: \(error.localizedDescription)", level: .error)
            }

        case .audioTranscodeOnly(let inputURL, _, _):
            state = .preparingStream("Transcoding audio track to AAC...")
            log("⚙️ Starting video-copy + AAC audio transcode pipeline...", level: .info)
            do {
                let isHEVC = (probe?.primaryVideo?.videoCodec == .hevc)
                let session = try await ffmpegPipeline.startSession(inputURL: inputURL, mode: .audioTranscodeOnly, audioStreamIndex: selectedAudioIndex, isHEVC: isHEVC)
                self.activePlayableURL = session.url
                self.state = .ready(strategy)
                log("✨ Audio transcode stream connected to AVPlayer.", level: .success)
            } catch {
                if case .ffmpegNotFound = (error as? FFmpegPipelineError) {
                    NotificationCenter.default.post(name: .openPrerequisitesSheetNotification, object: nil)
                }
                state = .error("Audio transcode pipeline failed: \(error.localizedDescription)")
                log("❌ Audio transcode failed: \(error.localizedDescription)", level: .error)
            }

        case .fullTranscode(let inputURL, _, _):
            state = .preparingStream("Transcoding video via VideoToolbox HW encoder...")
            log("⚙️ Starting Apple Silicon VideoToolbox hardware transcode...", level: .info)
            do {
                let session = try await ffmpegPipeline.startSession(inputURL: inputURL, mode: .fullHardwareTranscode, audioStreamIndex: selectedAudioIndex)
                self.activePlayableURL = session.url
                self.state = .ready(strategy)
                log("✨ Hardware transcode stream connected to AVPlayer.", level: .success)
            } catch {
                if case .ffmpegNotFound = (error as? FFmpegPipelineError) {
                    NotificationCenter.default.post(name: .openPrerequisitesSheetNotification, object: nil)
                }
                state = .error("Transcode pipeline failed: \(error.localizedDescription)")
                log("❌ Transcode failed: \(error.localizedDescription)", level: .error)
            }

        default:
            break
        }
    }

    private func isDirectDownloadOrMediaURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        let query = url.query?.lowercased() ?? ""

        // Known video and streaming platforms MUST always be extracted via yt-dlp:
        let videoPlatforms = [
            "youtube.com", "youtu.be", "vimeo.com", "bilibili.com", "twitch.tv",
            "tiktok.com", "twitter.com", "x.com", "dailymotion.com", "facebook.com",
            "instagram.com", "reddit.com", "soundcloud.com", "nicovideo.jp"
        ]
        if videoPlatforms.contains(where: { host.contains($0) }) {
            return false
        }

        // Direct media extensions (e.g. .mp4, .mkv, .m3u8, .mov, etc.)
        let mediaExts = ["mp4", "mkv", "mov", "webm", "m3u8", "ts", "avi", "flv", "m4v"]
        if mediaExts.contains(url.pathExtension.lowercased()) {
            return true
        }

        // Cloud storage and CDN direct download patterns (e.g. PikPak, Google Drive, Alist)
        let knownDirectHosts = ["mypikpak.com", "pikpak", "drive.google.com", "dropbox.com", "115.com", "alist", "mediafire.com", "mega.nz", "box.com", "onedrive.live.com"]
        if knownDirectHosts.contains(where: { host.contains($0) }) {
            return true
        }

        if path.contains("/download") || path.contains("/file/") || path.contains("/stream") || path.contains("/raw") || query.contains("download") || query.contains("fid=") {
            return true
        }

        return false
    }

    private func processOnlineURL(webURL: URL, originalInput: String) async {
        let isDirect = isDirectDownloadOrMediaURL(webURL)

        if !isDirect {
            state = .extractingOnline("Resolving stream metadata with yt-dlp...")
            log("🌐 Invoking yt-dlp extractor for \(originalInput)", level: .info)

            do {
                let extracted = try await YtDlpService.shared.extract(url: webURL)
                self.extractedOnlineInfo = extracted
                NowPlayingManager.shared.mediaItemDidChange()

                Task { @MainActor in
                    WindowManager.shared.setMediaDocument(url: nil, title: extracted.title)
                }

                if let thumb = extracted.thumbnailURL {
                    Task.detached(priority: .utility) { [weak self] in
                        if let (data, _) = try? await URLSession.shared.data(from: thumb),
                           let img = NSImage(data: data) {
                            await MainActor.run { [weak self] in
                                self?.currentArtwork = img
                                NowPlayingManager.shared.updateArtwork(img)
                            }
                        }
                    }
                }
                if let d = extracted.duration, d > 0 {
                    PlayerController.shared.setKnownDuration(d)
                }
                SubtitleManager.shared.setAvailableTracks(extracted.subtitles)
                if let initial = extracted.subtitles.first(where: { !$0.isAutoGenerated && ($0.languageCode == "en" || $0.isDefault) }) ?? extracted.subtitles.first(where: { !$0.isAutoGenerated }) ?? extracted.subtitles.first {
                    SubtitleManager.shared.selectTrack(initial)
                }
                if !extracted.subtitles.isEmpty {
                    log("💬 Loaded \(extracted.subtitles.count) subtitles/captions (including auto-generated).", level: .info)
                }
                log("🎯 Resolved online media: \"\(extracted.title)\" by \(extracted.uploader ?? "Unknown") [\(extracted.resolution ?? "Auto")]", level: .success)

                let strategy = CompatibilityMatrix.evaluate(
                    source: .online(url: webURL, originalInput: originalInput),
                    probe: nil,
                    onlineInfo: extracted
                )
                self.activeStrategy = strategy
                log("💡 Evaluated Online Strategy: [\(strategy.badgeLabel)]", level: .success)

                if let masterPlaylist = extracted.hlsMasterPlaylist {
                    state = .preparingStream("Connecting high-speed native HLS stream...")
                    do {
                        let streamURL = try ffmpegPipeline.startHLSProxySession(masterPlaylist: masterPlaylist)
                        self.activePlayableURL = streamURL
                        self.state = .ready(strategy)
                        log("⚡️ Connected high-speed native HLS multi-variant stream to AVPlayer via local proxy.", level: .success)
                        return
                    } catch {
                        log("⚠️ HLS proxy failed: \(error.localizedDescription). Falling back to piped stream...", level: .warning)
                    }
                }

                if extracted.isDirectlyPlayable && !extracted.needsPipedStream {
                    self.activePlayableURL = extracted.selectedStreamURL
                    self.state = .ready(strategy)
                    log("⚡️ Streaming direct progressive/HLS URL in AVPlayer.", level: .success)
                    return
                }

                state = .preparingStream("Connecting online stream via yt-dlp & FFmpeg bridge...")
                log("⚙️ Routing stream through yt-dlp ➔ FFmpeg pipeline...", level: .info)
                let initTime = self.pendingInitialTime ?? 0
                let session = try await ffmpegPipeline.startOnlinePipedSession(webURL: webURL, seekTime: initTime > 0 ? initTime : nil)
                self.activePlayableURL = session.url
                if initTime > 0 {
                    self.pendingInitialTime = nil
                    PlayerController.shared.loadStreamFromSeek(url: session.url, expectedDuration: extracted.duration, timeOffset: session.actualStartTime)
                }
                self.state = .ready(strategy)
                log("✨ Online stream connected to AVPlayer via local bridge.", level: .success)
                return
            } catch {
                if case .ytDlpNotFound = (error as? YtDlpError) {
                    NotificationCenter.default.post(name: .openPrerequisitesSheetNotification, object: nil)
                    state = .error("yt-dlp is required for this URL. Please install it via Prerequisites.")
                    return
                }
                if case .ffmpegNotFound = (error as? FFmpegPipelineError) {
                    NotificationCenter.default.post(name: .openPrerequisitesSheetNotification, object: nil)
                    state = .error("FFmpeg is required for this stream. Please install it via Prerequisites.")
                    return
                }
                log("❌ Online video extraction error: \(error.localizedDescription)", level: .error)
                state = .error("Failed to load online video: \(error.localizedDescription)")
                return
            }
        }

        // Direct Stream & Cloud Drive fallback (e.g. CDN, direct progressive files)
        await processDirectOnlineStream(webURL: webURL, originalInput: originalInput)
    }

    private func processDirectOnlineStream(webURL: URL, originalInput: String) async {
        state = .probing("Probing online media stream with FFprobe...")
        log("🌐 Inspecting direct stream from \(webURL.host ?? "remote host")...", level: .info)

        var probe: MediaProbeResult? = nil
        do {
            probe = try await FFprobeService.shared.probe(url: webURL)
            self.probeResult = probe
            if let p = probe {
                if p.duration > 0 {
                    PlayerController.shared.setKnownDuration(p.duration)
                }
                log("📊 Container: \(p.containerFormat.friendlyName) | Duration: \(p.formattedDuration) | Bitrate: \(p.formattedBitrate)", level: .success)
                if let v = p.primaryVideo {
                    log("🎥 Video Stream #\(v.index): \(v.codecLongName) (\(v.videoCodec?.description ?? v.codecName)) \(v.resolutionString ?? "") @ \(v.fpsString ?? "")", level: .info)
                }
                if let a = p.primaryAudio {
                    log("🔊 Audio Stream #\(a.index): \(a.codecLongName) (\(a.audioCodec?.description ?? a.codecName))", level: .info)
                }
                let localSubTracks = p.subtitles.filter { $0.isTextBasedSubtitle }.map { sub -> SubtitleTrack in
                    let name = sub.title ?? (sub.language != nil ? (Locale.current.localizedString(forLanguageCode: sub.language!) ?? sub.language!.uppercased()) : "Track \(sub.index)")
                    return SubtitleTrack(
                        id: "stream_\(sub.index)",
                        name: name,
                        languageCode: sub.language,
                        isAutoGenerated: false,
                        vttURL: nil,
                        streamIndex: sub.index,
                        sourceURL: webURL,
                        isDefault: sub.isDefault
                    )
                }
                SubtitleManager.shared.setAvailableTracks(localSubTracks)

                // Auto-select subtitle only if explicitly marked as default in the stream
                if let initial = localSubTracks.first(where: { $0.isDefault }) {
                    SubtitleManager.shared.selectTrack(initial)
                } else {
                    SubtitleManager.shared.selectTrack(nil)
                }
                if !localSubTracks.isEmpty {
                    log("💬 Loaded \(localSubTracks.count) text subtitle tracks in online stream.", level: .info)
                }

                // Populate Audio Tracks for online stream
                let onlineAudioTracks = p.audioStreams.map { a -> AudioTrack in
                    let lang = a.language
                    let langDisplay = lang != nil ? (Locale.current.localizedString(forLanguageCode: lang!) ?? lang!.uppercased()) : nil
                    let title = a.title
                    var name = title ?? langDisplay ?? "Track \(a.index)"
                    if let ch = a.channels {
                        let chStr = ch == 1 ? "Mono" : (ch == 2 ? "Stereo" : (ch == 6 ? "5.1 Surround" : (ch == 8 ? "7.1 Surround" : "\(ch) ch")))
                        name += " (\(chStr))"
                    }
                    return AudioTrack(
                        id: "audio_\(a.index)",
                        streamIndex: a.index,
                        name: name,
                        languageCode: lang,
                        codecName: a.codecName,
                        channels: a.channels,
                        channelLayout: a.channelLayout,
                        sampleRate: a.sampleRate,
                        isDefault: a.isDefault
                    )
                }
                AudioManager.shared.setAvailableTracks(onlineAudioTracks)
                if !onlineAudioTracks.isEmpty {
                    log("🔊 Loaded \(onlineAudioTracks.count) audio track(s) in online stream.", level: .info)
                }
                if !p.chapters.isEmpty {
                    PlayerController.shared.setChapters(p.chapters)
                    log("📑 Loaded \(p.chapters.count) chapter marker(s).", level: .info)
                }
            }
        } catch {
            log("⚠️ FFprobe remote note: \(error.localizedDescription). Attempting direct playback heuristics.", level: .warning)
        }

        let strategy = CompatibilityMatrix.evaluate(source: .online(url: webURL, originalInput: originalInput), probe: probe, onlineInfo: nil)
        self.activeStrategy = strategy
        log("💡 Evaluated Direct Strategy: [\(strategy.badgeLabel)] - \(strategy.strategyTitle)", level: .success)

        let selectedAudioIndex = AudioManager.shared.selectedTrack?.streamIndex

        switch strategy {
        case .directNative, .onlineDirect:
            self.activePlayableURL = webURL
            self.state = .ready(strategy)
            log("⚡️ AVPlayer direct native online stream connected.", level: .success)

        case .remuxOnly(let inputURL, _, _):
            state = .preparingStream("Remuxing online container into local stream...")
            log("⚙️ Starting zero-reencode HLS remux pipeline for online stream...", level: .info)
            do {
                let isHEVC = (probe?.primaryVideo?.videoCodec == .hevc)
                let session = try await ffmpegPipeline.startSession(inputURL: inputURL, mode: .remuxCopy, audioStreamIndex: selectedAudioIndex, isHEVC: isHEVC)
                self.activePlayableURL = session.url
                self.state = .ready(strategy)
                log("✨ Live online remux stream connected to AVPlayer.", level: .success)
            } catch {
                let isNativeVideo = probe?.primaryVideo?.videoCodec?.isNativelyDecodable ?? true
                if isNativeVideo {
                    log("❌ Remux stream failed: \(error.localizedDescription)", level: .error)
                    state = .error("Stream remux failed: \(error.localizedDescription)")
                } else {
                    log("⚠️ Remux pipeline note: \(error.localizedDescription). Falling back to Apple Silicon hardware transcode...", level: .warning)
                    do {
                        state = .preparingStream("Transcoding online video via VideoToolbox HW encoder...")
                        let session = try await ffmpegPipeline.startSession(inputURL: inputURL, mode: .fullHardwareTranscode, audioStreamIndex: selectedAudioIndex)
                        self.activePlayableURL = session.url
                        self.state = .ready(.fullTranscode(inputURL: inputURL, streamURL: session.url, reason: "Hardware transcode fallback."))
                        log("✨ Online hardware transcode stream connected to AVPlayer.", level: .success)
                    } catch {
                        log("❌ Transcode failed: \(error.localizedDescription)", level: .error)
                        state = .error("Stream pipeline failed: \(error.localizedDescription)")
                    }
                }
            }

        case .audioTranscodeOnly(let inputURL, _, _):
            state = .preparingStream("Transcoding online audio track to AAC...")
            log("⚙️ Starting online video-copy + AAC transcode pipeline...", level: .info)
            do {
                let isHEVC = (probe?.primaryVideo?.videoCodec == .hevc)
                let session = try await ffmpegPipeline.startSession(inputURL: inputURL, mode: .audioTranscodeOnly, audioStreamIndex: selectedAudioIndex, isHEVC: isHEVC)
                self.activePlayableURL = session.url
                self.state = .ready(strategy)
                log("✨ Online audio transcode stream connected to AVPlayer.", level: .success)
            } catch {
                let isNativeVideo = probe?.primaryVideo?.videoCodec?.isNativelyDecodable ?? true
                if isNativeVideo {
                    log("❌ Audio transcode stream failed: \(error.localizedDescription)", level: .error)
                    state = .error("Stream preparation failed: \(error.localizedDescription)")
                } else {
                    log("⚠️ Audio transcode note: \(error.localizedDescription). Falling back to Apple Silicon hardware transcode...", level: .warning)
                    do {
                        state = .preparingStream("Transcoding online video via VideoToolbox HW encoder...")
                        let session = try await ffmpegPipeline.startSession(inputURL: inputURL, mode: .fullHardwareTranscode, audioStreamIndex: selectedAudioIndex)
                        self.activePlayableURL = session.url
                        self.state = .ready(.fullTranscode(inputURL: inputURL, streamURL: session.url, reason: "Hardware transcode fallback."))
                        log("✨ Online hardware transcode stream connected to AVPlayer.", level: .success)
                    } catch {
                        log("❌ Transcode failed: \(error.localizedDescription)", level: .error)
                        state = .error("Stream pipeline failed: \(error.localizedDescription)")
                    }
                }
            }

        case .fullTranscode(let inputURL, _, _), .onlineTranscode(let inputURL, _, _, _):
            state = .preparingStream("Transcoding online video via VideoToolbox HW encoder...")
            log("⚙️ Starting Apple Silicon VideoToolbox hardware transcode for online stream...", level: .info)
            do {
                let session = try await ffmpegPipeline.startSession(inputURL: inputURL, mode: .fullHardwareTranscode, audioStreamIndex: selectedAudioIndex)
                self.activePlayableURL = session.url
                self.state = .ready(strategy)
                log("✨ Online hardware transcode stream connected to AVPlayer.", level: .success)
            } catch {
                log("❌ Transcode failed: \(error.localizedDescription)", level: .error)
                state = .error("Hardware transcode failed: \(error.localizedDescription)")
            }
        }
    }

    /// Switches the active audio track for the current stream in real-time.
    public func switchAudioTrack(to track: AudioTrack) async {
        guard let source = currentSource else { return }
        let currentSec = PlayerController.shared.currentTime
        log("🔊 Switching audio track to '\(track.name)' (Stream #\(track.streamIndex)) at \(PlayerController.shared.formattedCurrentTime)", level: .info)

        switch source {
        case .local(let fileURL):
            do {
                let mode: PipelineMode
                switch activeStrategy {
                case .audioTranscodeOnly:
                    mode = .audioTranscodeOnly
                case .fullTranscode:
                    mode = .fullHardwareTranscode
                default:
                    mode = .remuxCopy
                }
                let isHEVC = (probeResult?.primaryVideo?.videoCodec == .hevc)
                let session = try await ffmpegPipeline.startSession(
                    inputURL: fileURL,
                    mode: mode,
                    audioStreamIndex: track.streamIndex,
                    seekTime: currentSec,
                    isHEVC: isHEVC
                )
                self.activePlayableURL = session.url
                PlayerController.shared.loadStreamFromSeek(url: session.url, expectedDuration: self.knownDuration, timeOffset: session.actualStartTime)
                log("✨ Audio track switched successfully.", level: .success)
            } catch {
                log("❌ Failed to switch audio track: \(error.localizedDescription)", level: .error)
            }
        case .online(let webURL, _):
            do {
                let isHEVC = (probeResult?.primaryVideo?.videoCodec == .hevc)
                let session = try await ffmpegPipeline.startSession(
                    inputURL: webURL,
                    mode: .remuxCopy,
                    audioStreamIndex: track.streamIndex,
                    seekTime: currentSec,
                    isHEVC: isHEVC
                )
                self.activePlayableURL = session.url
                PlayerController.shared.loadStreamFromSeek(url: session.url, expectedDuration: self.knownDuration, timeOffset: session.actualStartTime)
                log("✨ Online audio track switched successfully.", level: .success)
            } catch {
                log("❌ Failed to switch online audio track: \(error.localizedDescription)", level: .error)
            }
        }
    }

    public var isFFmpegRunning: Bool {
        ffmpegPipeline.isRunning
    }

    public var isPipelineActive: Bool {
        if let url = activePlayableURL, url.isFileURL, url.pathExtension.lowercased() == "mp4" {
            return false
        }
        if ffmpegPipeline.isRunning { return true }
        switch activeStrategy {
        case .some(.remuxOnly), .some(.audioTranscodeOnly), .some(.fullTranscode), .some(.onlineTranscode):
            return true
        case .some(.directNative), .some(.onlineDirect), .none:
            return false
        }
    }

    /// Fast-forwards / seeks an active streaming or transcoding session directly to an unloaded timestamp.
    public func seekPipeline(to targetSeconds: Double) async {
        guard let source = currentSource, isPipelineActive else { return }
        log("⏩ Seeking stream pipeline to \(formatSeconds(targetSeconds))...", level: .info)

        let selectedAudioIndex = AudioManager.shared.selectedTrack?.streamIndex
        let knownD = self.knownDuration

        switch source {
        case .local(let fileURL):
            do {
                let mode: PipelineMode
                switch activeStrategy {
                case .audioTranscodeOnly:
                    mode = .audioTranscodeOnly
                case .fullTranscode:
                    mode = .fullHardwareTranscode
                default:
                    mode = .remuxCopy
                }
                let isHEVC = (probeResult?.primaryVideo?.videoCodec == .hevc)
                let session = try await ffmpegPipeline.startSession(
                    inputURL: fileURL,
                    mode: mode,
                    audioStreamIndex: selectedAudioIndex,
                    seekTime: targetSeconds,
                    isHEVC: isHEVC
                )
                PlayerController.shared.loadStreamFromSeek(url: session.url, expectedDuration: knownD, timeOffset: session.actualStartTime)
                self.activePlayableURL = session.url
                log("✨ Pipeline fast-forwarded to \(formatSeconds(session.actualStartTime)).", level: .success)
            } catch {
                log("❌ Seek pipeline failed: \(error.localizedDescription)", level: .error)
            }

        case .online(let webURL, _):
            do {
                if let strategy = activeStrategy, case .onlineTranscode = strategy {
                    // Video platform stream (YouTube, Vimeo, etc.)
                    let session = try await ffmpegPipeline.startOnlinePipedSession(webURL: webURL, seekTime: targetSeconds)
                    PlayerController.shared.loadStreamFromSeek(url: session.url, expectedDuration: knownD, timeOffset: session.actualStartTime)
                    self.activePlayableURL = session.url
                    log("✨ Online stream fast-forwarded to \(formatSeconds(session.actualStartTime)).", level: .success)
                } else {
                    let mode: PipelineMode
                    switch activeStrategy {
                    case .audioTranscodeOnly:
                        mode = .audioTranscodeOnly
                    case .fullTranscode:
                        mode = .fullHardwareTranscode
                    default:
                        mode = .remuxCopy
                    }
                    let isHEVC = (probeResult?.primaryVideo?.videoCodec == .hevc)
                    let session = try await ffmpegPipeline.startSession(
                        inputURL: webURL,
                        mode: mode,
                        audioStreamIndex: selectedAudioIndex,
                        seekTime: targetSeconds,
                        isHEVC: isHEVC
                    )
                    self.activePlayableURL = session.url
                    PlayerController.shared.loadStreamFromSeek(url: session.url, expectedDuration: knownD, timeOffset: session.actualStartTime)
                    log("✨ Stream fast-forwarded to \(formatSeconds(session.actualStartTime)).", level: .success)
                }
            } catch {
                log("❌ Online seek failed: \(error.localizedDescription)", level: .error)
            }
        }
    }

    /// Gracefully recovers from unexpected AVPlayer playback failures (e.g. HLS CDN 404) by falling back to piped streaming.
    public func handlePlaybackFailure(error: String) {
        Task { @MainActor in
            guard let source = self.currentSource, case .online(let webURL, _) = source,
                  self.extractedOnlineInfo?.hlsMasterPlaylist != nil else { return }

            self.log("⚠️ Native HLS stream reported playback error: \(error). Recovering via online piped stream bridge...", level: .warning)
            self.extractedOnlineInfo?.hlsMasterPlaylist = nil
            self.state = .preparingStream("Switching to compatible piped stream...")

            do {
                let session = try await self.ffmpegPipeline.startOnlinePipedSession(webURL: webURL)
                self.activePlayableURL = session.url
                let fallbackStrategy: PlaybackStrategy = .onlineTranscode(
                    streamURL: session.url,
                    originalURL: webURL,
                    title: self.extractedOnlineInfo?.title ?? "Online Stream",
                    reason: "Dynamic fallback compatibility bridge"
                )
                self.activeStrategy = fallbackStrategy
                self.state = .ready(fallbackStrategy)
                self.log("✨ Seamlessly recovered playback via online piped bridge.", level: .success)
            } catch {
                self.state = .error("Stream playback failed: \(error.localizedDescription)")
                self.log("❌ Stream recovery failed: \(error.localizedDescription)", level: .error)
            }
        }
    }

    /// Automatically discovers external sidecar subtitle/lyric files (.srt, .vtt, .ass, .ssa, .sub, .lrc)
    /// located in the video's folder or in standard Subs/ / Subtitles/ subdirectories.
    private func findSidecarSubtitles(for fileURL: URL) -> [SubtitleTrack] {
        let parentDir = fileURL.deletingLastPathComponent()
        let baseName = fileURL.deletingPathExtension().lastPathComponent.lowercased()
        let validExtensions = Set(["srt", "vtt", "ass", "ssa", "sub", "lrc"])
        var sidecarURLs: [URL] = []
        let fm = FileManager.default

        // 1. Check parent directory for matching prefix
        if let files = try? fm.contentsOfDirectory(at: parentDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for file in files {
                let ext = file.pathExtension.lowercased()
                guard validExtensions.contains(ext) else { continue }
                let name = file.deletingPathExtension().lastPathComponent.lowercased()
                if name == baseName || name.hasPrefix(baseName + ".") || name.hasPrefix(baseName + "_") || name.hasPrefix(baseName + "-") {
                    sidecarURLs.append(file)
                }
            }
        }

        // 2. Check "Subs" and "Subtitles" folders in parent directory
        for folder in ["Subs", "subs", "Subtitles", "subtitles"] {
            let subDir = parentDir.appendingPathComponent(folder, isDirectory: true)
            if let files = try? fm.contentsOfDirectory(at: subDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for file in files {
                    let ext = file.pathExtension.lowercased()
                    if validExtensions.contains(ext) {
                        sidecarURLs.append(file)
                    }
                }
            }
        }

        return sidecarURLs.map { url in
            let filename = url.deletingPathExtension().lastPathComponent
            let lang = extractLanguageToken(from: filename, baseName: baseName)
            let langDisplay = lang != nil ? (Locale.current.localizedString(forLanguageCode: lang!) ?? lang!.uppercased()) : nil
            let ext = url.pathExtension.uppercased()
            let title = langDisplay != nil ? "\(langDisplay!) (\(ext)) - \(url.lastPathComponent)" : "\(url.lastPathComponent) (\(ext))"

            return SubtitleTrack(
                id: "sidecar_\(url.path)",
                name: title,
                languageCode: lang,
                isAutoGenerated: false,
                vttURL: url,
                streamIndex: nil,
                sourceURL: url,
                isDefault: false
            )
        }
    }

    private func extractLanguageToken(from filename: String, baseName: String) -> String? {
        let lower = filename.lowercased()
        var suffix = lower
        if lower.hasPrefix(baseName) {
            suffix = String(lower.dropFirst(baseName.count)).trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
        }
        let tokens = suffix.components(separatedBy: CharacterSet(charactersIn: "._- "))
        let knownLangs = [
            "en", "eng", "zh", "chi", "zho", "es", "spa", "fr", "fre", "fra",
            "de", "ger", "deu", "ja", "jpn", "ko", "kor", "it", "ita", "ru",
            "rus", "pt", "por", "ar", "ara"
        ]
        for token in tokens {
            if knownLangs.contains(token) {
                return token
            }
        }
        return nil
    }

    public func stop() {
        loadTask?.cancel()
        ffmpegPipeline.stop()
        pipelineStats = nil
        activePlayableURL = nil
        activeStrategy = nil
        currentArtwork = nil
        currentSource = nil
        probeResult = nil
        extractedOnlineInfo = nil
        isInspectorPresented = false
        SubtitleManager.shared.reset()
        AudioManager.shared.reset()
        WindowManager.shared.resetInitialMediaSize()
        NowPlayingManager.shared.clear()
        state = .idle
        log("Playback stopped and pipelines dismantled.", level: .info)
    }
}
