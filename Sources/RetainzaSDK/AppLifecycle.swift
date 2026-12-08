import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Sends `app_open` on launch and on every return to the foreground.
///
/// "App launch" campaigns fire on that event, so it has to arrive without the
/// host app wiring a lifecycle callback — before 1.2 nothing sent it, and an
/// "every launch" in-app message never showed.
enum AppLifecycle {
    private static var observer: NSObjectProtocol?

    static func install(_ client: RetainzaClient) {
        uninstall()
        #if canImport(UIKit) && !os(watchOS)
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak client] _ in
            Task { await client?.appOpen() }
        }
        #endif
        Task { await client.appOpen() }
    }

    static func uninstall() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }
}
