import CoreMedia
import Foundation
import VideoToolbox

public struct PipelineStats: Sendable {
    public let fps: Double
    public let speedFactor: String
    public let currentTime: String
    public let bitrate: String
    public let isReadyForPlayback: Bool
}

public struct PipelineSession: Sendable {
    public let url: URL
    public let actualStartTime: Double

    public init(url: URL, actualStartTime: Double) {
        self.url = url
        self.actualStartTime = actualStartTime
    }
}

public enum PipelineMode: Sendable {
    case remuxCopy
    case audioTranscodeOnly
    case fullHardwareTranscode
}

public enum FFmpegPipelineError: LocalizedError, Sendable {
    case ffmpegNotFound
    case sessionDirectoryCreationFailed
    case pipelineLaunchFailed(String)
    case timedOutWaitingForPlaylist

    public var errorDescription: String? {
        switch self {
        case .ffmpegNotFound:
            return "FFmpeg was not found. Use Media Engines & Codecs (⌘,) to install automatically."
        case .sessionDirectoryCreationFailed:
            return "Could not create temporary session directory for streaming."
        case .pipelineLaunchFailed(let msg):
            return "Failed to launch FFmpeg pipeline: \(msg)"
        case .timedOutWaitingForPlaylist:
            return "Stream preparation timed out while waiting for initial media segments."
        }
    }
}

/// Manages active FFmpeg stream copy, remuxing, or transcoding pipelines.
public final class FFmpegPipeline: @unchecked Sendable {
    private var activeProcess: Process?
    private var activeYtDlpProcess: Process?
    private var sessionDir: URL?
    private let streamingServer = LocalStreamingServer()
    private let syncQueue = DispatchQueue(label: "player.pipeline.sync")

    public var onStatsUpdated: (@Sendable (PipelineStats) -> Void)?
    public var onLogLine: (@Sendable (String) -> Void)?

    public init() {}

    public var isRunning: Bool {
        syncQueue.sync { activeProcess?.isRunning ?? false }
    }

    public var activeSessionDirectory: URL? {
        sessionDir
    }

    /// Runs the exact same `-noaccurate_seek -ss <seekTime>` demuxer seek via `-f framecrc -` (~80ms, zero decode)
    /// to read the exact PTS of frame 0 that FFmpeg actually lands on, keeping subtitles frame-accurate.
    private static func probeActualSeekStart(ffmpegPath: String, fileURL: URL, seekTime: Double) async -> Double? {
        guard fileURL.isFileURL, seekTime > 0.5 else { return nil }
        let args = [
            "-v", "error",
            "-nostdin",
            "-noaccurate_seek",
            "-ss", String(format: "%.3f", seekTime),
            "-i", fileURL.path,
            "-frames:v", "1",
            "-map", "0:v:0",
            "-c:v", "copy",
            "-copyts",
            "-f", "framecrc",
            "-"
        ]
        guard let output = try? await ProcessRunner.run(executablePath: ffmpegPath, arguments: args),
              output.exitCode == 0 else {
            return nil
        }

        var tbNum: Double = 1.0
        var tbDen: Double = 1000.0
        for rawLine in output.stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#tb 0:") {
                let frac = line.dropFirst("#tb 0:".count).trimmingCharacters(in: .whitespaces)
                let parts = frac.split(separator: "/")
                if parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]), d > 0 {
                    tbNum = n
                    tbDen = d
                }
            } else if !line.isEmpty && !line.hasPrefix("#") {
                // Format: stream_index, dts, pts, duration, size, crc
                let cols = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if cols.count >= 3, let pts = Double(cols[2]) {
                    return pts * (tbNum / tbDen)
                }
            }
        }
        return nil
    }

    /// Prepares and starts the FFmpeg streaming session, returning the active PipelineSession with aligned start time.
    public func startSession(inputURL: URL, mode: PipelineMode, audioStreamIndex: Int? = nil, seekTime: Double? = nil, isHEVC: Bool = false) async throws -> PipelineSession {
        stop()

        guard let ffmpegPath = ToolLocator.shared.path(for: "ffmpeg") else {
            throw FFmpegPipelineError.ffmpegNotFound
        }

        // Create isolated session directory in /tmp
        let sessionID = UUID().uuidString.prefix(8)
        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("player_stream_\(sessionID)")
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            throw FFmpegPipelineError.sessionDirectoryCreationFailed
        }
        self.sessionDir = tempDir

        let audioMap = (audioStreamIndex != nil) ? "0:\(audioStreamIndex!)" : "0:a:0?"
        let isDialogueActive = await AudioManager.shared.isEnhanceDialogueEnabled

        // Fast-path for local stream-copy remux (e.g. MKV with H.264/HEVC + AAC):
        // Remuxing directly to a local faststart .mp4 takes <1s for a typical 1080p episode and gives
        // AVPlayer 100% native local seeking with zero HLS segmentation or HTTP streaming overhead.
        if inputURL.isFileURL && mode == .remuxCopy && seekTime == nil && !isDialogueActive {
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: inputURL.path)[.size] as? Int64) ?? 0
            if fileSize > 0 && fileSize <= 6_000_000_000 {
                let remuxFile = tempDir.appendingPathComponent("remux.mp4")
                var remuxArgs = [
                    "-nostdin", "-y",
                    "-fflags", "+genpts",
                    "-i", inputURL.path,
                    "-map", "0:v:0?",
                    "-map", audioMap,
                    "-c:v", "copy"
                ]
                if isHEVC {
                    remuxArgs.append(contentsOf: ["-tag:v", "hvc1"])
                }
                remuxArgs.append(contentsOf: [
                    "-c:a", "copy",
                    "-avoid_negative_ts", "make_zero",
                    "-movflags", "+faststart",
                    remuxFile.path
                ])
                onLogLine?("Fast-remuxing local file to native MP4...")
                if let res = try? await ProcessRunner.run(executablePath: ffmpegPath, arguments: remuxArgs),
                   res.exitCode == 0,
                   FileManager.default.fileExists(atPath: remuxFile.path) {
                    onLogLine?("Native MP4 remux ready at \(remuxFile.path)")
                    return PipelineSession(url: remuxFile, actualStartTime: 0.0)
                }
                try? FileManager.default.removeItem(at: remuxFile)
            }
        }

        // Attempt starting local HTTP server (falls back seamlessly to native file:// HLS)
        _ = try? streamingServer.start(serving: tempDir)
        let playlistFile = tempDir.appendingPathComponent("playlist.m3u8")
        let segmentPattern = tempDir.appendingPathComponent("segment_%03d.m4s").path
        let initFileName = "init.mp4"

        // Build FFmpeg arguments based on requested mode
        var args: [String] = [
            "-nostdin",
            "-y",
            "-fflags", "+genpts"
        ]

        var effectiveSeekTime: Double = 0.0
        if let sTime = seekTime, sTime > 0.5 {
            // Pass the exact requested `sTime` to FFmpeg, and probe the exact frame-0 PTS it lands on
            // so `actualStartTime` / `streamTimeOffset` matches video, audio, and subtitles to the millisecond.
            if inputURL.isFileURL, let actualPts = await Self.probeActualSeekStart(ffmpegPath: ffmpegPath, fileURL: inputURL, seekTime: sTime) {
                effectiveSeekTime = actualPts
            } else {
                effectiveSeekTime = sTime
            }
            args.append(contentsOf: [
                "-noaccurate_seek",
                "-ss", String(format: "%.3f", sTime)
            ])
        }

        if !inputURL.isFileURL {
            args.append(contentsOf: [
                "-user_agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
                "-multiple_requests", "1",
                "-seekable", "1",
                "-reconnect", "1",
                "-reconnect_streamed", "1",
                "-reconnect_delay_max", "5",
                "-reconnect_on_network_error", "1",
                "-reconnect_on_http_error", "4xx,5xx",
                "-rw_timeout", "15000000",
                "-recv_buffer_size", "16777216",
                "-tcp_nodelay", "1",
                "-analyzeduration", "2000000",
                "-probesize", "2000000"
            ])
        }

        args.append(contentsOf: [
            "-i", inputURL.isFileURL ? inputURL.path : inputURL.absoluteString
        ])

        let dialogueFilter: String? = isDialogueActive
            ? "highpass=f=80,equalizer=f=2800:t=q:w=1.2:g=4,acompressor=threshold=-20dB:ratio=2.5:attack=5:release=100:makeup=2"
            : nil

        switch mode {
        case .remuxCopy, .audioTranscodeOnly:
            // Zero video re-encoding: stream copy video, preserve multichannel audio in studio-grade high-fidelity AAC
            args.append(contentsOf: [
                "-map", "0:v:0?",
                "-map", audioMap,
                "-c:v", "copy"
            ])
            if isHEVC {
                args.append(contentsOf: ["-tag:v", "hvc1"])
            }
            args.append(contentsOf: [
                "-c:a", "aac",
                "-b:a", "384k",
                "-ar", "48000"
            ])
            if let af = dialogueFilter {
                args.append(contentsOf: ["-af", af])
            }
            args.append(contentsOf: [
                "-max_muxing_queue_size", "4096",
                "-avoid_negative_ts", "make_zero"
            ])
        case .fullHardwareTranscode:
            // Hardware accelerated Apple Silicon VideoToolbox encoding.
            // Preserves studio-grade high-fidelity audio up to multichannel surround.
            args.append(contentsOf: [
                "-map", "0:v:0?",
                "-map", audioMap,
                "-c:v", "h264_videotoolbox",
                "-pix_fmt", "yuv420p",
                "-b:v", "6000k",
                "-c:a", "aac",
                "-b:a", "640k",
                "-ar", "48000"
            ])
            if let af = dialogueFilter {
                args.append(contentsOf: ["-af", af])
            }
            args.append(contentsOf: [
                "-max_muxing_queue_size", "4096",
                "-avoid_negative_ts", "make_zero"
            ])
        }

        // HLS segmentation parameters for fast startup (using modern Apple fMP4/CMAF with independent segments)
        args.append(contentsOf: [
            "-f", "hls",
            "-hls_playlist_type", "event",
            "-hls_time", "2",
            "-hls_list_size", "0",
            "-hls_flags", "independent_segments+temp_file",
            "-hls_segment_type", "fmp4",
            "-hls_fmp4_init_filename", initFileName,
            "-hls_segment_filename", segmentPattern,
            playlistFile.path
        ])

        onLogLine?("Launching FFmpeg [\(mode)] pipeline: \(ffmpegPath)")

        let proc = try ProcessRunner.spawnStreaming(
            executablePath: ffmpegPath,
            arguments: args,
            onOutput: { [weak self] line in
                self?.onLogLine?(line)
            },
            onError: { [weak self] line in
                self?.parseProgress(line: line)
                self?.onLogLine?(line)
            }
        )

        syncQueue.sync {
            self.activeProcess = proc
        }

        // Wait until playlist.m3u8 exists and has at least one segment
        let timeoutSec: Double = inputURL.isFileURL ? 10.0 : 35.0
        let ready = await waitForFirstSegment(playlistURL: playlistFile, timeout: timeoutSec)
        guard ready else {
            stop()
            throw FFmpegPipelineError.timedOutWaitingForPlaylist
        }

        let playbackURL = streamingServer.serverURL?.appendingPathComponent("playlist.m3u8") ?? playlistFile
        onLogLine?("Local stream ready at \(playbackURL.absoluteString) (aligned at \(effectiveSeekTime)s)")
        return PipelineSession(url: playbackURL, actualStartTime: effectiveSeekTime)
    }

    /// Serves a synthesized multi-variant HLS master playlist through the local HTTP server.
    /// This connects directly to CDN nodes with full line speed, adaptive bitrate, zero CPU transcode overhead, and instant seeking.
    public func startHLSProxySession(masterPlaylist: String) throws -> URL {
        stop()

        let sessionID = UUID().uuidString.prefix(8)
        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("player_hls_\(sessionID)")
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            throw FFmpegPipelineError.sessionDirectoryCreationFailed
        }
        self.sessionDir = tempDir

        let playlistFile = tempDir.appendingPathComponent("playlist.m3u8")
        try masterPlaylist.write(to: playlistFile, atomically: true, encoding: .utf8)

        let serverBaseURL = try streamingServer.start(serving: tempDir)
        let playbackURL = serverBaseURL.appendingPathComponent("playlist.m3u8")
        onLogLine?("⚡️ Local HLS manifest proxy ready at \(playbackURL.absoluteString)")
        return playbackURL
    }

    /// Pipes yt-dlp stdout directly into ffmpeg stdin to stream online sources without 403 Forbidden errors.
    public func startOnlinePipedSession(webURL: URL, seekTime: Double? = nil) async throws -> PipelineSession {
        stop()

        guard let ytPath = ToolLocator.shared.path(for: "yt-dlp") else {
            throw YtDlpError.ytDlpNotFound
        }
        guard let ffmpegPath = ToolLocator.shared.path(for: "ffmpeg") else {
            throw FFmpegPipelineError.ffmpegNotFound
        }

        let sessionID = UUID().uuidString.prefix(8)
        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("player_stream_\(sessionID)")
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            throw FFmpegPipelineError.sessionDirectoryCreationFailed
        }
        self.sessionDir = tempDir

        _ = try? streamingServer.start(serving: tempDir)
        let playlistFile = tempDir.appendingPathComponent("playlist.m3u8")
        let segmentPattern = tempDir.appendingPathComponent("segment_%03d.m4s").path

        var env = ProcessInfo.processInfo.environment
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let playerBin = appSupport?.appendingPathComponent("Player/bin").path ?? ""
        env["PATH"] = "\(playerBin):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"

        // yt-dlp extraction process outputting to pipe:
        let ytProc = Process()
        ytProc.executableURL = URL(fileURLWithPath: ytPath)
        let formatSort = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
            ? "lang,res,fps,hdr,tbr,codec"
            : "lang,res,fps,hdr,tbr,codec:vp9:h264"
        var ytArgs = [
            "-o", "-",
            "--ffmpeg-location", ffmpegPath,
            "--format-sort", formatSort,
            "-f", "bestvideo+(bestaudio[format_id!*=dub][format_note!*=dub]/bestaudio[format_id!*=dub]/bestaudio)/best",
            "--merge-output-format", "mkv",
            "--no-playlist",
            "--no-part",
            "--buffer-size", "1M"
        ]

        if FileManager.default.fileExists(atPath: "/opt/homebrew/bin/deno") || FileManager.default.fileExists(atPath: "/opt/homebrew/bin/node") {
            ytArgs.append(contentsOf: ["--js-runtimes", "deno:/opt/homebrew/bin/deno,node:/opt/homebrew/bin/node"])
        }

        if let sTime = seekTime, sTime > 0.5 {
            ytArgs.append(contentsOf: ["--download-sections", "*\(Int(sTime))-inf"])
        }

        ytArgs.append(webURL.absoluteString)
        ytProc.arguments = ytArgs
        ytProc.environment = env

        // ffmpeg process receiving from pipe:0
        // Stream copies video (already AVC H.264) and transcodes audio to stereo AAC
        let isDialogueOnlineActive = await AudioManager.shared.isEnhanceDialogueEnabled
        let onlineDialogueFilter: String? = isDialogueOnlineActive
            ? "highpass=f=80,equalizer=f=2800:t=q:w=1.2:g=4,acompressor=threshold=-20dB:ratio=2.5:attack=5:release=100:makeup=2"
            : nil

        let ffmpegProc = Process()
        ffmpegProc.executableURL = URL(fileURLWithPath: ffmpegPath)
        var ffmpegArgs = [
            "-nostdin",
            "-y",
            "-i", "pipe:0",
            "-map", "0:v:0?",
            "-map", "0:a:0?",
            "-c:v", "copy",
            "-c:a", "aac",
            "-ac", "2",
            "-b:a", "256k",
            "-ar", "48000"
        ]
        if let af = onlineDialogueFilter {
            ffmpegArgs.append(contentsOf: ["-af", af])
        }
        // Use fMP4 HLS segments so `-c:v copy` preserves H.264, HEVC, VP9, and AV1 (4K/8K)
        // without dropping the video stream (MPEG-TS cannot carry VP9 or AV1).
        ffmpegArgs.append(contentsOf: [
            "-avoid_negative_ts", "make_zero",
            "-f", "hls",
            "-hls_segment_type", "fmp4",
            "-hls_fmp4_init_filename", "init.mp4",
            "-hls_playlist_type", "event",
            "-hls_time", "2",
            "-hls_list_size", "0",
            "-hls_flags", "independent_segments+temp_file",
            "-hls_segment_filename", segmentPattern,
            playlistFile.path
        ])
        ffmpegProc.arguments = ffmpegArgs
        ffmpegProc.environment = env

        // Inter-process pipe: yt-dlp stdout -> ffmpeg stdin
        let streamPipe = Pipe()
        ytProc.standardOutput = streamPipe
        ffmpegProc.standardInput = streamPipe

        let ytErrPipe = Pipe()
        ytProc.standardError = ytErrPipe

        let ffmpegErrPipe = Pipe()
        ffmpegProc.standardError = ffmpegErrPipe

        ytErrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: chunk, encoding: .utf8) else { return }
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty {
                self?.onLogLine?("[yt-dlp] \(line)")
            }
        }

        ffmpegErrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: chunk, encoding: .utf8) else { return }
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty {
                self?.parseProgress(line: line)
                self?.onLogLine?("[ffmpeg] \(line)")
            }
        }

        onLogLine?("Spawning yt-dlp -> FFmpeg streaming bridge for \(webURL.host ?? "stream")...")

        do {
            try ytProc.run()
            try ffmpegProc.run()
        } catch {
            stop()
            throw FFmpegPipelineError.pipelineLaunchFailed(error.localizedDescription)
        }

        syncQueue.sync {
            self.activeYtDlpProcess = ytProc
            self.activeProcess = ffmpegProc
        }

        // Wait for first segment to be written (generous timeout for cold yt-dlp + ffmpeg startup)
        let ready = await waitForFirstSegment(playlistURL: playlistFile, timeout: 60.0)
        guard ready else {
            stop()
            throw FFmpegPipelineError.timedOutWaitingForPlaylist
        }

        let playbackURL = streamingServer.serverURL?.appendingPathComponent("playlist.m3u8") ?? playlistFile
        let actualStart = seekTime ?? 0.0
        onLogLine?("Online stream bridged at \(playbackURL.absoluteString) (offset \(actualStart)s)")
        return PipelineSession(url: playbackURL, actualStartTime: actualStart)
    }

    public func stop() {
        syncQueue.sync {
            if let proc = activeProcess, proc.isRunning {
                proc.terminationHandler = nil
                proc.terminate()
                let pid = proc.processIdentifier
                if pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
            activeProcess = nil

            if let yt = activeYtDlpProcess, yt.isRunning {
                yt.terminationHandler = nil
                yt.terminate()
                let pid = yt.processIdentifier
                if pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
            activeYtDlpProcess = nil
        }
        streamingServer.stop()

        if let dir = sessionDir {
            sessionDir = nil
            DispatchQueue.global(qos: .utility).async {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    private func parseProgress(line: String) {
        // Example ffmpeg progress line:
        // frame=  150 fps=32.4 q=-1.0 size=N/A time=00:00:05.00 bitrate=N/A speed=18.4x
        guard line.contains("time=") || line.contains("speed=") else { return }

        var fps: Double = 0
        var speed = "1.0x"
        var time = "00:00:00"
        var bitrate = ""

        let components = line.split(separator: " ").filter { !$0.isEmpty }
        for comp in components {
            let str = String(comp)
            if str.hasPrefix("fps=") {
                fps = Double(str.replacingOccurrences(of: "fps=", with: "")) ?? 0
            } else if str.hasPrefix("speed=") {
                speed = str.replacingOccurrences(of: "speed=", with: "")
            } else if str.hasPrefix("time=") {
                time = str.replacingOccurrences(of: "time=", with: "")
            } else if str.hasPrefix("bitrate=") {
                bitrate = str.replacingOccurrences(of: "bitrate=", with: "")
            }
        }

        let stats = PipelineStats(fps: fps, speedFactor: speed, currentTime: time, bitrate: bitrate, isReadyForPlayback: true)
        onStatsUpdated?(stats)
    }

    private func waitForFirstSegment(playlistURL: URL, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let fm = FileManager.default
        let initURL = playlistURL.deletingLastPathComponent().appendingPathComponent("init.mp4")

        while Date() < deadline {
            if fm.fileExists(atPath: playlistURL.path),
               let content = try? String(contentsOf: playlistURL, encoding: .utf8) {
                if content.contains(".ts") {
                    return true
                }
                if content.contains(".m4s") && fm.fileExists(atPath: initURL.path) {
                    return true
                }
            }
            if !isRunning {
                // Pipeline exited prematurely; do not hang the full timeout
                return false
            }
            try? await Task.sleep(nanoseconds: 80_000_000) // 80ms check
        }
        return false
    }
}
