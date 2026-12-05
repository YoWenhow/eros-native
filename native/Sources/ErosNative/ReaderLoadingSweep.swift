import SwiftUI
import UIKit

struct ReaderLoadingSweep: UIViewRepresentable {
    @Environment(\.appAccent) private var accent

    func makeUIView(context: Context) -> TrackView { TrackView() }

    func updateUIView(_ view: TrackView, context: Context) {
        view.tintColor = accent.uiColor
    }

    static func dismantleUIView(_ view: TrackView, coordinator: ()) {
        view.stopAnimation()
    }

    @MainActor final class TrackView: UIView {
        private static let sweepKey = "readerLoadingSweep"
        private let segment = CALayer()
        private var sceneIsActive = false

        init() {
            super.init(frame: .zero)
            isOpaque = false
            isUserInteractionEnabled = false
            layer.addSublayer(segment)
            updateSegmentColor()
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
                (view: TrackView, _) in view.updateSegmentColor()
            }
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(sceneActivationChanged(_:)),
                                      name: UIScene.didActivateNotification, object: nil)
            notifications.addObserver(self, selector: #selector(sceneActivationChanged(_:)),
                                      name: UIScene.willDeactivateNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        func stopAnimation() {
            sceneIsActive = false
            segment.removeAnimation(forKey: Self.sweepKey)
        }

        override func tintColorDidChange() {
            super.tintColorDidChange()
            updateSegmentColor()
        }

        private func updateSegmentColor() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            segment.backgroundColor = tintColor.resolvedColor(with: traitCollection).cgColor
            CATransaction.commit()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            sceneIsActive = window?.windowScene?.activationState == .foregroundActive
            reconcileAnimation()
        }

        @objc private func sceneActivationChanged(_ notification: Notification) {
            guard let scene = notification.object as? UIWindowScene, scene === window?.windowScene else { return }
            sceneIsActive = notification.name == UIScene.didActivateNotification
            reconcileAnimation()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = CGSize(width: bounds.width * 0.3, height: bounds.height)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            if segment.bounds.size != size || segment.position != center {
                segment.removeAnimation(forKey: Self.sweepKey)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                segment.bounds = CGRect(origin: .zero, size: size)
                segment.position = center
                segment.cornerRadius = size.height / 2
                CATransaction.commit()
            }
            reconcileAnimation()
        }

        private func reconcileAnimation() {
            guard sceneIsActive, window != nil, !segment.bounds.isEmpty else {
                segment.removeAnimation(forKey: Self.sweepKey)
                return
            }
            guard segment.animation(forKey: Self.sweepKey) == nil else { return }
            // Both endpoints are clipped by the track, so restarting leaves no visible jump.
            let halfWidth = segment.bounds.width / 2
            let animation = CABasicAnimation(keyPath: "position.x")
            animation.fromValue = bounds.minX - halfWidth
            animation.toValue = bounds.maxX + halfWidth
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            animation.duration = 1.1
            animation.repeatCount = .infinity
            segment.add(animation, forKey: Self.sweepKey)
        }
    }
}
