import SwiftUI
import AppKit
import AVKit
import AVFoundation
import Combine

/// Click-through NSHostingView so Picture-in-Picture native controls and window dragging remain fully interactive.
private final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Subtitle overlay rendered directly inside the floating macOS Picture-in-Picture window.
private struct PiPSubtitleOverlayView: View {
    @ObservedObject private var subtitleManager = SubtitleManager.shared
    @ObservedObject private var captionAppearance = CaptionAppearanceManager.shared

    var body: some View {
        GeometryReader { geo in
            if let cueText = subtitleManager.currentCueText, !cueText.isEmpty {
                let h = geo.size.height > 0 ? geo.size.height : 240
                let dynamicBaseSize = max(10.0, min(h * 0.056, 24.0))
                let effectiveFontSize = dynamicBaseSize * captionAppearance.fontScale
                let padH = max(6.0, dynamicBaseSize * 0.45)
                let padV = max(3.0, dynamicBaseSize * 0.22)
                let edgeMargin = max(8.0, h * 0.06)

                VStack {
                    if subtitleManager.currentCuePosition != .top {
                        Spacer()
                    }

                    Text(cueText)
                        .font(.system(size: effectiveFontSize, weight: .medium, design: .default))
                        .foregroundColor(captionAppearance.textColor)
                        .shadow(
                            color: captionAppearance.hasShadow ? captionAppearance.shadowColor : Color.clear,
                            radius: captionAppearance.hasShadow ? 1.5 : 0,
                            x: 0,
                            y: 1.0
                        )
                        .multilineTextAlignment(.center)
                        .lineSpacing(max(1.5, dynamicBaseSize * 0.14))
                        .padding(.horizontal, padH)
                        .padding(.vertical, padV)
                        .background(
                            RoundedRectangle(cornerRadius: max(4, captionAppearance.cornerRadius * 0.7), style: .continuous)
                                .fill(captionAppearance.backgroundColor)
                        )
                        .padding(.horizontal, 12)
                        .padding(.top, subtitleManager.currentCuePosition == .top ? edgeMargin : 0)
                        .padding(.bottom, subtitleManager.currentCuePosition == .bottom ? edgeMargin : 0)

                    if subtitleManager.currentCuePosition != .bottom {
                        Spacer()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Custom AppKit view combining AVPlayerLayer with macOS drag-and-drop support and native PiP.
public final class NativePlayerNSView: NSView, AVPictureInPictureControllerDelegate {
    public var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    public override func makeBackingLayer() -> CALayer {
        let pl = AVPlayerLayer()
        pl.backgroundColor = NSColor.black.cgColor
        pl.videoGravity = PlayerController.shared.isLetterboxed ? .resizeAspect : .resizeAspectFill
        pl.masksToBounds = true
        pl.needsDisplayOnBoundsChange = true
        return pl
    }

    public var pipController: AVPictureInPictureController?
    public var onFileDropped: ((URL) -> Void)?
    /// Hardware-decoded display layer used for native in-process MKV/WebM playback.
    public let nativeDisplayLayer: AVSampleBufferDisplayLayer = {
        let dl = AVSampleBufferDisplayLayer()
        dl.backgroundColor = NSColor.black.cgColor
        dl.videoGravity = PlayerController.shared.isLetterboxed ? .resizeAspect : .resizeAspectFill
        dl.isHidden = true
        return dl
    }()
    /// Zero-copy overlay layer displaying `ScrubEngine` decoded frames while scrubbing MP4/MOV/MKV.
    private let scrubOverlayLayer: CALayer = {
        let l = CALayer()
        l.contentsGravity = .resizeAspect
        l.backgroundColor = NSColor.black.cgColor
        l.isHidden = true
        return l
    }()
    private var pipSubtitleHostingView: NSView?
    private var metalFXView: MetalFXVideoView?
    private var cancellables = Set<AnyCancellable>()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        autoresizingMask = [.width, .height]

        if AVPictureInPictureController.isPictureInPictureSupported() {
            pipController = AVPictureInPictureController(playerLayer: playerLayer)
            pipController?.delegate = self
        }

        registerForDraggedTypes([.fileURL, .URL])
        layer?.addSublayer(nativeDisplayLayer)
        layer?.addSublayer(scrubOverlayLayer)
        PlayerController.shared.activePlayerNSView = self
        VideoEnhancer.shared.register(playerLayer: playerLayer)

        Publishers.CombineLatest3(
            VideoEnhancer.shared.$isMetalFXActive,
            PlayerController.shared.$isPictureInPictureActive,
            PlayerController.shared.$isPlaying
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] isMetalFX, isPiP, isPlaying in
            self?.updateMetalFXVisibility(enabled: isMetalFX && !isPiP, isPlaying: isPlaying)
        }
        .store(in: &cancellables)

        VideoEnhancer.shared.$intensity
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.metalFXView?.triggerRedraw()
            }
            .store(in: &cancellables)

        PlayerController.shared.$isLetterboxed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isLetterboxed in
                guard let self else { return }
                self.nativeDisplayLayer.videoGravity = isLetterboxed ? .resizeAspect : .resizeAspectFill
                self.scrubOverlayLayer.contentsGravity = isLetterboxed ? .resizeAspect : .resizeAspectFill
                self.metalFXView?.triggerRedraw()
            }
            .store(in: &cancellables)
    }

    /// Shows or hides the native `AVSampleBufferDisplayLayer` used for in-process MKV/WebM playback.
    public func setNativePlaybackVisible(_ visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nativeDisplayLayer.isHidden = !visible
        playerLayer.isHidden = visible
        CATransaction.commit()
    }

    /// Displays a decoded `CVPixelBuffer` directly on the scrub overlay (or hides it when `nil`).
    public func setScrubFrame(_ pixelBuffer: CVPixelBuffer?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let pixelBuffer {
            scrubOverlayLayer.contents = pixelBuffer
            scrubOverlayLayer.isHidden = false
        } else {
            scrubOverlayLayer.contents = nil
            scrubOverlayLayer.isHidden = true
        }
        CATransaction.commit()
    }

    public func teardown() {
        cancellables.removeAll()
        metalFXView?.isPaused = true
        metalFXView?.isHidden = true
        metalFXView?.resetFrameCache()
    }

    private func updateMetalFXVisibility(enabled: Bool, isPlaying: Bool) {
        if enabled {
            if metalFXView == nil, let mfx = MetalFXVideoView.make(frame: bounds) {
                mfx.autoresizingMask = [.width, .height]
                addSubview(mfx)
                metalFXView = mfx
            }
            metalFXView?.frame = bounds
            metalFXView?.isHidden = false
            metalFXView?.isPaused = !isPlaying
            metalFXView?.triggerRedraw()
        } else {
            metalFXView?.isHidden = true
            metalFXView?.isPaused = true
        }
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        nativeDisplayLayer.frame = bounds
        scrubOverlayLayer.frame = bounds
        CATransaction.commit()
        metalFXView?.frame = bounds
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        nativeDisplayLayer.frame = bounds
        scrubOverlayLayer.frame = bounds
        CATransaction.commit()
        metalFXView?.frame = bounds
    }

    public override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        nativeDisplayLayer.frame = bounds
        scrubOverlayLayer.frame = bounds
        CATransaction.commit()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let win = window else {
            NotificationCenter.default.removeObserver(self)
            if PlayerController.shared.activePlayerNSView === self {
                PlayerController.shared.activePlayerNSView = nil
            }
            return
        }
        win.isOpaque = true
        win.backgroundColor = .black
        win.appearance = NSAppearance(named: .darkAqua)
        win.hasShadow = true
        win.isMovableByWindowBackground = false
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .visible
        win.styleMask.insert([.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        PlayerController.shared.activePlayerNSView = self

        NotificationCenter.default.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleFullScreenChange), name: NSWindow.didExitFullScreenNotification, object: win)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEnterFullScreenNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleFullScreenChange), name: NSWindow.didEnterFullScreenNotification, object: win)
    }

    @objc private func handleFullScreenChange() {
        needsLayout = true
        layer?.setNeedsLayout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.needsLayout = true
            self.layer?.setNeedsLayout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.playerLayer.frame = self.bounds
            CATransaction.commit()
        }
    }

    @discardableResult
    public func ensurePiPController() -> AVPictureInPictureController? {
        if pipController == nil && AVPictureInPictureController.isPictureInPictureSupported() {
            pipController = AVPictureInPictureController(playerLayer: playerLayer)
            pipController?.delegate = self
        }
        return pipController
    }

    /// Toggles Picture-in-Picture safely.
    public func togglePiP() {
        guard let pip = ensurePiPController() else {
            print("[PiP] Picture-in-Picture is not supported on this platform.")
            return
        }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            pip.startPictureInPicture()
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate (PiP Subtitle Injection)

    nonisolated public func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            PlayerController.shared.isPictureInPictureActive = true
            self?.attachPiPSubtitleOverlay(to: pictureInPictureController)
        }
    }

    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            PlayerController.shared.isPictureInPictureActive = true
            self?.attachPiPSubtitleOverlay(to: pictureInPictureController)
        }
    }

    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            PlayerController.shared.isPictureInPictureActive = false
            self?.detachPiPSubtitleOverlay()
        }
    }

    nonisolated public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor [weak self] in
            PlayerController.shared.isPictureInPictureActive = false
            self?.detachPiPSubtitleOverlay()
        }
    }

    @MainActor
    private func attachPiPSubtitleOverlay(to controller: AVPictureInPictureController) {
        guard let pipVC = controller.value(forKey: "pictureInPictureViewController") as? NSViewController else {
            return
        }
        let containerView = pipVC.view
        if let existing = pipSubtitleHostingView, existing.superview === containerView {
            return
        }
        pipSubtitleHostingView?.removeFromSuperview()

        let overlay = PassthroughHostingView(rootView: PiPSubtitleOverlayView())
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.clear.cgColor
        overlay.layer?.zPosition = 999

        containerView.addSubview(overlay, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: containerView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: containerView.bottomAnchor)
        ])
        pipSubtitleHostingView = overlay
    }

    @MainActor
    private func detachPiPSubtitleOverlay() {
        pipSubtitleHostingView?.removeFromSuperview()
        pipSubtitleHostingView = nil
    }

    // MARK: - Drag and Drop

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pboard = sender.draggingPasteboard
        if let types = pboard.types, types.contains(.fileURL) || types.contains(.URL) {
            return .copy
        }
        return []
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pboard = sender.draggingPasteboard
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], let first = urls.first {
            onFileDropped?(first)
            return true
        }
        return false
    }
}

/// SwiftUI wrapper for native AppKit video rendering.
public struct NativePlayerView: NSViewRepresentable {
    public let player: AVPlayer
    public var onFileDropped: ((URL) -> Void)?

    public init(player: AVPlayer, onFileDropped: ((URL) -> Void)? = nil) {
        self.player = player
        self.onFileDropped = onFileDropped
    }

    public func makeNSView(context: Context) -> NativePlayerNSView {
        let view = NativePlayerNSView()
        view.playerLayer.player = player
        view.onFileDropped = onFileDropped
        PlayerController.shared.activePlayerNSView = view
        return view
    }

    public func updateNSView(_ nsView: NativePlayerNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
        let targetGravity: AVLayerVideoGravity = PlayerController.shared.isLetterboxed ? .resizeAspect : .resizeAspectFill
        if nsView.playerLayer.videoGravity != targetGravity {
            nsView.playerLayer.videoGravity = targetGravity
        }
        nsView.onFileDropped = onFileDropped
        PlayerController.shared.activePlayerNSView = nsView

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nsView.playerLayer.frame = nsView.bounds
        CATransaction.commit()
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativePlayerNSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    public static func dismantleNSView(_ nsView: NativePlayerNSView, coordinator: ()) {
        nsView.teardown()
        if let pip = nsView.pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        nsView.playerLayer.player = nil
        if PlayerController.shared.activePlayerNSView === nsView {
            PlayerController.shared.activePlayerNSView = nil
        }
    }
}

/// Native macOS AirPlay Route Picker wrapped for SwiftUI supporting both Video and Audio targeting.
public struct AirPlayRoutePicker: NSViewRepresentable {
    public enum Mode {
        case video
        case audio
    }

    public let player: AVPlayer
    public var mode: Mode

    public init(player: AVPlayer, mode: Mode = .video) {
        self.player = player
        self.mode = mode
    }

    public func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.player = player
        picker.isRoutePickerButtonBordered = false
        picker.setValue(mode == .video, forKey: "prioritizesVideoDevices")
        picker.appearance = NSAppearance(named: .darkAqua)
        picker.setRoutePickerButtonColor(NSColor.white.withAlphaComponent(0.82), for: .normal)
        picker.setRoutePickerButtonColor(.white, for: .normalHighlighted)
        picker.setRoutePickerButtonColor(NSColor.controlAccentColor, for: .active)
        picker.setRoutePickerButtonColor(NSColor.controlAccentColor, for: .activeHighlighted)
        return picker
    }

    public func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
        let shouldPrioritize = (mode == .video)
        if (nsView.value(forKey: "prioritizesVideoDevices") as? Bool) != shouldPrioritize {
            nsView.setValue(shouldPrioritize, forKey: "prioritizesVideoDevices")
        }
        nsView.appearance = NSAppearance(named: .darkAqua)
        nsView.setRoutePickerButtonColor(NSColor.white.withAlphaComponent(0.82), for: .normal)
        nsView.setRoutePickerButtonColor(.white, for: .normalHighlighted)
        nsView.setRoutePickerButtonColor(NSColor.controlAccentColor, for: .active)
        nsView.setRoutePickerButtonColor(NSColor.controlAccentColor, for: .activeHighlighted)
    }
}
