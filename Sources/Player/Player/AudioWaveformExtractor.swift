import Accelerate
import AVFoundation
import Foundation

/// Pure Apple SDK (`AVAudioFile` + `Accelerate/vDSP`) waveform peak extractor
/// for audio-only playback modes. Produces normalized `0...1` amplitude bars.
public enum AudioWaveformExtractor {
    public static func extractPeaks(from url: URL, barCount: Int = 120) async -> [Float] {
        guard url.isFileURL, barCount > 0 else { return [] }
        return await Task.detached(priority: .utility) {
            extractSync(from: url, barCount: barCount)
        }.value
    }

    private static func extractSync(from url: URL, barCount: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url) else { return [] }
        let totalFrames = file.length
        guard totalFrames > 0 else { return [] }

        let framesPerBar = max(1, Int(totalFrames / Int64(barCount)))
        let chunkFrames = AVAudioFrameCount(min(framesPerBar, 16_384))
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: chunkFrames
        ) else { return [] }

        var peaks = [Float](repeating: 0, count: barCount)
        let channels = Int(file.processingFormat.channelCount)

        for bar in 0..<barCount {
            if Task.isCancelled { return [] }
            let startFrame = Int64(bar) * Int64(framesPerBar)
            guard startFrame < totalFrames else { break }
            file.framePosition = startFrame

            do {
                try file.read(into: buffer, frameCount: chunkFrames)
            } catch {
                continue
            }

            let readCount = Int(buffer.frameLength)
            guard readCount > 0, let channelData = buffer.floatChannelData else { continue }

            var barPeak: Float = 0
            for ch in 0..<channels {
                var chPeak: Float = 0
                vDSP_maxmgv(channelData[ch], 1, &chPeak, vDSP_Length(readCount))
                if chPeak > barPeak { barPeak = chPeak }
            }
            peaks[bar] = barPeak
        }

        var maxPeak: Float = 0
        vDSP_maxv(peaks, 1, &maxPeak, vDSP_Length(peaks.count))
        guard maxPeak > 0.0001 else { return peaks }

        var scale = 1.0 / maxPeak
        vDSP_vsmul(peaks, 1, &scale, &peaks, 1, vDSP_Length(peaks.count))
        return peaks
    }
}
