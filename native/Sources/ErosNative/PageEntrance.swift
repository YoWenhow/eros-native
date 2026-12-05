import SwiftUI
import UIKit
import ErosCore

@MainActor final class PageEntrancePlayer {
    private var playback = PageEntrancePlayback()

    func claim(_ cue: PageEntranceCue) -> Bool { playback.claim(cue) }

    func discard<ID>(_ batch: PageEntranceBatch<ID>?) {
        if let batch { playback.discard(through: batch.receivedAt) }
    }
}

private extension EnvironmentValues {
    @Entry var pageEntranceOffset: CGFloat = 0
}

extension View {
    func pageEntranceDrawing() -> some View { modifier(PageEntranceDrawing()) }

    func pageEntrance(_ cue: PageEntranceCue?, player: PageEntrancePlayer) -> some View {
        modifier(PageEntranceModifier(cue: cue, player: player))
    }

    func detailSectionEntrance(_ cue: PageEntranceCue?, player: PageEntrancePlayer) -> some View {
        modifier(DetailSectionEntrance(cue: cue, player: player))
    }
}

private struct DetailSectionEntrance: ViewModifier {
    let cue: PageEntranceCue?
    let player: PageEntrancePlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presented = false

    func body(content: Content) -> some View {
        let pending = cue != nil && !presented && !reduceMotion
        content.visualEffect { effect, _ in
            effect.offset(y: pending ? -8 : 0).opacity(pending ? 0 : 1)
        }
        .task(id: cue) {
            guard !presented else { return }
            guard let cue, !reduceMotion, player.claim(cue) else {
                presented = true
                return
            }
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.20).delay(cue.delay)) {
                presented = true
            }
        }
    }
}

private struct PageEntranceDrawing: ViewModifier {
    @Environment(\.pageEntranceOffset) private var offset

    func body(content: Content) -> some View {
        let offset = offset
        content.visualEffect { content, _ in content.offset(y: offset) }
    }
}

private struct PageEntranceModifier: ViewModifier {
    let cue: PageEntranceCue?
    let player: PageEntrancePlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var offset: CGFloat = 0
    @State private var playing: PageEntranceCue?

    func body(content: Content) -> some View {
        let eligible = cue != nil && !reduceMotion
        let screen = UIScreen.main.bounds
        content.environment(\.pageEntranceOffset, eligible ? offset : 0)
            .onGeometryChange(for: Bool.self) { geometry in
                guard eligible else { return false }
                return geometry.isInPreviewViewport(fallback: screen)
            } action: { value in
                visible = value
                if value { enter() }
                else { stop() }
            }
            .onChange(of: cue) {
                stop()
                if visible { enter() }
            }
            .onChange(of: reduceMotion) { stop() }
            .onDisappear {
                visible = false
                stop()
            }
            .task(id: playing) {
                guard let playing else { return }
                await Task.yield()
                guard !Task.isCancelled, self.playing == playing, !reduceMotion else { return }
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18).delay(playing.delay)) {
                    offset = 0
                }
            }
    }

    private func enter() {
        guard !reduceMotion, let cue, player.claim(cue) else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            offset = -8
            playing = cue
        }
    }

    private func stop() {
        guard playing != nil else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            offset = 0
            playing = nil
        }
    }
}
