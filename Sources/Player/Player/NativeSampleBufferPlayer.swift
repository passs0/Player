import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Cleanroom native playback engine for local Matroska / WebM files parsed by `MatroskaReader`.
/// Feeds compressed video straight into `AVSampleBufferDisplayLayer` (hardware-decoded via `VideoToolbox`)
/// synchronized against an `AVSampleBufferAudioRenderer` on a shared `AVSampleBufferRenderSynchronizer`.
/// Falls back cleanly when a container uses codecs macOS cannot decode natively.
public final class NativeSampleBufferPlayer: @unchecked Sendable {
    public let reader: MatroskaReader
    public let videoIndex: MediaIndex
    public let displayLayer: AVSampleBufferDisplayLayer
    private let audioRenderer: AVSampleBufferAudioRenderer
    private let synchronizer: AVSampleBufferRenderSynchronizer

    private let feedQueue = DispatchQueue(label: "player.native.feed", qos: .userInteractive)
    private var videoCursor: Int = 0
    private var audioCursor: Int = 0
    private var audioTrackNumber: Int?
    private var audioPackets: [MatroskaReader.Packet] = []
    private var audioFormat: CMAudioFormatDescription?
    private var audioIsPCM = false
    private var audioCodecDelay: Double = 0

    private var desiredRate: Float = 1.0
    private var isStopped = false
    private var periodicObserver: Any?

    public var onTimeUpdate: (@MainActor (Double) -> Void)?
    public var onEnd: (@MainActor () -> Void)?

    public var isPlaying: Bool {
        synchronizer.rate != 0
    }

    public var duration: Double {
        videoIndex.duration
    }

    public var currentSeconds: Double {
        let sec = CMTimeGetSeconds(synchronizer.currentTime())
        guard sec.isFinite && !sec.isNaN else { return 0 }
        return max(0, min(duration, sec))
    }

    public var volume: Float {
        get { audioRenderer.volume }
        set { audioRenderer.volume = max(0, min(1, newValue)) }
    }

    public var isMuted: Bool {
        get { audioRenderer.isMuted }
        set { audioRenderer.isMuted = newValue }
    }

    public var videoSize: CGSize {
        let dims = CMVideoFormatDescriptionGetDimensions(videoIndex.formatDescription)
        return CGSize(width: max(0, Int(dims.width)), height: max(0, Int(dims.height)))
    }

    /// Initializes the native MKV/WebM playback pipeline. Returns `nil` if the video or primary
    /// audio codec cannot be decoded natively by macOS.
    public init?(reader: MatroskaReader, displayLayer: AVSampleBufferDisplayLayer) {
        guard let vIndex = reader.makeVideoMediaIndex(),
              ScrubEngine.canDecode(vIndex) else {
            return nil
        }

        // Verify primary audio track (if any) has a native macOS format description.
        var chosenAudioTrack: Int?
        var chosenAudioPackets: [MatroskaReader.Packet] = []
        var chosenAudioFormat: CMAudioFormatDescription?
        var chosenIsPCM = false
        var chosenDelay = 0.0

        if let audio = reader.primaryAudioTrack {
            guard let audioInfo = reader.makeAudioFormatDescription(for: audio) else {
                return nil
            }
            chosenAudioTrack = audio.number
            chosenAudioPackets = reader.packetsByTrack[audio.number] ?? []
            chosenAudioFormat = audioInfo.format
            chosenIsPCM = audioInfo.isPCM
            chosenDelay = audioInfo.codecDelaySeconds
        }

        self.reader = reader
        self.videoIndex = vIndex
        self.displayLayer = displayLayer
        self.audioRenderer = AVSampleBufferAudioRenderer()
        self.synchronizer = AVSampleBufferRenderSynchronizer()

        self.audioTrackNumber = chosenAudioTrack
        self.audioPackets = chosenAudioPackets
        self.audioFormat = chosenAudioFormat
        self.audioIsPCM = chosenIsPCM
        self.audioCodecDelay = chosenDelay

        synchronizer.addRenderer(displayLayer)
        if chosenAudioFormat != nil {
            synchronizer.addRenderer(audioRenderer)
        }

        startFeeding()
        installTimeObserver()
    }

    deinit {
        teardown()
    }

    private func installTimeObserver() {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        periodicObserver = synchronizer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self, !self.isStopped else { return }
            let sec = CMTimeGetSeconds(time)
            guard sec.isFinite && !sec.isNaN else { return }
            let clamped = max(0, min(self.duration, sec))
            Task { @MainActor [weak self] in
                self?.onTimeUpdate?(clamped)
            }
            if self.isPlaying && self.duration > 0 && sec >= self.duration - 0.08 {
                self.pause()
                Task { @MainActor [weak self] in
                    self?.onEnd?()
                }
            }
        }
    }

    private func startFeeding() {
        displayLayer.requestMediaDataWhenReady(on: feedQueue) { [weak self] in
            self?.pumpVideo()
        }
        if audioFormat != nil {
            audioRenderer.requestMediaDataWhenReady(on: feedQueue) { [weak self] in
                self?.pumpAudio()
            }
        }
    }

    private func pumpVideo() {
        guard !isStopped else { return }
        while displayLayer.isReadyForMoreMediaData && videoCursor < videoIndex.samples.count {
            let idx = videoCursor
            videoCursor += 1
            guard let sb = videoIndex.sampleBuffer(for: idx) else { continue }
            displayLayer.enqueue(sb)
        }
    }

    private func pumpAudio() {
        guard !isStopped, let audioFormat else { return }
        while audioRenderer.isReadyForMoreMediaData && audioCursor < audioPackets.count {
            let pkt = audioPackets[audioCursor]
            audioCursor += 1
            guard let sb = reader.makeAudioSampleBuffer(
                packet: pkt,
                formatDescription: audioFormat,
                isPCM: audioIsPCM
            ) else { continue }
            audioRenderer.enqueue(sb)
        }
    }

    public func play(rate: Float? = nil) {
        if let rate { desiredRate = max(0.1, rate) }
        if duration > 0 && currentSeconds >= duration - 0.1 {
            seek(to: 0)
        }
        synchronizer.setRate(desiredRate, time: synchronizer.currentTime())
    }

    public func pause() {
        synchronizer.setRate(0, time: synchronizer.currentTime())
    }

    public func setRate(_ rate: Float) {
        desiredRate = max(0.1, rate)
        if isPlaying {
            synchronizer.setRate(desiredRate, time: synchronizer.currentTime())
        }
    }

    public func seek(to seconds: Double) {
        let clamped = max(0, min(duration, seconds))
        let targetFrame = videoIndex.frameIndex(at: clamped)
        let startKeyframe = videoIndex.gopStart(for: targetFrame)
        let targetPTS = CMTime(value: videoIndex.samples[targetFrame].pts, timescale: videoIndex.timescale)

        let wasPlaying = isPlaying
        let rateToRestore = desiredRate
        synchronizer.setRate(0, time: targetPTS)

        feedQueue.sync {
            displayLayer.flush()
            audioRenderer.flush()
            videoCursor = startKeyframe

            let tScale = Double(reader.timecodeScaleNS) / 1e9
            let audioTargetSec = max(0, clamped - audioCodecDelay)
            audioCursor = audioPackets.firstIndex { Double($0.pts) * tScale >= audioTargetSec } ?? audioPackets.count
        }

        // Prime initial frames so the display layer shows immediately while paused or resuming.
        feedQueue.async { [weak self] in
            self?.pumpVideo()
            self?.pumpAudio()
        }

        if wasPlaying {
            synchronizer.setRate(rateToRestore, time: targetPTS)
        }
    }

    public func teardown() {
        guard !isStopped else { return }
        isStopped = true
        if let obs = periodicObserver {
            synchronizer.removeTimeObserver(obs)
            periodicObserver = nil
        }
        displayLayer.stopRequestingMediaData()
        audioRenderer.stopRequestingMediaData()
        synchronizer.setRate(0, time: synchronizer.currentTime())
        displayLayer.flushAndRemoveImage()
        audioRenderer.flush()
        synchronizer.removeRenderer(displayLayer, at: .invalid, completionHandler: nil)
        if audioFormat != nil {
            synchronizer.removeRenderer(audioRenderer, at: .invalid, completionHandler: nil)
        }
    }
}
