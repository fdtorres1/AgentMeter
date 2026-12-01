import Combine
import SwiftUI

struct PaceTooltipTrigger: View {
    let symbolName: String
    let message: String

    @StateObject private var presentation = PaceTooltipPresentation()

    var body: some View {
        let isShowing = presentation.isShowing
        let isHovered = presentation.isHovered
        Button(action: presentation.showImmediately) {
            Image(systemName: symbolName)
                .font(.caption2)
                .foregroundStyle(.primary)
                .frame(width: 24, height: 18)
                .background(.primary.opacity(isHovered ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover(perform: presentation.hoverChanged)
        .onDisappear(perform: presentation.dismiss)
        .anchorPreference(key: PaceTooltipKey.self, value: .bounds) { anchor in
            isShowing ? AnchoredPaceTooltip(anchor: anchor, message: message) : nil
        }
        // The meter already speaks the pace and projection as a single value.
        .accessibilityHidden(true)
    }
}

@MainActor
final class PaceTooltipPresentation: ObservableObject {
    @Published private(set) var isHovered = false
    @Published private(set) var isShowing = false
    private let hoverDelay: Duration
    private var hoverTask: Task<Void, Never>?

    init(hoverDelay: Duration = .milliseconds(250)) {
        self.hoverDelay = hoverDelay
    }

    func hoverChanged(_ hovering: Bool) {
        guard hovering else {
            dismiss()
            return
        }
        isHovered = true
        guard !isShowing, hoverTask == nil else { return }
        hoverTask = Task { [weak self, hoverDelay] in
            try? await Task.sleep(for: hoverDelay)
            guard !Task.isCancelled else { return }
            self?.hoverTask = nil
            self?.isShowing = true
        }
    }

    func showImmediately() {
        hoverTask?.cancel()
        hoverTask = nil
        isShowing = true
    }

    func dismiss() {
        hoverTask?.cancel()
        hoverTask = nil
        isHovered = false
        isShowing = false
    }
}

extension View {
    /// Draws above the scroll content without changing its layout or taking focus.
    func paceTooltipOverlay() -> some View {
        overlayPreferenceValue(PaceTooltipKey.self) { tooltip in
            GeometryReader { geometry in
                if let tooltip {
                    let trigger = geometry[tooltip.anchor]
                    if CGRect(origin: .zero, size: geometry.size).intersects(trigger) {
                        let shape = RoundedRectangle(cornerRadius: 6)
                        PaceTooltipLayout(trigger: trigger) {
                            Text(verbatim: tooltip.message)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                                .overlay { shape.strokeBorder(.primary.opacity(0.16)) }
                                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                        }
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct AnchoredPaceTooltip {
    let anchor: Anchor<CGRect>
    let message: String
}

private struct PaceTooltipKey: PreferenceKey {
    static let defaultValue: AnchoredPaceTooltip? = nil

    static func reduce(value: inout AnchoredPaceTooltip?, nextValue: () -> AnchoredPaceTooltip?) {
        value = nextValue() ?? value
    }
}

private struct PaceTooltipLayout: Layout {
    let trigger: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let tooltip = subviews.first else { return }
        let margin: CGFloat = 6
        let gap: CGFloat = 4
        let width = max(0, min(250, bounds.width - 2 * margin))
        let size = tooltip.sizeThatFits(ProposedViewSize(width: width, height: nil))
        let trailing = min(bounds.minX + trigger.maxX, bounds.maxX - margin)
        let x = max(bounds.minX + margin, trailing - size.width)
        let below = bounds.minY + trigger.maxY + gap
        let above = bounds.minY + trigger.minY - gap - size.height
        let y = below + size.height <= bounds.maxY - margin ? below : max(bounds.minY + margin, above)
        tooltip.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
    }
}
