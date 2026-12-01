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
        private var link: UIUpdateLink?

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
                  ) else {
                disableLink()
                return
            }
            let rate = Float(maximum)
            guard linkedScene !== scene || link?.preferredFrameRateRange.maximum != rate else { return }

            disableLink()
            // Register a phase action for iOS 27. The default passive mode lets an idle scene rest.
            let link = UIUpdateLink(windowScene: scene, actionHandler: { _, _ in })
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(80, rate), maximum: rate, preferred: rate)
            linkedScene = scene
            self.link = link
            link.isEnabled = true
        }

        private func disableLink() {
            link?.isEnabled = false
            link = nil
            linkedScene = nil
        }
    }
}
