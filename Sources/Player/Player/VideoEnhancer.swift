import AppKit
import AVFoundation
import Combine
import Metal
import MetalFX

/// Real-time GPU video upscaling controller for Player.
/// Uses Apple's native `MTLFXSpatialScaler` on Apple Silicon when Hardware Super-Resolution is enabled,
/// and falls back to zero-copy `AVPlayerLayer` playback otherwise.
@MainActor
public final class VideoEnhancer: ObservableObject {
    public static let shared = VideoEnhancer()
    private static let autoSuperResKey = "Player_AutoSuperResolution"
    private static let intensityKey = "Player_VideoEnhancementIntensity"

    @Published public var isAutomaticSuperResolutionEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutomaticSuperResolutionEnabled, forKey: Self.autoSuperResKey)
            updateMetalFXState()
        }
    }

    /// Adjustable detail/sharpening intensity from 0.0 (pure MetalFX) to 1.0 (maximum).
    @Published public var intensity: Double {
        didSet {
            let clamped = max(0.0, min(1.0, intensity))
            if abs(clamped - intensity) > 0.0001 {
                intensity = clamped
                return
            }
            UserDefaults.standard.set(intensity, forKey: Self.intensityKey)
        }
    }

    @Published public private(set) var isMetalFXActive: Bool = false

    public let supportsMetalFX: Bool = {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXSpatialScalerDescriptor.supportsDevice(dev)
    }()

    private init() {
        self.isAutomaticSuperResolutionEnabled = UserDefaults.standard.object(forKey: Self.autoSuperResKey) as? Bool ?? true
        if let savedIntensity = UserDefaults.standard.object(forKey: Self.intensityKey) as? Double {
            self.intensity = max(0.0, min(1.0, savedIntensity))
        } else {
            self.intensity = 0.25
        }
        updateMetalFXState()
    }

    private func updateMetalFXState() {
        isMetalFXActive = isAutomaticSuperResolutionEnabled && supportsMetalFX
    }

    /// Ensures the fallback `AVPlayerLayer` remains unfiltered.
    public func register(playerLayer: AVPlayerLayer) {
        playerLayer.filters = nil
    }
}
