import SwiftUI

public extension View {
    /// Applies native macOS 26+ Liquid Glass (`glassEffect`) with an `.ultraThinMaterial` fallback on earlier macOS versions.
    @ViewBuilder
    func playerLiquidGlass(cornerRadius: CGFloat = 24, isHighlighted: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            self
                .environment(\.colorScheme, .dark)
                .glassEffect(.regular, in: shape)
                .overlay {
                    if isHighlighted {
                        shape.strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1.5)
                    }
                }
                .shadow(color: .black.opacity(0.32), radius: 18, x: 0, y: 8)
        } else {
            self
                .background(
                    shape
                        .fill(.ultraThinMaterial)
                        .environment(\.colorScheme, .dark)
                )
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        isHighlighted ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.22),
                        lineWidth: isHighlighted ? 1.5 : 1
                    )
                )
                .shadow(color: .black.opacity(0.42), radius: 22, x: 0, y: 8)
        }
    }
}
