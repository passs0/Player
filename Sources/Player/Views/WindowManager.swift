import AppKit
import SwiftUI
import Combine

/// Manages window presentation styles, smooth sizing to video natural resolution,
/// aspect-ratio preservation, titlebar proxy icons, and Desktop Always-On-Top floating behavior.
@MainActor
public final class WindowManager: NSObject, ObservableObject {
    public static let shared = WindowManager()

    /// Indicates whether the window is pinned always on top of other desktop windows.
    @Published public private(set) var isPinnedAlwaysOnTop: Bool = false

    /// Tracks active Full Screen transitions to prevent AppKit animation deadlocks.
    @Published public private(set) var isTransitioningFullScreen: Bool = false

    public weak var mainWindow: NSWindow?
    public private(set) var preFullScreenFrame: NSRect?
    public private(set) var hasAppliedInitialMediaSize: Bool = false
    private var preMediaFrame: NSRect?
    private var currentNaturalSize: CGSize?
    private var fullScreenExitObserver: NSObjectProtocol?
    private var windowNotificationObservers: [NSObjectProtocol] = []

    public static let welcomeDefaultSize = CGSize(width: 580, height: 380)
    public static let audioDefaultSize = CGSize(width: 440, height: 500)
    public static let audioMinSize = CGSize(width: 320, height: 360)
    public static let videoMinSize = CGSize(width: 320, height: 180)

    private override init() {
        super.init()
    }

    /// Registers the main application window without hijacking SwiftUI's internal delegate.
    public func register(window: NSWindow) {
        if self.mainWindow === window { return }
        self.mainWindow = window

        // DO NOT override window.delegate! SwiftUI.AppKitWindow relies on its internal WindowDelegate
        // for full screen enter/exit frame restoration and scene management.
        setupWindowNotifications(for: window)

        window.tabbingMode = .disallowed
        window.styleMask.insert([.titled, .closable, .miniaturizable, .fullSizeContentView])
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.hasShadow = true
        window.isOpaque = true
        window.isMovableByWindowBackground = true
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.titleVisibility = .hidden
        window.title = "Player"
        if MediaCoordinator.shared.state == .idle {
            transitionToWelcome(animated: false)
        } else {
            applyChrome(isIdle: false)
        }
    }

    /// Single source of truth for main window chrome across welcome, audio, and video modes.
    public func applyChrome(isIdle: Bool) {
        guard let window = mainWindow, !isTransitioningFullScreen else { return }
        window.isOpaque = true
        window.hasShadow = true
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.titleVisibility = .hidden
        window.tabbingMode = .disallowed
        window.isMovableByWindowBackground = true
        window.styleMask.insert([.titled, .closable, .miniaturizable, .fullSizeContentView])

        if isIdle {
            window.backgroundColor = .windowBackgroundColor
            window.appearance = nil
            window.styleMask.remove(.resizable)
            window.standardWindowButton(.zoomButton)?.isEnabled = false
        } else {
            window.backgroundColor = .black
            window.appearance = NSAppearance(named: .darkAqua)
            window.styleMask.insert(.resizable)
            window.standardWindowButton(.zoomButton)?.isEnabled = true
        }
    }

    private func setupWindowNotifications(for window: NSWindow) {
        for obs in windowNotificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowNotificationObservers.removeAll()

        let center = NotificationCenter.default

        let willEnter = center.addObserver(
            forName: NSWindow.willEnterFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.isTransitioningFullScreen = true
                if let win = self.mainWindow, !win.styleMask.contains(.fullScreen), win.frame.width >= 100 {
                    self.preFullScreenFrame = win.frame
                }
            }
        }

        let didEnter = center.addObserver(
            forName: NSWindow.didEnterFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.isTransitioningFullScreen = false
            }
        }

        let willExit = center.addObserver(
            forName: NSWindow.willExitFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.isTransitioningFullScreen = true
            }
        }

        let didExit = center.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.isTransitioningFullScreen = false
                
                // Immediately trigger clean layout recalculation
                self.mainWindow?.contentView?.needsLayout = true
                self.mainWindow?.contentView?.layoutSubtreeIfNeeded()
            }
        }

        let didResize = center.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self, let win = self.mainWindow else { return }
                if !win.styleMask.contains(.fullScreen) && !self.isTransitioningFullScreen && win.frame.width >= 100 {
                    self.preFullScreenFrame = win.frame
                }
            }
        }

        let willClose = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                PlayerController.shared.shutdownOnQuit()
                SleepPreventionManager.shared.setSleepDisabled(false)
                SubtitleManager.shared.reset()
                MediaCoordinator.shared.stop()
            }
        }

        windowNotificationObservers = [willEnter, didEnter, willExit, didExit, didResize, willClose]
    }

    /// Adapts window size smoothly based on whether media is pure audio, video, or idle.
    public func transitionToMedia(isAudio: Bool, videoSize: CGSize? = nil, animated: Bool = true) {
        guard let window = mainWindow else { return }

        if isAudio {
            currentNaturalSize = nil
            window.minSize = Self.audioMinSize
            window.maxSize = CGSize(width: 10000, height: 10000)

            let current = window.frame
            let newWidth = Self.audioDefaultSize.width
            let newHeight = Self.audioDefaultSize.height
            let newX = max(40, current.origin.x + (current.width - newWidth) / 2)
            let newY = max(40, current.origin.y + (current.height - newHeight) / 2)

            let targetRect = NSRect(x: newX, y: newY, width: newWidth, height: newHeight)
            window.setFrame(targetRect, display: true, animate: animated)
        } else {
            let natSize = videoSize ?? currentNaturalSize ?? CGSize(width: 900, height: 506)
            currentNaturalSize = natSize

            window.minSize = Self.videoMinSize
            window.contentMinSize = Self.videoMinSize
            window.maxSize = CGSize(width: 10000, height: 10000)
            window.contentMaxSize = CGSize(width: 10000, height: 10000)
            applyChrome(isIdle: false)

            let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let maxW = screen.width * 0.82
            let maxH = screen.height * 0.82

            var targetW = natSize.width
            var targetH = natSize.height

            // Scale down to fit screen if needed
            let scaleW = maxW / max(targetW, 1)
            let scaleH = maxH / max(targetH, 1)
            let fitScale = min(1.0, min(scaleW, scaleH))

            targetW *= fitScale
            targetH *= fitScale

            // Ensure not smaller than minimum size
            if targetW < Self.videoMinSize.width {
                let up = Self.videoMinSize.width / targetW
                targetW *= up
                targetH *= up
            }

            let current = window.frame
            let clampedW = min(targetW, screen.width)
            let clampedH = min(targetH, screen.height)
            var newX = current.origin.x - (clampedW - current.width) / 2
            var newY = current.origin.y - (clampedH - current.height) / 2
            newX = max(screen.minX, min(screen.maxX - clampedW, newX))
            newY = max(screen.minY, min(screen.maxY - clampedH, newY))

            let targetRect = NSRect(x: newX.rounded(), y: newY.rounded(), width: clampedW.rounded(), height: clampedH.rounded())
            self.preFullScreenFrame = targetRect

            // Only lock `hasAppliedInitialMediaSize` once the real natural video size is known.
            // Earlier calls with `videoSize == nil` prepare window chrome without preventing the
            // real aspect ratio from resizing the window when the track finishes loading.
            if !hasAppliedInitialMediaSize {
                if videoSize != nil {
                    hasAppliedInitialMediaSize = true
                }
                if !window.styleMask.contains(.fullScreen) {
                    window.setFrame(targetRect, display: true, animate: animated)
                }
            }
        }
    }

    /// Resets initial media sizing so the next loaded video opens at its own native size.
    public func resetInitialMediaSize() {
        hasAppliedInitialMediaSize = false
    }

    /// Returns the window to the clean, compact Welcome screen presentation.
    public func transitionToWelcome(animated: Bool = true) {
        hasAppliedInitialMediaSize = false
        guard let window = mainWindow else { return }

        // If currently in macOS native Full Screen, exit full screen first to prevent AppKit animation freezes
        if window.styleMask.contains(.fullScreen) {
            if let existing = fullScreenExitObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            fullScreenExitObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    if let obs = self.fullScreenExitObserver {
                        NotificationCenter.default.removeObserver(obs)
                        self.fullScreenExitObserver = nil
                    }
                    self.transitionToWelcome(animated: animated)
                }
            }
            window.toggleFullScreen(nil)
            return
        }

        currentNaturalSize = nil
        window.minSize = Self.welcomeDefaultSize
        window.contentMinSize = Self.welcomeDefaultSize
        window.maxSize = Self.welcomeDefaultSize
        window.contentMaxSize = Self.welcomeDefaultSize
        applyChrome(isIdle: true)
        window.representedURL = nil
        window.title = "Player"
        updateTitlebarVisibility(visible: true, animated: animated)

        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetW = Self.welcomeDefaultSize.width
        let targetH = Self.welcomeDefaultSize.height
        let newX = screen.minX + (screen.width - targetW) / 2
        let newY = screen.minY + (screen.height - targetH) / 2

        let targetRect = NSRect(x: newX, y: newY, width: targetW, height: targetH)
        window.setFrame(targetRect, display: true, animate: animated)
    }

    /// Sets the document URL and title for macOS document proxy icon integration.
    public func setMediaDocument(url: URL?, title: String?) {
        guard let window = mainWindow else { return }
        window.representedURL = url
        window.title = title ?? (url?.deletingPathExtension().lastPathComponent ?? "Player")
    }

    /// Fades only the close/minimize/zoom traffic lights in or out with the player controls.
    /// With `titlebarAppearsTransparent = true` and `titleVisibility = .hidden`, no dark titlebar
    /// strip or text hangs over the video in windowed mode.
    public func updateTitlebarVisibility(visible: Bool, animated: Bool = true) {
        guard let window = mainWindow, !window.styleMask.contains(.fullScreen) else { return }
        let buttons: [NSButton] = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        let targetAlpha: CGFloat = visible ? 1.0 : 0.0
        guard buttons.contains(where: { abs($0.alphaValue - targetAlpha) > 0.001 }) else { return }
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                for button in buttons {
                    button.animator().alphaValue = targetAlpha
                }
            }
        } else {
            for button in buttons {
                button.alphaValue = targetAlpha
            }
        }
    }

    /// QuickTime Zoom: Actual Size (⌘1)
    public func zoomToActualSize() {
        guard let window = mainWindow, let size = currentNaturalSize, size.width > 0, size.height > 0 else { return }
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = screen.width * 0.95
        let maxH = screen.height * 0.95
        let scale = min(1.0, min(maxW / size.width, maxH / size.height))
        let targetW = size.width * scale
        let targetH = size.height * scale
        let current = window.frame
        let newX = max(screen.minX, current.origin.x - (targetW - current.width) / 2)
        let newY = max(screen.minY, current.origin.y - (targetH - current.height) / 2)
        window.setFrame(NSRect(x: newX, y: newY, width: targetW, height: targetH), display: true, animate: true)
    }

    /// QuickTime Zoom: Double Size (⌘2)
    public func zoomToDoubleSize() {
        guard let window = mainWindow, let size = currentNaturalSize, size.width > 0, size.height > 0 else { return }
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetW = min(screen.width * 0.95, size.width * 2.0)
        let targetH = targetW / (size.width / size.height)
        let current = window.frame
        let newX = max(screen.minX, current.origin.x - (targetW - current.width) / 2)
        let newY = max(screen.minY, current.origin.y - (targetH - current.height) / 2)
        window.setFrame(NSRect(x: newX, y: newY, width: targetW, height: targetH), display: true, animate: true)
    }

    /// QuickTime Zoom: Fit to Screen (⌘3 or ⌘0)
    public func zoomToFitScreen() {
        guard let window = mainWindow, let size = currentNaturalSize, size.width > 0, size.height > 0 else { return }
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let aspect = size.width / size.height
        let screenAspect = screen.width / screen.height
        let targetW: CGFloat
        let targetH: CGFloat
        if screenAspect > aspect {
            targetH = screen.height * 0.92
            targetW = targetH * aspect
        } else {
            targetW = screen.width * 0.92
            targetH = targetW / aspect
        }
        let newX = screen.minX + (screen.width - targetW) / 2
        let newY = screen.minY + (screen.height - targetH) / 2
        window.setFrame(NSRect(x: newX, y: newY, width: targetW, height: targetH), display: true, animate: true)
    }

    /// Toggles Always-On-Top floating window level.
    public func togglePinAlwaysOnTop() {
        isPinnedAlwaysOnTop.toggle()
        guard let window = mainWindow else { return }
        window.level = isPinnedAlwaysOnTop ? .floating : .normal
        if isPinnedAlwaysOnTop {
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        } else {
            window.collectionBehavior = [.fullScreenPrimary, .managed]
        }
    }

    /// Safely toggles Full Screen on the primary player window without risking targeting auxiliary toolbars.
    public func toggleFullScreen() {
        guard !isTransitioningFullScreen else { return }
        guard let window = mainWindow ?? NSApp.windows.first(where: { !($0 is NSPanel) && $0.className != "NSTitlebarToolbarWindow" && $0.canBecomeMain }) else { return }

        // Ensure application and window are active and key so macOS automatically switches Space to the video
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        window.toggleFullScreen(nil)

        // Safety watchdog: reset transition flag if AppKit drops notification under extreme load
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self?.isTransitioningFullScreen == true {
                self?.isTransitioningFullScreen = false
            }
        }
    }
}
