import SwiftUI
import UIKit

struct PrivacyCoverView: View {
    @ScaledMetric(relativeTo: .title) private var symbolSize = iOSLayout.privacySymbolSize

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            Image(systemName: "cup.and.saucer.fill")
                .font(.system(size: symbolSize))
                .foregroundStyle(.tint)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

private final class SceneObserverToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(center: NotificationCenter, token: NSObjectProtocol) {
        self.center = center
        self.token = token
    }

    deinit {
        center.removeObserver(token)
    }
}

@MainActor
final class WindowPrivacyCover: PrivacyCovering {
    private var window: UIWindow?
    private var observer: SceneObserverToken?

    init(notificationCenter: NotificationCenter = .default) {
        let token = notificationCenter.addObserver(
            forName: UIScene.willDeactivateNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let scene = notification.object as? UIWindowScene
            MainActor.assumeIsolated {
                self?.show(in: scene)
            }
        }
        observer = SceneObserverToken(center: notificationCenter, token: token)
    }

    func show() {
        show(in: nil)
    }

    func hide() {
        window?.isHidden = true
    }

    private func show(in scene: UIWindowScene?) {
        guard let scene = scene ?? Self.foregroundScene() else {
            return
        }
        if window?.windowScene !== scene {
            let coverWindow = UIWindow(windowScene: scene)
            coverWindow.windowLevel = UIWindow.Level.alert + 1
            coverWindow.rootViewController = UIHostingController(rootView: PrivacyCoverView())
            window = coverWindow
        }
        window?.isHidden = false
    }

    private static func foregroundScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
    }
}
