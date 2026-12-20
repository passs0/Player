import AVFoundation
import CoreMedia
import Foundation
import UniformTypeIdentifiers
import VideoToolbox

/// One video sample in decode order within a memory-mapped media container.
public struct SampleRecord: Sendable {
    public var pts: Int64
    public var dts: Int64
    public var duration: Int64
    public var offset: Int64
    public var size: Int32
    public var isSync: Bool
    public var isDroppable: Bool
}

/// Keeps a read-only `mmap` region alive while zero-copy `CMBlockBuffer` instances reference it.
private final class MappedFileRegion {
    let base: UnsafeMutableRawPointer
    let length: Int

    init?(url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return nil }
        let fileLen = Int(st.st_size)
        guard let ptr = mmap(nil, fileLen, PROT_READ, MAP_PRIVATE, fd, 0),
              ptr != MAP_FAILED else {
            return nil
        }
        self.base = ptr
        self.length = fileLen
    }

    deinit {
        munmap(base, length)
    }
}

/// Cleanroom flat sample table paired with a read-only `mmap` view of the underlying file.
/// Allows both the scrub chase engine and the thumbnail preview decoder to feed raw compressed
/// samples straight into `VideoToolbox` with zero demuxer or copy overhead.
public final class MediaIndex: @unchecked Sendable {
    public let url: URL
    public let samples: [SampleRecord]
    /// Indices into `samples` ordered by presentation timestamp.
    public let displayOrder: [Int32]
    /// For each decode index `i`, the decode index of the sync sample governing it.
    public let syncOf: [Int32]
    /// Decode indices of all sync (keyframe) samples, sorted by decode order.
    public let keyframeIndices: [Int]
    public let timescale: Int32
    public let startPTS: Int64
    public let formatDescription: CMVideoFormatDescription
    public let duration: Double
    public let frameDuration: Double

    private let region: MappedFileRegion
    private let codecType: CMVideoCodecType
    private let nalLengthSize: Int
    private let hevcTemporalLayers: Int
    /// Lazily populated drop flags per decode index: 0 = unknown, 1 = droppable, 2 = referenced.
    private let dropState: UnsafeMutablePointer<UInt8>

    public static func supportsDirectSampleCursor(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let utType = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension)
        guard let utType else { return false }
        let supported: [UTType] = [
            .mpeg4Movie,
            .quickTimeMovie,
            UTType("public.3gpp"),
            UTType("public.3gpp2")
        ].compactMap { $0 }
        return supported.contains { utType.conforms(to: $0) }
    }

    /// Builds a `MediaIndex` for local MP4/MOV/M4V/3GP files via `AVSampleCursor`.
    public convenience init?(asset: AVURLAsset) async {
        guard Self.supportsDirectSampleCursor(asset.url),
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              (try? await track.load(.canProvideSampleCursors)) == true,
              let formatDesc = try? await track.load(.formatDescriptions).first,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else {
            return nil
        }

        let timescale = (try? await track.load(.naturalTimeScale)) ?? 600
        let standardizedURL = asset.url.standardizedFileURL.absoluteURL
        let ownPath = standardizedURL.path

        let fps = Double((try? await track.load(.nominalFrameRate)) ?? 0)
        let rangeSecs = (try? await track.load(.timeRange))?.duration.seconds ?? 0
        var collected: [SampleRecord] = []
        if fps > 0 && rangeSecs.isFinite && rangeSecs > 0 {
            collected.reserveCapacity(min(2_000_000, Int(fps * rangeSecs * 1.05) + 64))
        } else {
            collected.reserveCapacity(65_536)
        }

        func scale(_ time: CMTime) -> Int64 {
            time.convertScale(timescale, method: .roundHalfAwayFromZero).value
        }

        var lastChunkURL: URL?
        repeat {
            if Task.isCancelled { return nil }
            let chunkURL = cursor.currentChunkStorageURL
            if chunkURL != lastChunkURL {
                guard chunkURL?.standardizedFileURL.path == ownPath else { return nil }
                lastChunkURL = chunkURL
            }
            let storageRange = cursor.currentSampleStorageRange
            guard storageRange.length >= 0, storageRange.length <= Int(Int32.max) else {
                return nil
            }
            let syncInfo = cursor.currentSampleSyncInfo
            collected.append(
                SampleRecord(
                    pts: scale(cursor.presentationTimeStamp),
                    dts: scale(cursor.decodeTimeStamp),
                    duration: scale(cursor.currentSampleDuration),
                    offset: storageRange.offset,
                    size: Int32(storageRange.length),
                    isSync: syncInfo.sampleIsFullSync.boolValue,
                    isDroppable: syncInfo.sampleIsDroppable.boolValue
                )
            )
        } while cursor.stepInDecodeOrder(byCount: 1) == 1

        self.init(
            url: standardizedURL,
            samples: collected,
            timescale: timescale,
            formatDescription: formatDesc
        )
    }

    public init?(
        url: URL,
        samples rawSamples: [SampleRecord],
        timescale: Int32,
        formatDescription: CMVideoFormatDescription,
        originPTS: Int64? = nil,
        explicitDuration: Double? = nil
    ) {
        guard !rawSamples.isEmpty, timescale > 0,
              let region = MappedFileRegion(url: url) else {
            return nil
        }

        let fileSize = Int64(region.length)
        var table = rawSamples
        if let truncatedIdx = table.firstIndex(where: { $0.offset < 0 || $0.offset + Int64($0.size) > fileSize }) {
            table.removeSubrange(truncatedIdx...)
        }
        guard !table.isEmpty else { return nil }

        // Ensure at least one sync sample exists and sample 0 is treated as sync.
        if !table.contains(where: \.isSync) {
            for idx in table.indices {
                table[idx].isSync = true
            }
        }
        table[0].isSync = true

        var syncMap = [Int32](repeating: 0, count: table.count)
        var keyframes: [Int] = []
        var latestSync: Int32 = 0
        for idx in table.indices {
            if table[idx].isSync {
                latestSync = Int32(idx)
                keyframes.append(idx)
            }
            syncMap[idx] = latestSync
        }

        let sortedByPTS = table.indices
            .sorted { table[$0].pts < table[$1].pts }
            .map(Int32.init)

        let codec = CMFormatDescriptionGetMediaSubType(formatDescription)
        var nalSize: Int32 = 4
        if codec == kCMVideoCodecType_H264 {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: &nalSize
            )
        } else if codec == kCMVideoCodecType_HEVC {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: &nalSize
            )
        }

        let atoms = CMFormatDescriptionGetExtension(
            formatDescription,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any]
        let temporalLayers: Int
        if let hvcc = atoms?["hvcC"] as? Data, hvcc.count > 21 {
            temporalLayers = Int((hvcc[hvcc.startIndex + 21] >> 3) & 0x07)
        } else {
            temporalLayers = 0
        }

        let firstPTS = originPTS ?? table[Int(sortedByPTS[0])].pts
        let lastSample = table[Int(sortedByPTS[sortedByPTS.count - 1])]
        let computedDuration = Double(max(1, lastSample.pts + max(1, lastSample.duration) - firstPTS)) / Double(timescale)
        let maxSampleDur = table.reduce(Int64(1)) { max($0, $1.duration) }

        self.url = url
        self.samples = table
        self.displayOrder = sortedByPTS
        self.syncOf = syncMap
        self.keyframeIndices = keyframes
        self.timescale = timescale
        self.startPTS = firstPTS
        self.formatDescription = formatDescription
        self.duration = (explicitDuration.flatMap { $0 > 0 ? $0 : nil }) ?? computedDuration
        self.frameDuration = Double(maxSampleDur) / Double(timescale)
        self.region = region
        self.codecType = codec
        self.nalLengthSize = max(1, min(4, Int(nalSize)))
        self.hevcTemporalLayers = temporalLayers

        self.dropState = .allocate(capacity: table.count)
        self.dropState.initialize(repeating: 0, count: table.count)
    }

    deinit {
        dropState.deallocate()
    }

    /// Returns true if no later frame references this sample, so it can be skipped while chasing.
    public func isDroppable(_ decodeIndex: Int) -> Bool {
        guard decodeIndex >= 0, decodeIndex < samples.count else { return false }
        let s = samples[decodeIndex]
        if s.isSync { return false }
        if s.isDroppable { return true }

        switch dropState[decodeIndex] {
        case 1: return true
        case 2: return false
        default: break
        }

        var droppable = false
        if codecType == kCMVideoCodecType_H264 || codecType == kCMVideoCodecType_HEVC {
            let bytes = region.base.assumingMemoryBound(to: UInt8.self)
            var cursor = Int(s.offset)
            let end = min(cursor + Int(s.size), region.length)
            while cursor + nalLengthSize + 2 <= end {
                var nalLen = 0
                for byteIdx in 0..<nalLengthSize {
                    nalLen = (nalLen << 8) | Int(bytes[cursor + byteIdx])
                }
                guard nalLen > 0 else { break }
                let headerByte = bytes[cursor + nalLengthSize]
                if codecType == kCMVideoCodecType_H264 {
                    let nalType = headerByte & 0x1F
                    if nalType == 1 || nalType == 5 {
                        droppable = (headerByte & 0x60) == 0
                        break
                    }
                } else {
                    let nalType = (headerByte >> 1) & 0x3F
                    let temporalIDPlus1 = Int(bytes[cursor + nalLengthSize + 1] & 0x07)
                    if nalType < 32 {
                        droppable = nalType <= 14
                            && nalType % 2 == 0
                            && hevcTemporalLayers > 0
                            && temporalIDPlus1 >= hevcTemporalLayers
                        break
                    }
                }
                cursor += nalLengthSize + nalLen
            }
        }

        dropState[decodeIndex] = droppable ? 1 : 2
        return droppable
    }

    /// Decode index of the frame displayed at `seconds`.
    public func frameIndex(at seconds: Double) -> Int {
        guard !displayOrder.isEmpty else { return 0 }
        let clamped = max(0, seconds)
        let targetPTS = startPTS + Int64((clamped * Double(timescale)).rounded())
        var lo = 0
        var hi = displayOrder.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if samples[Int(displayOrder[mid])].pts <= targetPTS {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return Int(displayOrder[lo])
    }

    /// Seconds timestamp of a sample in decode order.
    public func seconds(for decodeIndex: Int) -> Double {
        Double(samples[decodeIndex].pts - startPTS) / Double(timescale)
    }

    /// Sync sample index where decoding must begin to reconstruct `decodeIndex`.
    /// Steps back one GOP for open-GOP leading pictures whose PTS precedes the keyframe's PTS.
    public func gopStart(for decodeIndex: Int) -> Int {
        guard decodeIndex >= 0, decodeIndex < syncOf.count else { return 0 }
        var syncIdx = Int(syncOf[decodeIndex])
        if samples[decodeIndex].pts < samples[syncIdx].pts, syncIdx > 0 {
            syncIdx = Int(syncOf[syncIdx - 1])
        }
        return syncIdx
    }

    /// Creates a zero-copy `CMSampleBuffer` referencing the mapped memory region.
    public func sampleBuffer(for decodeIndex: Int) -> CMSampleBuffer? {
        guard decodeIndex >= 0, decodeIndex < samples.count else { return nil }
        let s = samples[decodeIndex]
        let startOffset = Int(s.offset)
        let byteCount = Int(s.size)
        guard startOffset >= 0, byteCount > 0, startOffset + byteCount <= region.length else {
            return nil
        }

        // Retain the MappedFileRegion for the lifetime of the CMBlockBuffer so munmap
        // cannot fire while VideoToolbox holds a reference to the compressed bytes.
        let retained = Unmanaged.passRetained(region)
        var source = CMBlockBufferCustomBlockSource(
            version: kCMBlockBufferCustomBlockSourceVersion,
            AllocateBlock: nil,
            FreeBlock: { refCon, _, _ in
                guard let refCon else { return }
                Unmanaged<MappedFileRegion>.fromOpaque(refCon).release()
            },
            refCon: retained.toOpaque()
        )

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: region.base + startOffset,
            blockLength: byteCount,
            blockAllocator: nil,
            customBlockSource: &source,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == noErr, let blockBuffer else {
            retained.release()
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: s.duration, timescale: timescale),
            presentationTimeStamp: CMTime(value: s.pts, timescale: timescale),
            decodeTimeStamp: CMTime(value: s.dts, timescale: timescale)
        )
        var sampleSize = byteCount
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        return sbStatus == noErr ? sampleBuffer : nil
    }

    /// Creates a hardware-accelerated `VTDecompressionSession` configured for display layers.
    public func makeDecompressionSession(realTime: Bool) -> VTDecompressionSession? {
        let spec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else { return nil }
        VTSessionSetProperty(
            session,
            key: kVTDecompressionPropertyKey_RealTime,
            value: realTime ? kCFBooleanTrue : kCFBooleanFalse
        )
        return session
    }

    /// Creates a hardware-accelerated `VTDecompressionSession` decoding directly to thumbnail BGRA pixels.
    public func makeThumbnailSession(width: Int, height: Int) -> VTDecompressionSession? {
        let spec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: max(2, width & ~1),
            kCVPixelBufferHeightKey: max(2, height & ~1),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        return status == noErr ? session : nil
    }
}
