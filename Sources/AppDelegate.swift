import UIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
  var window: UIWindow?

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let win = UIWindow(frame: UIScreen.main.bounds)
    win.backgroundColor = UIColor(red: 0.035, green: 0.039, blue: 0.051, alpha: 1.0)
    win.rootViewController = ViewController()
    win.makeKeyAndVisible()
    self.window = win
    return true
  }

  func application(
    _ application: UIApplication,
    supportedInterfaceOrientationsFor window: UIWindow?
  ) -> UIInterfaceOrientationMask {
    return .landscape
  }
}
