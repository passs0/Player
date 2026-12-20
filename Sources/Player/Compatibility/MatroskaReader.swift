import AudioToolbox
import CoreMedia
import Foundation
import VideoToolbox

/// Cleanroom in-process Matroska / WebM (EBML) parser operating directly over a read-only `mmap`.
/// Produces flat per-track packet tables and native CoreMedia format descriptions so supported
/// MKV/WebM files can play through `AVSampleBufferDisplayLayer` + `VideoToolbox` with zero `ffmpeg` subprocesses.
public final class MatroskaReader: @unchecked Sendable {
    public struct Track: Sendable {
        public var number: Int = 0
        public var type: Int = 0 // 1 video, 2 audio, 17 subtitle
        public var codecID: String = ""
        public var codecPrivate: Data?
        public var defaultDurationNS: Int64 = 0
        public var width: Int = 0
        public var height: Int = 0
        public var displayWidth: Int = 0
        public var displayHeight: Int = 0
        public var sampleRate: Double = 48_000
        public var channels: Int = 2
        public var bitDepth: Int = 0
        public var codecDelayNS: Int64 = 0
        public var isDefault: Bool = true
        public var language: String = "und"
        public var name: String = ""
        public var colorMatrix: Int = 2
        public var colorTransfer: Int = 2
        public var colorPrimaries: Int = 2
        public var colorRange: Int = 0
    }

    public struct Packet: Sendable {
        public var pts: Int64          // in timecodeScale units (typically 1 ms)
        public var offset: Int64       // byte offset in mapped file
        public var size: Int32         // compressed byte length
        public var isKeyframe: Bool
        public var isDiscardable: Bool
        public var duration: Int32     // in timecodeScale units, 0 if unspecified
    }

    private final class MappedBuffer {
        let raw: UnsafeMutableRawPointer
        let bytes: UnsafePointer<UInt8>
        let length: Int

        init?(url: URL) {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_size > 64 else { return nil }
            let len = Int(st.st_size)
            guard let ptr = mmap(nil, len, PROT_READ, MAP_PRIVATE, fd, 0),
                  ptr != MAP_FAILED else {
                return nil
            }
            self.raw = ptr
            self.bytes = UnsafePointer(ptr.assumingMemoryBound(to: UInt8.self))
            self.length = len
        }

        deinit {
            munmap(raw, length)
        }
    }

    // EBML / Matroska element IDs
    private enum ElementID {
        static let ebmlHeader: UInt32       = 0x1A45DFA3
        static let segment: UInt32          = 0x18538067
        static let info: UInt32             = 0x1549A966
        static let timecodeScale: UInt32    = 0x2AD7B1
        static let duration: UInt32         = 0x4489
        static let tracks: UInt32           = 0x1654AE6B
        static let trackEntry: UInt32       = 0xAE
        static let trackNumber: UInt32      = 0xD7
        static let trackType: UInt32        = 0x83
        static let flagDefault: UInt32      = 0x88
        static let defaultDuration: UInt32  = 0x23E383
        static let name: UInt32             = 0x536E
        static let language: UInt32         = 0x22B59C
        static let languageBCP47: UInt32    = 0x22B59D
        static let codecID: UInt32          = 0x86
        static let codecPrivate: UInt32     = 0x63A2
        static let codecDelay: UInt32       = 0x56AA
        static let video: UInt32            = 0xE0
        static let pixelWidth: UInt32       = 0xB0
        static let pixelHeight: UInt32      = 0xBA
        static let displayWidth: UInt32     = 0x54B0
        static let displayHeight: UInt32    = 0x54BA
        static let colour: UInt32           = 0x55B0
        static let matrixCoeffs: UInt32     = 0x55B1
        static let colourRange: UInt32      = 0x55B9
        static let transferChars: UInt32    = 0x55BA
        static let primaries: UInt32        = 0x55BB
        static let audio: UInt32            = 0xE1
        static let samplingFreq: UInt32     = 0xB5
        static let channels: UInt32         = 0x9F
        static let bitDepth: UInt32         = 0x6264
        static let cluster: UInt32          = 0x1F43B675
        static let clusterTimestamp: UInt32 = 0xE7
        static let simpleBlock: UInt32      = 0xA3
        static let blockGroup: UInt32       = 0xA0
        static let block: UInt32            = 0xA1
        static let blockDuration: UInt32    = 0x9B
    }

    public let url: URL
    public private(set) var timecodeScaleNS: Int64 = 1_000_000 // default 1 ms
    public private(set) var declaredDurationSeconds: Double = 0
    public private(set) var tracks: [Track] = []
    public private(set) var packetsByTrack: [Int: [Packet]] = [:]
    /// True while a large (>256 MB) MKV/WebM is still indexing remaining clusters in the background.
    public private(set) var isIndexingInBackground: Bool = false

    private static let lazyThresholdBytes = 256 * 1024 * 1024
    private static let initialClusterWindowBytes = 16 * 1024 * 1024
    private var pendingResumeOffset: Int = 0
    private var segmentEndOffset: Int = 0
    private let buffer: MappedBuffer

    public var videoTrack: Track? {
        tracks.first { $0.type == 1 && $0.isDefault } ?? tracks.first { $0.type == 1 }
    }

    public var audioTracks: [Track] {
        tracks.filter { $0.type == 2 }
    }

    public var primaryAudioTrack: Track? {
        tracks.first { $0.type == 2 && $0.isDefault } ?? tracks.first { $0.type == 2 }
    }

    public var durationSeconds: Double {
        if declaredDurationSeconds > 0 { return declaredDurationSeconds }
        let scale = Double(timecodeScaleNS) / 1e9
        var maxEnd: Double = 0
        if let v = videoTrack, let list = packetsByTrack[v.number], let last = list.last {
            let lastDur = last.duration > 0 ? Double(last.duration) * scale : (Double(v.defaultDurationNS) / 1e9)
            maxEnd = max(maxEnd, Double(last.pts) * scale + max(0, lastDur))
        }
        return maxEnd
    }

    public init?(url: URL) {
        guard url.isFileURL, let mapped = MappedBuffer(url: url) else { return nil }
        self.url = url.standardizedFileURL.absoluteURL
        self.buffer = mapped
        guard parse() else { return nil }
        guard let v = videoTrack, let vp = packetsByTrack[v.number], !vp.isEmpty else {
            return nil
        }
    }

    // MARK: - EBML Parsing

    private func readElementID(at offset: inout Int, limit: Int) -> UInt32? {
        guard offset < limit else { return nil }
        let first = buffer.bytes[offset]
        guard first != 0 else { return nil }
        var len = 1
        var mask: UInt8 = 0x80
        while (first & mask) == 0 {
            mask >>= 1
            len += 1
            if len > 4 { return nil }
        }
        guard offset + len <= limit else { return nil }
        var id: UInt32 = 0
        for i in 0..<len {
            id = (id << 8) | UInt32(buffer.bytes[offset + i])
        }
        offset += len
        return id
    }

    private func readVINTSize(at offset: inout Int, limit: Int, signed: Bool = false) -> (value: Int64, isUnknown: Bool)? {
        guard offset < limit else { return nil }
        let first = buffer.bytes[offset]
        guard first != 0 else { return nil }
        var len = 1
        var mask: UInt8 = 0x80
        while (first & mask) == 0 {
            mask >>= 1
            len += 1
            if len > 8 { return nil }
        }
        guard offset + len <= limit else { return nil }
        var val: UInt64 = UInt64(first & ~mask)
        var allOnes = (first & ~mask) == (mask - 1)
        for i in 1..<len {
            let b = buffer.bytes[offset + i]
            val = (val << 8) | UInt64(b)
            if b != 0xFF { allOnes = false }
        }
        offset += len
        if signed {
            let bias: Int64 = (1 << (7 * len - 1)) - 1
            return (Int64(bitPattern: val) - bias, false)
        }
        if allOnes {
            return (-1, true)
        }
        guard val <= UInt64(Int64.max) else { return nil }
        return (Int64(val), false)
    }

    private func readUInt(at offset: Int, length: Int) -> UInt64 {
        let count = min(8, max(0, length))
        var val: UInt64 = 0
        for i in 0..<count {
            val = (val << 8) | UInt64(buffer.bytes[offset + i])
        }
        return val
    }

    private func readFloat(at offset: Int, length: Int) -> Double {
        if length == 4 {
            let bits = UInt32(readUInt(at: offset, length: 4))
            return Double(Float(bitPattern: bits))
        } else if length == 8 {
            let bits = readUInt(at: offset, length: 8)
            return Double(bitPattern: bits)
        }
        return 0
    }

    private func readString(at offset: Int, length: Int) -> String {
        guard length > 0 else { return "" }
        let slice = UnsafeBufferPointer(start: buffer.bytes + offset, count: length)
        let trimmed = slice.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    private func readData(at offset: Int, length: Int) -> Data {
        guard length > 0, offset + length <= buffer.length else { return Data() }
        return Data(bytes: buffer.bytes + offset, count: length)
    }

    private func parse() -> Bool {
        let limit = buffer.length
        var offset = 0

        // Must begin with EBML header.
        guard let headID = readElementID(at: &offset, limit: limit),
              headID == ElementID.ebmlHeader,
              let headSize = readVINTSize(at: &offset, limit: limit),
              !headSize.isUnknown else {
            return false
        }
        offset += Int(headSize.value)
        guard offset < limit else { return false }

        // Locate Segment element.
        guard let segID = readElementID(at: &offset, limit: limit),
              segID == ElementID.segment,
              let segSize = readVINTSize(at: &offset, limit: limit) else {
            return false
        }
        let segEnd = segSize.isUnknown ? limit : min(limit, offset + Int(segSize.value))

        var rawDuration: Double = 0
        var clusterBytesRead = 0
        let useLazyIndex = (limit > Self.lazyThresholdBytes)
        self.segmentEndOffset = segEnd
        self.pendingResumeOffset = segEnd

        while offset < segEnd {
            let elemStart = offset
            guard let id = readElementID(at: &offset, limit: segEnd),
                  let size = readVINTSize(at: &offset, limit: segEnd) else {
                break
            }
            let payloadStart = offset
            let payloadEnd = size.isUnknown ? segEnd : min(segEnd, payloadStart + Int(size.value))

            switch id {
            case ElementID.info:
                parseInfo(from: payloadStart, to: payloadEnd, rawDuration: &rawDuration)
            case ElementID.tracks:
                parseTracks(from: payloadStart, to: payloadEnd)
            case ElementID.cluster:
                parseCluster(from: payloadStart, to: payloadEnd)
                clusterBytesRead += max(0, payloadEnd - elemStart)
                if useLazyIndex && !tracks.isEmpty && clusterBytesRead >= Self.initialClusterWindowBytes && payloadEnd < segEnd {
                    pendingResumeOffset = payloadEnd
                    isIndexingInBackground = true
                    offset = segEnd
                    continue
                }
            default:
                break
            }

            if payloadEnd <= elemStart { break }
            offset = payloadEnd
        }

        if rawDuration > 0 {
            declaredDurationSeconds = rawDuration * (Double(timecodeScaleNS) / 1e9)
        }
        return !tracks.isEmpty && !packetsByTrack.isEmpty
    }

    /// Finishes indexing remaining clusters for a lazily opened (>256 MB) MKV/WebM file.
    /// Safe to call from a background utility task; invokes `completion` once done.
    public func finishLazyIndexing(completion: @escaping @Sendable () -> Void) {
        guard isIndexingInBackground, pendingResumeOffset < segmentEndOffset else {
            completion()
            return
        }
        let startOffset = pendingResumeOffset
        let endOffset = segmentEndOffset
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            var offset = startOffset
            while offset < endOffset {
                let elemStart = offset
                guard let id = self.readElementID(at: &offset, limit: endOffset),
                      let size = self.readVINTSize(at: &offset, limit: endOffset) else {
                    break
                }
                let payloadStart = offset
                let payloadEnd = size.isUnknown ? endOffset : min(endOffset, payloadStart + Int(size.value))
                if id == ElementID.cluster {
                    self.parseCluster(from: payloadStart, to: payloadEnd)
                }
                if payloadEnd <= elemStart { break }
                offset = payloadEnd
            }
            self.pendingResumeOffset = endOffset
            self.isIndexingInBackground = false
            completion()
        }
    }

    private func parseInfo(from start: Int, to end: Int, rawDuration: inout Double) {
        var offset = start
        while offset < end {
            guard let id = readElementID(at: &offset, limit: end),
                  let size = readVINTSize(at: &offset, limit: end),
                  !size.isUnknown else { break }
            let len = Int(size.value)
            let next = min(end, offset + len)
            switch id {
            case ElementID.timecodeScale:
                let scale = Int64(readUInt(at: offset, length: len))
                if scale > 0 { timecodeScaleNS = scale }
            case ElementID.duration:
                rawDuration = readFloat(at: offset, length: len)
            default:
                break
            }
            offset = next
        }
    }

    private func parseTracks(from start: Int, to end: Int) {
        var offset = start
        while offset < end {
            guard let id = readElementID(at: &offset, limit: end),
                  let size = readVINTSize(at: &offset, limit: end),
                  !size.isUnknown else { break }
            let next = min(end, offset + Int(size.value))
            if id == ElementID.trackEntry {
                if let track = parseTrackEntry(from: offset, to: next) {
                    tracks.append(track)
                    packetsByTrack[track.number] = []
                }
            }
            offset = next
        }
    }

    private func parseTrackEntry(from start: Int, to end: Int) -> Track? {
        var t = Track()
        var offset = start
        while offset < end {
            guard let id = readElementID(at: &offset, limit: end),
                  let size = readVINTSize(at: &offset, limit: end),
                  !size.isUnknown else { break }
            let len = Int(size.value)
            let next = min(end, offset + len)
            switch id {
            case ElementID.trackNumber: t.number = Int(readUInt(at: offset, length: len))
            case ElementID.trackType: t.type = Int(readUInt(at: offset, length: len))
            case ElementID.flagDefault: t.isDefault = readUInt(at: offset, length: len) != 0
            case ElementID.defaultDuration: t.defaultDurationNS = Int64(readUInt(at: offset, length: len))
            case ElementID.name: t.name = readString(at: offset, length: len)
            case ElementID.language, ElementID.languageBCP47: t.language = readString(at: offset, length: len)
            case ElementID.codecID: t.codecID = readString(at: offset, length: len)
            case ElementID.codecPrivate: t.codecPrivate = readData(at: offset, length: len)
            case ElementID.codecDelay: t.codecDelayNS = Int64(readUInt(at: offset, length: len))
            case ElementID.video: parseVideoSection(from: offset, to: next, into: &t)
            case ElementID.audio: parseAudioSection(from: offset, to: next, into: &t)
            default: break
            }
            offset = next
        }
        return t.number > 0 ? t : nil
    }

    private func parseVideoSection(from start: Int, to end: Int, into track: inout Track) {
        var offset = start
        while offset < end {
            guard let id = readElementID(at: &offset, limit: end),
                  let size = readVINTSize(at: &offset, limit: end),
                  !size.isUnknown else { break }
            let len = Int(size.value)
            let next = min(end, offset + len)
            switch id {
            case ElementID.pixelWidth: track.width = Int(readUInt(at: offset, length: len))
            case ElementID.pixelHeight: track.height = Int(readUInt(at: offset, length: len))
            case ElementID.displayWidth: track.displayWidth = Int(readUInt(at: offset, length: len))
            case ElementID.displayHeight: track.displayHeight = Int(readUInt(at: offset, length: len))
            case ElementID.colour: parseColourSection(from: offset, to: next, into: &track)
            default: break
            }
            offset = next
        }
    }

    private func parseColourSection(from start: Int, to end: Int, into track: inout Track) {
        var offset = start
        while offset < end {
            guard let id = readElementID(at: &offset, limit: end),
                  let size = readVINTSize(at: &offset, limit: end),
                  !size.isUnknown else { break }
            let len = Int(size.value)
            let next = min(end, offset + len)
            switch id {
            case ElementID.matrixCoeffs: track.colorMatrix = Int(readUInt(at: offset, length: len))
            case ElementID.colourRange: track.colorRange = Int(readUInt(at: offset, length: len))
            case ElementID.transferChars: track.colorTransfer = Int(readUInt(at: offset, length: len))
            case ElementID.primaries: track.colorPrimaries = Int(readUInt(at: offset, length: len))
            default: break
            }
            offset = next
        }
    }

    private func parseAudioSection(from start: Int, to end: Int, into track: inout Track) {
        var offset = start
        while offset < end {
            guard let id = readElementID(at: &offset, limit: end),
                  let size = readVINTSize(at: &offset, limit: end),
                  !size.isUnknown else { break }
            let len = Int(size.value)
            let next = min(end, offset + len)
            switch id {
            case ElementID.samplingFreq: track.sampleRate = readFloat(at: offset, length: len)
            case ElementID.channels: track.channels = Int(readUInt(at: offset, length: len))
            case ElementID.bitDepth: track.bitDepth = Int(readUInt(at: offset, length: len))
            default: break
            }
            offset = next
        }
    }

    private func parseCluster(from start: Int, to end: Int) {
        var offset = start
        var clusterTS: Int64 = 0
        while offset < end {
            let elemStart = offset
            guard let id = readElementID(at: &offset, limit: end),
                  let size = readVINTSize(at: &offset, limit: end),
                  !size.isUnknown else { break }
            let len = Int(size.value)
            let next = min(end, offset + len)
            switch id {
            case ElementID.clusterTimestamp:
                clusterTS = Int64(readUInt(at: offset, length: len))
            case ElementID.simpleBlock:
                parseBlock(from: offset, to: next, clusterTS: clusterTS, isSimpleBlock: true, duration: 0)
            case ElementID.blockGroup:
                parseBlockGroup(from: offset, to: next, clusterTS: clusterTS)
            default:
                break
            }
            if next <= elemStart { break }
            offset = next
        }
    }

    private func parseBlockGroup(from start: Int, to end: Int, clusterTS: Int64) {
        var offset = start
        var blockRange: (Int, Int)?
        var blockDur: Int32 = 0
        while offset < end {
            guard let id = readElementID(at: &offset, limit: end),
                  let size = readVINTSize(at: &offset, limit: end),
                  !size.isUnknown else { break }
            let len = Int(size.value)
            let next = min(end, offset + len)
            switch id {
            case ElementID.block: blockRange = (offset, next)
            case ElementID.blockDuration: blockDur = Int32(min(Int64(Int32.max), Int64(readUInt(at: offset, length: len))))
            default: break
            }
            offset = next
        }
        if let (bStart, bEnd) = blockRange {
            parseBlock(from: bStart, to: bEnd, clusterTS: clusterTS, isSimpleBlock: false, duration: blockDur)
        }
    }

    private func parseBlock(from start: Int, to end: Int, clusterTS: Int64, isSimpleBlock: Bool, duration: Int32) {
        var offset = start
        guard let trackVINT = readVINTSize(at: &offset, limit: end), !trackVINT.isUnknown else { return }
        let trackNum = Int(trackVINT.value)
        guard packetsByTrack[trackNum] != nil, offset + 3 <= end else { return }

        let relTS = Int16(bitPattern: (UInt16(buffer.bytes[offset]) << 8) | UInt16(buffer.bytes[offset + 1]))
        let flags = buffer.bytes[offset + 2]
        offset += 3

        let isKeyframe = isSimpleBlock ? ((flags & 0x80) != 0) : true
        let isDiscardable = isSimpleBlock ? ((flags & 0x01) != 0) : false
        let lacingMode = (flags >> 1) & 0x03
        let pts = clusterTS + Int64(relTS)

        if lacingMode == 0 {
            let size = end - offset
            guard size > 0, size <= Int(Int32.max) else { return }
            packetsByTrack[trackNum]?.append(
                Packet(pts: pts, offset: Int64(offset), size: Int32(size),
                       isKeyframe: isKeyframe, isDiscardable: isDiscardable, duration: duration)
            )
            return
        }

        guard offset < end else { return }
        let frameCount = Int(buffer.bytes[offset]) + 1
        offset += 1
        var frameSizes: [Int] = []
        frameSizes.reserveCapacity(frameCount)

        switch lacingMode {
        case 1: // Xiph lacing
            var sum = 0
            for _ in 0..<(frameCount - 1) {
                var sz = 0
                while offset < end {
                    let b = Int(buffer.bytes[offset])
                    offset += 1
                    sz += b
                    if b < 255 { break }
                }
                frameSizes.append(sz)
                sum += sz
            }
            frameSizes.append(max(0, (end - offset) - sum))

        case 2: // Fixed-size lacing
            let remaining = max(0, end - offset)
            let each = remaining / frameCount
            for _ in 0..<frameCount { frameSizes.append(each) }

        case 3: // EBML lacing
            guard let first = readVINTSize(at: &offset, limit: end) else { return }
            var current = Int(first.value)
            var sum = current
            frameSizes.append(current)
            for _ in 1..<(frameCount - 1) {
                guard let delta = readVINTSize(at: &offset, limit: end, signed: true) else { return }
                current += Int(delta.value)
                guard current >= 0 else { return }
                frameSizes.append(current)
                sum += current
            }
            frameSizes.append(max(0, (end - offset) - sum))

        default:
            return
        }

        let perFrameDur = duration > 0 ? duration / Int32(max(1, frameCount)) : 0
        var cursor = offset
        for sz in frameSizes {
            guard sz > 0, cursor + sz <= end, sz <= Int(Int32.max) else { break }
            packetsByTrack[trackNum]?.append(
                Packet(pts: pts, offset: Int64(cursor), size: Int32(sz),
                       isKeyframe: isKeyframe, isDiscardable: isDiscardable, duration: perFrameDur)
            )
            cursor += sz
        }
    }

    // MARK: - CoreMedia Bridge

    public func makeVideoFormatDescription() -> CMVideoFormatDescription? {
        guard let v = videoTrack, v.width > 0, v.height > 0 else { return nil }
        let codecType: CMVideoCodecType
        var atoms: [String: Any] = [:]

        switch v.codecID {
        case "V_MPEG4/ISO/AVC":
            guard let priv = v.codecPrivate, !priv.isEmpty else { return nil }
            codecType = kCMVideoCodecType_H264
            atoms["avcC"] = priv
        case "V_MPEGH/ISO/HEVC":
            guard let priv = v.codecPrivate, !priv.isEmpty else { return nil }
            codecType = kCMVideoCodecType_HEVC
            atoms["hvcC"] = priv
        case "V_VP9":
            codecType = kCMVideoCodecType_VP9
            if let priv = v.codecPrivate, !priv.isEmpty {
                atoms["vpcC"] = priv
            }
        case "V_AV1":
            guard VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) else { return nil }
            codecType = kCMVideoCodecType_AV1
            if let priv = v.codecPrivate, !priv.isEmpty {
                atoms["av1C"] = priv
            }
        default:
            return nil
        }

        var extensions: [CFString: Any] = [:]
        if !atoms.isEmpty {
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = atoms
        }
        if v.displayWidth > 0 && v.displayHeight > 0 && (v.displayWidth != v.width || v.displayHeight != v.height) {
            let parH = Double(v.displayWidth) / Double(v.width)
            let parV = Double(v.displayHeight) / Double(v.height)
            extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: max(1, Int((parH * 1000).rounded())),
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: max(1, Int((parV * 1000).rounded()))
            ]
        }

        var formatDesc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: Int32(v.width),
            height: Int32(v.height),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &formatDesc
        )
        return status == noErr ? formatDesc : nil
    }

    public func makeAudioFormatDescription(for track: Track) -> (format: CMAudioFormatDescription, isPCM: Bool, codecDelaySeconds: Double)? {
        let sampleRate = track.sampleRate > 0 ? track.sampleRate : 48_000
        let channels = UInt32(max(1, track.channels))
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = sampleRate
        asbd.mChannelsPerFrame = channels
        var magicCookie: Data?
        var isPCM = false
        var delay = 0.0

        switch track.codecID {
        case let id where id.hasPrefix("A_AAC"):
            asbd.mFormatID = kAudioFormatMPEG4AAC
            asbd.mFramesPerPacket = 1024
            magicCookie = track.codecPrivate
            delay = 1024.0 / sampleRate
        case "A_OPUS":
            asbd.mFormatID = kAudioFormatOpus
            asbd.mFramesPerPacket = 960
            magicCookie = track.codecPrivate
            delay = Double(track.codecDelayNS) / 1e9
        case "A_AC3":
            asbd.mFormatID = kAudioFormatAC3
            asbd.mFramesPerPacket = 1536
        case "A_EAC3":
            asbd.mFormatID = kAudioFormatEnhancedAC3
            asbd.mFramesPerPacket = 1536
        case "A_FLAC":
            asbd.mFormatID = kAudioFormatFLAC
            magicCookie = track.codecPrivate
        case "A_MPEG/L3":
            asbd.mFormatID = kAudioFormatMPEGLayer3
            asbd.mFramesPerPacket = 1152
        case "A_PCM/INT/LIT":
            let bits = UInt32(track.bitDepth > 0 ? track.bitDepth : 16)
            let bytesPerFrame = (bits / 8) * channels
            asbd.mFormatID = kAudioFormatLinearPCM
            asbd.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked
            asbd.mBitsPerChannel = bits
            asbd.mBytesPerFrame = bytesPerFrame
            asbd.mBytesPerPacket = bytesPerFrame
            asbd.mFramesPerPacket = 1
            isPCM = true
        case "A_PCM/FLOAT/IEEE":
            let bits = UInt32(track.bitDepth > 0 ? track.bitDepth : 32)
            let bytesPerFrame = (bits / 8) * channels
            asbd.mFormatID = kAudioFormatLinearPCM
            asbd.mFormatFlags = kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked
            asbd.mBitsPerChannel = bits
            asbd.mBytesPerFrame = bytesPerFrame
            asbd.mBytesPerPacket = bytesPerFrame
            asbd.mFramesPerPacket = 1
            isPCM = true
        default:
            return nil
        }

        var desc: CMAudioFormatDescription?
        let status: OSStatus
        if let cookie = magicCookie, !cookie.isEmpty {
            status = cookie.withUnsafeBytes { raw in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: 0,
                    layout: nil,
                    magicCookieSize: raw.count,
                    magicCookie: raw.baseAddress,
                    extensions: nil,
                    formatDescriptionOut: &desc
                )
            }
        } else {
            status = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &desc
            )
        }
        guard status == noErr, let desc else { return nil }
        return (desc, isPCM, delay)
    }

    /// Creates a `MediaIndex` for the video track so `ScrubEngine` and `VideoToolboxThumbnailer`
    /// operate natively on this MKV/WebM file.
    public func makeVideoMediaIndex() -> MediaIndex? {
        guard let v = videoTrack,
              let packets = packetsByTrack[v.number], !packets.isEmpty,
              let formatDesc = makeVideoFormatDescription(),
              1_000_000_000 % timecodeScaleNS == 0 else {
            return nil
        }
        let timescale = Int32(1_000_000_000 / timecodeScaleNS)
        let fixedDur = v.defaultDurationNS > 0 ? max(1, v.defaultDurationNS / timecodeScaleNS) : 0

        let order = packets.indices.sorted { packets[$0].pts < packets[$1].pts }
        var durations = [Int64](repeating: fixedDur, count: packets.count)
        if fixedDur == 0 {
            for (rank, idx) in order.enumerated() {
                if rank + 1 < order.count {
                    durations[idx] = max(1, packets[order[rank + 1]].pts - packets[idx].pts)
                } else if rank > 0 {
                    durations[idx] = durations[order[rank - 1]]
                } else {
                    durations[idx] = 1
                }
            }
        }

        // Derive monotonic DTS from sorted PTS shifted back by maximum reorder depth.
        let sortedPTS = order.map { packets[$0].pts }
        let maxReorder = packets.indices.reduce(Int64(0)) { acc, i in
            max(acc, sortedPTS[i] - packets[i].pts)
        }
        let records = packets.indices.map { i in
            SampleRecord(
                pts: packets[i].pts,
                dts: sortedPTS[i] - maxReorder,
                duration: durations[i],
                offset: packets[i].offset,
                size: packets[i].size,
                isSync: packets[i].isKeyframe,
                isDroppable: packets[i].isDiscardable
            )
        }

        return MediaIndex(
            url: url,
            samples: records,
            timescale: timescale,
            formatDescription: formatDesc,
            explicitDuration: declaredDurationSeconds > 0 ? declaredDurationSeconds : nil
        )
    }

    /// Creates a zero-copy `CMSampleBuffer` for an audio packet.
    public func makeAudioSampleBuffer(
        packet: Packet,
        formatDescription: CMAudioFormatDescription,
        isPCM: Bool
    ) -> CMSampleBuffer? {
        let start = Int(packet.offset)
        let byteCount = Int(packet.size)
        guard start >= 0, byteCount > 0, start + byteCount <= buffer.length else { return nil }

        let retained = Unmanaged.passRetained(buffer)
        var source = CMBlockBufferCustomBlockSource(
            version: kCMBlockBufferCustomBlockSourceVersion,
            AllocateBlock: nil,
            FreeBlock: { refCon, _, _ in
                guard let refCon else { return }
                Unmanaged<MappedBuffer>.fromOpaque(refCon).release()
            },
            refCon: retained.toOpaque()
        )

        var block: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: buffer.raw + start,
            blockLength: byteCount,
            blockAllocator: nil,
            customBlockSource: &source,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &block
        )
        guard status == noErr, let block else {
            retained.release()
            return nil
        }

        let timescale = Int32(max(1, 1_000_000_000 / timecodeScaleNS))
        let pts = CMTime(value: packet.pts, timescale: timescale)

        var sampleBuffer: CMSampleBuffer?
        if isPCM {
            let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
            let bytesPerFrame = max(1, Int(asbdPtr?.pointee.mBytesPerFrame ?? 4))
            let sampleCount = max(1, byteCount / bytesPerFrame)
            let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                formatDescription: formatDescription,
                sampleCount: sampleCount,
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            )
            return sbStatus == noErr ? sampleBuffer : nil
        } else {
            var packetDesc = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(byteCount)
            )
            let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                formatDescription: formatDescription,
                sampleCount: 1,
                presentationTimeStamp: pts,
                packetDescriptions: &packetDesc,
                sampleBufferOut: &sampleBuffer
            )
            return sbStatus == noErr ? sampleBuffer : nil
        }
    }
}
