import Errand
import SwiftUI
import UIKit

@main
struct ErrandDeviceCheckApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            ContentView(model: .shared)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Background task handlers must be registered before launch finishes.
        AppModel.shared.launch()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if !AppModel.shared.errand.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler) {
            completionHandler()
        }
    }
}
