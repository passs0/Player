import Foundation
import SwiftUI
import Combine
import PlayerCore

public enum PlaylistRepeatMode: String, CaseIterable, Sendable {
    case off = "Off"
    case all = "Repeat All"
}

public struct PlaylistItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let source: MediaSource
    public var title: String
    public var subtitle: String
    public var duration: Double?

    public init(
        id: UUID = UUID(),
        source: MediaSource,
        title: String? = nil,
        subtitle: String? = nil,
        duration: Double? = nil
    ) {
        self.id = id
        self.source = source
        self.title = title ?? source.displayName
        self.subtitle = subtitle ?? source.displaySubtitle
        self.duration = duration
    }
}

/// Manages the active playback queue ("Up Next"), folder ingestion, and continuous playback.
@MainActor
public final class PlaylistManager: ObservableObject {
    public static let shared = PlaylistManager()

    @Published public private(set) var items: [PlaylistItem] = []
    @Published public private(set) var currentIndex: Int? = nil
    @Published public var isSidebarPresented: Bool = false
    @Published public var isContinuousPlaybackEnabled: Bool = true
    @Published public var repeatMode: PlaylistRepeatMode = .off

    /// Guard flag to avoid resetting the queue when `MediaCoordinator` opens an item on our behalf.
    private var isOpeningFromQueue = false

    private init() {}

    public var currentItem: PlaylistItem? {
        guard let idx = currentIndex, items.indices.contains(idx) else { return nil }
        return items[idx]
    }

    public var hasNext: Bool {
        PlaylistQueueLogic.nextIndex(
            currentIndex: currentIndex,
            count: items.count,
            wrapAround: repeatMode == .all
        ) != nil
    }

    public var hasPrevious: Bool {
        PlaylistQueueLogic.previousIndex(
            currentIndex: currentIndex,
            count: items.count,
            wrapAround: repeatMode == .all
        ) != nil
    }

    public var canLoadSiblingFolder: Bool {
        guard case .local(let url) = currentItem?.source else { return false }
        let folder = url.deletingLastPathComponent()
        let siblings = PlaylistQueueLogic.mediaURLs(inFolder: folder)
        return siblings.count > 1 && siblings.count != items.count
    }

    // MARK: - Opening & Syncing

    /// Called by `MediaCoordinator.openSource` so direct opens (e.g. Open Recent / URL sheet) stay synced with the queue.
    public func syncExternalOpen(source: MediaSource) {
        guard !isOpeningFromQueue else { return }

        if let existingIdx = items.firstIndex(where: { $0.source == source }) {
            currentIndex = existingIdx
            return
        }

        items = [PlaylistItem(source: source)]
        currentIndex = 0
    }

    /// Updates metadata (e.g., resolved online title or duration) for the currently active queue item.
    public func updateCurrentMetadata(title: String? = nil, duration: Double? = nil) {
        guard let idx = currentIndex, items.indices.contains(idx) else { return }
        if let title, !title.isEmpty, items[idx].title != title {
            items[idx].title = title
        }
        if let duration, duration > 0, items[idx].duration != duration {
            items[idx].duration = duration
        }
    }

    /// Replaces the queue with the media files found inside `folderURL` and starts playback.
    public func openFolder(_ folderURL: URL) {
        let urls = PlaylistQueueLogic.mediaURLs(inFolder: folderURL)
        guard !urls.isEmpty else {
            PlayerController.shared.showHUD(message: "No playable media in folder", iconName: "folder.badge.questionmark")
            return
        }
        let newItems = urls.map { PlaylistItem(source: .local($0)) }
        replaceQueue(with: newItems, startAt: 0)
        PlayerController.shared.showHUD(
            message: "Queued \(newItems.count) items (⇧⌘U)",
            iconName: "music.note.list"
        )
    }

    /// Opens an array of local URLs (files and/or folders), building a queue and starting playback.
    public func openURLs(_ urls: [URL]) {
        let expanded = expandLocalURLs(urls)
        guard !expanded.isEmpty else { return }

        if expanded.count == 1, let only = expanded.first {
            MediaCoordinator.shared.openLocalFile(url: only)
            return
        }

        let newItems = expanded.map { PlaylistItem(source: .local($0)) }
        replaceQueue(with: newItems, startAt: 0)
        PlayerController.shared.showHUD(
            message: "Queued \(newItems.count) items (⇧⌘U)",
            iconName: "music.note.list"
        )
    }

    /// Appends local files or folders to the end of the current queue without interrupting playback.
    public func appendURLs(_ urls: [URL]) {
        let expanded = expandLocalURLs(urls)
        guard !expanded.isEmpty else { return }

        let existingSources = Set(items.map { $0.source })
        let additions = expanded
            .map { MediaSource.local($0) }
            .filter { !existingSources.contains($0) }
            .map { PlaylistItem(source: $0) }

        guard !additions.isEmpty else { return }
        let wasEmpty = items.isEmpty
        items.append(contentsOf: additions)

        if wasEmpty {
            playItem(at: 0)
        } else {
            NowPlayingManager.shared.updateQueueAvailability()
            PlayerController.shared.showHUD(
                message: "Added \(additions.count) item\(additions.count == 1 ? "" : "s") to Up Next",
                iconName: "text.badge.plus"
            )
        }
    }

    /// Loads all sibling media files from the current item's parent folder into the queue, preserving the current item.
    public func loadSiblingFolderForCurrentItem() {
        guard case .local(let url) = currentItem?.source else { return }
        let folder = url.deletingLastPathComponent()
        let siblings = PlaylistQueueLogic.mediaURLs(inFolder: folder)
        guard !siblings.isEmpty else { return }

        let newItems = siblings.map { PlaylistItem(source: .local($0)) }
        let newIdx = newItems.firstIndex(where: { $0.source == .local(url) }) ?? 0
        items = newItems
        currentIndex = newIdx
        NowPlayingManager.shared.updateQueueAvailability()
        PlayerController.shared.showHUD(
            message: "Loaded \(newItems.count) items from \(folder.lastPathComponent)",
            iconName: "folder"
        )
    }

    public func replaceQueue(with newItems: [PlaylistItem], startAt index: Int = 0) {
        items = newItems
        guard !newItems.isEmpty, newItems.indices.contains(index) else {
            currentIndex = nil
            NowPlayingManager.shared.updateQueueAvailability()
            return
        }
        playItem(at: index)
    }

    // MARK: - Playback Navigation

    public func playItem(at index: Int) {
        guard items.indices.contains(index) else { return }
        currentIndex = index
        let item = items[index]
        isOpeningFromQueue = true
        defer { isOpeningFromQueue = false }

        if case .local(let url) = item.source {
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        }
        MediaCoordinator.shared.openSource(item.source)
        NowPlayingManager.shared.updateQueueAvailability()
    }

    public func playItem(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        playItem(at: idx)
    }

    @discardableResult
    public func playNext() -> Bool {
        guard let nextIdx = PlaylistQueueLogic.nextIndex(
            currentIndex: currentIndex,
            count: items.count,
            wrapAround: repeatMode == .all
        ) else {
            return false
        }
        playItem(at: nextIdx)
        return true
    }

    @discardableResult
    public func playPrevious() -> Bool {
        guard let prevIdx = PlaylistQueueLogic.previousIndex(
            currentIndex: currentIndex,
            count: items.count,
            wrapAround: repeatMode == .all
        ) else {
            return false
        }
        playItem(at: prevIdx)
        return true
    }

    /// Called when the current media reaches its end. Returns `true` if continuous playback advanced to another item.
    @discardableResult
    public func handlePlaybackEnded() -> Bool {
        guard isContinuousPlaybackEnabled else { return false }
        return playNext()
    }

    // MARK: - Queue Editing

    public func moveItems(from sourceOffsets: IndexSet, to destination: Int) {
        let currentID = currentItem?.id
        items.move(fromOffsets: sourceOffsets, toOffset: destination)
        if let currentID {
            currentIndex = items.firstIndex(where: { $0.id == currentID })
        }
        NowPlayingManager.shared.updateQueueAvailability()
    }

    public func removeItem(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let wasPlaying = (idx == currentIndex)
        items.remove(at: idx)

        if items.isEmpty {
            currentIndex = nil
        } else if wasPlaying {
            let nextIdx = min(idx, items.count - 1)
            playItem(at: nextIdx)
        } else if let cur = currentIndex, idx < cur {
            currentIndex = cur - 1
        }
        NowPlayingManager.shared.updateQueueAvailability()
    }

    public func clearUpcoming() {
        guard let current = currentItem else {
            items.removeAll()
            currentIndex = nil
            NowPlayingManager.shared.updateQueueAvailability()
            return
        }
        items = [current]
        currentIndex = 0
        NowPlayingManager.shared.updateQueueAvailability()
    }

    public func reset() {
        items.removeAll()
        currentIndex = nil
        NowPlayingManager.shared.updateQueueAvailability()
    }

    public func toggleSidebar() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            let next = !isSidebarPresented
            if next {
                MediaCoordinator.shared.isInspectorPresented = false
            }
            isSidebarPresented = next
        }
    }

    public func toggleRepeatMode() {
        repeatMode = (repeatMode == .off) ? .all : .off
        showRepeatHUD()
    }

    private func showRepeatHUD() {
        PlayerController.shared.showHUD(
            message: repeatMode == .all ? "Queue Repeat: All" : "Queue Repeat: Off",
            iconName: "repeat"
        )
    }

    // MARK: - Helpers

    private func expandLocalURLs(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for url in urls where url.isFileURL {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                for child in PlaylistQueueLogic.mediaURLs(inFolder: url) {
                    if seen.insert(child.path).inserted {
                        result.append(child)
                    }
                }
            } else if PlaylistQueueLogic.isSupportedMediaURL(url) {
                if seen.insert(url.path).inserted {
                    result.append(url)
                }
            }
        }
        return result
    }
}
