import FileProvider
import UIKit

/// The app only carries the two extensions. Deckhand starts it once with `--register` after installing it: that adds the Deckhand
/// place to the Files app. Opened by hand it says what it is.
@objc(AppDelegate)
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("deckhand"), displayName: "Deckhand")
        let registering = CommandLine.arguments.contains("--register")
        NSFileProviderManager.add(domain) { error in
            if let error { NSLog("Deckhand: could not add the Files location: \(error)") }
            if registering { exit(error == nil ? 0 : 1) }
        }
        return true
    }
}

@objc(SceneDelegate)
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        let label = UILabel()
        label.numberOfLines = 0
        label.textAlignment = .center
        label.text = "Deckhand is in the share sheet and in the Files app.\n\nThis app only carries them: Deckhand on the Mac installed it."
        label.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 32),
            label.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -32),
        ])
        window = UIWindow(windowScene: scene)
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, "AppDelegate")
