import AppKit
import AVFoundation
import CoreVideo
import Metal
import MetalFX
import MetalKit

/// Real-time Apple Silicon MetalFX (`MTLFXSpatialScaler`) video renderer.
/// Upscales decoded `CVPixelBuffer` frames (`64RGBAHalf` / `rgba16Float`) directly on the GPU,
/// preserving both SDR and 10-bit+ HDR headroom, with Fit/Fill aspect support and optional CAS detail.
@MainActor
public final class MetalFXVideoView: MTKView, MTKViewDelegate {
    private let mtlDevice: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?
    private var pipelineState: MTLRenderPipelineState?

    private var spatialScaler: MTLFXSpatialScaler?
    private var upscaledTexture: MTLTexture?
    private var scalerKey: ScalerKey?

    private weak var lastVideoOutput: AVPlayerItemVideoOutput?
    private var cachedCVTexture: CVMetalTexture?
    private var cachedInputTexture: MTLTexture?
    private var cachedIsHDR: Bool = false
    private var needsRedraw: Bool = false

    private struct ScalerKey: Equatable {
        let inW: Int
        let inH: Int
        let outW: Int
        let outH: Int
        let isHDR: Bool
    }

    private struct Uniforms {
        var scaleX: Float
        var scaleY: Float
        var texelX: Float
        var texelY: Float
        var sharpness: Float
    }

    public static func make(frame: NSRect) -> MetalFXVideoView? {
        guard let dev = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(dev),
              let queue = dev.makeCommandQueue() else {
            return nil
        }
        return MetalFXVideoView(frame: frame, device: dev, queue: queue)
    }

    private init(frame: NSRect, device dev: MTLDevice, queue: MTLCommandQueue) {
        self.mtlDevice = dev
        self.commandQueue = queue
        super.init(frame: frame, device: dev)

        self.delegate = self
        self.colorPixelFormat = .rgba16Float
        self.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        self.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        self.framebufferOnly = true
        self.autoResizeDrawable = true
        self.preferredFramesPerSecond = 60
        self.isPaused = false
        self.enableSetNeedsDisplay = false

        if let metalLayer = self.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = false
            metalLayer.isOpaque = true
        }

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
        buildRenderPipeline()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func triggerRedraw() {
        needsRedraw = true
        if isPaused && !isHidden {
            draw()
        }
    }

    public func resetFrameCache() {
        cachedCVTexture = nil
        cachedInputTexture = nil
        needsRedraw = true
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        // Let clicks, drags, and hover events pass straight through to NativePlayerNSView / SwiftUI
        nil
    }

    private func buildRenderPipeline() {
        let msl = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float scaleX;
            float scaleY;
            float texelX;
            float texelY;
            float sharpness;
        };

        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };

        vertex VertexOut metalfx_vertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]]) {
            const float2 pos[4] = {
                float2(-1.0, -1.0),
                float2( 1.0, -1.0),
                float2(-1.0,  1.0),
                float2( 1.0,  1.0)
            };
            const float2 uv[4] = {
                float2(0.0, 1.0),
                float2(1.0, 1.0),
                float2(0.0, 0.0),
                float2(1.0, 0.0)
            };
            VertexOut out;
            out.position = float4(pos[vid].x * u.scaleX, pos[vid].y * u.scaleY, 0.0, 1.0);
            out.texCoord = uv[vid];
            return out;
        }

        fragment float4 metalfx_fragment(VertexOut in [[stage_in]],
                                         texture2d<float> tex [[texture(0)]],
                                         constant Uniforms& u [[buffer(0)]]) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float4 c = tex.sample(s, in.texCoord);
            if (u.sharpness <= 0.001) {
                return c;
            }
            float3 n = tex.sample(s, in.texCoord + float2(0.0, -u.texelY)).rgb;
            float3 s_ = tex.sample(s, in.texCoord + float2(0.0,  u.texelY)).rgb;
            float3 e = tex.sample(s, in.texCoord + float2( u.texelX, 0.0)).rgb;
            float3 w = tex.sample(s, in.texCoord + float2(-u.texelX, 0.0)).rgb;

            float3 mn = min(c.rgb, min(min(n, s_), min(e, w)));
            float3 mx = max(c.rgb, max(max(n, s_), max(e, w)));
            float3 lap = (n + s_ + e + w) * 0.25 - c.rgb;
            float3 sharpened = clamp(c.rgb - lap * u.sharpness, mn, mx);
            return float4(sharpened, c.a);
        }
        """

        guard let lib = try? mtlDevice.makeLibrary(source: msl, options: nil),
              let vfn = lib.makeFunction(name: "metalfx_vertex"),
              let ffn = lib.makeFunction(name: "metalfx_fragment") else {
            return
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        pipelineState = try? mtlDevice.makeRenderPipelineState(descriptor: desc)
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        needsRedraw = true
    }

    public func draw(in view: MTKView) {
        guard !isHidden,
              let pipelineState,
              let output = PlayerController.shared.videoOutput else {
            return
        }

        if lastVideoOutput !== output {
            lastVideoOutput = output
            cachedCVTexture = nil
            cachedInputTexture = nil
        }

        let hostItemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        var pulledNewFrame = false

        if hostItemTime.isValid && !hostItemTime.isIndefinite && output.hasNewPixelBuffer(forItemTime: hostItemTime),
           let pb = output.copyPixelBuffer(forItemTime: hostItemTime, itemTimeForDisplay: nil) {
            updateInputTexture(from: pb)
            pulledNewFrame = true
        } else if cachedInputTexture == nil,
                  let itemTime = PlayerController.shared.player.currentItem?.currentTime(),
                  itemTime.isValid && !itemTime.isIndefinite,
                  let pb = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
            updateInputTexture(from: pb)
            pulledNewFrame = true
        }

        guard pulledNewFrame || needsRedraw,
              let inputTex = cachedInputTexture else {
            return
        }
        needsRedraw = false

        let drawW = Int(drawableSize.width)
        let drawH = Int(drawableSize.height)
        guard drawW > 0, drawH > 0, inputTex.width > 0, inputTex.height > 0 else { return }

        let isLetterboxed = PlayerController.shared.isLetterboxed
        let srcAspect = Float(inputTex.width) / Float(inputTex.height)
        let dstAspect = Float(drawW) / Float(drawH)

        let targetW: Int
        let targetH: Int
        let scaleX: Float
        let scaleY: Float

        if isLetterboxed {
            if srcAspect > dstAspect {
                targetW = drawW
                targetH = max(1, Int(round(Float(drawW) / srcAspect)))
                scaleX = 1.0
                scaleY = Float(targetH) / Float(drawH)
            } else {
                targetH = drawH
                targetW = max(1, Int(round(Float(drawH) * srcAspect)))
                scaleX = Float(targetW) / Float(drawW)
                scaleY = 1.0
            }
        } else {
            if srcAspect > dstAspect {
                targetH = drawH
                targetW = max(1, Int(round(Float(drawH) * srcAspect)))
                scaleX = Float(targetW) / Float(drawW)
                scaleY = 1.0
            } else {
                targetW = drawW
                targetH = max(1, Int(round(Float(drawW) / srcAspect)))
                scaleX = 1.0
                scaleY = Float(targetH) / Float(drawH)
            }
        }

        guard let cmdBuf = commandQueue.makeCommandBuffer() else { return }

        var displayTex: MTLTexture = inputTex
        if targetW > inputTex.width || targetH > inputTex.height {
            if let scaler = ensureScaler(inW: inputTex.width, inH: inputTex.height, outW: targetW, outH: targetH, isHDR: cachedIsHDR),
               let outTex = upscaledTexture {
                scaler.colorTexture = inputTex
                scaler.outputTexture = outTex
                scaler.encode(commandBuffer: cmdBuf)
                displayTex = outTex
            }
        }

        guard let renderPass = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: renderPass) else {
            return
        }

        var uniforms = Uniforms(
            scaleX: scaleX,
            scaleY: scaleY,
            texelX: 1.0 / Float(max(1, displayTex.width)),
            texelY: 1.0 / Float(max(1, displayTex.height)),
            sharpness: Float(VideoEnhancer.shared.intensity) * 0.65
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(displayTex, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    private func updateInputTexture(from pixelBuffer: CVPixelBuffer) {
        guard let cache = textureCache else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return }

        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .rgba16Float,
            w,
            h,
            0,
            &cvTex
        )
        guard status == kCVReturnSuccess, let wrapped = cvTex, let tex = CVMetalTextureGetTexture(wrapped) else {
            return
        }

        let transfer = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String
        let isPQ = transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        let isHLG = transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
        let isLinear = transfer == (kCVImageBufferTransferFunction_Linear as String)
        cachedIsHDR = isPQ || isHLG || isLinear

        let targetColorSpace: CGColorSpace?
        if isPQ {
            targetColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        } else if isHLG {
            targetColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        } else if isLinear {
            targetColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        } else if let attachments = CVBufferCopyAttachments(pixelBuffer, .shouldPropagate) {
            targetColorSpace = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue()
                ?? CGColorSpace(name: CGColorSpace.sRGB)
        } else {
            targetColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        }

        if let cs = targetColorSpace, self.colorspace !== cs {
            self.colorspace = cs
        }
        if let metalLayer = self.layer as? CAMetalLayer, metalLayer.wantsExtendedDynamicRangeContent != cachedIsHDR {
            metalLayer.wantsExtendedDynamicRangeContent = cachedIsHDR
        }

        cachedCVTexture = wrapped
        cachedInputTexture = tex
    }

    private func ensureScaler(inW: Int, inH: Int, outW: Int, outH: Int, isHDR: Bool) -> MTLFXSpatialScaler? {
        let key = ScalerKey(inW: inW, inH: inH, outW: outW, outH: outH, isHDR: isHDR)
        if key == scalerKey, let existing = spatialScaler {
            return existing
        }

        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = inW
        desc.inputHeight = inH
        desc.outputWidth = outW
        desc.outputHeight = outH
        desc.colorTextureFormat = .rgba16Float
        desc.outputTextureFormat = .rgba16Float
        desc.colorProcessingMode = isHDR ? .hdr : .perceptual

        guard let newScaler = desc.makeSpatialScaler(device: mtlDevice) else {
            return nil
        }

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: outW,
            height: outH,
            mipmapped: false
        )
        texDesc.storageMode = .private
        texDesc.usage = [.renderTarget, .shaderRead]

        guard let outTex = mtlDevice.makeTexture(descriptor: texDesc) else {
            return nil
        }

        spatialScaler = newScaler
        upscaledTexture = outTex
        scalerKey = key
        return newScaler
    }
}
