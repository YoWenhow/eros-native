import SwiftUI
import UIKit
import ErosCore

/// Attaches the preference to the actual root window scene, including its presentations.
struct NativeFrameRateBridge: UIViewRepresentable {
    let prefers120Hz: Bool
    let sceneIsActive: Bool

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        anchor.apply(prefers120Hz: prefers120Hz, sceneIsActive: sceneIsActive)
        return anchor
    }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.apply(prefers120Hz: prefers120Hz, sceneIsActive: sceneIsActive)
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.apply(prefers120Hz: false, sceneIsActive: false)
    }

    @MainActor final class Anchor: UIView {
        private var prefers120Hz = false
        private var sceneIsActive = false
        private weak var linkedScene: UIWindowScene?
        private var link: CADisplayLink?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reconcile()
        }

        func apply(prefers120Hz: Bool, sceneIsActive: Bool) {
            self.prefers120Hz = prefers120Hz
            self.sceneIsActive = sceneIsActive
            reconcile()
        }

        private func reconcile() {
            guard let scene = window?.windowScene,
                  let maximum = DisplayFrameRatePreference.target(
                    prefers120Hz: prefers120Hz, sceneIsActive: sceneIsActive,
                    screenMaximum: scene.screen.maximumFramesPerSecond
                  ), maximum > 60 else {
                disableLink()
                return
            }
            let rate = Float(maximum)
            guard linkedScene !== scene || link?.preferredFrameRateRange.maximum != rate else { return }

            disableLink()
            // Request cadence through the scene's display, without a UIKit update action.
            guard let link = scene.displayLink(target: FrameTick(), selector: #selector(FrameTick.handle(_:))) else { return }
            link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
            linkedScene = scene
            self.link = link
            link.add(to: .main, forMode: .common)
        }

        private func disableLink() {
            link?.invalidate()
            link = nil
            linkedScene = nil
        }
    }

    private final class FrameTick: NSObject {
        @objc func handle(_ link: CADisplayLink) {}
    }
}
