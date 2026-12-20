import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import QuartzCore
import VideoToolbox

/// Supplies timeline preview thumbnails for a hovering or dragging cursor.
/// The returned `Int` key identifies the image so callers can skip redundant layer updates.
public protocol ScrubPreviewSource: AnyObject {
    var spacing: Double { get set }
    func request(seconds: Double, completion: @escaping @MainActor (CGImage, Int) -> Void)
    func cancelAll()
}

/// Cleanroom thumbnail preview decoder backed by a `MediaIndex` and a dedicated
/// hardware-accelerated `VTDecompressionSession` outputting directly at thumbnail resolution.
/// Decodes up to `maxPlannedFrames` evenly spaced thumbnails in two passes:
/// 1. Keyframes nearest the pointer first (single decode each).
/// 2. Intermediate frames in long GOPs (> `longGOPThreshold` seconds) in small async batches.
public final class VideoToolboxThumbnailer: ScrubPreviewSource {
    private let index: MediaIndex
    private let thumbWidth: Int
    private let thumbHeight: Int
    private let queue = DispatchQueue(label: "player.preview.vt", qos: .userInitiated)

    private static let maxPlannedFrames = 240
    private static let longGOPThreshold = 2.0
    private static let batchSize = 8
    private static let maxAdHocKeyframes = 24

    public var spacing: Double = 0

    // Accessed only on `queue`
    private var session: VTDecompressionSession?
    private var cache: [Int: CGImage] = [:]
    private var adHocOrder: [Int] = []
    private var wantedKeyframe: Int?
    private var isBusy = false
    private var idleWorkItem: DispatchWorkItem?
    private var pointerRank = -1
    private var lastRequestTime = 0.0
    private var latestCompletion: (@MainActor (CGImage, Int) -> Void)?
    private var lastShownKey = -1

    private var activeGOP = -1
    private var nextDecodeIndex = -1
    private var endDecodeIndex = -1
    private var completedGOPs = Set<Int>()

    private lazy var displayRank: [Int32] = {
        var ranks = [Int32](repeating: 0, count: index.samples.count)
        for (pos, decodeIdx) in index.displayOrder.enumerated() {
            ranks[Int(decodeIdx)] = Int32(pos)
        }
        return ranks
    }()

    private lazy var plan: (keyframes: [Int], longGroups: [Int: Int], targets: Set<Int>) = {
        let total = index.displayOrder.count
        guard total > 0 else { return ([], [:], []) }

        let sortedSyncs = index.keyframeIndices.sorted { index.seconds(for: $0) < index.seconds(for: $1) }
        var gopLength: [Int: Double] = [:]
        for (i, key) in sortedSyncs.enumerated() {
            let nextSec = (i + 1 < sortedSyncs.count) ? index.seconds(for: sortedSyncs[i + 1]) : index.duration
            gopLength[key] = max(0, nextSec - index.seconds(for: key))
        }

        let picks: [Int]
        if total <= Self.maxPlannedFrames {
            picks = index.displayOrder.map(Int.init)
        } else {
            picks = (0..<Self.maxPlannedFrames).map { i in
                let idx = i * (total - 1) / (Self.maxPlannedFrames - 1)
                return Int(index.displayOrder[idx])
            }
        }

        var targets = Set<Int>()
        var keys = Set<Int>()
        var longGroups: [Int: Int] = [:]

        for decodeIdx in picks {
            let syncIdx = Int(index.syncOf[decodeIdx])
            if decodeIdx == syncIdx || (gopLength[syncIdx] ?? 0) <= Self.longGOPThreshold {
                targets.insert(syncIdx)
                keys.insert(syncIdx)
            } else {
                targets.insert(syncIdx)
                targets.insert(decodeIdx)
                keys.insert(syncIdx)
                longGroups[syncIdx] = max(longGroups[syncIdx] ?? decodeIdx, decodeIdx)
            }
        }
        return (Array(keys), longGroups, targets)
    }()

    public init(index: MediaIndex, maxWidth: Int = 384) {
        self.index = index
        let dims = CMVideoFormatDescriptionGetDimensions(index.formatDescription)
        let srcW = max(1, Int(dims.width))
        let srcH = max(1, Int(dims.height))
        let w = min(maxWidth, srcW)
        let h = max(2, (w * srcH / srcW) & ~1)
        self.thumbWidth = max(2, w & ~1)
        self.thumbHeight = h
    }

    deinit {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    public func request(seconds: Double, completion: @escaping @MainActor (CGImage, Int) -> Void) {
        let decodeIdx = index.frameIndex(at: seconds)
        queue.async { [weak self] in
            guard let self else { return }
            self.lastRequestTime = CACurrentMediaTime()
            self.pointerRank = Int(self.displayRank[decodeIdx])
            self.latestCompletion = completion
            self.emitNearestCached()

            let syncIdx = Int(self.index.syncOf[decodeIdx])
            self.wantedKeyframe = (self.cache[syncIdx] == nil) ? syncIdx : nil
            if !self.isBusy {
                self.isBusy = true
                self.queue.async { [weak self] in self?.step() }
            }
        }
    }

    public func cancelAll() {
        queue.async { [weak self] in
            guard let self else { return }
            self.latestCompletion = nil
            self.wantedKeyframe = nil
            self.lastShownKey = -1
        }
    }

    private func emitNearestCached() {
        guard let completion = latestCompletion else { return }
        var bestKey = -1
        var bestDist = Int.max
        for key in cache.keys {
            let dist = abs(Int(displayRank[key]) - pointerRank)
            if dist < bestDist {
                bestDist = dist
                bestKey = key
            }
        }
        guard bestKey >= 0, bestKey != lastShownKey, let img = cache[bestKey] else { return }
        lastShownKey = bestKey
        Task { @MainActor in
            completion(img, bestKey)
        }
    }

    private func step() {
        if let key = wantedKeyframe {
            wantedKeyframe = nil
            decodeKeyframe(key)
            if !plan.targets.contains(key) {
                adHocOrder.removeAll { $0 == key }
                adHocOrder.append(key)
                while adHocOrder.count > Self.maxAdHocKeyframes {
                    cache[adHocOrder.removeFirst()] = nil
                }
            }
            scheduleNext(after: spacing)
            return
        }

        // Only prefetch while hovered recently and not competing with drag playback.
        guard spacing == 0, CACurrentMediaTime() - lastRequestTime < 0.6 else {
            isBusy = false
            scheduleIdleCleanup()
            return
        }

        if let nextKey = nearest(in: plan.keyframes.filter { cache[$0] == nil }) {
            decodeKeyframe(nextKey)
            scheduleNext(after: 0)
            return
        }

        if activeGOP < 0 || nextDecodeIndex > endDecodeIndex {
            if activeGOP >= 0 {
                completedGOPs.insert(activeGOP)
            }
            guard let nextGOP = nearestPendingGroup() else {
                activeGOP = -1
                isBusy = false
                scheduleIdleCleanup()
                return
            }
            activeGOP = nextGOP
            nextDecodeIndex = nextGOP
            endDecodeIndex = plan.longGroups[nextGOP] ?? nextGOP
        }

        runGroupBatch()
        emitNearestCached()
        scheduleNext(after: 0)
    }

    private func scheduleNext(after delay: Double) {
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.step() }
        } else {
            queue.async { [weak self] in self?.step() }
        }
    }

    private func nearest(in candidates: [Int]) -> Int? {
        candidates.min {
            abs(Int(displayRank[$0]) - pointerRank) < abs(Int(displayRank[$1]) - pointerRank)
        }
    }

    private func nearestPendingGroup() -> Int? {
        var best: Int?
        var bestDist = Int.max
        for (key, endIdx) in plan.longGroups where !completedGOPs.contains(key) {
            let startRank = Int(displayRank[key])
            let endRank = Int(displayRank[endIdx])
            let dist = pointerRank < startRank ? (startRank - pointerRank)
                : (pointerRank > endRank ? (pointerRank - endRank) : 0)
            if dist < bestDist {
                bestDist = dist
                best = key
            }
        }
        return best
    }

    private func decodeKeyframe(_ key: Int) {
        if activeGOP >= 0 && nextDecodeIndex > activeGOP {
            nextDecodeIndex = activeGOP
        }
        if let img = decodeBatch([key]).first?.1 {
            cache[key] = img
            emitNearestCached()
        }
    }

    private func runGroupBatch() {
        let upper = min(nextDecodeIndex + Self.batchSize, endDecodeIndex + 1)
        let range = nextDecodeIndex..<upper
        nextDecodeIndex = upper
        if session == nil && range.lowerBound != activeGOP {
            nextDecodeIndex = activeGOP
            return
        }
        for (decodeIdx, img) in decodeBatch(Array(range)) {
            cache[decodeIdx] = img
        }
    }

    private func decodeBatch(_ indices: [Int]) -> [(Int, CGImage)] {
        if session == nil {
            session = index.makeThumbnailSession(width: thumbWidth, height: thumbHeight)
        }
        guard let session else { return [] }

        final class BatchCollector {
            let lock = NSLock()
            var images: [(Int, CGImage)] = []
            var failed = false
        }

        let collector = BatchCollector()
        let isSingle = (indices.count == 1)

        for decodeIdx in indices {
            guard let sampleBuffer = index.sampleBuffer(for: decodeIdx) else { continue }
            let wantOutput = isSingle || (plan.targets.contains(decodeIdx) && cache[decodeIdx] == nil)
            var flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
            if !wantOutput {
                flags.insert(._DoNotOutputFrame)
            }

            let status = VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sampleBuffer,
                flags: flags,
                infoFlagsOut: nil
            ) { decodeStatus, _, imageBuffer, _, _ in
                if decodeStatus != noErr && decodeStatus != kVTVideoDecoderReferenceMissingErr {
                    collector.lock.lock()
                    collector.failed = true
                    collector.lock.unlock()
                    return
                }
                guard wantOutput, decodeStatus == noErr, let imageBuffer else { return }
                var cgImage: CGImage?
                VTCreateCGImageFromCVPixelBuffer(imageBuffer, options: nil, imageOut: &cgImage)
                if let cgImage {
                    collector.lock.lock()
                    collector.images.append((decodeIdx, cgImage))
                    collector.lock.unlock()
                }
            }

            if status != noErr && status != kVTVideoDecoderReferenceMissingErr {
                collector.lock.lock()
                collector.failed = true
                collector.lock.unlock()
                break
            }
        }

        VTDecompressionSessionWaitForAsynchronousFrames(session)
        if collector.failed {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
            if activeGOP >= 0 {
                nextDecodeIndex = activeGOP
            }
        }
        return collector.images
    }

    private func scheduleIdleCleanup() {
        idleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isBusy else { return }
            if let s = self.session {
                VTDecompressionSessionInvalidate(s)
                self.session = nil
            }
            if self.activeGOP >= 0 {
                self.nextDecodeIndex = self.activeGOP
            }
            if CACurrentMediaTime() - self.lastRequestTime > 120 {
                self.cache.removeAll()
                self.adHocOrder.removeAll()
                self.completedGOPs.removeAll()
                self.activeGOP = -1
                self.lastShownKey = -1
            } else {
                self.queue.asyncAfter(deadline: .now() + 30) { [weak self] in
                    self?.scheduleIdleCleanup()
                }
            }
        }
        idleWorkItem = item
        queue.asyncAfter(deadline: .now() + 4, execute: item)
    }
}

/// Fallback preview thumbnailer using `AVAssetImageGenerator` for assets without a `MediaIndex`.
/// Coalesces rapid hover requests so only one generation runs at a time, backed by a bounded cache.
public final class AVAssetThumbnailer: ScrubPreviewSource {
    private let generator: AVAssetImageGenerator
    private let queue = DispatchQueue(label: "player.preview.av", qos: .userInitiated)
    private var cache: [Int: CGImage] = [:]
    private var cacheOrder: [Int] = []
    private static let maxCacheEntries = 120

    private var inFlight = false
    private var pendingBucket: Int?
    private var latestCompletion: (@MainActor (CGImage, Int) -> Void)?

    public var spacing: Double = 0

    public init(asset: AVAsset, maxSize: CGSize = CGSize(width: 384, height: 216)) {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = maxSize
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.75, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.75, preferredTimescale: 600)
        self.generator = gen
    }

    public func request(seconds: Double, completion: @escaping @MainActor (CGImage, Int) -> Void) {
        let bucket = max(0, Int((seconds * 2.0).rounded())) // 0.5 s granularity
        queue.async { [weak self] in
            guard let self else { return }
            self.latestCompletion = completion
            if let cached = self.cache[bucket] {
                Task { @MainActor in completion(cached, bucket) }
                return
            }
            // Emit nearest cached frame immediately while decoding the requested bucket.
            if let nearest = self.cache.keys.min(by: { abs($0 - bucket) < abs($1 - bucket) }),
               let img = self.cache[nearest] {
                Task { @MainActor in completion(img, nearest) }
            }
            if self.inFlight {
                self.pendingBucket = bucket
                return
            }
            self.generate(bucket: bucket)
        }
    }

    public func cancelAll() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingBucket = nil
            self.latestCompletion = nil
            self.generator.cancelAllCGImageGeneration()
        }
    }

    private func generate(bucket: Int) {
        inFlight = true
        let targetTime = CMTime(seconds: Double(bucket) / 2.0, preferredTimescale: 600)
        generator.generateCGImageAsynchronously(for: targetTime) { [weak self] cgImage, _, _ in
            guard let self else { return }
            self.queue.async {
                self.inFlight = false
                if let cgImage {
                    self.cache[bucket] = cgImage
                    self.cacheOrder.append(bucket)
                    while self.cacheOrder.count > Self.maxCacheEntries {
                        self.cache.removeValue(forKey: self.cacheOrder.removeFirst())
                    }
                    if let completion = self.latestCompletion {
                        Task { @MainActor in completion(cgImage, bucket) }
                    }
                }
                if let next = self.pendingBucket {
                    self.pendingBucket = nil
                    if let cached = self.cache[next], let completion = self.latestCompletion {
                        Task { @MainActor in completion(cached, next) }
                    } else {
                        self.generate(bucket: next)
                    }
                }
            }
        }
    }
}
