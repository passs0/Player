import Foundation
import AVFoundation
import AVKit
import Combine
import CoreImage
import SwiftUI
import PlayerCore

/// Controller managing the AVPlayer instance, playback state, seeking, and metrics.
@MainActor
public final class PlayerController: ObservableObject {
    public static let shared = PlayerController()

    public let player = AVPlayer()
    public weak var activePlayerNSView: NativePlayerNSView?

    @Published public private(set) var isPlaying: Bool = false {
        didSet {
            SleepPreventionManager.shared.setSleepDisabled(isPlaying)
        }
    }
    @Published public private(set) var isBuffering: Bool = false
    @Published public var isPictureInPictureActive: Bool = false
    @Published public var isLoopEnabled: Bool = false
    @Published public private(set) var abLoopStart: Double? = nil
    @Published public private(set) var abLoopEnd: Double? = nil
    @Published public private(set) var chapters: [MediaChapter] = []

    private var lastABLoopJumpAt: Date = .distantPast

    public var isABLoopActive: Bool {
        abLoopStart != nil && abLoopEnd != nil
    }
    public var liveMetrics: LiveMediaMetrics { LiveMetricsManager.shared.liveMetrics }
    @Published public var resumeNotificationText: String? = nil
    @Published public var hudMessage: String? = nil
    @Published public var hudIconName: String? = nil
    private var hudDismissTask: Task<Void, Never>?

    /// Current base time offset for active transcode / HLS streaming pipelines.
    @Published public private(set) var streamTimeOffset: Double = 0

    /// State indicating an active seek/scrub operation is in progress, preventing periodic time observer snapback.
    @Published public private(set) var isSeeking: Bool = false
    private var seekTargetTime: Double? = nil
    private var seekTimeoutTask: Task<Void, Never>?
    private var streamSeekTask: Task<Void, Never>?

    // Coalesced AVPlayer drag scrubbing (only one rough seek in flight at a time).
    private var avScrubBusy = false
    private var avScrubNext: Double?

    // Cleanroom fast-seek & native MKV/WebM components.
    private var mediaIndex: MediaIndex?
    private var scrubEngine: ScrubEngine?
    private var previewSource: ScrubPreviewSource?
    private var nativePlayer: NativeSampleBufferPlayer?
    public private(set) var isUsingNativeMKV: Bool = false
    private var indexingTask: Task<Void, Never>?
    private var isScrubOverlayActive = false

    private var pendingResumeTime: Double? = nil
    private var pendingInitialSeekTime: Double? = nil
    private var lastSavedResumeTime: Double = 0
    private var resumeToastTask: Task<Void, Never>?

    public var currentTime: Double {
        get { PlayerTimeState.shared.currentTime }
        set { PlayerTimeState.shared.currentTime = newValue }
    }
    public var duration: Double {
        get { PlayerTimeState.shared.duration }
        set { PlayerTimeState.shared.duration = newValue }
    }
    public var loadedDuration: Double {
        get { PlayerTimeState.shared.loadedDuration }
        set { PlayerTimeState.shared.loadedDuration = newValue }
    }

    @Published public var volume: Float = 1.0 {
        didSet {
            let effective = isMuted ? 0 : volume
            player.volume = effective
            nativePlayer?.volume = effective
        }
    }
    @Published public var isMuted: Bool = false {
        didSet {
            player.isMuted = isMuted
            nativePlayer?.isMuted = isMuted
        }
    }
    private func effectiveAVRate(for requested: Float) -> Float {
        if let url = currentLoadedURL, !url.isFileURL, requested > 2.0 {
            return 2.0
        }
        return requested
    }

    @Published public var playbackRate: Float = 1.0 {
        didSet {
            if let nativePlayer {
                nativePlayer.setRate(playbackRate)
            } else {
                let effective = effectiveAVRate(for: playbackRate)
                player.defaultRate = effective
                if isPlaying {
                    player.rate = effective
                }
                if effective < playbackRate {
                    showHUD(message: "Streaming speed capped at 2×", iconName: "gauge.with.dots.needle.50percent")
                }
            }
            if isPlaying {
                NowPlayingManager.shared.updatePlaybackState(isPlaying: true, rate: playbackRate)
            }
        }
    }
    @Published public var isLetterboxed: Bool = true {
        didSet {
            activePlayerNSView?.playerLayer.videoGravity = isLetterboxed ? .resizeAspect : .resizeAspectFill
        }
    }

    public func toggleLetterbox() {
        isLetterboxed.toggle()
        let mode = isLetterboxed ? "Fit to Screen (Preserve Aspect)" : "Fill Screen (Crop)"
        showHUD(message: "Video Aspect: \(mode)", iconName: "aspectratio")
    }

    /// Displays a transient, non-intrusive on-screen notification pill (HUD).
    public func showHUD(message: String, iconName: String = "info.circle") {
        hudDismissTask?.cancel()
        hudMessage = message
        hudIconName = iconName
        hudDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                self?.hudMessage = nil
                self?.hudIconName = nil
            }
        }
    }

    @Published public private(set) var naturalVideoSize: CGSize?
    /// Normalized `0...1` amplitude peaks for audio-only waveform scrubber display.
    @Published public private(set) var audioWaveformPeaks: [Float] = []
    private var waveformTask: Task<Void, Never>?

    private var timeObserverToken: Any?
    private var itemStatusObserver: NSKeyValueObservation?
    private var itemDurationObserver: NSKeyValueObservation?
    private var itemPresentationSizeObserver: NSKeyValueObservation?
    private var itemLoadedRangesObserver: NSKeyValueObservation?
    private var itemBufferObserver: NSKeyValueObservation?
    private var itemKeepUpObserver: NSKeyValueObservation?
    private var itemEndObserver: NSObjectProtocol?
    private var itemStallObserver: NSObjectProtocol?
    private var legibleOutput: AVPlayerItemLegibleOutput?
    public private(set) var videoOutput: AVPlayerItemVideoOutput?
    private lazy var legibleDelegateBridge = LegibleOutputBridge { [weak self] text in
        Task { @MainActor [weak self] in
            guard self != nil else { return }
            SubtitleManager.shared.updateNativeLegibleText(text)
        }
    }

    public init() {
        setupTimeObserver()
    }

    deinit {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
    }

    /// Currently loaded media URL, used to prevent duplicate reloads when `activePlayableURL` updates after a pipeline seek.
    public private(set) var currentLoadedURL: URL? = nil

    public func load(url: URL, expectedDuration: Double? = nil, initialTime: Double? = nil) {
        currentLoadedURL = url
        naturalVideoSize = nil
        cleanupItemObservers()
        teardownFastSeekAndNative()
        seekTimeoutTask?.cancel()
        streamSeekTask?.cancel()
        abLoopStart = nil
        abLoopEnd = nil
        lastABLoopJumpAt = .distantPast
        avScrubBusy = false
        avScrubNext = nil
        isSeeking = false
        seekTargetTime = nil
        streamTimeOffset = 0
        resumeToastTask?.cancel()
        resumeNotificationText = nil
        player.volume = 0
        let wasPlaying = self.isPlaying
        player.pause()
        activePlayerNSView?.setNativePlaybackVisible(false)
        activePlayerNSView?.setScrubFrame(nil)

        if let initTime = initialTime, initTime > 0 {
            self.pendingInitialSeekTime = initTime
            PlayerTimeState.shared.currentTime = initTime
            self.pendingResumeTime = nil
        } else {
            self.pendingInitialSeekTime = nil
            PlayerTimeState.shared.reset()
            // Check if there is a saved resume position for this media source
            if let src = MediaCoordinator.shared.currentSource,
               let saved = PlaybackResumeManager.shared.savedPosition(for: src) {
                self.pendingResumeTime = saved
            } else {
                self.pendingResumeTime = nil
            }
        }

        if let exp = expectedDuration, exp > 0 {
            PlayerTimeState.shared.duration = exp
        }

        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain
        item.preferredPeakBitRate = 0
        item.preferredMaximumResolution = .zero
        if !url.isFileURL {
            item.preferredForwardBufferDuration = 10.0
        }
        setupItemObservers(for: item, autoResumePlayback: wasPlaying)

        let effective = effectiveAVRate(for: playbackRate)
        player.defaultRate = effective
        player.replaceCurrentItem(with: item)
        player.actionAtItemEnd = .pause
        player.volume = isMuted ? 0 : volume
        player.isMuted = isMuted
        player.playImmediately(atRate: effective)
        isPlaying = true
        NowPlayingManager.shared.mediaItemDidChange()
        prepareFastSeekAndPreview(for: item.asset, url: url)
        prepareAudioWaveformIfNeeded(url: url)
        startWebStreamCachingIfNeeded(loadedURL: url)
    }

    private func prepareAudioWaveformIfNeeded(url: URL) {
        waveformTask?.cancel()
        audioWaveformPeaks = []
        guard url.isFileURL, MediaCoordinator.shared.isAudioMode else { return }
        waveformTask = Task { @MainActor [weak self] in
            let peaks = await AudioWaveformExtractor.extractPeaks(from: url, barCount: 120)
            guard !Task.isCancelled, let self, self.currentLoadedURL == url else { return }
            self.audioWaveformPeaks = peaks
        }
    }

    private func startWebStreamCachingIfNeeded(loadedURL: URL) {
        guard !loadedURL.isFileURL,
              let source = MediaCoordinator.shared.currentSource,
              case .online(let pageURL, _) = source else { return }

        let directURL = loadedURL.pathExtension.lowercased() == "m3u8" ? nil : loadedURL
        WebStreamCache.shared.prefetch(pageURL: pageURL, directURL: directURL) { [weak self] cachedFile in
            guard let self,
                  self.currentLoadedURL == loadedURL,
                  case .online(let activePage, _) = MediaCoordinator.shared.currentSource,
                  activePage == pageURL else { return }
            self.swapToCachedLocalFile(cachedFile)
        }
    }

    private func swapToCachedLocalFile(_ localURL: URL) {
        let resumeTime = PlayerTimeState.shared.currentTime
        let wasPlaying = isPlaying
        let desiredRate = playbackRate

        let item = AVPlayerItem(url: localURL)
        item.audioTimePitchAlgorithm = .timeDomain
        item.preferredPeakBitRate = 0
        item.preferredMaximumResolution = .zero
        cleanupItemObservers()
        setupItemObservers(for: item, autoResumePlayback: wasPlaying)

        currentLoadedURL = localURL
        player.defaultRate = desiredRate
        player.replaceCurrentItem(with: item)
        player.volume = isMuted ? 0 : volume
        player.isMuted = isMuted
        if resumeTime > 0.5 {
            player.seek(to: CMTime(seconds: resumeTime, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if wasPlaying {
                        self.player.playImmediately(atRate: desiredRate)
                    }
                }
            }
        } else if wasPlaying {
            player.playImmediately(atRate: desiredRate)
        }
        prepareFastSeekAndPreview(for: item.asset, url: localURL)
    }

    /// Attempts to start in-process native playback for a local MKV/WebM parsed by `MatroskaReader`.
    /// Returns `false` if the codecs cannot be decoded natively so the caller can fall back to `FFmpegPipeline`.
    public func loadNativeMKV(reader: MatroskaReader) -> Bool {
        guard let view = activePlayerNSView else { return false }
        cleanupItemObservers()
        teardownFastSeekAndNative()
        player.pause()
        player.replaceCurrentItem(with: nil)

        guard let engine = NativeSampleBufferPlayer(reader: reader, displayLayer: view.nativeDisplayLayer) else {
            return false
        }

        isUsingNativeMKV = true
        nativePlayer = engine
        view.setNativePlaybackVisible(true)
        view.setScrubFrame(nil)

        let vSize = engine.videoSize
        if vSize.width > 0 && vSize.height > 0 {
            naturalVideoSize = vSize
            WindowManager.shared.transitionToMedia(isAudio: false, videoSize: vSize)
        }
        if engine.duration > 0 {
            PlayerTimeState.shared.duration = engine.duration
        }
        PlayerTimeState.shared.currentTime = 0
        engine.volume = isMuted ? 0 : volume
        engine.isMuted = isMuted

        engine.onTimeUpdate = { [weak self] seconds in
            guard let self, !self.isSeeking else { return }
            PlayerTimeState.shared.currentTime = seconds
            SubtitleManager.shared.updateTime(seconds)
            NowPlayingManager.shared.updateElapsedTime(seconds)
            self.enforceABLoopIfNeeded(at: seconds)
        }
        engine.onEnd = { [weak self] in
            guard let self else { return }
            if let loopStart = self.abLoopStart, self.abLoopEnd != nil {
                self.nativePlayer?.seek(to: loopStart)
                self.nativePlayer?.play(rate: self.playbackRate)
            } else if self.isLoopEnabled {
                self.nativePlayer?.seek(to: 0)
                self.nativePlayer?.play(rate: self.playbackRate)
            } else if PlaylistManager.shared.handlePlaybackEnded() {
                // Continuous playback advanced to next queue item
            } else {
                self.isPlaying = false
                NowPlayingManager.shared.updatePlaybackState(isPlaying: false, rate: 0.0)
            }
        }

        installScrubEngine(for: engine.videoIndex)
        previewSource = VideoToolboxThumbnailer(index: engine.videoIndex)
        if reader.isIndexingInBackground {
            reader.finishLazyIndexing { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isUsingNativeMKV, let updatedIndex = reader.makeVideoMediaIndex() else { return }
                    if reader.durationSeconds > 0 {
                        PlayerTimeState.shared.duration = reader.durationSeconds
                    }
                    self.installScrubEngine(for: updatedIndex)
                    self.previewSource?.cancelAll()
                    self.previewSource = VideoToolboxThumbnailer(index: updatedIndex)
                }
            }
        }
        engine.seek(to: 0)
        engine.play(rate: playbackRate)
        isPlaying = true
        NowPlayingManager.shared.mediaItemDidChange()
        return true
    }

    private func teardownFastSeekAndNative() {
        WebStreamCache.shared.cancel()
        waveformTask?.cancel()
        waveformTask = nil
        audioWaveformPeaks = []
        indexingTask?.cancel()
        indexingTask = nil
        scrubEngine?.stop()
        scrubEngine = nil
        mediaIndex = nil
        previewSource?.cancelAll()
        previewSource = nil
        isScrubOverlayActive = false
        if let nativePlayer {
            nativePlayer.teardown()
            self.nativePlayer = nil
        }
        isUsingNativeMKV = false
    }

    private func prepareFastSeekAndPreview(for asset: AVAsset, url: URL) {
        // Prefer online storyboard spritesheets when available (instant hover previews on HLS streams).
        if let sb = MediaCoordinator.shared.extractedOnlineInfo?.storyboard {
            previewSource = StoryboardThumbnailer(spec: sb)
            return
        }

        // Immediate fallback previewer so hover scrubbing works before indexing finishes.
        previewSource = AVAssetThumbnailer(asset: asset)

        guard url.isFileURL,
              MediaIndex.supportsDirectSampleCursor(url),
              let urlAsset = asset as? AVURLAsset else {
            return
        }

        indexingTask = Task.detached(priority: .utility) { [weak self] in
            guard let index = await MediaIndex(asset: urlAsset), !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.isUsingNativeMKV else { return }
                self.installScrubEngine(for: index)
                self.previewSource?.cancelAll()
                self.previewSource = VideoToolboxThumbnailer(index: index)
            }
        }
    }

    private func installScrubEngine(for index: MediaIndex) {
        self.mediaIndex = index
        guard let engine = ScrubEngine(index: index) else { return }
        engine.onFrame = { [weak self] pixelBuffer, _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.isScrubOverlayActive else { return }
                self.activePlayerNSView?.setScrubFrame(pixelBuffer)
            }
        }
        engine.setIdle(!isPlaying)
        self.scrubEngine = engine
    }

    // MARK: - Scrubbing & Hover Preview API

    /// Called when the pointer enters the timeline bar so the decoder session can warm up.
    public func warmScrub() {
        scrubEngine?.warm()
    }

    /// Requests a preview thumbnail for the given timeline timestamp.
    public func requestPreview(at seconds: Double, completion: @escaping @MainActor (CGImage, Int) -> Void) {
        previewSource?.request(seconds: seconds, completion: completion)
    }

    public func cancelPreview() {
        previewSource?.cancelAll()
    }

    /// Active drag scrubbing: uses `ScrubEngine` for instant VideoToolbox frames when indexed,
    /// and coalesces `AVPlayer.seek` calls so only one rough seek is in flight at a time.
    public func scrub(to seconds: Double) {
        let maxD = max(PlayerTimeState.shared.duration, MediaCoordinator.shared.knownDuration ?? 0)
        let targetSec = max(0, min(seconds, maxD > 0 ? maxD : seconds))
        isSeeking = true
        seekTargetTime = targetSec
        PlayerTimeState.shared.currentTime = targetSec
        SubtitleManager.shared.handleUserSeek(to: targetSec)
        previewSource?.spacing = 0.04

        if let scrubEngine {
            isScrubOverlayActive = true
            scrubEngine.seek(toSeconds: targetSec)
            return
        }

        if let nativePlayer {
            nativePlayer.seek(to: targetSec)
            return
        }

        coalescedAVPlayerScrub(to: max(0, targetSec - streamTimeOffset))
    }

    private func coalescedAVPlayerScrub(to relativeSeconds: Double) {
        guard !MediaCoordinator.shared.isPipelineActive || isTimestampBuffered(relativeSeconds) else {
            return
        }
        if avScrubBusy {
            avScrubNext = relativeSeconds
            return
        }
        avScrubBusy = true
        let tol = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(
            to: CMTime(seconds: relativeSeconds, preferredTimescale: 90_000),
            toleranceBefore: tol,
            toleranceAfter: tol
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.avScrubBusy = false
                if let next = self.avScrubNext {
                    self.avScrubNext = nil
                    self.coalescedAVPlayerScrub(to: next)
                }
            }
        }
    }

    /// Ends an active drag scrub with a single exact seek and hides the scrub overlay once settled.
    public func finishScrub(at seconds: Double) {
        previewSource?.spacing = 0
        avScrubNext = nil
        scrubEngine?.settle()
        seek(to: seconds, accurate: true)
    }

    /// Explicitly updates duration from metadata (FFprobe or yt-dlp) when available.
    public func setKnownDuration(_ seconds: Double) {
        guard seconds > 0, seconds.isFinite, !seconds.isNaN else { return }
        if PlayerTimeState.shared.duration <= 2.0 || PlayerTimeState.shared.duration < seconds {
            PlayerTimeState.shared.duration = seconds
            NowPlayingManager.shared.updateNowPlayingInfo()
        }
    }

    public func play() {
        isScrubOverlayActive = false
        activePlayerNSView?.setScrubFrame(nil)
        scrubEngine?.setIdle(false)
        if let nativePlayer {
            nativePlayer.play(rate: playbackRate)
        } else {
            let effective = effectiveAVRate(for: playbackRate)
            player.defaultRate = effective
            player.playImmediately(atRate: effective)
        }
        isPlaying = true
        NowPlayingManager.shared.updatePlaybackState(isPlaying: true, rate: playbackRate)
    }

    public func pause() {
        if let nativePlayer {
            nativePlayer.pause()
        } else {
            player.pause()
        }
        scrubEngine?.setIdle(true)
        isPlaying = false
        saveCurrentPosition()
        NowPlayingManager.shared.updatePlaybackState(isPlaying: false, rate: 0.0)
    }

    public func saveCurrentPosition() {
        if let src = MediaCoordinator.shared.currentSource {
            PlaybackResumeManager.shared.savePosition(
                PlayerTimeState.shared.currentTime,
                duration: PlayerTimeState.shared.duration,
                for: src
            )
        }
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func toggleMute() {
        isMuted.toggle()
    }

    public func adjustVolume(by delta: Float) {
        if isMuted && delta > 0 {
            isMuted = false
        }
        volume = max(0.0, min(1.0, volume + delta))
    }

    /// Checks if a given timestamp is already contained in AVPlayer's loaded time ranges.
    public func isTimestampBuffered(_ targetSeconds: Double) -> Bool {
        guard let item = player.currentItem else { return false }
        for val in item.loadedTimeRanges {
            let range = val.timeRangeValue
            let start = CMTimeGetSeconds(range.start)
            let dur = CMTimeGetSeconds(range.duration)
            if start.isFinite && dur.isFinite && !start.isNaN && !dur.isNaN {
                if targetSeconds >= start && targetSeconds <= (start + dur - 0.5) {
                    return true
                }
            }
        }
        return false
    }

    public func seek(to seconds: Double, accurate: Bool = true) {
        let maxD = max(PlayerTimeState.shared.duration, MediaCoordinator.shared.knownDuration ?? 0)
        let targetSec = max(0, min(seconds, maxD > 0 ? maxD : seconds))
        let rawRelativeSec = targetSec - streamTimeOffset
        let relativeSec = max(0, rawRelativeSec)
        let cmTime = CMTime(seconds: relativeSec, preferredTimescale: 600)
        SubtitleManager.shared.handleUserSeek(to: targetSec)

        // Prevent periodic time observer snapback during user seeking
        isSeeking = true
        seekTargetTime = targetSec
        PlayerTimeState.shared.currentTime = targetSec
        NowPlayingManager.shared.updateElapsedTime(targetSec)

        seekTimeoutTask?.cancel()
        seekTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.isSeeking = false
            self?.seekTargetTime = nil
        }

        if let nativePlayer {
            nativePlayer.seek(to: targetSec)
            isSeeking = false
            seekTargetTime = nil
            seekTimeoutTask?.cancel()
            isScrubOverlayActive = false
            activePlayerNSView?.setScrubFrame(nil)
            PlayerTimeState.shared.currentTime = targetSec
            SubtitleManager.shared.updateTime(targetSec)
            return
        }

        // Check if we must re-seek the FFmpeg pipeline:
        // 1. Target is earlier than the current stream segment start (rawRelativeSec < -0.5)
        // 2. FFmpeg is still actively remuxing/transcoding and the target isn't buffered yet.
        // If FFmpeg already finished remuxing to the end of the file, AVPlayer can seek directly in the completed HLS.
        let beforeStreamStart = rawRelativeSec < -0.5
        let needsPipelineSeek = MediaCoordinator.shared.isPipelineActive && (
            beforeStreamStart || (MediaCoordinator.shared.isFFmpegRunning && !isTimestampBuffered(relativeSec))
        )

        if needsPipelineSeek {
            // Seeking to an unloaded timestamp in an active transcoding / HLS stream:
            streamSeekTask?.cancel()
            streamSeekTask = Task { @MainActor in
                // 100ms debounce to coalesce rapid seek interactions
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
                await MediaCoordinator.shared.seekPipeline(to: targetSec)
            }
            return
        }

        // Seeking within buffered data or direct native stream
        let tolerance = accurate ? CMTime.zero : CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] completed in
            Task { @MainActor [weak self] in
                guard let self = self, completed else { return }
                self.isSeeking = false
                self.seekTargetTime = nil
                self.seekTimeoutTask?.cancel()
                self.isScrubOverlayActive = false
                self.activePlayerNSView?.setScrubFrame(nil)

                let actualSec = CMTimeGetSeconds(self.player.currentTime())
                let settledEffective = (actualSec.isFinite && !actualSec.isNaN) ? (self.streamTimeOffset + actualSec) : targetSec
                PlayerTimeState.shared.currentTime = settledEffective
                SubtitleManager.shared.updateTime(settledEffective)
            }
        }
    }

    /// Seamlessly connects the player to a newly re-aligned stream segment pipeline without resetting duration or timeline state.
    public func loadStreamFromSeek(url: URL, expectedDuration: Double? = nil, timeOffset: Double) {
        cleanupItemObservers()
        resumeToastTask?.cancel()
        resumeNotificationText = nil

        self.streamTimeOffset = timeOffset
        self.isSeeking = true
        self.seekTargetTime = timeOffset
        PlayerTimeState.shared.currentTime = timeOffset

        if let exp = expectedDuration, exp > 0 {
            PlayerTimeState.shared.duration = exp
        }

        let item = AVPlayerItem(url: url)
        item.preferredPeakBitRate = 0
        item.preferredMaximumResolution = .zero
        setupItemObservers(for: item, autoResumePlayback: true)

        currentLoadedURL = url
        avScrubBusy = false
        avScrubNext = nil
        player.replaceCurrentItem(with: item)
        player.actionAtItemEnd = .pause
        player.volume = isMuted ? 0 : volume
        player.isMuted = isMuted
        player.rate = playbackRate
        player.play()
        isPlaying = true
        self.isSeeking = false
        self.seekTargetTime = nil
        self.seekTimeoutTask?.cancel()
    }

    public func seekRelative(seconds: Double) {
        seek(to: PlayerTimeState.shared.currentTime + seconds)
    }

    /// Toggles continuous loop playback when reaching the end of the media.
    public func toggleLoop() {
        isLoopEnabled.toggle()
        showHUD(
            message: isLoopEnabled ? "Loop: On" : "Loop: Off",
            iconName: isLoopEnabled ? "repeat.1" : "repeat"
        )
    }

    /// Steps playback forward or backward by exact video frames (pauses first if playing).
    public func stepFrame(by count: Int) {
        guard count != 0 else { return }
        if isPlaying {
            pause()
        }

        if let nativePlayer {
            let idx = nativePlayer.videoIndex
            let current = idx.frameIndex(at: nativePlayer.currentSeconds)
            let nextIdx = max(0, min(idx.samples.count - 1, current + count))
            let targetSec = idx.seconds(for: nextIdx)
            nativePlayer.seek(to: targetSec)
            PlayerTimeState.shared.currentTime = targetSec
            SubtitleManager.shared.updateTime(targetSec)
            return
        }

        if let item = player.currentItem,
           ((count > 0 && item.canStepForward) || (count < 0 && item.canStepBackward)) {
            item.step(byCount: count)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 35_000_000)
                guard let self = self else { return }
                let sec = CMTimeGetSeconds(self.player.currentTime())
                if sec.isFinite && !sec.isNaN {
                    let effectiveTime = self.streamTimeOffset + sec
                    PlayerTimeState.shared.currentTime = effectiveTime
                    SubtitleManager.shared.updateTime(effectiveTime)
                }
            }
            return
        }

        let fps = MediaCoordinator.shared.probeResult?.primaryVideo?.fps ?? 30.0
        let frameDuration = 1.0 / max(1.0, fps)
        seekRelative(seconds: Double(count) * frameDuration)
    }

    /// Captures the current video frame (preserving 10-bit+ HDR color when present) and saves it to Desktop (or Pictures fallback).
    public func takeScreenshot() {
        guard let item = player.currentItem,
              case .ready = MediaCoordinator.shared.state,
              !MediaCoordinator.shared.isAudioMode else { return }

        let itemTime = item.currentTime()
        let effectiveTime = PlayerTimeState.shared.currentTime
        var pixelBuffer: CVPixelBuffer? = nil
        if let output = videoOutput {
            let hostTime = output.itemTime(forHostTime: CACurrentMediaTime())
            if hostTime.isValid && !hostTime.isIndefinite {
                pixelBuffer = output.copyPixelBuffer(forItemTime: hostTime, itemTimeForDisplay: nil)
            }
            if pixelBuffer == nil {
                pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
            }
        }
        let asset = item.asset
        let localSourceURL: URL? = {
            if case .local(let url) = MediaCoordinator.shared.currentSource { return url }
            return nil
        }()

        Task { @MainActor [weak self] in
            guard let self = self else { return }

            let videoTrack = try? await asset.loadTracks(withMediaType: .video).first
            let preferredTransform = (try? await videoTrack?.load(.preferredTransform)) ?? .identity
            let characteristics = (try? await videoTrack?.load(.mediaCharacteristics)) ?? []
            let trackIsHDR = characteristics.contains(.containsHDRVideo)

            var fallbackCGImage: CGImage? = nil
            if pixelBuffer == nil {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
                fallbackCGImage = try? await generator.image(at: itemTime).image
            }

            let capturedBuffer = pixelBuffer.map { SendableBox($0) }
            let capturedCG = fallbackCGImage.map { SendableBox($0) }
            let ffmpegPath = ToolLocator.shared.path(for: "ffmpeg")

            let result: (url: URL, isHDR: Bool, folderName: String)? = await Task.detached(priority: .userInitiated) {
                if let saved = Self.renderAndSaveScreenshot(
                    pixelBuffer: capturedBuffer?.value,
                    fallbackCGImage: capturedCG?.value,
                    preferredTransform: preferredTransform,
                    trackIsHDR: trackIsHDR
                ) {
                    return saved
                }
                // Final fallback for paused HLS-remuxed local files: extract exact frame with FFmpeg
                if let localURL = localSourceURL, let ff = ffmpegPath {
                    return Self.extractAndSaveWithFFmpeg(
                        ffmpegPath: ff,
                        fileURL: localURL,
                        timestamp: effectiveTime,
                        isHDR: trackIsHDR
                    )
                }
                return nil
            }.value

            if let result = result {
                let prefix = result.isHDR ? "HDR Screenshot" : "Screenshot"
                let suffix = result.folderName == "Desktop" ? "Saved" : "Saved to \(result.folderName)"
                self.showHUD(message: "\(prefix) \(suffix)", iconName: "camera.fill")
            } else {
                self.showHUD(message: "Screenshot Failed", iconName: "exclamationmark.triangle")
            }
        }
    }

    private nonisolated static func renderAndSaveScreenshot(
        pixelBuffer: CVPixelBuffer?,
        fallbackCGImage: CGImage?,
        preferredTransform: CGAffineTransform,
        trackIsHDR: Bool
    ) -> (url: URL, isHDR: Bool, folderName: String)? {
        var ciImage: CIImage
        var isHDR = trackIsHDR

        if let pb = pixelBuffer {
            let transfer = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String
            if transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
                || transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
                || transfer == (kCVImageBufferTransferFunction_Linear as String) {
                isHDR = true
            }
            ciImage = CIImage(cvPixelBuffer: pb).oriented(exifOrientation(for: preferredTransform))
        } else if let cg = fallbackCGImage {
            if let csName = cg.colorSpace?.name as String? {
                let hdrSpaces: Set<String> = [
                    CGColorSpace.itur_2100_PQ as String,
                    CGColorSpace.itur_2100_HLG as String,
                    CGColorSpace.displayP3_PQ as String,
                    CGColorSpace.displayP3_HLG as String,
                    CGColorSpace.extendedLinearITUR_2020 as String,
                    CGColorSpace.extendedLinearDisplayP3 as String,
                    CGColorSpace.extendedITUR_2020 as String,
                    CGColorSpace.extendedDisplayP3 as String
                ]
                if hdrSpaces.contains(csName) {
                    isHDR = true
                }
            }
            ciImage = CIImage(cgImage: cg)
        } else {
            return nil
        }

        guard !ciImage.extent.isEmpty else { return nil }

        let workingSpace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
        let ciContext = CIContext(options: workingSpace.map { [.workingColorSpace: $0] } ?? [:])

        var pngData: Data?
        if isHDR, let pqSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            pngData = ciContext.pngRepresentation(of: ciImage, format: .RGBA16, colorSpace: pqSpace)
        }
        if pngData == nil {
            let sdrSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            pngData = ciContext.pngRepresentation(of: ciImage, format: .RGBA8, colorSpace: sdrSpace)
            isHDR = false
        }

        guard let data = pngData else { return nil }
        return saveScreenshotData(data, isHDR: isHDR)
    }

    private nonisolated static func extractAndSaveWithFFmpeg(
        ffmpegPath: String,
        fileURL: URL,
        timestamp: Double,
        isHDR: Bool
    ) -> (url: URL, isHDR: Bool, folderName: String)? {
        let tmpFile = URL(fileURLWithPath: "/tmp/player_shot_\(UUID().uuidString.prefix(8)).png")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-v", "error",
            "-nostdin",
            "-y",
            "-ss", String(format: "%.3f", max(0, timestamp)),
            "-i", fileURL.path,
            "-frames:v", "1",
            tmpFile.path
        ]
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, let data = try? Data(contentsOf: tmpFile), !data.isEmpty else {
                return nil
            }
            return saveScreenshotData(data, isHDR: isHDR)
        } catch {
            return nil
        }
    }

    private nonisolated static func exifOrientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
        if abs(t.a) < 0.01 && abs(t.d) < 0.01 {
            if t.b > 0 && t.c < 0 { return .right }
            if t.b < 0 && t.c > 0 { return .left }
        } else if t.a < -0.5 && t.d < -0.5 {
            return .down
        }
        return .up
    }

    private nonisolated static let screenshotDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return df
    }()

    private nonisolated static func saveScreenshotData(_ data: Data, isHDR: Bool) -> (url: URL, isHDR: Bool, folderName: String)? {
        let fm = FileManager.default
        let baseName = "Player Screenshot \(screenshotDateFormatter.string(from: Date()))"

        let candidates: [(FileManager.SearchPathDirectory, String)] = [
            (.desktopDirectory, "Desktop"),
            (.picturesDirectory, "Pictures"),
            (.downloadsDirectory, "Downloads")
        ]

        for (searchDir, folderName) in candidates {
            guard let dir = fm.urls(for: searchDir, in: .userDomainMask).first else { continue }
            var destURL = dir.appendingPathComponent("\(baseName).png")
            var counter = 2
            while fm.fileExists(atPath: destURL.path) {
                destURL = dir.appendingPathComponent("\(baseName) (\(counter)).png")
                counter += 1
            }
            do {
                try data.write(to: destURL, options: .atomic)
                return (destURL, isHDR, folderName)
            } catch {
                NSLog("⚠️ Screenshot write failed for %@: %@", destURL.path, error.localizedDescription)
                continue
            }
        }
        return nil
    }

    // MARK: - A–B Loop

    /// Sets Point A for A–B looping at the specified time (defaults to current playback time).
    public func setABLoopStart(at time: Double? = nil) {
        let t = max(0, time ?? PlayerTimeState.shared.currentTime)
        abLoopStart = t
        if let end = abLoopEnd, end <= t + 0.2 {
            abLoopEnd = nil
        }
        showHUD(message: "A–B Loop: A set at \(formatLoopTime(t))", iconName: "repeat")
    }

    /// Sets Point B for A–B looping at the specified time (defaults to current playback time).
    public func setABLoopEnd(at time: Double? = nil) {
        let t = max(0, time ?? PlayerTimeState.shared.currentTime)
        guard let start = abLoopStart else {
            setABLoopStart(at: t)
            return
        }
        guard let range = PlaylistQueueLogic.validatedABLoopRange(a: start, b: t) else {
            showHUD(message: "Point B must be after Point A", iconName: "exclamationmark.triangle")
            return
        }
        abLoopStart = range.start
        abLoopEnd = range.end
        showHUD(
            message: "A–B Loop: \(formatLoopTime(range.start)) – \(formatLoopTime(range.end))",
            iconName: "repeat"
        )
        if PlayerTimeState.shared.currentTime >= range.end {
            seek(to: range.start)
        }
    }

    /// Cycles A–B loop state: Set A → Set B → Clear.
    public func cycleABLoop() {
        if abLoopStart == nil {
            setABLoopStart()
        } else if abLoopEnd == nil {
            setABLoopEnd()
        } else {
            clearABLoop()
        }
    }

    /// Clears the active A–B loop markers.
    public func clearABLoop() {
        guard abLoopStart != nil || abLoopEnd != nil else { return }
        abLoopStart = nil
        abLoopEnd = nil
        lastABLoopJumpAt = .distantPast
        showHUD(message: "A–B Loop: Off", iconName: "repeat")
    }

    private func enforceABLoopIfNeeded(at currentSeconds: Double) {
        guard isPlaying,
              !isSeeking,
              let a = abLoopStart,
              let b = abLoopEnd,
              b > a + 0.1,
              currentSeconds >= b else {
            return
        }
        let now = Date()
        guard now.timeIntervalSince(lastABLoopJumpAt) >= 0.35 else { return }
        lastABLoopJumpAt = now
        seek(to: a)
    }

    private func formatLoopTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    /// Updates available chapter markers for the active media.
    public func setChapters(_ newChapters: [MediaChapter]) {
        self.chapters = newChapters.sorted { $0.startTime < $1.startTime }
    }

    /// Returns the chapter currently containing the active playback timestamp.
    public var currentChapter: MediaChapter? {
        let t = PlayerTimeState.shared.currentTime
        return chapters.last { $0.startTime <= t + 0.5 }
    }

    /// Seeks directly to the start of the specified chapter.
    public func jumpToChapter(_ chapter: MediaChapter) {
        seek(to: chapter.startTime)
        showHUD(message: chapter.title, iconName: "list.bullet")
    }

    /// Jumps to the next chapter marker if available.
    public func nextChapter() {
        guard !chapters.isEmpty else { return }
        let t = PlayerTimeState.shared.currentTime
        if let next = chapters.first(where: { $0.startTime > t + 0.5 }) {
            jumpToChapter(next)
        }
    }

    /// Jumps to the previous chapter marker (or restarts the current chapter if > 3s into it).
    public func previousChapter() {
        guard !chapters.isEmpty else { return }
        let t = PlayerTimeState.shared.currentTime
        if let curIdx = chapters.lastIndex(where: { $0.startTime <= t + 0.5 }) {
            let cur = chapters[curIdx]
            if t - cur.startTime > 3.0 || curIdx == 0 {
                jumpToChapter(cur)
            } else {
                jumpToChapter(chapters[curIdx - 1])
            }
        } else if let first = chapters.first {
            jumpToChapter(first)
        }
    }

    /// Refreshes live resolution, FPS, codec, color space, and frame drop metrics from the active AVPlayerItem.
    public func refreshLiveMetrics() async {
        await LiveMetricsManager.shared.refresh(from: player.currentItem)
    }

    public func togglePictureInPicture() {
        activePlayerNSView?.togglePiP()
    }

    public func reset() {
        cleanupItemObservers()
        seekTimeoutTask?.cancel()
        streamSeekTask?.cancel()
        isSeeking = false
        seekTargetTime = nil
        streamTimeOffset = 0
        abLoopStart = nil
        abLoopEnd = nil
        lastABLoopJumpAt = .distantPast
        chapters.removeAll()
        LiveMetricsManager.shared.reset()
        if let pip = activePlayerNSView?.pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        player.volume = 0
        player.pause()
        activePlayerNSView?.playerLayer.player = nil
        player.replaceCurrentItem(with: nil)
        SubtitleManager.shared.reset()
        PlayerTimeState.shared.reset()
        isPlaying = false
        naturalVideoSize = nil
        NowPlayingManager.shared.clear()
    }

    /// Synchronously tears down playback, saves resume position, mutes audio, and dismantles AVPlayer on quit.
    public func shutdownOnQuit() {
        saveCurrentPosition()
        cleanupItemObservers()
        seekTimeoutTask?.cancel()
        streamSeekTask?.cancel()
        isSeeking = false
        if let pip = activePlayerNSView?.pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        player.volume = 0
        player.isMuted = true
        player.pause()
        activePlayerNSView?.playerLayer.player = nil
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        naturalVideoSize = nil
        NowPlayingManager.shared.clear()
        SubtitleManager.shared.reset()
        PlayerTimeState.shared.reset()
    }

    // MARK: - Internal Observers

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let sec = CMTimeGetSeconds(time)
                guard sec.isFinite && !sec.isNaN else { return }

                let effectiveTime = self.streamTimeOffset + sec

                // If user is actively seeking or awaiting stream repositioning:
                if self.isSeeking, let target = self.seekTargetTime {
                    if abs(effectiveTime - target) <= 2.0 {
                        self.isSeeking = false
                        self.seekTargetTime = nil
                        self.seekTimeoutTask?.cancel()
                    } else {
                        // Hold intended seek target so the scrubber does not snap back while buffering
                        return
                    }
                }

                PlayerTimeState.shared.currentTime = effectiveTime
                SubtitleManager.shared.updateTime(effectiveTime)
                NowPlayingManager.shared.periodicSync(currentTime: effectiveTime, duration: PlayerTimeState.shared.duration)
                self.enforceABLoopIfNeeded(at: effectiveTime)

                // Throttle saving playback position every 2.5 seconds
                if abs(effectiveTime - self.lastSavedResumeTime) >= 2.5,
                   let src = MediaCoordinator.shared.currentSource {
                    self.lastSavedResumeTime = effectiveTime
                    PlaybackResumeManager.shared.savePosition(
                        effectiveTime,
                        duration: PlayerTimeState.shared.duration,
                        for: src
                    )
                }
            }
        }
    }

    private func setupItemObservers(for item: AVPlayerItem, autoResumePlayback: Bool = false) {
        let output = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
        output.suppressesPlayerRendering = true
        output.setDelegate(legibleDelegateBridge, queue: .main)
        item.add(output)
        self.legibleOutput = output

        let vOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf
        ])
        vOutput.suppressesPlayerRendering = false
        item.add(vOutput)
        self.videoOutput = vOutput

        itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                switch observedItem.status {
                case .readyToPlay:
                    let d = CMTimeGetSeconds(observedItem.duration)
                    if d.isFinite && !d.isNaN && d > 2.0 && d > PlayerTimeState.shared.duration {
                        PlayerTimeState.shared.duration = d
                        NowPlayingManager.shared.updateNowPlayingInfo()
                    }
                    self.isBuffering = false
                    self.syncNativeSubtitleSelection(for: SubtitleManager.shared.selectedTrack)
                    self.syncNativeAudioSelection(for: AudioManager.shared.selectedTrack)

                    // Auto-discover native audio tracks if not already detected by FFprobe
                    Task { @MainActor in
                        if AudioManager.shared.availableTracks.isEmpty,
                           let group = try? await observedItem.asset.loadMediaSelectionGroup(for: .audible) {
                            let tracks = group.options.enumerated().map { (idx, opt) -> AudioTrack in
                                let lang = opt.extendedLanguageTag ?? opt.locale?.language.languageCode?.identifier
                                return AudioTrack(
                                    id: "native_audio_\(idx)",
                                    streamIndex: idx,
                                    name: opt.displayName,
                                    languageCode: lang,
                                    isDefault: opt == group.defaultOption
                                )
                            }
                            if !tracks.isEmpty {
                                AudioManager.shared.setAvailableTracks(tracks)
                            }
                        }

                        // Auto-discover native subtitle tracks (such as HLS closed captions/subtitles) if not already detected
                        if SubtitleManager.shared.availableTracks.isEmpty,
                           let group = try? await observedItem.asset.loadMediaSelectionGroup(for: .legible) {
                            let tracks = group.options.enumerated().map { (idx, opt) -> SubtitleTrack in
                                let lang = opt.extendedLanguageTag ?? opt.locale?.language.languageCode?.identifier
                                return SubtitleTrack(
                                    id: "native_sub_\(idx)",
                                    name: opt.displayName,
                                    languageCode: lang,
                                    isAutoGenerated: false
                                )
                            }
                            if !tracks.isEmpty {
                                SubtitleManager.shared.setAvailableTracks(tracks)
                                if let initial = tracks.first(where: { ($0.languageCode == "en" || $0.languageCode == "eng") }) ?? tracks.first {
                                    SubtitleManager.shared.selectTrack(initial)
                                }
                            }
                        }

                        // Auto-discover native AVAsset chapter markers if not already populated by FFprobe
                        if self.chapters.isEmpty,
                           let locales = try? await observedItem.asset.load(.availableChapterLocales),
                           !locales.isEmpty {
                            let groups = (try? await observedItem.asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)) ?? []
                            var nativeChapters: [MediaChapter] = []
                            for (idx, group) in groups.enumerated() {
                                let start = CMTimeGetSeconds(group.timeRange.start)
                                let dur = CMTimeGetSeconds(group.timeRange.duration)
                                guard start.isFinite && !start.isNaN else { continue }
                                let titleItem = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first
                                let loadedTitle = try? await titleItem?.load(.stringValue)
                                let title = loadedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                                nativeChapters.append(MediaChapter(
                                    id: idx,
                                    title: (title?.isEmpty == false) ? title! : "Chapter \(idx + 1)",
                                    startTime: start,
                                    endTime: start + (dur.isFinite ? dur : 0)
                                ))
                            }
                            if !nativeChapters.isEmpty && self.chapters.isEmpty {
                                self.setChapters(nativeChapters)
                            }
                        }

                        await self.refreshLiveMetrics()
                    }

                    // Perform initial seek or auto-resume
                    if let initTime = self.pendingInitialSeekTime, initTime > 0 {
                        self.pendingInitialSeekTime = nil
                        self.seek(to: initTime)
                    } else if let resumeSec = self.pendingResumeTime, resumeSec > 4.0 {
                        self.pendingResumeTime = nil
                        self.seek(to: resumeSec)
                        self.showResumeToast(time: resumeSec)
                    }

                    if self.isPlaying || autoResumePlayback {
                        self.isPlaying = true
                        self.player.play()
                        self.player.rate = self.playbackRate
                    }
                case .failed:
                    self.isPlaying = false
                    let errDesc = observedItem.error?.localizedDescription ?? "Unknown AVPlayerItem error"
                    print("[AVPlayerItem] Failed error: \(errDesc)")
                    MediaCoordinator.shared.log("❌ AVPlayer item failed: \(errDesc)", level: .error)
                    MediaCoordinator.shared.handlePlaybackFailure(error: errDesc)
                default:
                    break
                }
            }
        }

        itemDurationObserver = item.observe(\.duration, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard self != nil else { return }
                let d = CMTimeGetSeconds(observedItem.duration)
                if d.isFinite && !d.isNaN && d > 2.0 && d > PlayerTimeState.shared.duration {
                    PlayerTimeState.shared.duration = d
                }
            }
        }

        itemPresentationSizeObserver = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let size = observedItem.presentationSize
                if size.width > 0 && size.height > 0 {
                    let isFirst = (self.naturalVideoSize == nil)
                    self.naturalVideoSize = size
                    if !MediaCoordinator.shared.isAudioMode && isFirst {
                        WindowManager.shared.transitionToMedia(isAudio: false, videoSize: size)
                    }
                }
            }
        }

        itemLoadedRangesObserver = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let range = observedItem.loadedTimeRanges.first?.timeRangeValue {
                    let start = CMTimeGetSeconds(range.start)
                    let dur = CMTimeGetSeconds(range.duration)
                    if start.isFinite && dur.isFinite && !start.isNaN && !dur.isNaN {
                        PlayerTimeState.shared.loadedDuration = max(PlayerTimeState.shared.loadedDuration, self.streamTimeOffset + start + dur)
                    }
                }
            }
        }

        itemBufferObserver = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                self?.isBuffering = observedItem.isPlaybackBufferEmpty
            }
        }

        itemKeepUpObserver = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if observedItem.isPlaybackLikelyToKeepUp {
                    self.isBuffering = false
                    if self.isPlaying && self.player.rate == 0 {
                        self.player.playImmediately(atRate: self.playbackRate)
                    }
                }
            }
        }

        itemStallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.isBuffering = true
                self.player.playImmediately(atRate: self.playbackRate)
            }
        }

        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let loopStart = self.abLoopStart, self.abLoopEnd != nil {
                    self.isPlaying = true
                    self.seek(to: loopStart)
                } else if self.isLoopEnabled {
                    if self.streamTimeOffset > 0 {
                        self.isPlaying = true
                        self.seek(to: 0)
                    } else {
                        self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
                            Task { @MainActor [weak self] in
                                guard let self = self, completed else { return }
                                PlayerTimeState.shared.currentTime = 0
                                SubtitleManager.shared.updateTime(0)
                                self.player.play()
                                self.player.rate = self.playbackRate
                                self.isPlaying = true
                            }
                        }
                    }
                } else if PlaylistManager.shared.handlePlaybackEnded() {
                    // Continuous playback advanced to next queue item
                } else {
                    self.isPlaying = false
                }
            }
        }
    }

    private func cleanupItemObservers() {
        if let obs = itemEndObserver {
            NotificationCenter.default.removeObserver(obs)
            itemEndObserver = nil
        }
        if let output = legibleOutput, let currentItem = player.currentItem {
            currentItem.remove(output)
        }
        legibleOutput = nil
        if let vOutput = videoOutput, let currentItem = player.currentItem {
            currentItem.remove(vOutput)
        }
        videoOutput = nil
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        itemDurationObserver?.invalidate()
        itemDurationObserver = nil
        itemPresentationSizeObserver?.invalidate()
        itemPresentationSizeObserver = nil
        itemLoadedRangesObserver?.invalidate()
        itemLoadedRangesObserver = nil
        itemBufferObserver?.invalidate()
        itemBufferObserver = nil
        itemKeepUpObserver?.invalidate()
        itemKeepUpObserver = nil
        if let stall = itemStallObserver {
            NotificationCenter.default.removeObserver(stall)
            itemStallObserver = nil
        }
    }

    /// Synchronizes AVPlayerItem's native legible media selection group with SubtitleManager's selected track.
    public func syncNativeSubtitleSelection(for track: SubtitleTrack?) {
        guard let item = player.currentItem else { return }
        Task { @MainActor in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            guard let track = track else {
                item.select(nil, in: group)
                SubtitleManager.shared.updateNativeLegibleText(nil)
                return
            }

            let options = group.options
            guard !options.isEmpty else { return }

            if let lang = track.languageCode?.lowercased() {
                if let matched = options.first(where: {
                    let optLang = $0.extendedLanguageTag?.lowercased() ?? $0.locale?.language.languageCode?.identifier.lowercased() ?? ""
                    return optLang == lang || optLang.hasPrefix(lang) || lang.hasPrefix(optLang)
                }) {
                    item.select(matched, in: group)
                    return
                }
            }

            if let matchedByName = options.first(where: {
                $0.displayName.localizedCaseInsensitiveContains(track.name) ||
                track.name.localizedCaseInsensitiveContains($0.displayName)
            }) {
                item.select(matchedByName, in: group)
                return
            }

            if let def = group.defaultOption ?? options.first {
                item.select(def, in: group)
            }
        }
    }

    /// Synchronizes AVPlayerItem's native audible media selection group with AudioManager's selected track.
    public func syncNativeAudioSelection(for track: AudioTrack?) {
        guard let item = player.currentItem else { return }
        Task { @MainActor in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible) else { return }
            let options = group.options
            guard !options.isEmpty else { return }

            if let track = track {
                if let lang = track.languageCode?.lowercased() {
                    if let matched = options.first(where: {
                        let optLang = $0.extendedLanguageTag?.lowercased() ?? $0.locale?.language.languageCode?.identifier.lowercased() ?? ""
                        return optLang == lang || optLang.hasPrefix(lang) || lang.hasPrefix(optLang)
                    }) {
                        item.select(matched, in: group)
                        return
                    }
                }
                if let matchedByName = options.first(where: {
                    $0.displayName.localizedCaseInsensitiveContains(track.name) ||
                    track.name.localizedCaseInsensitiveContains($0.displayName)
                }) {
                    item.select(matchedByName, in: group)
                    return
                }
            }

            if let def = group.defaultOption ?? options.first {
                item.select(def, in: group)
            }
        }
    }

    /// Shows a transient macOS notification toast indicating auto-resume from a saved position.
    public func showResumeToast(time: Double) {
        let formatted = formatSeconds(time)
        resumeNotificationText = "Resumed from \(formatted)"

        resumeToastTask?.cancel()
        resumeToastTask = Task {
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.25)) {
                    self.resumeNotificationText = nil
                }
            }
        }
    }

    /// Re-starts playback from the very beginning and clears the saved position.
    public func restartFromBeginning() {
        resumeToastTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            resumeNotificationText = nil
        }
        if let src = MediaCoordinator.shared.currentSource {
            PlaybackResumeManager.shared.clearPosition(for: src)
        }
        seek(to: 0)
    }

    // MARK: - Formatted Strings

    public var formattedCurrentTime: String {
        formatSeconds(currentTime)
    }

    public var formattedDuration: String {
        formatSeconds(duration)
    }

    public var formattedRemainingTime: String {
        let rem = max(0, duration - currentTime)
        return "-\(formatSeconds(rem))"
    }
}

internal func formatSeconds(_ seconds: Double) -> String {
    guard seconds.isFinite && !seconds.isNaN && seconds >= 0 else { return "00:00" }
    let total = Int(seconds)
    let s = total % 60
    let m = (total % 3600) / 60
    let h = total / 3600
    if h > 0 {
        return String(format: "%02d:%02d:%02d", h, m, s)
    } else {
        return String(format: "%02d:%02d", m, s)
    }
}

/// Delegate bridge receiving real-time legible subtitle cues directly from AVPlayerItem.
private final class LegibleOutputBridge: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    private let onText: (String?) -> Void

    init(onText: @escaping (String?) -> Void) {
        self.onText = onText
    }

    func legibleOutput(
        _ output: AVPlayerItemLegibleOutput,
        didOutputAttributedStrings strings: [NSAttributedString],
        nativeSampleBuffers nativeSamples: [Any],
        forItemTime itemTime: CMTime
    ) {
        let combined = strings.map { $0.string }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        onText(combined.isEmpty ? nil : combined)
    }

    func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
        onText(nil)
    }
}

private struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
