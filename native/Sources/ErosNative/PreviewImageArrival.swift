import SwiftUI
import UIKit
import ErosServices

struct PreviewImageArrival<Key: Hashable, Content: View>: View {
    let key: Key
    let ready: Bool
    let memory: PreviewRenderMemory<Key, UIImage>
    @ViewBuilder let content: (Double) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var state = PreviewArrivalState<Key>()

    private struct Presentation: Equatable {
        let key: Key
        let ready: Bool
        let visible: Bool
    }

    var body: some View {
        let screen = UIScreen.main.bounds
        let waits = !reduceMotion && visible && state.waitsForImage(key) && !memory.hasPresented(key)
        content(waits ? 0 : 1)
            .onGeometryChange(for: Bool.self) { $0.isInPreviewViewport(fallback: screen) } action: { visible = $0 }
            .onChange(of: Presentation(key: key, ready: ready, visible: visible), initial: true) { _, next in
                let animate = next.ready && next.visible && waits
                var updated = state
                updated.observe(key: next.key, visible: next.visible, ready: next.ready)
                if next.ready && next.visible { memory.recordPresentation(next.key) }
                if animate {
                    withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)) { state = updated }
                } else {
                    state = updated
                }
            }
            .onDisappear {
                visible = false
                state = PreviewArrivalState()
            }
    }
}

extension GeometryProxy {
    func isInPreviewViewport(fallback screen: CGRect) -> Bool {
        let frame = frame(in: .global)
        let viewport = bounds(of: .scrollView).map {
            CGRect(x: frame.minX + $0.minX, y: frame.minY + $0.minY, width: $0.width, height: $0.height)
        } ?? screen
        return !frame.isEmpty && frame.intersects(viewport)
    }
}

extension View {
    func previewImageOpacity(_ opacity: Double) -> some View {
        self.opacity(opacity)
            .background {
                // The source still contains a visible surface when the fade begins.
                Color(uiColor: .secondarySystemGroupedBackground).opacity(1 - opacity)
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
