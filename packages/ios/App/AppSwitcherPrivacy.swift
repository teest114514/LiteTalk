import Foundation

/// Per scene. A notification from another or a retired scene cannot reveal
/// this scene. Repeated cover events still refresh the cover's stacking order.
struct AppSwitcherPrivacyState<SceneID: Equatable> {
    enum Event { case willDeactivate, didEnterBackground, didActivate }
    private var scene: SceneID?

    mutating func attach(_ scene: SceneID, active: Bool) -> Bool {
        self.scene = scene
        return !active
    }

    mutating func detach() { scene = nil }

    func shouldCover(after event: Event, from source: SceneID) -> Bool? {
        guard scene == source else { return nil }
        switch event {
        case .willDeactivate, .didEnterBackground: return true
        case .didActivate: return false
        }
    }
}

#if os(iOS)
import SwiftUI
import UIKit

/// Attach to the actual app window so the cover is also above SwiftUI
/// sheets and native sheets, without creating or activating another window.
@MainActor
struct AppSwitcherPrivacyCover: UIViewRepresentable {
    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor(frame: .zero)
        anchor.isUserInteractionEnabled = false
        anchor.accessibilityElementsHidden = true
        return anchor
    }
    func updateUIView(_ view: Anchor, context: Context) {}
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.detach() }

    final class Anchor: UIView {
        private var lifecycle = AppSwitcherPrivacyState<ObjectIdentifier>()
        private weak var attachedWindow: UIWindow?
        private weak var attachedScene: UIWindowScene?
        private var cover: UIView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, let scene = window.windowScene else { detach(); return }
            if attachedWindow === window, attachedScene === scene { return }
            detach()
            attachedWindow = window
            attachedScene = scene
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(willDeactivate(_:)),
                               name: UIScene.willDeactivateNotification, object: scene)
            center.addObserver(self, selector: #selector(didEnterBackground(_:)),
                               name: UIScene.didEnterBackgroundNotification, object: scene)
            center.addObserver(self, selector: #selector(didActivate(_:)),
                               name: UIScene.didActivateNotification, object: scene)
            center.addObserver(self, selector: #selector(didDisconnect(_:)),
                               name: UIScene.didDisconnectNotification, object: scene)
            setCover(lifecycle.attach(ObjectIdentifier(scene), active: scene.activationState == .foregroundActive))
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            lifecycle.detach()
            setCover(false)
            attachedWindow = nil
            attachedScene = nil
        }

        @objc private func willDeactivate(_ notification: Notification) { handle(.willDeactivate, notification) }
        @objc private func didEnterBackground(_ notification: Notification) { handle(.didEnterBackground, notification) }
        @objc private func didActivate(_ notification: Notification) { handle(.didActivate, notification) }

        @objc private func didDisconnect(_ notification: Notification) {
            guard let scene = notification.object as? UIWindowScene, attachedScene === scene else { return }
            detach()
        }

        private func handle(_ event: AppSwitcherPrivacyState<ObjectIdentifier>.Event, _ notification: Notification) {
            guard let scene = notification.object as? UIWindowScene,
                  let show = lifecycle.shouldCover(after: event, from: ObjectIdentifier(scene))
            else { return }
            setCover(show)
        }

        private func setCover(_ visible: Bool) {
            guard visible, let window = attachedWindow else {
                cover?.removeFromSuperview()
                cover = nil
                return
            }
            let shield = cover ?? Self.makeCover()
            UIView.performWithoutAnimation {
                if shield.superview !== window {
                    window.addSubview(shield)
                    NSLayoutConstraint.activate([
                        shield.topAnchor.constraint(equalTo: window.topAnchor),
                        shield.bottomAnchor.constraint(equalTo: window.bottomAnchor),
                        shield.leadingAnchor.constraint(equalTo: window.leadingAnchor),
                        shield.trailingAnchor.constraint(equalTo: window.trailingAnchor),
                    ])
                    cover = shield
                }
                window.bringSubviewToFront(shield)
                window.layoutIfNeeded()
            }
        }

        private static func makeCover() -> UIView {
            let shield = UIView()
            shield.translatesAutoresizingMaskIntoConstraints = false
            shield.backgroundColor = .systemBackground
            shield.isOpaque = true
            shield.isUserInteractionEnabled = false
            shield.accessibilityElementsHidden = true

            let icon = UIImageView(image: UIImage(systemName: "lock.shield.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 42, weight: .semibold)))
            icon.tintColor = .systemTeal
            icon.contentMode = .center

            let name = UILabel()
            name.text = "小而美"
            name.font = .preferredFont(forTextStyle: .title2)
            name.adjustsFontForContentSizeCategory = true
            name.textColor = .label
            name.textAlignment = .center

            let message = UILabel()
            message.text = String(localized: "已隐藏聊天预览")
            message.font = .preferredFont(forTextStyle: .footnote)
            message.adjustsFontForContentSizeCategory = true
            message.textColor = .secondaryLabel
            message.textAlignment = .center
            message.numberOfLines = 0

            let stack = UIStackView(arrangedSubviews: [icon, name, message])
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.axis = .vertical
            stack.alignment = .fill
            stack.spacing = 10
            shield.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: shield.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: shield.centerYAnchor),
                stack.leadingAnchor.constraint(greaterThanOrEqualTo: shield.leadingAnchor, constant: 24),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: shield.trailingAnchor, constant: -24),
            ])
            return shield
        }
    }
}
#endif
