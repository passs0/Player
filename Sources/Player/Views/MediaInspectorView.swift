import SwiftUI
import AppKit

/// Apple QuickTime-style compact floating Movie Inspector palette (⌘I).
/// Floats gracefully beside the media canvas with native unified corner radius and vibrancy.
public struct MediaInspectorView: View {
    @ObservedObject var coordinator: MediaCoordinator
    @ObservedObject private var playerController = PlayerController.shared
    @ObservedObject private var metricsManager = LiveMetricsManager.shared
    @ObservedObject private var timeState = PlayerTimeState.shared
    var onClose: (() -> Void)?

    public init(coordinator: MediaCoordinator, onClose: (() -> Void)? = nil) {
        self.coordinator = coordinator
        self.onClose = onClose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Movie Inspector")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white.opacity(0.92))

                Spacer()

                Button {
                    if let onClose {
                        onClose()
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            coordinator.isInspectorPresented = false
                        }
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help("Close (⌘I)")
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                inspectorRow(
                    label: "Source:",
                    value: sourceName,
                    subvalue: containerFormat
                )

                if let format = formatString {
                    inspectorRow(label: "Format:", value: format)
                }

                if let fps = fpsString {
                    inspectorRow(label: "FPS:", value: fps)
                }

                if let color = colorString {
                    inspectorRow(label: "Color:", value: color)
                }

                if let audio = audioString {
                    inspectorRow(label: "Audio:", value: audio)
                }

                if let size = fileSizeString {
                    inspectorRow(label: "Data Size:", value: size)
                }

                if let bitrate = currentBitrate {
                    inspectorRow(label: "Data Rate:", value: bitrate)
                }

                if let duration = durationString {
                    inspectorRow(label: "Duration:", value: duration)
                }

                if metricsManager.liveMetrics.droppedFrames > 0 {
                    inspectorRow(label: "Dropped:", value: "\(metricsManager.liveMetrics.droppedFrames) frames")
                }
            }
            .monospacedDigit()
            .textSelection(.enabled)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: 324, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .playerLiquidGlass(cornerRadius: 22)
        .onTapGesture {
            // Absorb taps inside the inspector card
        }
        .task(id: coordinator.isInspectorPresented) {
            guard coordinator.isInspectorPresented else { return }
            while !Task.isCancelled {
                await metricsManager.refresh(from: playerController.player.currentItem)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func inspectorRow(label: String, value: String, subvalue: String? = nil) -> some View {
        GridRow {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)

            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(value)

                if let sub = subvalue, !sub.isEmpty {
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .textSelection(.enabled)
                }
            }
            .gridColumnAlignment(.leading)
        }
    }

    private var sourceName: String {
        if let source = coordinator.currentSource {
            return source.displayName
        }
        return "None"
    }

    private var containerFormat: String? {
        if let fmt = coordinator.probeResult?.formatName {
            return fmt.uppercased()
        }
        if let ext = coordinator.currentSource?.fileExtension, !ext.isEmpty {
            return ext.uppercased()
        }
        return nil
    }

    private var effectiveFPS: Double? {
        coordinator.probeResult?.primaryVideo?.fps ?? metricsManager.liveMetrics.fps
    }

    private var formatString: String? {
        let vCodec = coordinator.probeResult?.primaryVideo?.codecName.uppercased() ?? metricsManager.liveMetrics.videoCodec
        let w = coordinator.probeResult?.primaryVideo?.width ?? metricsManager.liveMetrics.width
        let h = coordinator.probeResult?.primaryVideo?.height ?? metricsManager.liveMetrics.height

        var parts: [String] = []
        if let vCodec, !vCodec.isEmpty {
            parts.append(vCodec)
        }
        if let width = w, let height = h, width > 0, height > 0 {
            parts.append("\(width) × \(height)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private var fpsString: String? {
        guard let fps = effectiveFPS, fps > 0 else { return nil }
        return (fps - fps.rounded()).magnitude < 0.05
            ? String(format: "%.0f fps", fps.rounded())
            : String(format: "%.2f fps", fps)
    }

    private var audioString: String? {
        if let details = coordinator.probeResult?.primaryAudio?.audioDetailsString, !details.isEmpty {
            return details
        }
        if let aCodec = metricsManager.liveMetrics.audioCodec, !aCodec.isEmpty {
            return aCodec
        }
        return nil
    }

    private var fileSizeString: String? {
        guard case .local(let url) = coordinator.currentSource,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let bytes = attrs[.size] as? Int64, bytes > 0 else {
            return nil
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var durationString: String? {
        guard timeState.duration > 0 else { return nil }
        return "\(Self.formatClock(timeState.currentTime)) / \(Self.formatClock(timeState.duration))"
    }

    private static func formatClock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    private var colorString: String? {
        coordinator.probeResult?.primaryVideo?.colorInfo ?? metricsManager.liveMetrics.colorInfo
    }

    private var currentBitrate: String? {
        if let stats = coordinator.pipelineStats, !stats.bitrate.isEmpty {
            return stats.bitrate
        }
        if let br = coordinator.probeResult?.overallBitrate, br > 0 {
            return String(format: "%.1f Mbps", Double(br) / 1_000_000.0)
        }
        if let ind = metricsManager.liveMetrics.indicatedBitrate, ind > 0 {
            return String(format: "%.1f Mbps", ind / 1_000_000.0)
        }
        return nil
    }
}

private struct InspectorVibrancyBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Manages the native QuickTime-style floating Movie Inspector panel (⌘I).
@MainActor
public final class InspectorPanelController: NSObject, NSWindowDelegate {
    public static let shared = InspectorPanelController()

    private var panel: NSPanel?

    private override init() {
        super.init()
    }

    public func setVisible(_ visible: Bool, relativeTo parentWindow: NSWindow?) {
        if visible {
            show(relativeTo: parentWindow)
        } else {
            panel?.orderOut(nil)
        }
    }

    private func show(relativeTo parentWindow: NSWindow?) {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 304, height: 220),
                styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.title = "Movie Inspector"
            p.titlebarAppearsTransparent = true
            p.appearance = NSAppearance(named: .darkAqua)
            p.backgroundColor = .clear
            p.isOpaque = false
            p.standardWindowButton(.miniaturizeButton)?.isHidden = true
            p.standardWindowButton(.zoomButton)?.isHidden = true
            p.isFloatingPanel = true
            p.hidesOnDeactivate = true
            p.isMovableByWindowBackground = true
            p.level = .floating
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            p.delegate = self
            let hosting = NSHostingController(
                rootView: MediaInspectorView(coordinator: MediaCoordinator.shared)
            )
            hosting.sizingOptions = [.preferredContentSize]
            p.contentViewController = hosting
            p.layoutIfNeeded()
            position(p, relativeTo: parentWindow)
            self.panel = p
        } else if let panel, !panel.isVisible {
            position(panel, relativeTo: parentWindow)
        }
        panel?.orderFront(nil)
    }

    private func position(_ panel: NSPanel, relativeTo parentWindow: NSWindow?) {
        guard let parent = parentWindow else {
            panel.center()
            return
        }
        let panelSize = panel.frame.size
        let visible = (parent.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var targetX = parent.frame.maxX + 12
        if targetX + panelSize.width > visible.maxX {
            targetX = parent.frame.minX - panelSize.width - 12
        }
        targetX = min(max(targetX, visible.minX), visible.maxX - panelSize.width)
        let targetY = min(max(parent.frame.maxY - panelSize.height, visible.minY), visible.maxY - panelSize.height)
        panel.setFrameOrigin(NSPoint(x: targetX, y: targetY))
    }

    public func windowWillClose(_ notification: Notification) {
        MediaCoordinator.shared.isInspectorPresented = false
    }
}
