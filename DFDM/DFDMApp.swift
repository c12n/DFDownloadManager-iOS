import SwiftUI
import UIKit

/// Hands background-session completion handlers from the app
/// delegate to whichever engine owns that session identifier,
/// whichever of them comes up first.
final class BackgroundSessionRelay {
    static let shared = BackgroundSessionRelay()
    var pendingHandlers: [String: () -> Void] = [:]
    weak var engine: BackgroundDownloadEngine?

    func store(_ handler: @escaping () -> Void, for identifier: String) {
        switch identifier {
        case BackgroundDownloadEngine.sessionIdentifier:
            if let engine { engine.backgroundCompletionHandler = handler }
            else { pendingHandlers[identifier] = handler }
        case HLSKit.sessionIdentifier:
            HLSKit.shared.backgroundCompletionHandler = handler
        default:
            pendingHandlers[identifier] = handler
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundSessionRelay.shared.store(completionHandler, for: identifier)
    }
}

@main
struct DFDMApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var manager = DownloadManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(manager)
                .onOpenURL { _ in manager.drainSharedLinks() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        manager.drainSharedLinks()
                        manager.settingsChanged()
                    }
                }
        }
    }
}
