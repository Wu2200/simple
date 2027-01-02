import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        CustomPlayerOrientationManager.setDeviceOrientationUpdatesActive(true)
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = BrowserViewController()
        window.makeKeyAndVisible()
        self.window = window
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        CustomPlayerOrientationManager.setDeviceOrientationUpdatesActive(true)
        if let windowScene = scene as? UIWindowScene {
            PerformanceDebugManager.shared.recordOrientationStateIfMismatched(
                sceneOrientation: windowScene.interfaceOrientation,
                reason: "sceneDidBecomeActive"
            )
        }
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        CustomPlayerOrientationManager.setDeviceOrientationUpdatesActive(false)
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        didUpdate previousCoordinateSpace: UICoordinateSpace,
        interfaceOrientation previousInterfaceOrientation: UIInterfaceOrientation,
        traitCollection previousTraitCollection: UITraitCollection
    ) {
        let current = windowScene.interfaceOrientation
        guard previousInterfaceOrientation != current else { return }
        PerformanceDebugManager.shared.recordEvent(
            category: "rotation",
            level: "info",
            message: "Scene方向变化 \(CustomPlayerOrientationManager.describe(interfaceOrientation: previousInterfaceOrientation))->\(CustomPlayerOrientationManager.describe(interfaceOrientation: current)) (device=\(CustomPlayerOrientationManager.describe(deviceOrientation: UIDevice.current.orientation)))"
        )
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        CustomPlayerOrientationManager.setDeviceOrientationUpdatesActive(false)
        if let browserVC = window?.rootViewController as? BrowserViewController {
            browserVC.persistCurrentSession()
        }
    }
}
