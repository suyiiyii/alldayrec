import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  /// A Live Activity tap opens alldayrec://live|device|upload. Handle it whether the app was cold or already running.
  override func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    for ctx in connectionOptions.urlContexts { DeepLink.receive(ctx.url) }
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    super.scene(scene, openURLContexts: URLContexts)
    for ctx in URLContexts { DeepLink.receive(ctx.url) }
  }
}
