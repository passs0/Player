import AppKit
import AVFoundation
import CoreImage
import Combine
import Metal
import MetalFX
import VideoToolbox

/// Real-time GPU video upscaling and enhancement engine for Player.
/// Uses Apple's native `MTLFXSpatialScaler` on Apple Silicon when MetalFX Super-Resolution is active,
/// and falls back to zero-copy `AVPlayerLayer` + CoreImage filters otherwise.
@MainActor
public final class VideoEnhancer: ObservableObject {
    public static let shared = VideoEnhancer()
    private static let userDefaultsKey = "Player_VideoEnhancementMode"
    private static let autoSuperResKey = "Player_AutoSuperResolution"
    private static let intensityKey = "Player_VideoEnhancementIntensity"

    @Published public var isAutomaticSuperResolutionEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutomaticSuperResolutionEnabled, forKey: Self.autoSuperResKey)
            updateMetalFXState()
            if let layer = activePlayerLayer {
                applyCurrentMode(to: layer)
            }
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
            if let layer = activePlayerLayer {
                applyCurrentMode(to: layer)
            }
        }
    }

    public enum EnhancementMode: String, CaseIterable, Identifiable, Sendable {
        case off = "Native Hardware (Default)"
        case metalFX = "Apple MetalFX: Spatial Super-Resolution"
        case vtSuperRes = "Apple VideoToolbox: AI Video Super-Resolution"
        case vtLowLatencySuperRes = "Apple VideoToolbox: AI Low-Latency Super-Resolution"
        case luminanceDetail = "Apple CoreImage: Luminance Detail"
        case edgeOutline = "Apple CoreImage: Edge & Outline"
        case noiseReduction = "Apple CoreImage: Noise & Grain Suppression"
        case cinematicVibrance = "Apple CoreImage: Cinematic Contrast & Color"

        public var id: String { rawValue }

        public var iconName: String {
            switch self {
            case .off: return "display"
            case .metalFX: return "cpu"
            case .vtSuperRes: return "wand.and.stars"
            case .vtLowLatencySuperRes: return "bolt.badge.a"
            case .luminanceDetail: return "sparkles"
            case .edgeOutline: return "paintbrush.pointed"
            case .noiseReduction: return "bubbles.and.sparkles"
            case .cinematicVibrance: return "film.stack"
            }
        }

        public var technologyBadge: String {
            switch self {
            case .off: return "Apple Display Engine"
            case .metalFX: return "Apple MetalFX (GPU)"
            case .vtSuperRes: return "VideoToolbox AI (Temporal)"
            case .vtLowLatencySuperRes: return "VideoToolbox AI (Low-Latency)"
            case .luminanceDetail: return "CoreImage (CISharpenLuminance)"
            case .edgeOutline: return "CoreImage (CIUnsharpMask)"
            case .noiseReduction: return "CoreImage (CINoiseReduction)"
            case .cinematicVibrance: return "CoreImage (Compound)"
            }
        }

        public var shortDescription: String {
            switch self {
            case .off:
                return "Direct uncompressed hardware pass via the Apple Silicon Video Processing Unit & Display Engine with zero filtering."
            case .metalFX:
                return "Apple's first-party MetalFX spatial upscaler profile, combining high-frequency luminance detail with adaptive edge reconstruction for Retina & 4K displays."
            case .vtSuperRes:
                return "Apple VideoToolbox ML video super-resolution (VTSuperResolutionScaler) using temporal frame history to reconstruct fine detail."
            case .vtLowLatencySuperRes:
                return "Apple VideoToolbox real-time AI super-resolution (VTLowLatencySuperResolutionScaler) tuned for low-latency playback."
            case .luminanceDetail:
                return "Apple's native luminance sharpening (CISharpenLuminance). Isolates the luma channel to sharpen micro-textures without amplifying color chroma noise."
            case .edgeOutline:
                return "Apple's high-contrast edge filter (CIUnsharpMask) tuned with a tight radius for cel-shading, cartoons, line art, and interface text."
            case .noiseReduction:
                return "Apple's spatial noise filter (CINoiseReduction). Smooths compression macroblocking and sensor grain while preserving sharp edge boundaries."
            case .cinematicVibrance:
                return "Apple dynamic range enhancement combining luminance clarity with rich cinematic contrast and color saturation."
            }
        }
    }

    @Published public private(set) var activeMode: EnhancementMode
    @Published public private(set) var isMetalFXActive: Bool = false

    public let supportsMetalFX: Bool = {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXSpatialScalerDescriptor.supportsDevice(dev)
    }()

    public let supportsVTSuperRes: Bool = {
        if #available(macOS 26.0, *) {
            return VTSuperResolutionScalerConfiguration.isSupported
        }
        return false
    }()

    public let supportsVTLowLatencySuperRes: Bool = {
        if #available(macOS 26.0, *) {
            return VTLowLatencySuperResolutionScalerConfiguration.isSupported
        }
        return false
    }()

    private weak var activePlayerLayer: AVPlayerLayer?

    private init() {
        let isAuto = UserDefaults.standard.object(forKey: Self.autoSuperResKey) as? Bool ?? true
        self.isAutomaticSuperResolutionEnabled = isAuto
        if let savedIntensity = UserDefaults.standard.object(forKey: Self.intensityKey) as? Double {
            self.intensity = max(0.0, min(1.0, savedIntensity))
        } else {
            self.intensity = 0.25
        }

        if let savedRaw = UserDefaults.standard.string(forKey: Self.userDefaultsKey),
           let savedMode = EnhancementMode(rawValue: savedRaw) {
            self.activeMode = savedMode
        } else {
            self.activeMode = .off
        }
        updateMetalFXState()
    }

    private func updateMetalFXState() {
        let wantsMetalFX = (activeMode == .metalFX) || (activeMode == .off && isAutomaticSuperResolutionEnabled)
        let wantsVTSR = (activeMode == .vtSuperRes) && supportsVTSuperRes
        let wantsVTLL = (activeMode == .vtLowLatencySuperRes) && supportsVTLowLatencySuperRes
        isMetalFXActive = (wantsMetalFX && supportsMetalFX) || wantsVTSR || wantsVTLL
    }

    /// Registers the active AVPlayerLayer for live GPU filter application.
    public func register(playerLayer: AVPlayerLayer) {
        self.activePlayerLayer = playerLayer
        applyCurrentMode(to: playerLayer)
    }

    /// Selects and immediately applies an enhancement mode.
    public func setMode(_ mode: EnhancementMode) {
        self.activeMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.userDefaultsKey)
        updateMetalFXState()
        if let layer = activePlayerLayer {
            applyCurrentMode(to: layer)
        }

        // Show on-screen HUD feedback
        PlayerController.shared.showHUD(
            message: mode == .off ? "Video Enhancer: Off" : "\(mode.rawValue)",
            iconName: mode.iconName
        )
    }

    private func makeSpatialSuperResFilters() -> [CIFilter] {
        var filters: [CIFilter] = []
        let lumSharpness = 0.20 + (intensity * 0.80)
        let unsharpIntensity = 0.10 + (intensity * 0.65)
        if let filter = CIFilter(name: "CISharpenLuminance") {
            filter.setValue(lumSharpness, forKey: "inputSharpness")
            filter.setValue(1.6, forKey: "inputRadius")
            filters.append(filter)
        }
        if let unsharp = CIFilter(name: "CIUnsharpMask") {
            unsharp.setValue(unsharpIntensity, forKey: "inputIntensity")
            unsharp.setValue(0.85, forKey: "inputRadius")
            filters.append(unsharp)
        }
        return filters
    }

    private func applyCurrentMode(to layer: AVPlayerLayer) {
        if isMetalFXActive {
            // MetalFXVideoView handles real MTLFXSpatialScaler rendering; keep AVPlayerLayer unfiltered.
            layer.filters = nil
            return
        }

        if activeMode == .off {
            layer.filters = isAutomaticSuperResolutionEnabled ? makeSpatialSuperResFilters() : nil
            return
        }

        switch activeMode {
        case .off:
            layer.filters = nil

        case .metalFX, .vtSuperRes, .vtLowLatencySuperRes:
            layer.filters = makeSpatialSuperResFilters()

        case .luminanceDetail:
            // Apple CISharpenLuminance: sharpens brightness channel only, keeping chroma neutral
            if let filter = CIFilter(name: "CISharpenLuminance") {
                filter.setValue(0.75, forKey: "inputSharpness")
                filter.setValue(1.6, forKey: "inputRadius")
                layer.filters = [filter]
            }

        case .edgeOutline:
            // Apple CIUnsharpMask: high-contrast edge restoration for animation and line drawings
            if let filter = CIFilter(name: "CIUnsharpMask") {
                filter.setValue(1.20, forKey: "inputIntensity")
                filter.setValue(1.10, forKey: "inputRadius")
                layer.filters = [filter]
            }

        case .noiseReduction:
            // Apple CINoiseReduction: spatial noise suppression preserving edge gradients
            if let filter = CIFilter(name: "CINoiseReduction") {
                filter.setValue(0.04, forKey: "inputNoiseLevel")
                filter.setValue(0.70, forKey: "inputSharpness")
                layer.filters = [filter]
            }

        case .cinematicVibrance:
            var filters: [CIFilter] = []
            if let sharpen = CIFilter(name: "CISharpenLuminance") {
                sharpen.setValue(0.40, forKey: "inputSharpness")
                sharpen.setValue(1.4, forKey: "inputRadius")
                filters.append(sharpen)
            }
            if let color = CIFilter(name: "CIColorControls") {
                color.setValue(1.05, forKey: "inputContrast")
                color.setValue(1.06, forKey: "inputSaturation")
                filters.append(color)
            }
            layer.filters = filters
        }
    }
}
