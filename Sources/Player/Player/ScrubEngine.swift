import CoreMedia
import Foundation
import QuartzCore
import VideoToolbox

/// Byte-bounded LRU cache of decoded `CVPixelBuffer` frames.
public final class DecodedFrameCache {
    private struct Entry {
        let pixelBuffer: CVPixelBuffer
        let byteSize: Int
        var lastUsedTick: UInt64
    }

    private var entries: [Int: Entry] = [:]
    private var tick: UInt64 = 0
    public private(set) var usedBytes: Int = 0
    public let budgetBytes: Int

    public init(budgetBytes: Int) {
        self.budgetBytes = max(4 * 1024 * 1024, budgetBytes)
    }

    public func peek(_ key: Int) -> CVPixelBuffer? {
        entries[key]?.pixelBuffer
    }

    public func get(_ key: Int) -> CVPixelBuffer? {
        guard var entry = entries[key] else { return nil }
        tick &+= 1
        entry.lastUsedTick = tick
        entries[key] = entry
        return entry.pixelBuffer
    }

    public func put(_ key: Int, _ pixelBuffer: CVPixelBuffer) {
        if entries[key] != nil { return }
        let size = max(1, CVPixelBufferGetDataSize(pixelBuffer))
        tick &+= 1
        entries[key] = Entry(pixelBuffer: pixelBuffer, byteSize: size, lastUsedTick: tick)
        usedBytes += size

        while usedBytes > budgetBytes,
              let victimKey = entries.min(by: { $0.value.lastUsedTick < $1.value.lastUsedTick })?.key,
              let removed = entries.removeValue(forKey: victimKey) {
            usedBytes -= removed.byteSize
        }
    }

    public func removeAll() {
        entries.removeAll()
        usedBytes = 0
    }
}

/// Cleanroom dual-lane `VideoToolbox` chase engine for instant timeline scrubbing and frame stepping.
/// Redirects a single background decode loop toward the latest requested frame without queueing stale seeks,
/// displays intermediate frames that are closer than what is currently shown, and pre-decodes the next GOP's
/// keyframe on a spare hardware session while dragging.
public final class ScrubEngine {
    public let index: MediaIndex
    /// Invoked on the decode/output thread whenever a closer frame is ready to show.
    public var onFrame: ((CVPixelBuffer, Int, Bool) -> Void)?
    /// Invoked when a target frame cannot be decoded after retries.
    public var onFail: ((Int) -> Void)?

    private final class DecoderLane {
        let session: VTDecompressionSession
        var gopStart: Int = -1
        var nextIndex: Int = -1
        var lastUsedTick: Int = 0
        var isBroken: Bool = false

        init(session: VTDecompressionSession) {
            self.session = session
        }
    }

    private let stateLock = NSLock()
    private let outputLock = NSLock()
    private let wakeSemaphore = DispatchSemaphore(value: 0)

    private var alive = true
    private var targetFrame = -1
    private var generation = 0
    private var direction = 0
    private var lastSeekTimestamp = 0.0
    private var previousSeekTimestamp = 0.0
    private var warmRequested = false
    private var lastWarmTimestamp = 0.0
    private var isIdle = true
    private var prefetchQueue: [Int] = []

    // Guarded by outputLock
    private var shownFrame = -1
    private let frameCache: DecodedFrameCache

    // Decode-thread-only state
    private var lanes: [DecoderLane] = []
    private var laneTick = 0
    private var failedGeneration = -1
    private var retryCount = 0
    private var restartTarget = -1
    private var restartCount = 0
    private var failedPrefetchFrame = -1

    private var chaseThread: Thread?

    public static func canDecode(_ index: MediaIndex) -> Bool {
        let codec = CMFormatDescriptionGetMediaSubType(index.formatDescription)
        if codec == kCMVideoCodecType_AV1 && !VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) {
            return false
        }
        var probeSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: index.formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: nil,
            outputCallback: nil,
            decompressionSessionOut: &probeSession
        )
        guard status == noErr, let probeSession else { return false }
        VTDecompressionSessionInvalidate(probeSession)
        return true
    }

    public init?(index: MediaIndex, cacheMB: Int = 32) {
        self.index = index
        self.frameCache = DecodedFrameCache(budgetBytes: cacheMB << 20)
        guard Self.canDecode(index) else { return nil }

        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.qualityOfService = .userInteractive
        thread.name = "player.scrub.chase"
        self.chaseThread = thread
        thread.start()
    }

    deinit {
        stop()
        releaseAllLanes()
    }

    /// Redirects the chase engine toward `decodeIndex`. Returns immediately.
    public func seek(toFrame decodeIndex: Int) {
        let clamped = max(0, min(decodeIndex, index.samples.count - 1))
        stateLock.lock()
        if clamped != targetFrame {
            direction = clamped > targetFrame ? 1 : -1
        }
        previousSeekTimestamp = lastSeekTimestamp
        lastSeekTimestamp = CACurrentMediaTime()
        targetFrame = clamped
        generation &+= 1
        stateLock.unlock()
        wakeSemaphore.signal()
    }

    public func seek(toSeconds seconds: Double) {
        seek(toFrame: index.frameIndex(at: seconds))
    }

    /// Signals that the user stopped dragging so the engine switches to full batch sizes for exact landing.
    public func settle() {
        stateLock.lock()
        lastSeekTimestamp = 0
        previousSeekTimestamp = 0
        stateLock.unlock()
        wakeSemaphore.signal()
    }

    /// Pre-creates a decoder session when the pointer enters the scrubber bar.
    public func warm() {
        stateLock.lock()
        let now = CACurrentMediaTime()
        guard now - lastWarmTimestamp > 0.5 else {
            stateLock.unlock()
            return
        }
        lastWarmTimestamp = now
        warmRequested = true
        stateLock.unlock()
        wakeSemaphore.signal()
    }

    /// Enables background keyframe prefetching while paused; clears decoded cache when active playback resumes.
    public func setIdle(_ idle: Bool) {
        stateLock.lock()
        isIdle = idle
        stateLock.unlock()
        if idle {
            wakeSemaphore.signal()
        } else {
            outputLock.lock()
            frameCache.removeAll()
            shownFrame = -1
            outputLock.unlock()
        }
    }

    public func prefetch(_ frames: [Int]) {
        stateLock.lock()
        prefetchQueue = frames
        stateLock.unlock()
        wakeSemaphore.signal()
    }

    public func stop() {
        stateLock.lock()
        let wasAlive = alive
        alive = false
        stateLock.unlock()
        if wasAlive {
            wakeSemaphore.signal()
        }
    }

    // MARK: - Chase Loop

    private var isActivelyMoving: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let now = CACurrentMediaTime()
        return (now - lastSeekTimestamp < 0.06) && (lastSeekTimestamp - previousSeekTimestamp < 0.35)
    }

    private func snapshotState() -> (target: Int, gen: Int, alive: Bool, warm: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let warm = warmRequested
        warmRequested = false
        return (targetFrame, generation, alive, warm)
    }

    private func currentShownFrame() -> Int {
        outputLock.lock()
        defer { outputLock.unlock() }
        return shownFrame
    }

    private func ptsDistance(_ a: Int, _ b: Int) -> Int64 {
        abs(index.samples[a].pts - index.samples[b].pts)
    }

    /// Caller must hold `outputLock`.
    private func offerFrame(_ pixelBuffer: CVPixelBuffer, decodeIndex: Int) {
        stateLock.lock()
        let currentTarget = targetFrame
        stateLock.unlock()
        guard currentTarget >= 0 else { return }

        if shownFrame >= 0, decodeIndex != currentTarget,
           ptsDistance(decodeIndex, currentTarget) >= ptsDistance(shownFrame, currentTarget) {
            return
        }
        shownFrame = decodeIndex
        onFrame?(pixelBuffer, decodeIndex, decodeIndex == currentTarget)
    }

    private func nextPrefetchTarget() -> Int? {
        stateLock.lock()
        let list = prefetchQueue
        let idle = isIdle
        let target = targetFrame
        stateLock.unlock()

        guard idle else { return nil }
        outputLock.lock()
        defer { outputLock.unlock() }

        if let explicit = list.first(where: { frameCache.peek($0) == nil }) {
            return explicit
        }
        // Warm nearest uncached keyframes outward up to 60% of the cache budget.
        guard frameCache.usedBytes < frameCache.budgetBytes * 6 / 10, target >= 0 else {
            return nil
        }
        let targetPTS = index.samples[target].pts
        return index.keyframeIndices
            .filter { frameCache.peek($0) == nil }
            .min { abs(index.samples[$0].pts - targetPTS) < abs(index.samples[$1].pts - targetPTS) }
    }

    private func isWantedFrame(_ decodeIndex: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return decodeIndex == targetFrame || prefetchQueue.contains(decodeIndex)
    }

    private func runLoop() {
        while true {
            let state = snapshotState()
            if !state.alive {
                releaseAllLanes()
                return
            }
            if state.warm {
                ensureLanes(1)
            }
            if state.target < 0 {
                if wakeSemaphore.wait(timeout: .now() + 1.5) == .timedOut {
                    releaseAllLanes()
                }
                continue
            }

            outputLock.lock()
            let alreadyShown = (shownFrame == state.target)
            let cached = alreadyShown ? nil : frameCache.get(state.target)
            if let cached {
                offerFrame(cached, decodeIndex: state.target)
            }
            outputLock.unlock()

            if alreadyShown || cached != nil || state.gen == failedGeneration {
                if alreadyShown, let prefetchFrame = nextPrefetchTarget(), prefetchFrame != failedPrefetchFrame {
                    chase(toward: prefetchFrame, gen: state.gen, isPrefetch: true)
                } else if wakeSemaphore.wait(timeout: .now() + 1.5) == .timedOut {
                    releaseAllLanes()
                }
                continue
            }

            chase(toward: state.target, gen: state.gen, isPrefetch: false)
        }
    }

    private func ensureLanes(_ count: Int) {
        while lanes.count < count, let session = index.makeDecompressionSession(realTime: false) {
            lanes.append(DecoderLane(session: session))
        }
    }

    private func releaseAllLanes() {
        guard !lanes.isEmpty else { return }
        for lane in lanes {
            VTDecompressionSessionWaitForAsynchronousFrames(lane.session)
            VTDecompressionSessionInvalidate(lane.session)
        }
        lanes.removeAll()
    }

    private func dropBrokenLanes() -> Bool {
        outputLock.lock()
        let broken = lanes.filter(\.isBroken)
        outputLock.unlock()
        guard !broken.isEmpty else { return false }

        for lane in broken {
            VTDecompressionSessionInvalidate(lane.session)
        }
        lanes.removeAll { candidate in broken.contains { $0 === candidate } }
        return true
    }

    private func feedSample(_ decodeIndex: Int, to lane: DecoderLane) {
        guard let sampleBuffer = index.sampleBuffer(for: decodeIndex) else { return }
        let keepKeyframe = index.samples[decodeIndex].isSync

        let status = VTDecompressionSessionDecodeFrame(
            lane.session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil
        ) { [weak self, weak lane] decodeStatus, _, imageBuffer, _, _ in
            guard let self else { return }
            if decodeStatus == kVTVideoDecoderReferenceMissingErr {
                return
            }
            if decodeStatus != noErr {
                self.outputLock.lock()
                lane?.isBroken = true
                self.outputLock.unlock()
                return
            }
            guard let imageBuffer else { return }
            self.outputLock.lock()
            if keepKeyframe || self.isWantedFrame(decodeIndex) {
                self.frameCache.put(decodeIndex, imageBuffer)
            }
            self.offerFrame(imageBuffer, decodeIndex: decodeIndex)
            self.outputLock.unlock()
        }

        if status != noErr && status != kVTVideoDecoderReferenceMissingErr {
            outputLock.lock()
            lane.isBroken = true
            outputLock.unlock()
        }
    }

    private func chase(toward target: Int, gen: Int, isPrefetch: Bool) {
        let gopStart = index.gopStart(for: target)

        if dropBrokenLanes() {
            if restartTarget == target {
                restartCount += 1
            } else {
                restartTarget = target
                restartCount = 1
            }
            if restartCount > 3 {
                restartTarget = -1
                restartCount = 0
                retryCount = 0
                if isPrefetch {
                    failedPrefetchFrame = target
                } else if snapshotState().gen == gen {
                    failedGeneration = gen
                    onFail?(target)
                }
                return
            }
        }

        ensureLanes(1)
        guard !lanes.isEmpty else { return }

        let activeLane: DecoderLane
        if let reusable = lanes.first(where: { $0.gopStart == gopStart && $0.nextIndex >= 0 && $0.nextIndex <= target }) {
            activeLane = reusable
        } else {
            activeLane = lanes.min { $0.lastUsedTick < $1.lastUsedTick }!
            activeLane.gopStart = gopStart
            activeLane.nextIndex = gopStart
            outputLock.lock()
            if let keyPX = frameCache.get(gopStart) {
                offerFrame(keyPX, decodeIndex: gopStart)
            }
            outputLock.unlock()
        }

        laneTick &+= 1
        activeLane.lastUsedTick = laneTick

        let moving = isActivelyMoving
        let batchLimit = moving ? 4 : 12
        var fed = 0
        var idx = activeLane.nextIndex

        while idx <= target && fed < batchLimit {
            if isPrefetch {
                stateLock.lock()
                let t = targetFrame
                stateLock.unlock()
                if t != currentShownFrame() {
                    activeLane.nextIndex = idx
                    return
                }
            }
            if idx != target && index.isDroppable(idx) {
                idx += 1
                continue
            }
            feedSample(idx, to: activeLane)
            fed += 1
            idx += 1
        }

        if fed > 0 && moving {
            VTDecompressionSessionFinishDelayedFrames(activeLane.session)
        }
        activeLane.nextIndex = idx

        if !isPrefetch && moving {
            speculateNextGOP(from: gopStart, excluding: activeLane)
        }

        if idx > target {
            VTDecompressionSessionWaitForAsynchronousFrames(activeLane.session)
            outputLock.lock()
            let reached = isPrefetch ? (frameCache.peek(target) != nil) : (shownFrame == target)
            outputLock.unlock()

            if !reached {
                if dropBrokenLanes(), retryCount < 2 {
                    retryCount += 1
                } else if isPrefetch {
                    failedPrefetchFrame = target
                    retryCount = 0
                } else if snapshotState().gen == gen {
                    failedGeneration = gen
                    retryCount = 0
                    onFail?(target)
                }
            } else {
                retryCount = 0
                restartTarget = -1
                restartCount = 0
            }
        }
    }

    private func speculateNextGOP(from currentGOPStart: Int, excluding activeLane: DecoderLane) {
        stateLock.lock()
        let dir = direction
        stateLock.unlock()
        guard dir != 0,
              let keyPos = index.keyframeIndices.firstIndex(of: currentGOPStart) else {
            return
        }
        let nextKeyPos = keyPos + dir
        guard index.keyframeIndices.indices.contains(nextKeyPos) else { return }
        let nextGOP = index.keyframeIndices[nextKeyPos]
        guard !lanes.contains(where: { $0.gopStart == nextGOP }) else { return }

        ensureLanes(2)
        guard let spare = lanes.first(where: { $0 !== activeLane }) else { return }
        spare.gopStart = nextGOP
        feedSample(nextGOP, to: spare)
        spare.nextIndex = nextGOP + 1
        VTDecompressionSessionFinishDelayedFrames(spare.session)
    }
}
