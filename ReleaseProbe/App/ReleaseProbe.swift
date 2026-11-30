import UIKit
import Traceway

@main
final class ProbeDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        var settings = TracewayOptions(screenCapture: true)
        settings.recordAllSessions = true
        settings.remoteConfig = false
        Traceway.initialize(token: "ios-dev-token", baseUrl: "http://127.0.0.1:8082", options: settings)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = ProbeController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}

final class ProbeController: UIViewController {
    let stage = UILabel()
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        stage.text = "iOS Ready"
        let advance = UIButton(type: .system)
        advance.setTitle("Advance", for: .normal)
        advance.addAction(UIAction { [weak self] _ in self?.stage.text = "iOS Advanced" }, for: .touchUpInside)
        let finish = UIButton(type: .system)
        finish.setTitle("Finish", for: .normal)
        finish.addAction(UIAction { [weak self] _ in
            self?.stage.text = "iOS Completed"
            Traceway.captureException(NSError(domain: "ReleaseProbe", code: 210, userInfo: [NSLocalizedDescriptionKey: "Release probe iOS completed"]))
        }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [stage, advance, finish])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: view.centerXAnchor), stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }
}
