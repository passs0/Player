import SwiftUI
import AppKit
import AVFoundation
import AVKit
import UniformTypeIdentifiers

/// Apple QuickTime Player Aesthetic Media Canvas
/// Features a single unified floating HUD bar, Apple-native controls,
/// document proxy integration, accessibility subtitles, and smooth aspect-ratio transitions.
public struct VideoPlayerView: View {
    @ObservedObject var coordinator: MediaCoordinator
    @ObservedObject var playerController: PlayerController
    @ObservedObject var subtitleManager = SubtitleManager.shared
    @ObservedObject var captionAppearance = CaptionAppearanceManager.shared
    @ObservedObject var playlistManager = PlaylistManager.shared

    var onOpenFile: () -> Void
    var onOpenURL: () -> Void

    @State private var showControls = true
    @State private var isHoveringOverControls = false
    @State private var hideTimer: Task<Void, Never>?
    @State private var isFullScreen = false
    @State private var isDropTargeted = false
    @State private var recentDocuments: [URL] = []

    public init(
        coordinator: MediaCoordinator,
        playerController: PlayerController,
        onOpenFile: @escaping () -> Void,
        onOpenURL: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        self.playerController = playerController
        self.onOpenFile = onOpenFile
        self.onOpenURL = onOpenURL
    }

    public var body: some View {
        ZStack {
            switch coordinator.state {
            case .idle:
                idleStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

            case .probing(let msg), .extractingOnline(let msg), .preparingStream(let msg):
                loadingView(message: msg)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

            case .ready:
                playerCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

            case .error(let errMsg):
                errorView(message: errMsg)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted) { providers in
            guard !providers.isEmpty else { return false }
            let group = DispatchGroup()
            let lock = NSLock()
            var droppedURLs: [URL] = []

            for provider in providers {
                let typeId = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    ? UTType.fileURL.identifier
                    : UTType.url.identifier
                guard provider.hasItemConformingToTypeIdentifier(typeId) else { continue }
                group.enter()
                provider.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                    defer { group.leave() }
                    var resolvedURL: URL?
                    if let url = item as? URL {
                        resolvedURL = url
                    } else if let data = item as? Data {
                        resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                    }
                    if let url = resolvedURL {
                        lock.lock()
                        droppedURLs.append(url)
                        lock.unlock()
                    }
                }
            }

            group.notify(queue: .main) {
                guard !droppedURLs.isEmpty else { return }
                if droppedURLs.count == 1, let only = droppedURLs.first {
                    let subExts = ["srt", "vtt", "ass", "ssa", "sub", "lrc"]
                    if only.isFileURL && subExts.contains(only.pathExtension.lowercased()) {
                        SubtitleManager.shared.loadExternalSubtitle(from: only)
                    } else if only.isFileURL {
                        coordinator.openLocalFile(url: only)
                    } else {
                        coordinator.openOnlineURL(string: only.absoluteString)
                    }
                } else {
                    let fileURLs = droppedURLs.filter { $0.isFileURL }
                    if !fileURLs.isEmpty {
                        PlaylistManager.shared.openURLs(fileURLs)
                    } else if let first = droppedURLs.first {
                        coordinator.openOnlineURL(string: first.absoluteString)
                    }
                }
            }
            return true
        }
        .onAppear {
            if let win = NSApp.keyWindow {
                isFullScreen = win.styleMask.contains(.fullScreen)
            }
            recentDocuments = NSDocumentController.shared.recentDocumentURLs
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            withAnimation(.easeInOut(duration: 0.25)) {
                isFullScreen = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            withAnimation(.easeInOut(duration: 0.25)) {
                isFullScreen = false
            }
        }
    }

    private var isAudioMode: Bool {
        coordinator.probeResult?.isAudioOnly == true || coordinator.currentSource?.isAudioTrack == true
    }

    // MARK: - Player Canvas (Unified Media Surface for Video and Audio)

    private var playerCanvas: some View {
        GeometryReader { geo in
            ZStack {
                // Layer 1: Hardware-Accelerated Video Surface OR Dedicated Audio Presentation
                if isAudioMode {
                    audioArtworkAndMetadataView
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else {
                    NativePlayerView(player: playerController.player) { droppedURL in
                        let subExts = ["srt", "vtt", "ass", "ssa", "sub", "lrc"]
                        if droppedURL.isFileURL && subExts.contains(droppedURL.pathExtension.lowercased()) {
                            SubtitleManager.shared.loadExternalSubtitle(from: droppedURL)
                        } else {
                            coordinator.openLocalFile(url: droppedURL)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .ignoresSafeArea()
                }

                // Layer 2: Background Tap Catch (Single tap: play/pause with transient glyph; Double tap: fullscreen)
                if !isAudioMode {
                    Color.clear
                        .contentShape(Rectangle())
                        .padding(6)
                        .onTapGesture(count: 2) {
                            toggleFullscreen()
                        }
                        .onTapGesture(count: 1) {
                            if coordinator.isInspectorPresented || playlistManager.isSidebarPresented {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    coordinator.isInspectorPresented = false
                                    playlistManager.isSidebarPresented = false
                                }
                            } else {
                                playerController.togglePlayPause()
                            }
                            registerUserActivity()
                        }
                }

                // Layer 3: Subtitles / Captions
                if !isAudioMode {
                    subtitlesOverlay(viewportSize: geo.size)
                }

                // Layer 4: Controls Overlay (The Single QuickTime Floating HUD in Video; Clean Card in Audio)
                if !isAudioMode {
                    VStack {
                        Spacer()
                            .allowsHitTesting(false)

                        quickTimeFloatingHUD(availableWidth: geo.size.width)
                            .padding(.horizontal, max(12, min(24, geo.size.width * 0.04)))
                            .padding(.bottom, max(14, min(24, geo.size.height * 0.04)))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(showControls || !playerController.isPlaying)
                    .opacity(showControls || !playerController.isPlaying ? 1.0 : 0.0)
                    .animation(.easeInOut(duration: 0.22), value: showControls || !playerController.isPlaying)
                }

                // Layer 5: Trailing Up Next & Chapters Sidebar + Centered Movie Inspector
                if playlistManager.isSidebarPresented {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        UpNextSidebarView(
                            playlistManager: playlistManager,
                            playerController: playerController
                        )
                        .frame(width: min(296, max(220, geo.size.width * 0.65)))
                        .padding(.top, isFullScreen ? 16 : 36)
                        .padding(.bottom, isAudioMode ? 12 : 76)
                        .padding(.trailing, 14)
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(5)
                }

                if coordinator.isInspectorPresented {
                    MediaInspectorView(coordinator: coordinator) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            coordinator.isInspectorPresented = false
                        }
                    }
                    .padding(.bottom, isAudioMode ? 0 : 48)
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                    .zIndex(6)
                }

                // Layer 6: Resume From Timestamp Toast Banner
                resumeToastView

                // Layer 7: On-Screen HUD Notification Banner
                generalHUDView
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    registerUserActivity()
                case .ended:
                    if playerController.isPlaying && !isAudioMode && !isHoveringOverControls {
                        scheduleControlsFade(afterSeconds: 1.5)
                    }
                }
            }
        }
    }

    // MARK: - Subtitles Overlay (Apple MediaAccessibility Consistent)

    private func subtitlesOverlay(viewportSize: CGSize) -> some View {
        Group {
            if let cueText = subtitleManager.currentCueText, !cueText.isEmpty {
                let h = viewportSize.height > 0 ? viewportSize.height : 720
                let dynamicBaseSize = max(18.0, min(h * 0.036, 48.0))
                let effectiveFontSize = dynamicBaseSize * captionAppearance.fontScale
                let padH = max(12.0, dynamicBaseSize * 0.55)
                let padV = max(5.0, dynamicBaseSize * 0.25)

                let letterboxBarHeight = calculateLetterboxBarHeight(viewportSize: viewportSize)
                let baseBottomPadding: CGFloat = (showControls || !playerController.isPlaying) ? 96 : 36
                let effectiveBottomPadding = (subtitleManager.placement == .mediaFrame)
                    ? max(letterboxBarHeight + 36, baseBottomPadding)
                    : baseBottomPadding

                let baseTopPadding: CGFloat = (showControls || !playerController.isPlaying) ? 72 : 36
                let effectiveTopPadding = (subtitleManager.placement == .mediaFrame)
                    ? max(letterboxBarHeight + 36, baseTopPadding)
                    : baseTopPadding

                VStack {
                    if subtitleManager.currentCuePosition != .top {
                        Spacer()
                    }

                    Text(cueText)
                        .font(.system(size: effectiveFontSize, weight: .medium, design: .default))
                        .foregroundColor(captionAppearance.textColor)
                        .shadow(
                            color: captionAppearance.hasShadow ? captionAppearance.shadowColor : Color.clear,
                            radius: captionAppearance.hasShadow ? 2.0 : 0,
                            x: 0,
                            y: 1.5
                        )
                        .multilineTextAlignment(.center)
                        .lineSpacing(max(3.0, dynamicBaseSize * 0.16))
                        .padding(.horizontal, padH)
                        .padding(.vertical, padV)
                        .background(
                            RoundedRectangle(cornerRadius: captionAppearance.cornerRadius, style: .continuous)
                                .fill(captionAppearance.backgroundColor)
                        )
                        .padding(.horizontal, 48)
                        .padding(.top, subtitleManager.currentCuePosition == .top ? effectiveTopPadding : 0)
                        .padding(.bottom, subtitleManager.currentCuePosition == .bottom ? effectiveBottomPadding : 0)
                        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: subtitleManager.placement)
                        .animation(.easeInOut(duration: 0.18), value: showControls || !playerController.isPlaying)

                    if subtitleManager.currentCuePosition != .bottom {
                        Spacer()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .transition(.opacity.animation(.easeInOut(duration: 0.15)))
            }
        }
    }

    private func calculateLetterboxBarHeight(viewportSize: CGSize) -> CGFloat {
        guard playerController.isLetterboxed else { return 0 }

        if let playerNSView = playerController.activePlayerNSView {
            let vr = playerNSView.playerLayer.videoRect
            if vr.height > 0 && vr.width > 0 && vr.height < viewportSize.height {
                let bar = (viewportSize.height - vr.height) / 2.0
                if bar > 0 { return bar }
            }
        }

        let videoWidth: CGFloat
        let videoHeight: CGFloat
        if let probeW = coordinator.probeResult?.primaryVideo?.width,
           let probeH = coordinator.probeResult?.primaryVideo?.height,
           probeW > 0, probeH > 0 {
            videoWidth = CGFloat(probeW)
            videoHeight = CGFloat(probeH)
        } else if let presSize = playerController.player.currentItem?.presentationSize,
                  presSize.width > 0, presSize.height > 0 {
            videoWidth = presSize.width
            videoHeight = presSize.height
        } else {
            return 0
        }

        let videoAspect = videoWidth / max(1.0, videoHeight)
        let viewportAspect = viewportSize.width / max(1.0, viewportSize.height)

        if viewportAspect < videoAspect {
            let renderedVideoHeight = viewportSize.width / videoAspect
            return max(0, (viewportSize.height - renderedVideoHeight) / 2.0)
        }

        return 0
    }

    // MARK: - Reusable Apple-Grade HUD Icon Button

    private struct HUDIconButton: View {
        let iconName: String
        var size: CGFloat = 13.5
        var weight: Font.Weight = .semibold
        var frameSize: CGFloat = 30
        var helpText: String
        var isSelected: Bool = false
        var xOffset: CGFloat = 0
        let action: () -> Void

        @State private var isHovered = false

        var body: some View {
            Button(action: action) {
                Image(systemName: iconName)
                    .font(.system(size: size, weight: weight))
                    .foregroundColor(isSelected ? .accentColor : (isHovered ? .white : .white.opacity(0.82)))
                    .offset(x: xOffset)
                    .frame(width: frameSize, height: frameSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .help(helpText)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
    }

    private struct HUDSpeedButton: View {
        let rate: Float
        let action: () -> Void

        @State private var isHovered = false

        private var rateText: String {
            if abs(rate - 1.0) < 0.01 {
                return "1×"
            }
            return "\(PlaybackSpeedMenuPresenter.formatRate(rate))×"
        }

        var body: some View {
            Button(action: action) {
                Text(rateText)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundColor(isHovered ? .white : .white.opacity(0.82))
                    .frame(height: 28)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .help("Playback Speed (\(rateText))")
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
    }

    // MARK: - Apple QuickTime Player Unified Floating HUD Bar

    private func quickTimeFloatingHUD(availableWidth: CGFloat) -> some View {
        let itemSpacing: CGFloat = 8
        let groupSpacing: CGFloat = 4
        let horizontalPadding: CGFloat = 18

        return HStack(spacing: itemSpacing) {
            // 1. Transport Controls: [Rewind 10] [Play / Pause] [Forward 10]
            HStack(spacing: groupSpacing) {
                HUDIconButton(
                    iconName: "gobackward.10",
                    size: 13.5,
                    weight: .semibold,
                    frameSize: 28,
                    helpText: "Rewind 10 seconds (⌘←)"
                ) {
                    playerController.seekRelative(seconds: -10)
                    registerUserActivity()
                }

                HUDIconButton(
                    iconName: playerController.isPlaying ? "pause.fill" : "play.fill",
                    size: 16.5,
                    weight: .bold,
                    frameSize: 32,
                    helpText: playerController.isPlaying ? "Pause (Space)" : "Play (Space)",
                    xOffset: playerController.isPlaying ? 0 : 1
                ) {
                    playerController.togglePlayPause()
                    registerUserActivity()
                }

                HUDIconButton(
                    iconName: "goforward.10",
                    size: 13.5,
                    weight: .semibold,
                    frameSize: 28,
                    helpText: "Forward 10 seconds (⌘→)"
                ) {
                    playerController.seekRelative(seconds: 10)
                    registerUserActivity()
                }
            }

            hudDivider

            // 2. Timeline Scrubber
            TimelineScrubberBar(
                playerController: playerController,
                fontSize: 11,
                textOpacity: 0.85,
                sliderHeight: 22,
                sliderMinWidth: 40,
                onUserActivity: registerUserActivity
            )

            hudDivider

            // 3. Volume Control (Always visible in both windowed and full screen modes)
            HStack(spacing: groupSpacing) {
                HUDIconButton(
                    iconName: volumeIconName,
                    size: 13,
                    weight: .semibold,
                    frameSize: 28,
                    helpText: playerController.isMuted ? "Unmute (M)" : "Mute (M)"
                ) {
                    playerController.toggleMute()
                    registerUserActivity()
                }

                NativeSlider(
                    value: Binding(
                        get: { Double(playerController.isMuted ? 0 : playerController.volume) },
                        set: { newVal in
                            playerController.isMuted = false
                            playerController.volume = Float(newVal)
                            registerUserActivity()
                        }
                    ),
                    in: 0.0...1.0,
                    trackFillColor: .white,
                    onEditingChanged: { _ in registerUserActivity() }
                )
                .frame(width: 50, height: 22)
            }

            hudDivider

            // 4. Auxiliary & Route Actions: [Playback Speed] [Subtitles & Audio] [PiP] [AirPlay] [Fullscreen]
            HStack(spacing: groupSpacing) {
                HUDSpeedButton(rate: playerController.playbackRate) {
                    PlaybackSpeedMenuPresenter.shared.show()
                    registerUserActivity()
                }

                HUDIconButton(
                    iconName: "list.bullet",
                    size: 13,
                    weight: .semibold,
                    frameSize: 28,
                    helpText: "Up Next & Chapters (⇧⌘U)",
                    isSelected: playlistManager.isSidebarPresented
                ) {
                    playlistManager.toggleSidebar()
                    registerUserActivity()
                }

                HUDIconButton(
                    iconName: "quote.bubble",
                    size: 13,
                    weight: .semibold,
                    frameSize: 28,
                    helpText: "Subtitles and Audio"
                ) {
                    OptionsMenuPresenter.shared.show()
                    registerUserActivity()
                }

                HUDIconButton(
                    iconName: playerController.isPictureInPictureActive ? "pip.exit" : "pip.enter",
                    size: 13,
                    weight: .semibold,
                    frameSize: 28,
                    helpText: "Picture in Picture",
                    isSelected: playerController.isPictureInPictureActive
                ) {
                    playerController.togglePictureInPicture()
                    registerUserActivity()
                }

                AirPlayRoutePicker(player: playerController.player, mode: .video)
                    .frame(width: 15, height: 15)
                    .frame(width: 28, height: 28)
                    .help("AirPlay Video (Apple TV / External Display)")

                HUDIconButton(
                    iconName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    size: 13,
                    weight: .semibold,
                    frameSize: 28,
                    helpText: isFullScreen ? "Exit Full Screen (^⌘F)" : "Enter Full Screen (^⌘F)"
                ) {
                    toggleFullscreen()
                    registerUserActivity()
                }
            }
        }
        .padding(.horizontal, horizontalPadding)
        .frame(height: 48)
        .frame(maxWidth: 678)
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onTapGesture {
            // Absorb background clicks on the pill so they never reach the video canvas play/pause
            registerUserActivity()
        }
        .playerLiquidGlass(cornerRadius: 24)
        .onHover { hovering in
            isHoveringOverControls = hovering
            if hovering {
                hideTimer?.cancel()
                withAnimation(.easeInOut(duration: 0.15)) {
                    showControls = true
                }
            } else {
                if playerController.isPlaying && !isAudioMode {
                    scheduleControlsFade(afterSeconds: 2.5)
                }
            }
        }
    }

    private var hudDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 16)
    }

    private var volumeIconName: String {
        if playerController.isMuted || playerController.volume == 0 {
            return "speaker.slash.fill"
        }
        if playerController.volume < 0.33 {
            return "speaker.wave.1.fill"
        }
        if playerController.volume < 0.66 {
            return "speaker.wave.2.fill"
        }
        return "speaker.wave.3.fill"
    }

    private var abLoopHelpText: String {
        if playerController.abLoopStart == nil {
            return "A–B Loop: Set Point A (B)"
        } else if playerController.abLoopEnd == nil {
            return "A–B Loop: Set Point B (B)"
        } else {
            return "A–B Loop: Clear (B)"
        }
    }

    // MARK: - Activity Tracking

    private func registerUserActivity() {
        if !showControls {
            withAnimation(.easeInOut(duration: 0.18)) {
                showControls = true
            }
            NSCursor.unhide()
            WindowManager.shared.updateTitlebarVisibility(visible: true)
        }

        hideTimer?.cancel()
        guard !isHoveringOverControls else { return }

        hideTimer = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if playerController.isPlaying && !isAudioMode && !isHoveringOverControls {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        showControls = false
                    }
                    NSCursor.setHiddenUntilMouseMoves(true)
                    WindowManager.shared.updateTitlebarVisibility(visible: false)
                }
            }
        }
    }

    private func scheduleControlsFade(afterSeconds: Double) {
        guard !isHoveringOverControls else { return }
        hideTimer?.cancel()
        hideTimer = Task {
            try? await Task.sleep(nanoseconds: UInt64(afterSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if playerController.isPlaying && !isAudioMode && !isHoveringOverControls {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        showControls = false
                    }
                    NSCursor.setHiddenUntilMouseMoves(true)
                    WindowManager.shared.updateTitlebarVisibility(visible: false)
                }
            }
        }
    }

    private func toggleFullscreen() {
        WindowManager.shared.toggleFullScreen()
        registerUserActivity()
    }

    private func quitVideoAndReturnToWelcome() {
        playerController.saveCurrentPosition()
        playerController.pause()
        coordinator.stop()
        playerController.reset()
        WindowManager.shared.transitionToWelcome()
    }

    // MARK: - Audio Mode (Apple Music Aesthetics)

    private var audioArtworkAndMetadataView: some View {
        GeometryReader { geometry in
            let availableSize = geometry.size
            let compactProgress = min(max((560 - availableSize.height) / 180, 0), 1)
            let artworkScale = 0.32 + (1 - compactProgress) * 0.08
            let artworkSize = min(
                220,
                max(96, min(availableSize.width * 0.58, availableSize.height * artworkScale))
            )

            ScrollView(.vertical) {
                audioLayout(
                    artworkSize: artworkSize,
                    compactProgress: compactProgress,
                    availableHeight: availableSize.height
                )
            }
            .frame(width: availableSize.width, height: availableSize.height)
            .background {
                audioAmbientBackground(size: availableSize)
            }
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func audioLayout(artworkSize: CGFloat, compactProgress: CGFloat, availableHeight: CGFloat) -> some View {
        VStack(spacing: 20 - 10 * compactProgress) {
            audioArtworkView(size: artworkSize)

            // Keep track information readable while allowing the artwork to yield space first.
            VStack(spacing: 6 - 2 * compactProgress) {
                Text(audioTrackTitle)
                    .font(.system(size: 19 - 2 * compactProgress, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .padding(.horizontal, 24)

                if let artistAlbum = audioArtistAndAlbumString {
                    Text(artistAlbum)
                        .font(.system(size: 13.5 - 1.5 * compactProgress, weight: .medium))
                        .foregroundColor(.white.opacity(0.78))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .padding(.horizontal, 24)
                }

                if let badge = audioCodecBadgeString {
                    Text(badge)
                        .font(.system(size: 10 - compactProgress, weight: .semibold))
                        .foregroundColor(.white.opacity(0.88))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3 - compactProgress)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.15), lineWidth: 0.5))
                        .padding(.top, 2 - compactProgress)
                }
            }

            // The transport and volume shelf stay together as the window changes size.
            VStack(spacing: 12 - 4 * compactProgress) {
                TimelineScrubberBar(
                    playerController: playerController,
                    fontSize: 11.5 - compactProgress,
                    textOpacity: 0.80,
                    sliderHeight: 16,
                    sliderMinWidth: nil,
                    onUserActivity: registerUserActivity
                )
                .padding(.horizontal, 24)

                HStack(spacing: 32 - 8 * compactProgress) {
                    Button(action: { playerController.seekRelative(seconds: -10) }) {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 18 - 2 * compactProgress, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .help("Rewind 10 seconds")
                    .accessibilityLabel("Rewind 10 seconds")

                    let playButtonSize = 56 - 8 * compactProgress
                    Button(action: { playerController.togglePlayPause() }) {
                        Image(systemName: playerController.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 26 - 4 * compactProgress, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: playButtonSize, height: playButtonSize)
                            .background(Circle().fill(Color.white.opacity(0.15)))
                            .offset(x: playerController.isPlaying ? 0 : 2)
                    }
                    .buttonStyle(.plain)
                    .help(playerController.isPlaying ? "Pause" : "Play")
                    .accessibilityLabel(playerController.isPlaying ? "Pause" : "Play")

                    Button(action: { playerController.seekRelative(seconds: 10) }) {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 18 - 2 * compactProgress, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .help("Forward 10 seconds")
                    .accessibilityLabel("Forward 10 seconds")
                }

                audioBottomShelf(compactProgress: compactProgress)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 24 - 16 * compactProgress)
        .frame(maxWidth: .infinity, minHeight: availableHeight, alignment: .center)
    }

    @ViewBuilder
    private func audioArtworkView(size: CGFloat) -> some View {
        let cornerRadius = min(26, size * 0.12)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        if let art = coordinator.currentArtwork {
            Image(nsImage: art)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(shape)
                .overlay(shape.stroke(Color.white.opacity(0.14), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.38), radius: 22, x: 0, y: 8)
                .accessibilityLabel("Album artwork")
        } else {
            shape
                .fill(LinearGradient(
                    colors: [Color.blue.opacity(0.40), Color.purple.opacity(0.30), Color.black.opacity(0.60)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
                .frame(width: size, height: size)
                .overlay(shape.stroke(Color.white.opacity(0.14), lineWidth: 1))
                .overlay {
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.28, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                }
                .shadow(color: Color.blue.opacity(0.18), radius: 18, x: 0, y: 6)
                .accessibilityLabel("No album artwork")
        }
    }

    private func audioBottomShelf(compactProgress: CGFloat) -> some View {
        HStack(spacing: 12) {
            Button(action: { playerController.toggleMute() }) {
                Image(systemName: volumeIconName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
            }
            .buttonStyle(.plain)
            .help(playerController.isMuted ? "Unmute" : "Mute")
            .accessibilityLabel(playerController.isMuted ? "Unmute" : "Mute")

            NativeSlider(
                value: Binding(
                    get: { Double(playerController.isMuted ? 0 : playerController.volume) },
                    set: { newVal in
                        playerController.isMuted = false
                        playerController.volume = Float(newVal)
                    }
                ),
                in: 0.0...1.0,
                trackFillColor: .white
            )
            .frame(width: 80 - 16 * compactProgress, height: 16)
            .accessibilityLabel("Volume")

            Spacer(minLength: 8)

            HUDSpeedButton(rate: playerController.playbackRate) {
                PlaybackSpeedMenuPresenter.shared.show()
                registerUserActivity()
            }

            Button(action: { playerController.cycleABLoop() }) {
                Image(systemName: "repeat")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(playerController.abLoopStart != nil ? .yellow : .white.opacity(0.82))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(abLoopHelpText)
            .accessibilityLabel("A–B Loop")

            Button(action: { playlistManager.toggleSidebar() }) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(playlistManager.isSidebarPresented ? .accentColor : .white.opacity(0.82))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("Up Next & Chapters (⇧⌘U)")
            .accessibilityLabel("Up Next & Chapters")

            AirPlayRoutePicker(player: playerController.player, mode: .audio)
                .frame(width: 15, height: 15)
                .frame(width: 24, height: 24)
                .help("AirPlay Audio")

            Button(action: { OptionsMenuPresenter.shared.show() }) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white.opacity(0.82))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("Audio Options")
            .accessibilityLabel("Audio Options")
        }
        .padding(.horizontal, 24)
    }

    private func audioAmbientBackground(size: CGSize) -> some View {
        ZStack {
            Color.black
            if let art = coordinator.currentArtwork {
                Image(nsImage: art)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .scaleEffect(1.14)
                    .blur(radius: 34)
                    .opacity(0.62)
            } else {
                LinearGradient(
                    colors: [Color.blue.opacity(0.38), Color.purple.opacity(0.24), Color.black.opacity(0.82)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            LinearGradient(
                colors: [Color.black.opacity(0.42), Color.black.opacity(0.54), Color.black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .accessibilityHidden(true)
        .ignoresSafeArea()
    }

    private var audioTrackTitle: String {
        if let probe = coordinator.probeResult, let t = probe.trackTitle, !t.isEmpty {
            return t
        }
        if let online = coordinator.extractedOnlineInfo {
            return online.title
        }
        if let cur = coordinator.currentSource {
            return cur.displayName
        }
        return "Audio Track"
    }

    private var audioArtistAndAlbumString: String? {
        if let probe = coordinator.probeResult {
            let artist = probe.trackArtist
            let album = probe.trackAlbum
            if let artist = artist, !artist.isEmpty, let album = album, !album.isEmpty {
                return "\(artist) — \(album)"
            } else if let artist = artist, !artist.isEmpty {
                return artist
            } else if let album = album, !album.isEmpty {
                return album
            }
        }
        if let uploader = coordinator.extractedOnlineInfo?.uploader, !uploader.isEmpty {
            return uploader
        }
        return nil
    }

    private var audioCodecBadgeString: String? {
        guard let probe = coordinator.probeResult else { return nil }
        var parts: [String] = []
        if let audio = probe.primaryAudio {
            let codecUpper = audio.codecName.uppercased()
            if codecUpper.contains("TRUEHD") {
                parts.append("Dolby TrueHD")
            } else if codecUpper.contains("MLP") {
                parts.append("MLP Lossless")
            } else if codecUpper.contains("FLAC") {
                parts.append("FLAC Lossless")
            } else if codecUpper.contains("ALAC") {
                parts.append("Apple Lossless")
            } else {
                parts.append(codecUpper)
            }

            if let ch = audio.channels {
                if ch >= 8 { parts.append("7.1") }
                else if ch >= 6 { parts.append("5.1") }
                else if ch == 2 { parts.append("Stereo") }
                else if ch == 1 { parts.append("Mono") }
            }

            if let sr = audio.sampleRate, sr > 0 {
                let khz = Double(sr) / 1000.0
                parts.append(String(format: "%.1f kHz", khz))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    // MARK: - Resume Toast View

    @ViewBuilder
    private var resumeToastView: some View {
        if let resumeText = playerController.resumeNotificationText {
            VStack {
                HStack(spacing: 9) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)

                    Text(resumeText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)

                    Button(action: {
                        playerController.restartFromBeginning()
                    }) {
                        Text("Restart")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(Color.cyan)
                            .underline()
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 2)

                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            playerController.resumeNotificationText = nil
                        }
                    }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.75))
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.40), radius: 12, x: 0, y: 4)
                .padding(.top, 24)
                Spacer()
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .transition(.move(edge: .top).combined(with: .opacity))
            .zIndex(150)
        }
    }

    // MARK: - General HUD View

    @ViewBuilder
    private var generalHUDView: some View {
        if let msg = playerController.hudMessage {
            VStack {
                HStack(spacing: 8) {
                    if let icon = playerController.hudIconName {
                        Image(systemName: icon)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    Text(msg)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.40), radius: 12, x: 0, y: 4)
                .padding(.top, 24)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(160)

                Spacer()
            }
            .allowsHitTesting(false)
            .animation(.spring(response: 0.28, dampingFraction: 0.8), value: playerController.hudMessage)
        }
    }

    // MARK: - Loading View

    private func loadingView(message: String) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 16) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .scaleEffect(1.15)
                    .colorInvert()

                Text(message)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(.ultraThinMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.50), radius: 20, x: 0, y: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Error View

    private func errorView(message: String) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32))
                    .foregroundColor(.orange)

                Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)

                HStack(spacing: 12) {
                    Button("Choose File", action: onOpenFile)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)

                    Button("Open URL", action: onOpenURL)
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                }
            }
            .padding(28)
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(.ultraThinMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.50), radius: 20, x: 0, y: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Minimalist Welcome Screen (Apple Native macOS Aesthetics)

    private var appIconImage: NSImage? {
        NSApp.applicationIconImage
    }

    private var idleStateView: some View {
        VStack(spacing: 20) {
            // App Icon
            if let icon = appIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 88, height: 88)
                    .shadow(color: .black.opacity(0.16), radius: 10, x: 0, y: 4)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.accentColor.gradient)
                        .frame(width: 88, height: 88)

                    Image(systemName: "play.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundColor(.white)
                        .offset(x: 2)
                }
                .shadow(color: .black.opacity(0.16), radius: 10, x: 0, y: 4)
            }

            VStack(spacing: 4) {
                Text("Player")
                    .font(.title.weight(.semibold))
                    .foregroundStyle(.primary)

                Text("Drop a video, audio file, or URL to play")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button(action: onOpenFile) {
                    Label("Open File…", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)

                Button(action: onOpenURL) {
                    Label("Open Location…", systemImage: "link")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .keyboardShortcut("l", modifiers: .command)
            }
            .padding(.top, 4)

            if !recentDocuments.isEmpty {
                Menu {
                    ForEach(recentDocuments.prefix(8), id: \.self) { url in
                        Button(action: { coordinator.openLocalFile(url: url) }) {
                            Text(url.lastPathComponent)
                        }
                    }
                    Divider()
                    Button("Clear Recent") {
                        NSDocumentController.shared.clearRecentDocuments(nil)
                        recentDocuments = []
                    }
                } label: {
                    Label("Open Recent", systemImage: "clock")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(32)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.accentColor.opacity(isDropTargeted ? 0.12 : 0.0))
                .padding(12)
                .animation(.easeInOut(duration: 0.18), value: isDropTargeted)
        )
        .onAppear {
            recentDocuments = NSDocumentController.shared.recentDocumentURLs
            WindowManager.shared.transitionToWelcome(animated: false)
        }
    }
}

/// Dedicated timeline scrubber view that observes PlayerTimeState independently
/// so progress ticks every 100ms without invalidating the entire player HUD tree.
private struct TimelineScrubberBar: View {
    @ObservedObject var playerController: PlayerController
    @ObservedObject private var timeState = PlayerTimeState.shared

    let fontSize: CGFloat
    let textOpacity: Double
    let sliderHeight: CGFloat
    let sliderMinWidth: CGFloat?
    let onUserActivity: () -> Void

    @State private var isDraggingScrubber = false
    @State private var wasPlayingBeforeScrub = false
    @State private var scrubTime: Double = 0
    @State private var hoveredTime: Double? = nil
    @State private var hoverFraction: CGFloat = 0
    @State private var previewImage: CGImage? = nil
    @State private var previewImageKey: Int = -1

    private var currentTimeValue: Double {
        isDraggingScrubber ? scrubTime : timeState.currentTime
    }

    private var previewAspectRatio: CGFloat {
        guard let size = playerController.naturalVideoSize, size.width > 0, size.height > 0 else {
            return 16.0 / 9.0
        }
        return max(0.5, min(2.6, size.width / size.height))
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(formatTime(currentTimeValue))
                .font(.system(size: fontSize, weight: .medium))
                .monospacedDigit()
                .foregroundColor(.white.opacity(textOpacity))
                .frame(minWidth: 36, alignment: .leading)

            NativeSlider(
                value: Binding(
                    get: { currentTimeValue },
                    set: { target in
                        scrubTime = target
                        let dur = max(timeState.duration, 1.0)
                        hoverFraction = CGFloat(max(0.0, min(1.0, target / dur)))
                        if isDraggingScrubber {
                            hoveredTime = target
                            playerController.scrub(to: target)
                            requestPreviewFrame(at: target)
                        } else {
                            playerController.seek(to: target, accurate: true)
                        }
                        onUserActivity()
                    }
                ),
                in: 0.0...max(timeState.duration, 1.0),
                trackFillColor: .white,
                onEditingChanged: { editing in
                    if editing {
                        scrubTime = timeState.currentTime
                        isDraggingScrubber = true
                        wasPlayingBeforeScrub = playerController.isPlaying
                        playerController.warmScrub()
                        if wasPlayingBeforeScrub { playerController.pause() }
                    } else {
                        isDraggingScrubber = false
                        hoveredTime = nil
                        playerController.cancelPreview()
                        playerController.finishScrub(at: scrubTime)
                        if wasPlayingBeforeScrub {
                            playerController.play()
                            wasPlayingBeforeScrub = false
                        }
                    }
                    onUserActivity()
                },
                onHoverChanged: { time, fraction in
                    if let time {
                        if hoveredTime == nil {
                            playerController.warmScrub()
                        }
                        hoveredTime = time
                        hoverFraction = fraction
                        requestPreviewFrame(at: time)
                    } else if !isDraggingScrubber {
                        hoveredTime = nil
                        playerController.cancelPreview()
                    }
                }
            )
            .frame(minWidth: sliderMinWidth, maxWidth: .infinity)
            .frame(height: sliderHeight)
            .background {
                if MediaCoordinator.shared.isAudioMode && !playerController.audioWaveformPeaks.isEmpty {
                    let peaks = playerController.audioWaveformPeaks
                    let progress = timeState.duration > 0 ? max(0, min(1, currentTimeValue / timeState.duration)) : 0
                    GeometryReader { geo in
                        let count = peaks.count
                        let step = geo.size.width / CGFloat(max(1, count))
                        HStack(alignment: .center, spacing: 1) {
                            ForEach(0..<count, id: \.self) { i in
                                let frac = Double(i) / Double(max(1, count - 1))
                                Capsule()
                                    .fill(Color.white.opacity(frac <= progress ? 0.55 : 0.18))
                                    .frame(width: max(1, step - 1), height: max(2, CGFloat(peaks[i]) * sliderHeight * 0.9))
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                if timeState.duration > 0 {
                    GeometryReader { geo in
                        let inset: CGFloat = 6.0
                        let usable = max(1.0, geo.size.width - inset * 2.0)

                        // A–B Loop Range & Markers
                        if let a = playerController.abLoopStart {
                            let clampedA = max(0, min(timeState.duration, a))
                            let xA = inset + usable * CGFloat(clampedA / timeState.duration)

                            if let b = playerController.abLoopEnd, b > a {
                                let clampedB = max(0, min(timeState.duration, b))
                                let xB = inset + usable * CGFloat(clampedB / timeState.duration)
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(Color.yellow.opacity(0.38))
                                    .frame(width: max(2, xB - xA), height: 6)
                                    .position(x: (xA + xB) * 0.5, y: geo.size.height * 0.5)

                                RoundedRectangle(cornerRadius: 1, style: .continuous)
                                    .fill(Color.yellow)
                                    .frame(width: 2.5, height: 12)
                                    .position(x: xB, y: geo.size.height * 0.5)
                            }

                            RoundedRectangle(cornerRadius: 1, style: .continuous)
                                .fill(Color.yellow)
                                .frame(width: 2.5, height: 12)
                                .position(x: xA, y: geo.size.height * 0.5)
                        }

                        // Chapter Markers
                        if !playerController.chapters.isEmpty {
                            ForEach(playerController.chapters) { chapter in
                                if chapter.startTime > 0.5 && chapter.startTime < timeState.duration - 0.5 {
                                    let x = inset + usable * CGFloat(chapter.startTime / timeState.duration)
                                    Capsule()
                                        .fill(Color.white.opacity(0.5))
                                        .frame(width: 2, height: 7)
                                        .position(x: x, y: geo.size.height * 0.5)
                                }
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if let displayTime = isDraggingScrubber ? scrubTime : hoveredTime, timeState.duration > 0 {
                    GeometryReader { geo in
                        let hasImage = (previewImage != nil)
                        let activeChapterTitle = chapterTitle(at: displayTime)
                        let hasChapter = (activeChapterTitle?.isEmpty == false)
                        let labelHeight: CGFloat = hasChapter ? 36 : 22
                        let bubbleWidth: CGFloat = hasImage ? 176 : (hasChapter ? 140 : 58)
                        let thumbHeight: CGFloat = hasImage ? (bubbleWidth / previewAspectRatio).rounded() : 0
                        let bubbleHeight: CGFloat = thumbHeight + labelHeight
                        let rawX = hoverFraction * geo.size.width
                        let clampedX = max(bubbleWidth * 0.5, min(geo.size.width - bubbleWidth * 0.5, rawX))

                        VStack(spacing: 0) {
                            if let img = previewImage {
                                Image(decorative: img, scale: 1.0, orientation: .up)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: bubbleWidth, height: thumbHeight)
                                    .clipped()
                            }

                            VStack(spacing: 1) {
                                if let title = activeChapterTitle, !title.isEmpty {
                                    Text(title)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundColor(.white.opacity(0.85))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .padding(.horizontal, 6)
                                }
                                Text(formatTime(displayTime))
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .foregroundColor(.white)
                            }
                            .frame(width: bubbleWidth, height: labelHeight)
                            .background(.ultraThinMaterial)
                            .environment(\.colorScheme, .dark)
                        }
                        .frame(width: bubbleWidth, height: bubbleHeight)
                        .clipShape(RoundedRectangle(cornerRadius: hasImage ? 7 : 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: hasImage ? 7 : 6, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.55), radius: 10, y: 4)
                        .position(x: clampedX, y: -(bubbleHeight * 0.5 + 10))
                        .allowsHitTesting(false)
                    }
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: timeState.duration) { _ in
                previewImage = nil
                previewImageKey = -1
            }

            Text(formatRemainingTime())
                .font(.system(size: fontSize, weight: .medium))
                .monospacedDigit()
                .foregroundColor(.white.opacity(textOpacity))
                .frame(minWidth: 42, alignment: .trailing)
        }
    }

    private func chapterTitle(at seconds: Double) -> String? {
        playerController.chapters.last { seconds >= $0.startTime }?.title
    }

    private func requestPreviewFrame(at seconds: Double) {
        playerController.requestPreview(at: seconds) { image, key in
            guard key != previewImageKey else { return }
            previewImageKey = key
            previewImage = image
        }
    }

    private func formatRemainingTime() -> String {
        let maxD = timeState.duration
        let cur = currentTimeValue
        if maxD > 0 {
            let rem = max(0, maxD - cur)
            return "-\(formatTime(rem))"
        }
        return "--:--"
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && !seconds.isNaN else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
