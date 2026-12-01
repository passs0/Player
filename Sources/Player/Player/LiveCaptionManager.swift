import Foundation
import AVFoundation
import Combine
import ScreenCaptureKit
import Speech
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// On-device Live Captions & Real-Time Neural Translation powered by Apple Speech & Translation frameworks.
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
    private let audioQueue = DispatchQueue(label: "player.livecaptions.audio", qos: .userInitiated)
    private let requestLock = NSLock()
    private nonisolated(unsafe) var activeRequestForAudioQueue: SFSpeechAudioBufferRecognitionRequest?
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
            PlayerController.shared.showHUD(
                message: "Allow Speech Recognition in System Settings",
                iconName: "exclamationmark.triangle"
            )
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first else {
                PlayerController.shared.showHUD(message: "No Display Available", iconName: "exclamationmark.triangle")
                return
            }

            // Clear any active subtitle track so Live Captions take over the embedded subtitle overlay
            if SubtitleManager.shared.selectedTrack != nil {
                SubtitleManager.shared.selectTrack(nil)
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
            self.isEnabled = true
            startRecognitionSession()

            SubtitleManager.shared.updateLiveCaptionText("Listening…")
            scheduleClearTimer()

            let langName = Self.sourceLanguages.first(where: { $0.id == sourceLanguage })?.name ?? sourceLanguage
            PlayerController.shared.showHUD(message: "Live Captions: \(langName)", iconName: "waveform.and.mic")
        } catch {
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
        requestLock.unlock()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil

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
                } else if error != nil {
                    // Roll over cleanly on Apple's ~1-minute recognition timeout
                    try? await Task.sleep(nanoseconds: 150_000_000)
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
                    // Fall back to showing original speech caption if the offline translation pack isn't installed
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

    /// Keeps only the latest ~14 words / 2 readable lines so live captions look like native TV/cinema subtitles.
    private static func compactCaptionTail(from fullText: String) -> String {
        let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Prefer the last sentence if punctuation is present
        let sentences = trimmed.components(separatedBy: CharacterSet(charactersIn: ".!?。！？"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let candidate = sentences.last ?? trimmed

        let words = candidate.split(separator: " ")
        if words.count > 16 {
            return words.suffix(16).joined(separator: " ")
        }
        if candidate.count > 90 && words.count <= 1 {
            // CJK text without spaces: keep tail
            return String(candidate.suffix(45))
        }
        return candidate
    }
}

// MARK: - SCStreamOutput & SCStreamDelegate

extension LiveCaptionManager: SCStreamOutput, SCStreamDelegate {
    nonisolated public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        guard let pcmBuffer = Self.makePCMBuffer(from: sampleBuffer) else { return }
        requestLock.lock()
        let req = activeRequestForAudioQueue
        requestLock.unlock()
        req?.append(pcmBuffer)
    }

    nonisolated public func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }

    private nonisolated static func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        guard let audioFormat = AVAudioFormat(streamDescription: asbd) else { return nil }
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
