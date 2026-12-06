import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// Live playback telemetry extracted directly from AVPlayerItem / AVAssetTrack.
public struct LiveMediaMetrics: Sendable, Equatable {
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    public var videoCodec: String?
    public var audioCodec: String?
    public var colorInfo: String?
    public var droppedFrames: Int = 0
    public var indicatedBitrate: Double?

    public init(
        width: Int? = nil,
        height: Int? = nil,
        fps: Double? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        colorInfo: String? = nil,
        droppedFrames: Int = 0,
        indicatedBitrate: Double? = nil
    ) {
        self.width = width
        self.height = height
        self.fps = fps
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.colorInfo = colorInfo
        self.droppedFrames = droppedFrames
        self.indicatedBitrate = indicatedBitrate
    }
}

/// Isolated telemetry manager for live playback diagnostics.
/// Kept separate from PlayerController so frequent Movie Inspector metric polling
/// NEVER fires `PlayerController.objectWillChange` or invalidates root SwiftUI App Scenes / NSMenus.
@MainActor
public final class LiveMetricsManager: ObservableObject {
    public static let shared = LiveMetricsManager()

    @Published public private(set) var liveMetrics = LiveMediaMetrics()

    private init() {}

    public func reset() {
        if liveMetrics != LiveMediaMetrics() {
            liveMetrics = LiveMediaMetrics()
        }
    }

    public func refresh(from item: AVPlayerItem?) async {
        guard let item = item else {
            reset()
            return
        }

        var metrics = LiveMediaMetrics()

        if let videoTrack = (try? await item.asset.loadTracks(withMediaType: .video))?.first {
            if let size = try? await videoTrack.load(.naturalSize), size.width > 0 && size.height > 0 {
                metrics.width = Int(size.width.rounded())
                metrics.height = Int(size.height.rounded())
            }
            if let rate = try? await videoTrack.load(.nominalFrameRate), rate > 0 {
                metrics.fps = Double(rate)
            }
            if let formats = try? await videoTrack.load(.formatDescriptions), let desc = formats.first {
                let subType = CMFormatDescriptionGetMediaSubType(desc)
                let codec = Self.friendlyCodecName(Self.fourCCString(subType))
                if !codec.isEmpty {
                    metrics.videoCodec = codec
                }

                if let extensions = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                    metrics.colorInfo = Self.friendlyColorSpace(from: extensions)
                }
            }
        }

        // Fallback for HLS / adaptive streams where AVAssetTrack metadata isn't exposed directly
        if metrics.width == nil || metrics.height == nil {
            let pSize = item.presentationSize
            if pSize.width > 0 && pSize.height > 0 {
                metrics.width = Int(pSize.width.rounded())
                metrics.height = Int(pSize.height.rounded())
            }
        }
        if metrics.fps == nil {
            if let liveFPS = item.tracks.first(where: { $0.assetTrack?.mediaType == .video })?.currentVideoFrameRate, liveFPS > 0 {
                metrics.fps = Double(liveFPS)
            }
        }

        if let audioTrack = (try? await item.asset.loadTracks(withMediaType: .audio))?.first,
           let formats = try? await audioTrack.load(.formatDescriptions),
           let desc = formats.first {
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            let codec = Self.friendlyCodecName(Self.fourCCString(subType))
            if !codec.isEmpty {
                metrics.audioCodec = codec
            }
        }

        if let lastEvent = item.accessLog()?.events.last {
            metrics.droppedFrames = max(0, lastEvent.numberOfDroppedVideoFrames)
            if lastEvent.indicatedBitrate > 0 {
                metrics.indicatedBitrate = lastEvent.indicatedBitrate
            } else if lastEvent.observedBitrate > 0 {
                metrics.indicatedBitrate = lastEvent.observedBitrate
            }
        }

        // Only update if there is a real diff, minimizing view invalidations
        if self.liveMetrics != metrics {
            self.liveMetrics = metrics
        }
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xff),
            UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff),
            UInt8(code & 0xff)
        ]
        return bytes.map { $0 >= 32 && $0 <= 126 ? String(UnicodeScalar($0)) : "" }
            .joined()
            .trimmingCharacters(in: .whitespaces)
    }

    private static func friendlyCodecName(_ fourCC: String) -> String {
        switch fourCC.lowercased() {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC"
        case "vp09", "vp9":  return "VP9"
        case "av01":         return "AV1"
        case "apch", "apcn", "apcs", "apco", "ap4h", "ap4x": return "Apple ProRes"
        case "mp4a", "aac":  return "AAC"
        case "ec-3":         return "Dolby Digital Plus"
        case "ac-3":         return "Dolby Digital"
        case "alac":         return "Apple Lossless"
        case "flac":         return "FLAC"
        case "opus":         return "Opus"
        case "lpcm":         return "Linear PCM"
        default:             return fourCC.uppercased()
        }
    }

    private static func friendlyColorSpace(from extensions: [String: Any]) -> String? {
        let primaries = extensions[kCVImageBufferColorPrimariesKey as String] as? String ?? ""
        let transfer = extensions[kCVImageBufferTransferFunctionKey as String] as? String ?? ""

        if transfer.contains("SMPTE_ST_2084") || transfer.contains("PQ") {
            return "Rec. 2020 (HDR10)"
        }
        if transfer.contains("HLG") {
            return "Rec. 2020 (HLG)"
        }
        if primaries.contains("P3_D65") {
            return "Display P3"
        }
        if primaries.contains("ITU_R_2020") {
            return "Rec. 2020"
        }
        if primaries.contains("ITU_R_709") {
            return "Rec. 709 (SDR)"
        }
        if primaries.contains("ITU_R_601") || primaries.contains("SMPTE_C") {
            return "Rec. 601 (SD)"
        }
        return nil
    }
}
