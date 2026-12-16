import AppKit
import AVFoundation
import CoreVideo
import Metal
import MetalFX
import MetalKit
import VideoToolbox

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

    private var vtProcessor: AnyObject?
    private var vtSessionKey: VTSessionKey?
    private var vtModelDownloadRequested: Bool = false
    private var vtPrevSrcPB: CVPixelBuffer?
    private var vtPrevDstPB: CVPixelBuffer?
    private var vtSrc420PB: CVPixelBuffer?
    private var vtDst420PB: CVPixelBuffer?
    private var vtDstRGBAPB: CVPixelBuffer?
    private var rgbaToNV12Pipeline: MTLComputePipelineState?
    private var nv12ToRGBAPipeline: MTLComputePipelineState?

    private weak var lastVideoOutput: AVPlayerItemVideoOutput?
    private var cachedCVTexture: CVMetalTexture?
    private var cachedInputTexture: MTLTexture?
    private var cachedPixelBuffer: CVPixelBuffer?
    private var cachedIsHDR: Bool = false
    private var needsRedraw: Bool = false

    private struct ScalerKey: Equatable {
        let inW: Int
        let inH: Int
        let outW: Int
        let outH: Int
        let isHDR: Bool
    }

    private struct VTSessionKey: Equatable {
        let mode: VideoEnhancer.EnhancementMode
        let inW: Int
        let inH: Int
        let scale: Float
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
        cachedPixelBuffer = nil
        vtPrevSrcPB = nil
        vtPrevDstPB = nil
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

        kernel void rgba16f_to_nv12(texture2d<float, access::read> src [[texture(0)]],
                                    texture2d<float, access::write> yOut [[texture(1)]],
                                    texture2d<float, access::write> uvOut [[texture(2)]],
                                    uint2 gid [[thread_position_in_grid]]) {
            uint w = yOut.get_width();
            uint h = yOut.get_height();
            uint2 base = gid * 2;
            if (base.x >= w || base.y >= h) return;

            const float3 yCoeff = float3(0.2126, 0.7152, 0.0722);
            float3 avg = float3(0.0);
            int count = 0;
            for (uint dy = 0; dy < 2; dy++) {
                for (uint dx = 0; dx < 2; dx++) {
                    uint2 p = base + uint2(dx, dy);
                    if (p.x < w && p.y < h) {
                        float3 rgb = clamp(src.read(p).rgb, 0.0, 1.0);
                        float y = dot(rgb, yCoeff) * (219.0 / 255.0) + (16.0 / 255.0);
                        yOut.write(float4(y, 0, 0, 1), p);
                        avg += rgb;
                        count++;
                    }
                }
            }
            avg /= float(max(count, 1));
            float yAvg = dot(avg, yCoeff);
            float cb = (avg.b - yAvg) / 1.8556 * (224.0 / 255.0) + 0.5;
            float cr = (avg.r - yAvg) / 1.5748 * (224.0 / 255.0) + 0.5;
            uvOut.write(float4(cb, cr, 0, 1), gid);
        }

        kernel void nv12_to_rgba16f(texture2d<float, access::read> yIn [[texture(0)]],
                                    texture2d<float, access::sample> uvIn [[texture(1)]],
                                    texture2d<float, access::write> dst [[texture(2)]],
                                    uint2 gid [[thread_position_in_grid]]) {
            uint w = dst.get_width();
            uint h = dst.get_height();
            if (gid.x >= w || gid.y >= h) return;
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 uvCoord = (float2(gid) + 0.5) / float2(w, h);
            float y = (yIn.read(gid).r - (16.0 / 255.0)) * (255.0 / 219.0);
            float2 cbcr = (uvIn.sample(s, uvCoord).rg - 0.5) * (255.0 / 224.0);
            float r = y + 1.5748 * cbcr.y;
            float g = y - 0.1873 * cbcr.x - 0.4681 * cbcr.y;
            float b = y + 1.8556 * cbcr.x;
            dst.write(float4(clamp(float3(r, g, b), 0.0, 1.0), 1.0), gid);
        }
        """

        guard let lib = try? mtlDevice.makeLibrary(source: msl, options: nil),
              let vfn = lib.makeFunction(name: "metalfx_vertex"),
              let ffn = lib.makeFunction(name: "metalfx_fragment") else {
            return
        }

        if let k1 = lib.makeFunction(name: "rgba16f_to_nv12") {
            rgbaToNV12Pipeline = try? mtlDevice.makeComputePipelineState(function: k1)
        }
        if let k2 = lib.makeFunction(name: "nv12_to_rgba16f") {
            nv12ToRGBAPipeline = try? mtlDevice.makeComputePipelineState(function: k2)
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
            let mode = VideoEnhancer.shared.activeMode
            var vtOutTex: MTLTexture? = nil
            if mode == .vtSuperRes || mode == .vtLowLatencySuperRes {
                vtOutTex = encodeVideoToolboxUpscale(
                    mode: mode,
                    inputTex: inputTex,
                    inputPB: cachedPixelBuffer,
                    targetW: targetW,
                    targetH: targetH,
                    cmdBuf: cmdBuf,
                    isNewFrame: pulledNewFrame
                )
            }
            if let vtOutTex {
                displayTex = vtOutTex
            } else if let scaler = ensureScaler(inW: inputTex.width, inH: inputTex.height, outW: targetW, outH: targetH, isHDR: cachedIsHDR),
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
        cachedPixelBuffer = pixelBuffer
    }

    private func encodeVideoToolboxUpscale(
        mode: VideoEnhancer.EnhancementMode,
        inputTex: MTLTexture,
        inputPB: CVPixelBuffer?,
        targetW: Int,
        targetH: Int,
        cmdBuf: MTLCommandBuffer,
        isNewFrame: Bool
    ) -> MTLTexture? {
        guard #available(macOS 26.0, *) else { return nil }
        let inW = inputTex.width
        let inH = inputTex.height

        if mode == .vtLowLatencySuperRes {
            guard VTLowLatencySuperResolutionScalerConfiguration.isSupported,
                  let toNV12 = rgbaToNV12Pipeline,
                  let toRGBA = nv12ToRGBAPipeline else { return nil }
            let scales = VTLowLatencySuperResolutionScalerConfiguration
                .supportedScaleFactors(frameWidth: inW, frameHeight: inH)
                .sorted()
            guard !scales.isEmpty else { return nil }
            let desired = max(Float(targetW) / Float(inW), Float(targetH) / Float(inH))
            let chosenScale = scales.first(where: { $0 >= desired }) ?? scales.last!
            let outW = Int(round(Float(inW) * chosenScale))
            let outH = Int(round(Float(inH) * chosenScale))
            let key = VTSessionKey(mode: mode, inW: inW, inH: inH, scale: chosenScale)
            if vtSessionKey != key || vtProcessor == nil {
                if let oldProc = vtProcessor as? VTFrameProcessor { oldProc.endSession() }
                let cfg = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: inW, frameHeight: inH, scaleFactor: chosenScale)
                let proc = VTFrameProcessor()
                do {
                    try proc.startSession(configuration: cfg)
                } catch {
                    return nil
                }
                vtProcessor = proc
                vtSessionKey = key
                vtSrc420PB = makePixelBuffer(width: inW, height: inH, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                vtDst420PB = makePixelBuffer(width: outW, height: outH, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                upscaledTexture = makeRGBA16FTexture(width: outW, height: outH)
            }
            guard let proc = vtProcessor as? VTFrameProcessor,
                  let srcPB = vtSrc420PB,
                  let dstPB = vtDst420PB,
                  let outTex = upscaledTexture,
                  let srcY = makePlaneTexture(pb: srcPB, plane: 0, format: .r8Unorm),
                  let srcUV = makePlaneTexture(pb: srcPB, plane: 1, format: .rg8Unorm),
                  let dstY = makePlaneTexture(pb: dstPB, plane: 0, format: .r8Unorm),
                  let dstUV = makePlaneTexture(pb: dstPB, plane: 1, format: .rg8Unorm) else {
                return nil
            }
            if isNewFrame || vtPrevSrcPB == nil {
                if let comp = cmdBuf.makeComputeCommandEncoder() {
                    comp.setComputePipelineState(toNV12)
                    comp.setTexture(inputTex, index: 0)
                    comp.setTexture(srcY, index: 1)
                    comp.setTexture(srcUV, index: 2)
                    let tg = MTLSize(width: 16, height: 16, depth: 1)
                    let groups = MTLSize(width: ((inW + 1) / 2 + 15) / 16, height: ((inH + 1) / 2 + 15) / 16, depth: 1)
                    comp.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
                    comp.endEncoding()
                }
                let pts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
                guard let srcFrame = VTFrameProcessorFrame(buffer: srcPB, presentationTimeStamp: pts),
                      let dstFrame = VTFrameProcessorFrame(buffer: dstPB, presentationTimeStamp: pts) else {
                    return nil
                }
                let params = VTLowLatencySuperResolutionScalerParameters(sourceFrame: srcFrame, destinationFrame: dstFrame)
                proc.process(with: cmdBuf, parameters: params)
                if let comp = cmdBuf.makeComputeCommandEncoder() {
                    comp.setComputePipelineState(toRGBA)
                    comp.setTexture(dstY, index: 0)
                    comp.setTexture(dstUV, index: 1)
                    comp.setTexture(outTex, index: 2)
                    let tg = MTLSize(width: 16, height: 16, depth: 1)
                    let groups = MTLSize(width: (outW + 15) / 16, height: (outH + 15) / 16, depth: 1)
                    comp.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
                    comp.endEncoding()
                }
                vtPrevSrcPB = srcPB
            }
            return outTex
        }

        if mode == .vtSuperRes {
            guard VTSuperResolutionScalerConfiguration.isSupported,
                  inW <= 1920, inH <= 1080,
                  let inputPB else { return nil }
            let scaleInt = VTSuperResolutionScalerConfiguration.supportedScaleFactors.first ?? 4
            let key = VTSessionKey(mode: mode, inW: inW, inH: inH, scale: Float(scaleInt))
            if vtSessionKey != key || vtProcessor == nil {
                guard let cfg = VTSuperResolutionScalerConfiguration(
                    frameWidth: inW,
                    frameHeight: inH,
                    scaleFactor: scaleInt,
                    inputType: .video,
                    usePrecomputedFlow: false,
                    qualityPrioritization: .normal,
                    revision: VTSuperResolutionScalerConfiguration.defaultRevision
                ) else { return nil }
                if cfg.configurationModelStatus != VTSuperResolutionScalerConfiguration.ModelStatus.ready {
                    if cfg.configurationModelStatus == VTSuperResolutionScalerConfiguration.ModelStatus.downloadRequired && !vtModelDownloadRequested {
                        vtModelDownloadRequested = true
                        Task {
                            try? await cfg.downloadConfigurationModel()
                            await MainActor.run { [weak self] in
                                self?.vtModelDownloadRequested = false
                                self?.needsRedraw = true
                            }
                        }
                    }
                    return nil
                }
                if let oldProc = vtProcessor as? VTFrameProcessor { oldProc.endSession() }
                let proc = VTFrameProcessor()
                do {
                    try proc.startSession(configuration: cfg)
                } catch {
                    return nil
                }
                vtProcessor = proc
                vtSessionKey = key
                vtPrevSrcPB = nil
                vtPrevDstPB = nil
                vtDstRGBAPB = makePixelBuffer(width: inW * scaleInt, height: inH * scaleInt, format: kCVPixelFormatType_64RGBAHalf)
            }
            guard let proc = vtProcessor as? VTFrameProcessor,
                  let dstPB = vtDstRGBAPB else { return nil }
            let pts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
            if isNewFrame {
                guard let srcFrame = VTFrameProcessorFrame(buffer: inputPB, presentationTimeStamp: pts),
                      let dstFrame = VTFrameProcessorFrame(buffer: dstPB, presentationTimeStamp: pts) else {
                    return nil
                }
                let prevSrc = vtPrevSrcPB.flatMap { VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: pts) }
                let prevDst = vtPrevDstPB.flatMap { VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: pts) }
                let subMode: VTSuperResolutionScalerParameters.SubmissionMode = (prevSrc != nil && prevDst != nil) ? .sequential : .random
                guard let params = VTSuperResolutionScalerParameters(
                    sourceFrame: srcFrame,
                    previousFrame: prevSrc,
                    previousOutputFrame: prevDst,
                    opticalFlow: nil,
                    submissionMode: subMode,
                    destinationFrame: dstFrame
                ) else { return nil }
                proc.process(with: cmdBuf, parameters: params)
                vtPrevSrcPB = inputPB
                vtPrevDstPB = dstPB
            }
            if let cache = textureCache {
                var cvTex: CVMetalTexture?
                let st = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, dstPB, nil, .rgba16Float,
                    inW * scaleInt, inH * scaleInt, 0, &cvTex
                )
                if st == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) {
                    return tex
                }
            }
            return nil
        }

        return nil
    }

    private func makePixelBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs as CFDictionary, &pb)
        return pb
    }

    private func makeRGBA16FTexture(width: Int, height: Int) -> MTLTexture? {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        td.usage = [.shaderRead, .shaderWrite, .renderTarget]
        td.storageMode = .private
        return mtlDevice.makeTexture(descriptor: td)
    }

    private func makePlaneTexture(pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> MTLTexture? {
        guard let cache = textureCache else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pb, plane)
        let h = CVPixelBufferGetHeightOfPlane(pb, plane)
        var cvTex: CVMetalTexture?
        let st = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pb, nil, format, w, h, plane, &cvTex
        )
        guard st == kCVReturnSuccess, let cvTex else { return nil }
        return CVMetalTextureGetTexture(cvTex)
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
