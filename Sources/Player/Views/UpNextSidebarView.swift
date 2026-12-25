import SwiftUI
import AppKit
import UniformTypeIdentifiers

public enum SidebarTab: String, CaseIterable {
    case upNext = "Up Next"
    case chapters = "Chapters"
}

/// Minimalist QuickTime-style trailing glass overlay for Queue ("Up Next") and Chapter Markers.
public struct UpNextSidebarView: View {
    @ObservedObject var playlistManager: PlaylistManager
    @ObservedObject var playerController: PlayerController
    @ObservedObject var timeState = PlayerTimeState.shared

    @State private var selectedTab: SidebarTab = .upNext
    @State private var hoveredItemID: UUID?
    @State private var hoveredChapterID: MediaChapter.ID?
    @State private var isDropTargeted = false

    public init(
        playlistManager: PlaylistManager,
        playerController: PlayerController
    ) {
        self.playlistManager = playlistManager
        self.playerController = playerController
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar

            if selectedTab == .upNext {
                upNextList
            } else {
                chaptersList
            }

            if playerController.abLoopStart != nil || playerController.abLoopEnd != nil {
                abLoopFooter
            }
        }
        .playerLiquidGlass(cornerRadius: 22, isHighlighted: isDropTargeted)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .onTapGesture {
            // Absorb taps inside the glass card
        }
    }

    // MARK: - Single Clean Header

    private var headerBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                pillTabButton(
                    title: "Up Next",
                    count: playlistManager.items.count,
                    tab: .upNext
                )
                pillTabButton(
                    title: "Chapters",
                    count: playerController.chapters.count,
                    tab: .chapters
                )
            }
            .padding(3)
            .background(Capsule().fill(Color.white.opacity(0.08)))

            Spacer(minLength: 4)

            Menu {
                Button("Add Files…") {
                    openAddPanel(chooseDirectories: false)
                }
                Button("Add Folder…") {
                    openAddPanel(chooseDirectories: true)
                }
                if playlistManager.canLoadSiblingFolder {
                    Button("Load Current Folder") {
                        playlistManager.loadSiblingFolderForCurrentItem()
                    }
                }

                Divider()

                Button {
                    playlistManager.isContinuousPlaybackEnabled.toggle()
                } label: {
                    if playlistManager.isContinuousPlaybackEnabled {
                        Label("Continuous Playback", systemImage: "checkmark")
                    } else {
                        Text("Continuous Playback")
                    }
                }

                Button {
                    playlistManager.toggleRepeatMode()
                } label: {
                    if playlistManager.repeatMode == .all {
                        Label("Repeat Queue", systemImage: "checkmark")
                    } else {
                        Text("Repeat Queue")
                    }
                }

                if playlistManager.items.count > 1 {
                    Divider()
                    Button("Clear Upcoming") {
                        playlistManager.clearUpcoming()
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Queue Options")

            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    playlistManager.isSidebarPresented = false
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .help("Close (⇧⌘U)")
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private func pillTabButton(title: String, count: Int, tab: SidebarTab) -> some View {
        let isSelected = (selectedTab == tab)
        return Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundColor(isSelected ? .white.opacity(0.85) : .white.opacity(0.5))
                }
            }
            .foregroundColor(isSelected ? .white : .white.opacity(0.65))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(isSelected ? Color.white.opacity(0.18) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Up Next List

    @ViewBuilder
    private var upNextList: some View {
        if playlistManager.items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 26, weight: .light))
                    .foregroundColor(.white.opacity(0.38))
                Text("Queue is Empty")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                Text("Drop files or a folder here, or use ··· to add media.")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(Array(playlistManager.items.enumerated()), id: \.element.id) { idx, item in
                        let isCurrent = (idx == playlistManager.currentIndex)
                        let isHovered = (hoveredItemID == item.id)

                        HStack(spacing: 10) {
                            Group {
                                if isCurrent {
                                    Image(systemName: playerController.isPlaying ? "speaker.wave.2.fill" : "play.fill")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundColor(.white)
                                } else {
                                    Text("\(idx + 1)")
                                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                                        .foregroundColor(.white.opacity(0.45))
                                }
                            }
                            .frame(width: 18, alignment: .center)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.system(size: 12.5, weight: isCurrent ? .semibold : .regular))
                                    .foregroundColor(isCurrent ? .white : .white.opacity(0.88))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if let dur = item.duration, dur > 0 {
                                    Text(formatTime(dur))
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundColor(.white.opacity(0.5))
                                }
                            }

                            Spacer(minLength: 4)

                            if isHovered && playlistManager.items.count > 1 {
                                Button {
                                    playlistManager.removeItem(id: item.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundColor(.white.opacity(0.55))
                                }
                                .buttonStyle(.plain)
                                .help("Remove from Queue")
                            }
                        }
                        .padding(.vertical, 7)
                        .padding(.horizontal, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(
                                    isCurrent
                                    ? Color.white.opacity(0.16)
                                    : (isHovered ? Color.white.opacity(0.08) : Color.clear)
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .onHover { hovering in
                            hoveredItemID = hovering ? item.id : (hoveredItemID == item.id ? nil : hoveredItemID)
                        }
                        .onTapGesture {
                            playlistManager.playItem(id: item.id)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .frame(maxHeight: .infinity)
        }
    }

    // MARK: - Chapters List

    @ViewBuilder
    private var chaptersList: some View {
        if playerController.chapters.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 26, weight: .light))
                    .foregroundColor(.white.opacity(0.38))
                Text("No Chapter Markers")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                Text("Chapters embedded in MP4, MKV, or M4A files will appear here.")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let activeID = playerController.chapters.last { $0.startTime <= timeState.currentTime + 0.5 }?.id
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(Array(playerController.chapters.enumerated()), id: \.element.id) { idx, chapter in
                        let isActive = (chapter.id == activeID)
                        let isHovered = (hoveredChapterID == chapter.id)
                        Button {
                            playerController.jumpToChapter(chapter)
                        } label: {
                            HStack(spacing: 10) {
                                Text(chapter.formattedStartTime)
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundColor(isActive ? .white : .white.opacity(0.52))
                                    .frame(minWidth: 44, alignment: .leading)

                                Text(chapter.title.isEmpty ? "Chapter \(idx + 1)" : chapter.title)
                                    .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
                                    .foregroundColor(isActive ? .white : .white.opacity(0.88))
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                Spacer(minLength: 4)

                                if isActive {
                                    Circle()
                                        .fill(Color.white)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(
                                        isActive
                                        ? Color.white.opacity(0.16)
                                        : (isHovered ? Color.white.opacity(0.08) : Color.clear)
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            hoveredChapterID = hovering ? chapter.id : (hoveredChapterID == chapter.id ? nil : hoveredChapterID)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .frame(maxHeight: .infinity)
        }
    }

    // MARK: - A–B Loop Footer

    private var abLoopFooter: some View {
        HStack(spacing: 8) {
            Image(systemName: "repeat")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.yellow)

            if let a = playerController.abLoopStart {
                if let b = playerController.abLoopEnd {
                    Text("A–B: \(formatTime(a)) – \(formatTime(b))")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundColor(.white.opacity(0.92))
                } else {
                    Text("A: \(formatTime(a))")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundColor(.white.opacity(0.92))
                }
            }

            Spacer(minLength: 4)

            if playerController.abLoopStart != nil && playerController.abLoopEnd == nil {
                Button("Set B") {
                    playerController.setABLoopEnd()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.yellow)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.yellow.opacity(0.2)))
            }

            Button("Clear") {
                playerController.clearABLoop()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(.white.opacity(0.75))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.white.opacity(0.1)))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.05))
    }

    // MARK: - Helpers

    private func openAddPanel(chooseDirectories: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !chooseDirectories
        panel.canChooseDirectories = chooseDirectories
        panel.allowsMultipleSelection = true
        if !chooseDirectories {
            let mediaExtensions = [
                "flac", "alac", "m4a", "aac", "wav", "aiff", "ogg", "opus",
                "mkv", "webm", "avi", "ts", "flv", "m4v", "thd", "truehd"
            ]
            panel.allowedContentTypes = [
                .movie, .video, .quickTimeMovie, .mpeg4Movie, .audio, .mp3
            ] + mediaExtensions.compactMap { UTType(filenameExtension: $0) }
        }
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            playlistManager.appendURLs(panel.urls)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var matched = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            matched = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var resolvedURL: URL?
                if let url = item as? URL {
                    resolvedURL = url
                } else if let data = item as? Data {
                    resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                }
                if let url = resolvedURL {
                    Task { @MainActor in
                        playlistManager.appendURLs([url])
                    }
                }
            }
        }
        return matched
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
