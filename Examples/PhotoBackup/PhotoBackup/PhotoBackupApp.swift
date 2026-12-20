import Errand
import SwiftUI
import UIKit

@main
struct PhotoBackupApp: App {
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
        // Errand must register its background tasks before launch finishes.
        _ = BackupModel.shared
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if !BackupModel.shared.errand.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler) {
            completionHandler()
        }
    }
}
