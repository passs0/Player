import Foundation
import AVFoundation
import Combine
import MediaToolbox
import ScreenCaptureKit
import Speech
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// On-device Live Captions & Real-Time Neural Translation powered by Apple Speech & Translation frameworks.
/// Uses in-process `MTAudioProcessingTap` for local/direct media (no Screen Recording permission needed)
/// and falls back to `ScreenCaptureKit` for remote HLS streams.
@MainActor
public final class LiveCaptionManager: NSObject, ObservableObject {
    public static let shared = LiveCaptionManager()

    private static let sourceLangKey = "Player_LiveCaptionSourceLanguage"
    private static let targetLangKey = "Player_LiveCaptionTargetLanguage"

    public struct LanguageOption: Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
    }

    public static let sourceLanguages: [LanguageOption] = [
        LanguageOption(id: "en-US", name: "English"),
        LanguageOption(id: "ja-JP", name: "Japanese"),
        LanguageOption(id: "zh-CN", name: "Chinese (Mandarin)"),
        LanguageOption(id: "zh-TW", name: "Chinese (Traditional)"),
        LanguageOption(id: "ko-KR", name: "Korean"),
        LanguageOption(id: "es-ES", name: "Spanish"),
        LanguageOption(id: "fr-FR", name: "French"),
        LanguageOption(id: "de-DE", name: "German")
    ]

    public static let targetLanguages: [LanguageOption] = [
        LanguageOption(id: "", name: "Off (Original Language)"),
        LanguageOption(id: "en", name: "English"),
        LanguageOption(id: "zh-Hans", name: "Chinese (Simplified)"),
        LanguageOption(id: "zh-Hant", name: "Chinese (Traditional)"),
        LanguageOption(id: "ja", name: "Japanese"),
        LanguageOption(id: "ko", name: "Korean"),
        LanguageOption(id: "es", name: "Spanish"),
        LanguageOption(id: "fr", name: "French"),
        LanguageOption(id: "de", name: "German")
    ]

    @Published public private(set) var isEnabled: Bool = false
    @Published public var sourceLanguage: String {
        didSet {
            UserDefaults.standard.set(sourceLanguage, forKey: Self.sourceLangKey)
            if isEnabled {
                restartRecognition()
            }
        }
    }
    @Published public var targetLanguage: String {
        didSet {
            UserDefaults.standard.set(targetLanguage, forKey: Self.targetLangKey)
            lastTranslationInput = ""
            if isEnabled && !lastRecognizedSegment.isEmpty {
                scheduleTranslation(for: lastRecognizedSegment)
            }
        }
    }

    private var stream: SCStream?
    private weak var tappedItem: AVPlayerItem?
    private let audioQueue = DispatchQueue(label: "player.livecaptions.audio", qos: .userInitiated)
    private let requestLock = NSLock()
    private nonisolated(unsafe) var activeRequestForAudioQueue: SFSpeechAudioBufferRecognitionRequest?
    private nonisolated(unsafe) var audioConverter: AVAudioConverter?
    private nonisolated(unsafe) var converterInputFormat: AVAudioFormat?

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var rolloverTimer: Task<Void, Never>?
    private var translationTask: Task<Void, Never>?
    private var clearTimer: Task<Void, Never>?
    private var lastRecognizedSegment: String = ""
    private var lastTranslationInput: String = ""

    private override init() {
        self.sourceLanguage = UserDefaults.standard.string(forKey: Self.sourceLangKey) ?? "en-US"
        self.targetLanguage = UserDefaults.standard.string(forKey: Self.targetLangKey) ?? ""
        super.init()
    }

    public func toggle() {
        if isEnabled {
            stop()
            PlayerController.shared.showHUD(message: "Live Captions: Off", iconName: "captions.bubble")
        } else {
            Task { await start() }
        }
    }

    public func start() async {
        guard !isEnabled else { return }

        let authStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        guard authStatus == .authorized else {
            MediaCoordinator.shared.log("⚠️ Speech Recognition permission denied (status \(authStatus.rawValue)).", level: .warning)
            PlayerController.shared.showHUD(
                message: "Allow Speech Recognition in System Settings",
                iconName: "exclamationmark.triangle"
            )
            return
        }

        // Clear any active subtitle track so Live Captions take over the embedded subtitle overlay
        if SubtitleManager.shared.selectedTrack != nil {
            SubtitleManager.shared.selectTrack(nil)
        }

        self.isEnabled = true
        startRecognitionSession()

        // Prefer in-process MTAudioProcessingTap for local/direct files (zero Screen Recording permission needed)
        if let item = PlayerController.shared.player.currentItem,
           await attachAudioTap(to: item) {
            SubtitleManager.shared.updateLiveCaptionText("Listening…")
            scheduleClearTimer()
            let langName = Self.sourceLanguages.first(where: { $0.id == sourceLanguage })?.name ?? sourceLanguage
            PlayerController.shared.showHUD(message: "Live Captions: \(langName)", iconName: "waveform.and.mic")
            return
        }

        // Fallback to ScreenCaptureKit for remote HLS streams (e.g. YouTube)
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first else {
                stop()
                PlayerController.shared.showHUD(message: "No Display Available", iconName: "exclamationmark.triangle")
                return
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = false
            config.sampleRate = 16000
            config.channelCount = 1
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

            let scStream = SCStream(filter: filter, configuration: config, delegate: self)
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            try await scStream.startCapture()

            self.stream = scStream
            SubtitleManager.shared.updateLiveCaptionText("Listening…")
            scheduleClearTimer()

            let langName = Self.sourceLanguages.first(where: { $0.id == sourceLanguage })?.name ?? sourceLanguage
            PlayerController.shared.showHUD(message: "Live Captions: \(langName)", iconName: "waveform.and.mic")
        } catch {
            MediaCoordinator.shared.log("❌ Live Captions capture error: \(error.localizedDescription)", level: .error)
            stop()
            PlayerController.shared.showHUD(
                message: "Allow Screen & Audio Recording in System Settings",
                iconName: "exclamationmark.triangle"
            )
        }
    }

    public func stop() {
        rolloverTimer?.cancel()
        rolloverTimer = nil
        translationTask?.cancel()
        translationTask = nil
        clearTimer?.cancel()
        clearTimer = nil

        requestLock.lock()
        activeRequestForAudioQueue = nil
        audioConverter = nil
        converterInputFormat = nil
        requestLock.unlock()

        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        if let item = tappedItem {
            item.audioMix = nil
            tappedItem = nil
        }

        if let scStream = stream {
            stream = nil
            Task.detached {
                try? await scStream.stopCapture()
            }
        }

        isEnabled = false
        lastRecognizedSegment = ""
        lastTranslationInput = ""
        SubtitleManager.shared.updateLiveCaptionText(nil)
    }

    // MARK: - In-Process MTAudioProcessingTap

    private func attachAudioTap(to item: AVPlayerItem) async -> Bool {
        // Remote HLS playlists (.m3u8) cannot be tapped via AVAssetTrack audioMix
        if let urlAsset = item.asset as? AVURLAsset, urlAsset.url.pathExtension.lowercased() == "m3u8" {
            return false
        }
        guard let audioTrack = try? await item.asset.loadTracks(withMediaType: .audio).first else {
            return false
        }

        let contextBox = Unmanaged.passRetained(TapContext(manager: self)).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: contextBox,
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<TapContext>.fromOpaque(storage).release()
            },
            prepare: { tap, _, processingFormat in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<TapContext>.fromOpaque(storage).takeUnretainedValue()
                ctx.audioFormat = AVAudioFormat(streamDescription: processingFormat)
            },
            unprepare: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<TapContext>.fromOpaque(storage).takeUnretainedValue()
                ctx.audioFormat = nil
            },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                var framesOut: CMItemCount = 0
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap,
                    numberFrames,
                    bufferListInOut,
                    flagsOut,
                    nil,
                    &framesOut
                )
                numberFramesOut.pointee = framesOut
                guard status == noErr, framesOut > 0 else { return }

                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<TapContext>.fromOpaque(storage).takeUnretainedValue()
                guard let fmt = ctx.audioFormat,
                      let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(framesOut)) else {
                    return
                }
                pcm.frameLength = AVAudioFrameCount(framesOut)
                let srcList = UnsafeMutableAudioBufferListPointer(bufferListInOut)
                let dstList = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
                let count = min(srcList.count, dstList.count)
                for i in 0..<count {
                    if let srcData = srcList[i].mData, let dstData = dstList[i].mData {
                        let byteCount = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
                        memcpy(dstData, srcData, byteCount)
                    }
                }
                ctx.manager?.enqueueAudioBuffer(pcm)
            }
        )

        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap
        )
        guard status == noErr, let createdTap = tap else {
            Unmanaged<TapContext>.fromOpaque(contextBox).release()
            return false
        }

        let inputParams = AVMutableAudioMixInputParameters(track: audioTrack)
        inputParams.audioTapProcessor = createdTap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [inputParams]
        item.audioMix = mix
        self.tappedItem = item
        return true
    }

    private nonisolated func enqueueAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        audioQueue.async { [weak self] in
            self?.forwardBufferToRecognizer(buffer)
        }
    }

    private nonisolated func forwardBufferToRecognizer(_ buffer: AVAudioPCMBuffer) {
        requestLock.lock()
        let req = activeRequestForAudioQueue
        requestLock.unlock()
        guard let req else { return }

        let targetFormat = req.nativeAudioFormat
        if buffer.format == targetFormat {
            req.append(buffer)
            return
        }

        if converterInputFormat != buffer.format || audioConverter == nil {
            converterInputFormat = buffer.format
            audioConverter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let converter = audioConverter else {
            req.append(buffer)
            return
        }

        let ratio = targetFormat.sampleRate / max(1.0, buffer.format.sampleRate)
        let outFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
            return
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status != .error, error == nil, outBuffer.frameLength > 0 {
            req.append(outBuffer)
        }
    }

    // MARK: - Apple Speech Recognition

    private func restartRecognition() {
        requestLock.lock()
        activeRequestForAudioQueue = nil
        requestLock.unlock()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        rolloverTimer?.cancel()
        startRecognitionSession()
    }

    private func startRecognitionSession() {
        guard isEnabled else { return }

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: sourceLanguage))
        guard let recognizer, recognizer.isAvailable else {
            MediaCoordinator.shared.log("⚠️ Speech recognizer unavailable for \(sourceLanguage).", level: .warning)
            SubtitleManager.shared.updateLiveCaptionText(nil)
            return
        }
        self.speechRecognizer = recognizer

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = request
        requestLock.lock()
        activeRequestForAudioQueue = request
        requestLock.unlock()

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                if let result {
                    let displayLine = Self.compactCaptionTail(from: result.bestTranscription.formattedString)
                    if !displayLine.isEmpty {
                        self.lastRecognizedSegment = displayLine
                        self.scheduleClearTimer()
                        if self.shouldTranslate {
                            self.scheduleTranslation(for: displayLine)
                        } else {
                            SubtitleManager.shared.updateLiveCaptionText(displayLine)
                        }
                    }
                    if result.isFinal {
                        self.restartRecognition()
                    }
                } else if let error {
                    MediaCoordinator.shared.log("ℹ️ Speech recognition rollover: \(error.localizedDescription)", level: .info)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if self.isEnabled {
                        self.restartRecognition()
                    }
                }
            }
        }

        // Proactively roll over every 45s before Apple's 60s single-request limit
        rolloverTimer?.cancel()
        rolloverTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard let self, !Task.isCancelled, self.isEnabled else { return }
            self.restartRecognition()
        }
    }

    private var shouldTranslate: Bool {
        guard !targetLanguage.isEmpty else { return false }
        let srcPrefix = sourceLanguage.split(separator: "-").first.map(String.init)?.lowercased() ?? sourceLanguage.lowercased()
        let tgtPrefix = targetLanguage.split(separator: "-").first.map(String.init)?.lowercased() ?? targetLanguage.lowercased()
        return srcPrefix != tgtPrefix || (srcPrefix == "zh" && sourceLanguage != targetLanguage)
    }

    private func scheduleTranslation(for text: String) {
        guard text != lastTranslationInput else { return }
        lastTranslationInput = text
        translationTask?.cancel()

        #if canImport(Translation)
        if #available(macOS 26.0, *) {
            let sourceID = sourceLanguage
            let targetID = targetLanguage
            translationTask = Task { @MainActor [weak self] in
                // Small debounce so rapid partial words coalesce cleanly
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard let self, !Task.isCancelled, self.isEnabled else { return }

                let srcLang = Locale.Language(identifier: sourceID)
                let tgtLang = Locale.Language(identifier: targetID)
                let availability = LanguageAvailability()
                let status = await availability.status(from: srcLang, to: tgtLang)

                guard status == .installed else {
                    SubtitleManager.shared.updateLiveCaptionText(text)
                    return
                }

                do {
                    let session = TranslationSession(installedSource: srcLang, target: tgtLang)
                    let response = try await session.translate(text)
                    guard !Task.isCancelled, self.isEnabled else { return }
                    SubtitleManager.shared.updateLiveCaptionText(response.targetText)
                } catch {
                    SubtitleManager.shared.updateLiveCaptionText(text)
                }
            }
            return
        }
        #endif
        SubtitleManager.shared.updateLiveCaptionText(text)
    }

    private func scheduleClearTimer() {
        clearTimer?.cancel()
        clearTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard let self, !Task.isCancelled, self.isEnabled else { return }
            SubtitleManager.shared.updateLiveCaptionText(nil)
        }
    }

    /// Keeps only the latest ~16 words / 2 readable lines so live captions look like native TV/cinema subtitles.
    private static func compactCaptionTail(from fullText: String) -> String {
        let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let sentences = trimmed.components(separatedBy: CharacterSet(charactersIn: ".!?。！？"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let candidate = sentences.last ?? trimmed

        let words = candidate.split(separator: " ")
        if words.count > 16 {
            return words.suffix(16).joined(separator: " ")
        }
        if candidate.count > 90 && words.count <= 1 {
            return String(candidate.suffix(45))
        }
        return candidate
    }
}

private final class TapContext: @unchecked Sendable {
    weak var manager: LiveCaptionManager?
    var audioFormat: AVAudioFormat?
    init(manager: LiveCaptionManager) {
        self.manager = manager
    }
}

// MARK: - SCStreamOutput & SCStreamDelegate (HLS Fallback)

extension LiveCaptionManager: SCStreamOutput, SCStreamDelegate {
    nonisolated public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        guard let pcmBuffer = Self.makePCMBuffer(from: sampleBuffer) else { return }
        forwardBufferToRecognizer(pcmBuffer)
    }

    nonisolated public func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }

    private nonisolated static func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let audioFormat = AVAudioFormat(streamDescription: asbd) else {
            return nil
        }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0, let pcmBuffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: frameCount) else {
            return nil
        }
        pcmBuffer.frameLength = frameCount

        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: pcmBuffer.mutableAudioBufferList
        )
        return status == noErr ? pcmBuffer : nil
    }
}
