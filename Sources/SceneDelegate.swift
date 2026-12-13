import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = BrowserViewController()
        window.makeKeyAndVisible()
        self.window = window
    }

    func sceneWillResignActive(_ scene: UIScene) {
        dismissActiveKeyboard(in: scene)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        dismissActiveKeyboard(in: scene)
        if let browserVC = window?.rootViewController as? BrowserViewController {
            browserVC.persistCurrentSession()
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        dismissActiveKeyboard(in: scene)
        if let browserVC = window?.rootViewController as? BrowserViewController {
            browserVC.persistCurrentSession()
        }
    }

    private func dismissActiveKeyboard(in scene: UIScene) {
        if let windowScene = scene as? UIWindowScene {
            for sceneWindow in windowScene.windows {
                sceneWindow.endEditing(true)
            }
        } else {
            window?.endEditing(true)
        }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if let browserVC = window?.rootViewController as? BrowserViewController {
            browserVC.dismissKeyboardForAppTransition()
        }
    }
}
