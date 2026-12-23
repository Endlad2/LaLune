// SPDX-License-Identifier: Apache-2.0
//
// UIScene lifecycle for Flutter 3.47 / iOS 27. The storyboard creates the
// FlutterViewController; FlutterSceneDelegate owns the window and connects it
// to the implicit Flutter engine. `UIApplicationSceneManifest` in Info.plist
// points UIKit at this class.

import Flutter
import UIKit

@available(iOS 16.7, *)
class SceneDelegate: FlutterSceneDelegate {
    override func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        super.scene(scene, willConnectTo: session, options: connectionOptions)
        guard let appDelegate = UIApplication.shared.delegate as? AppDelegate else { return }
        if let window = self.window ?? (scene as? UIWindowScene)?.windows.first {
            self.window = window
            appDelegate.attach(window: window)
        }
        for context in connectionOptions.urlContexts {
            _ = appDelegate.offerConfigLink(context.url)
        }
    }

    override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let appDelegate = UIApplication.shared.delegate as? AppDelegate else {
            super.scene(scene, openURLContexts: URLContexts)
            return
        }
        for context in URLContexts {
            _ = appDelegate.offerConfigLink(context.url)
        }
        super.scene(scene, openURLContexts: URLContexts)
    }

    override func sceneWillEnterForeground(_ scene: UIScene) {
        super.sceneWillEnterForeground(scene)
        (UIApplication.shared.delegate as? AppDelegate)?.appBecameActive()
    }

    override func sceneDidBecomeActive(_ scene: UIScene) {
        super.sceneDidBecomeActive(scene)
        (UIApplication.shared.delegate as? AppDelegate)?.appBecameActive()
    }

    override func sceneDidEnterBackground(_ scene: UIScene) {
        super.sceneDidEnterBackground(scene)
        (UIApplication.shared.delegate as? AppDelegate)?.appEnteredBackground()
    }
}
