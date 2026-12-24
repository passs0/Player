import PlayerCore
import Foundation

/// Detailed stream metadata extracted from media inspection.
public struct MediaStream: Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let kind: StreamKind
    public let codecName: String
    public let codecLongName: String
    public let profile: String?
    public let bitrate: Int64?

    // Video specific
    public let width: Int?
    public let height: Int?
    public let fps: Double?
    public let pixelFormat: String?
    public let videoCodec: VideoCodec?
    public let colorInfo: String?

    // Audio specific
    public let sampleRate: Int?
    public let channels: Int?
    public let channelLayout: String?
    public let audioCodec: AudioCodec?

    // Subtitle / Track metadata
    public let language: String?
    public let title: String?
    public let isDefault: Bool

    public var resolutionString: String? {
        guard let w = width, let h = height else { return nil }
        return "\(w) × \(h)"
    }

    public var fpsString: String? {
        guard let fps = fps else { return nil }
        return String(format: "%.2f fps", fps)
    }

    public var audioDetailsString: String? {
        var parts: [String] = []
        if let layout = channelLayout {
            parts.append(layout)
        } else if let ch = channels {
            parts.append("\(ch) ch")
        }
        if let sr = sampleRate {
            parts.append("\(sr / 1000) kHz")
        }
        if let br = bitrate {
            parts.append("\(br / 1000) kbps")
        }
        return parts.joined(separator: ", ")
    }

    public var isTextBasedSubtitle: Bool {
        guard kind == .subtitle else { return false }
        let lower = codecName.lowercased()
        return !lower.contains("pgs") && !lower.contains("dvd") && !lower.contains("dvb") && !lower.contains("xsub") && !lower.contains("bitmap")
    }
}

/// Represents an embedded chapter marker within a media container.
public struct MediaChapter: Identifiable, Hashable, Sendable {
    public let id: Int
    public let title: String
    public let startTime: Double
    public let endTime: Double

    public var formattedStartTime: String {
        let total = max(0, Int(startTime))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%02d:%02d", minutes, seconds)
        }
    }
}

/// Comprehensive probe result analyzing the container format and all streams.
public struct MediaProbeResult: Hashable, Sendable {
    public let filename: String
    public let formatName: String
    public let formatLongName: String
    public let duration: Double
    public let sizeBytes: Int64
    public let overallBitrate: Int64
    public let containerFormat: ContainerFormat
    public let streams: [MediaStream]
    public let tags: [String: String]
    public let chapters: [MediaChapter]

    public var primaryVideo: MediaStream? {
        streams.first { $0.kind == .video }
    }

    public var primaryAudio: MediaStream? {
        streams.first { $0.kind == .audio }
    }

    public var isAudioOnly: Bool {
        primaryVideo == nil && primaryAudio != nil
    }

    public var trackTitle: String? {
        tags["title"] ?? tags["TITLE"] ?? tags["Title"]
    }

    public var trackArtist: String? {
        tags["artist"] ?? tags["ARTIST"] ?? tags["Artist"]
    }

    public var trackAlbum: String? {
        tags["album"] ?? tags["ALBUM"] ?? tags["Album"]
    }

    public var audioStreams: [MediaStream] {
        streams.filter { $0.kind == .audio }
    }

    public var subtitles: [MediaStream] {
        streams.filter { $0.kind == .subtitle }
    }

    public var formattedDuration: String {
        let totalSeconds = Int(duration)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%02d:%02d", minutes, seconds)
        }
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    public var formattedBitrate: String {
        if overallBitrate > 0 {
            return "\(overallBitrate / 1000) kbps"
        }
        return "Unknown"
    }
}
