import SwiftUI
import AppKit
import UniformTypeIdentifiers

public struct PlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    public init() {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    public var body: some Scene {
        Window("Player", id: "main") {
            MainWindowView()
                .ignoresSafeArea()
                .onOpenURL { url in
                    Task { @MainActor in
                        handleIncomingURL(url)
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 580, height: 380)
        .commands {
            PlayerCommands()
        }

        Settings {
            SettingsView()
        }
    }

    @MainActor
    private func handleIncomingURL(_ url: URL) {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows {
            if window.canBecomeKey {
                window.makeKeyAndOrderFront(nil)
            }
        }

        if url.isFileURL {
            MediaCoordinator.shared.openLocalFile(url: url)
            return
        }

        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "player" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                if components.host?.lowercased() == "open" {
                    if let targetURL = components.queryItems?.first(where: { $0.name == "url" })?.value {
                        let timeParam = components.queryItems?.first(where: { $0.name == "time" })?.value
                        let initTime = timeParam.flatMap { Double($0) }
                        MediaCoordinator.shared.openOnlineURL(string: targetURL, initialTime: initTime)
                        return
                    }
                }
            }

            let absolute = url.absoluteString
            if absolute.hasPrefix("player://") {
                let stripped = String(absolute.dropFirst("player://".count))
                if stripped.hasPrefix("http://") || stripped.hasPrefix("https://") {
                    MediaCoordinator.shared.openOnlineURL(string: stripped)
                    return
                }
            }
        }

        MediaCoordinator.shared.openOnlineURL(string: url.absoluteString)
    }
}

// MARK: - Native Commands
struct PlayerCommands: Commands {
    @ObservedObject var windowManager = WindowManager.shared
    @ObservedObject var playerController = PlayerController.shared
    @ObservedObject var playlistManager = PlaylistManager.shared

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                UpdateChecker.check(repo: "passs0/player", appName: "Player")
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("Open Media File…") {
                PlayerCommands.openFileDialog()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Open Folder…") {
                PlayerCommands.openFolderDialog()
            }
            .keyboardShortcut("o", modifiers: [.shift, .command])

            Button("Open Location…") {
                NotificationCenter.default.post(name: .openURLSheetNotification, object: nil)
            }
            .keyboardShortcut("l", modifiers: .command)

            Menu("Open Recent") {
                let recents = NSDocumentController.shared.recentDocumentURLs
                if recents.isEmpty {
                    Text("No Recent Documents")
                } else {
                    ForEach(recents.prefix(10), id: \.self) { url in
                        Button(url.lastPathComponent) {
                            Task { @MainActor in
                                MediaCoordinator.shared.openLocalFile(url: url)
                            }
                        }
                    }
                    Divider()
                    Button("Clear Menu") {
                        NSDocumentController.shared.clearRecentDocuments(nil)
                    }
                }
            }

            Divider()

            Button("Close") {
                NotificationCenter.default.post(name: .closeMediaNotification, object: nil)
            }
            .keyboardShortcut("w", modifiers: .command)
        }

        CommandGroup(replacing: .sidebar) {
            Button("Actual Size") {
                WindowManager.shared.zoomToActualSize()
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("Double Size") {
                WindowManager.shared.zoomToDoubleSize()
            }
            .keyboardShortcut("2", modifiers: .command)

            Button("Fit to Screen") {
                WindowManager.shared.zoomToFitScreen()
            }
            .keyboardShortcut("3", modifiers: .command)

            Divider()

            Button("Enter Full Screen") {
                WindowManager.shared.toggleFullScreen()
            }
            .keyboardShortcut("f", modifiers: [.control, .command])

            Divider()

            Button(windowManager.isPinnedAlwaysOnTop ? "Unpin from Always on Top" : "Keep Window Always on Top") {
                WindowManager.shared.togglePinAlwaysOnTop()
            }
            .keyboardShortcut("p", modifiers: [.command, .option])

            Button(playerController.isLoopEnabled ? "Disable Loop" : "Loop") {
                PlayerController.shared.toggleLoop()
            }
            .keyboardShortcut("l", modifiers: [.option, .command])

            Menu("A–B Loop") {
                Button("Set Point A") {
                    PlayerController.shared.setABLoopStart()
                }
                Button("Set Point B") {
                    PlayerController.shared.setABLoopEnd()
                }
                .disabled(playerController.abLoopStart == nil)
                Divider()
                Button("Clear A–B Loop") {
                    PlayerController.shared.clearABLoop()
                }
                .disabled(playerController.abLoopStart == nil && playerController.abLoopEnd == nil)
            }

            Divider()

            Button(playlistManager.isSidebarPresented ? "Hide Up Next Sidebar" : "Show Up Next Sidebar") {
                PlaylistManager.shared.toggleSidebar()
            }
            .keyboardShortcut("u", modifiers: [.shift, .command])

            Divider()

            Menu("Chapters") {
                if playerController.chapters.isEmpty {
                    Text("No Chapters")
                } else {
                    Button("Previous Chapter") {
                        PlayerController.shared.previousChapter()
                    }
                    .keyboardShortcut("[", modifiers: .command)

                    Button("Next Chapter") {
                        PlayerController.shared.nextChapter()
                    }
                    .keyboardShortcut("]", modifiers: .command)

                    Divider()

                    let currentChapID = playerController.currentChapter?.id
                    ForEach(playerController.chapters) { chapter in
                        Button {
                            PlayerController.shared.jumpToChapter(chapter)
                        } label: {
                            if chapter.id == currentChapID {
                                Label("\(chapter.title) (\(chapter.formattedStartTime))", systemImage: "checkmark")
                            } else {
                                Text("\(chapter.title) (\(chapter.formattedStartTime))")
                            }
                        }
                    }
                }
            }

            Divider()

            Button("Movie Inspector") {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    let next = !MediaCoordinator.shared.isInspectorPresented
                    if next {
                        PlaylistManager.shared.isSidebarPresented = false
                    }
                    MediaCoordinator.shared.isInspectorPresented = next
                }
            }
            .keyboardShortcut("i", modifiers: .command)
        }

        CommandMenu("Playback") {
            Button(playerController.isPlaying ? "Pause" : "Play") {
                PlayerController.shared.togglePlayPause()
            }
            .keyboardShortcut(.space, modifiers: [])

            Button("Step Forward 5s") {
                PlayerController.shared.seekRelative(seconds: 5)
            }
            .keyboardShortcut(.rightArrow, modifiers: [])

            Button("Step Backward 5s") {
                PlayerController.shared.seekRelative(seconds: -5)
            }
            .keyboardShortcut(.leftArrow, modifiers: [])

            Button("Jump Forward 30s") {
                PlayerController.shared.seekRelative(seconds: 30)
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)

            Button("Jump Backward 30s") {
                PlayerController.shared.seekRelative(seconds: -30)
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)

            Divider()

            Button("Previous in Queue") {
                PlaylistManager.shared.playPrevious()
            }
            .keyboardShortcut("[", modifiers: [.shift, .command])
            .disabled(!playlistManager.hasPrevious)

            Button("Next in Queue") {
                PlaylistManager.shared.playNext()
            }
            .keyboardShortcut("]", modifiers: [.shift, .command])
            .disabled(!playlistManager.hasNext)

            Toggle("Continuous Playback", isOn: $playlistManager.isContinuousPlaybackEnabled)

            Button(playlistManager.repeatMode == .all ? "Disable Queue Repeat" : "Repeat Queue") {
                PlaylistManager.shared.toggleRepeatMode()
            }

            Divider()

            Button("Step Forward 1 Frame") {
                PlayerController.shared.stepFrame(by: 1)
            }
            .keyboardShortcut(".", modifiers: [])

            Button("Step Backward 1 Frame") {
                PlayerController.shared.stepFrame(by: -1)
            }
            .keyboardShortcut(",", modifiers: [])

            Divider()

            Button(PlayerController.shared.isMuted ? "Unmute" : "Mute") {
                PlayerController.shared.toggleMute()
            }
            .keyboardShortcut("m", modifiers: [])

            Button(AudioManager.shared.isEnhanceDialogueEnabled ? "Disable Enhance Dialogue" : "Enhance Dialogue") {
                AudioManager.shared.toggleEnhanceDialogue()
            }

            Divider()

            Menu("Playback Speed") {
                ForEach(PlaybackSpeedMenuPresenter.availableRates, id: \.self) { r in
                    Button {
                        PlayerController.shared.playbackRate = r
                        let label = r == 1.0 ? "1× (Normal)" : "\(PlaybackSpeedMenuPresenter.formatRate(r))×"
                        PlayerController.shared.showHUD(message: "Playback Speed: \(label)", iconName: "gauge.with.dots.needle.50percent")
                    } label: {
                        let label = r == 1.0 ? "1× (Normal)" : "\(PlaybackSpeedMenuPresenter.formatRate(r))×"
                        if abs(playerController.playbackRate - r) < 0.01 {
                            Label(label, systemImage: "checkmark")
                        } else {
                            Text(label)
                        }
                    }
                }
            }

            Divider()

            Menu("Subtitles") {
                Button("Search Subtitles Online…") {
                    NotificationCenter.default.post(name: .openSubtitleSearchSheetNotification, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .option])

                Divider()

                Menu("Subtitle Delay") {
                    Button("Earlier by 0.5s") {
                        SubtitleManager.shared.adjustSubtitleDelay(by: -0.5)
                    }
                    .keyboardShortcut("G", modifiers: [.shift])

                    Button("Earlier by 0.1s") {
                        SubtitleManager.shared.adjustSubtitleDelay(by: -0.1)
                    }
                    .keyboardShortcut("g", modifiers: [])

                    Button("Reset Delay to 0.0s") {
                        SubtitleManager.shared.resetSubtitleDelay()
                    }
                    .keyboardShortcut("g", modifiers: [.option])

                    Button("Later by 0.1s") {
                        SubtitleManager.shared.adjustSubtitleDelay(by: 0.1)
                    }
                    .keyboardShortcut("h", modifiers: [])

                    Button("Later by 0.5s") {
                        SubtitleManager.shared.adjustSubtitleDelay(by: 0.5)
                    }
                    .keyboardShortcut("H", modifiers: [.shift])
                }

                Divider()

                Menu("Placement") {
                    Button("In Letterbox Bar (Display Height)") {
                        SubtitleManager.shared.setPlacement(.letterbox)
                    }
                    Button("Inside Video (Media Height)") {
                        SubtitleManager.shared.setPlacement(.mediaFrame)
                    }

                    Divider()

                    Button("Toggle Placement") {
                        SubtitleManager.shared.togglePlacement()
                    }
                    .keyboardShortcut("z", modifiers: [])
                }
            }

            Button("Toggle Aspect Ratio (Fit / Fill)") {
                PlayerController.shared.toggleLetterbox()
            }
            .keyboardShortcut("c", modifiers: [])

            Divider()

            Button("Take Screenshot") {
                PlayerController.shared.takeScreenshot()
            }
            .keyboardShortcut("s", modifiers: .command)
        }
    }

    @MainActor
    public static func openFileDialog() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        let mediaExtensions = [
            "flac", "alac", "m4a", "aac", "wav", "aiff", "ogg", "opus",
            "mkv", "webm", "avi", "ts", "flv", "m4v", "thd", "truehd"
        ]
        panel.allowedContentTypes = [
            .movie, .video, .quickTimeMovie, .mpeg4Movie, .audio, .mp3
        ] + mediaExtensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            let urls = panel.urls
            Task { @MainActor in
                PlaylistManager.shared.openURLs(urls)
            }
        }
    }

    @MainActor
    public static func openFolderDialog() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { @MainActor in
                PlaylistManager.shared.openFolder(url)
            }
        }
    }
}

public extension Notification.Name {
    static let openURLSheetNotification = Notification.Name("PlayerOpenURLSheetNotification")
    static let openPrerequisitesSheetNotification = Notification.Name("PlayerOpenPrerequisitesSheetNotification")
    static let openSubtitleSearchSheetNotification = Notification.Name("PlayerOpenSubtitleSearchSheetNotification")
    static let closeMediaNotification = Notification.Name("PlayerCloseMediaNotification")
}
