import SwiftUI
import AppKit

/// Apple Native AppKit NSSlider wrapped for SwiftUI.
/// Uses macOS system controls with genuine white capsule thumb and trackFillColor.
/// Fully immune to window-background dragging (`mouseDownCanMoveWindow = false`).
public struct NativeSlider: NSViewRepresentable {
    @Binding public var value: Double
    public var range: ClosedRange<Double> = 0.0...1.0
    public var trackFillColor: NSColor = .controlAccentColor
    public var onEditingChanged: ((Bool) -> Void)?
    public var onHoverChanged: ((Double?, CGFloat) -> Void)?

    public init(
        value: Binding<Double>,
        in range: ClosedRange<Double> = 0.0...1.0,
        trackFillColor: NSColor = .controlAccentColor,
        onEditingChanged: ((Bool) -> Void)? = nil,
        onHoverChanged: ((Double?, CGFloat) -> Void)? = nil
    ) {
        self._value = value
        self.range = range
        self.trackFillColor = trackFillColor
        self.onEditingChanged = onEditingChanged
        self.onHoverChanged = onHoverChanged
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NativeAppKitSlider {
        let slider = NativeAppKitSlider(
            value: value,
            minValue: range.lowerBound,
            maxValue: range.upperBound,
            target: context.coordinator,
            action: #selector(Coordinator.valueChanged(_:))
        )
        slider.isContinuous = true
        slider.focusRingType = .none
        slider.controlSize = .small
        slider.onEditingChanged = onEditingChanged
        slider.onHoverChanged = onHoverChanged
        if #available(macOS 14.0, *) {
            slider.trackFillColor = trackFillColor
        }
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }

    public func updateNSView(_ nsView: NativeAppKitSlider, context: Context) {
        context.coordinator.parent = self
        nsView.onEditingChanged = onEditingChanged
        nsView.onHoverChanged = onHoverChanged

        if range.upperBound > range.lowerBound {
            if range.upperBound > nsView.maxValue {
                nsView.maxValue = range.upperBound
                nsView.minValue = range.lowerBound
            } else {
                nsView.minValue = range.lowerBound
                nsView.maxValue = range.upperBound
            }
        }

        if !nsView.isTrackingMouse {
            let clamped = max(nsView.minValue, min(nsView.maxValue, value))
            if abs(nsView.doubleValue - clamped) > 0.005 {
                nsView.doubleValue = clamped
            }
        }

        if #available(macOS 14.0, *) {
            if nsView.trackFillColor != trackFillColor {
                nsView.trackFillColor = trackFillColor
            }
        }
    }

    public final class Coordinator: NSObject {
        var parent: NativeSlider

        init(_ parent: NativeSlider) {
            self.parent = parent
        }

        @objc func valueChanged(_ sender: NSSlider) {
            parent.value = sender.doubleValue
        }
    }
}

/// Native AppKit NSSlider subclass configured for responsive media playback control.
public final class NativeAppKitSlider: NSSlider {
    public var onEditingChanged: ((Bool) -> Void)?
    public var onHoverChanged: ((Double?, CGFloat) -> Void)?
    public private(set) var isTrackingMouse = false
    private var hoverTrackingArea: NSTrackingArea?

    // Prevent macOS window-background dragging from intercepting slider interactions
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func valueAndFraction(for event: NSEvent) -> (value: Double, fraction: CGFloat) {
        let point = convert(event.locationInWindow, from: nil)
        let knobInset: CGFloat = 6.0
        let usableWidth = max(1.0, bounds.width - knobInset * 2.0)
        let fraction = max(0.0, min(1.0, (point.x - knobInset) / usableWidth))
        let val = minValue + Double(fraction) * (maxValue - minValue)
        return (val, fraction)
    }

    public override func mouseEntered(with event: NSEvent) {
        guard isEnabled, maxValue > minValue, onHoverChanged != nil else { return }
        let hit = valueAndFraction(for: event)
        onHoverChanged?(hit.value, hit.fraction)
    }

    public override func mouseMoved(with event: NSEvent) {
        guard isEnabled, maxValue > minValue, onHoverChanged != nil else { return }
        let hit = valueAndFraction(for: event)
        onHoverChanged?(hit.value, hit.fraction)
    }

    public override func mouseExited(with event: NSEvent) {
        if !isTrackingMouse {
            onHoverChanged?(nil, 0)
        }
    }

    public override func mouseDown(with event: NSEvent) {
        guard isEnabled, maxValue > minValue, bounds.width > 0 else { return }
        isTrackingMouse = true
        onEditingChanged?(true)

        // Move the thumb directly under the cursor first so clicking anywhere on the track
        // jumps immediately, then hand off to super.mouseDown so AppKit renders the native
        // macOS Liquid Glass thumb magnification and drag physics.
        let hit = valueAndFraction(for: event)
        doubleValue = hit.value
        onHoverChanged?(hit.value, hit.fraction)
        sendAction(action, to: target)

        super.mouseDown(with: event)
        isTrackingMouse = false
        onEditingChanged?(false)
        if !bounds.contains(convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)) {
            onHoverChanged?(nil, 0)
        }
    }
}
