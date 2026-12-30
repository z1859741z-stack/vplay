import SwiftUI
import CodaCore

@main
struct CodaIOSApp: App {
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var downloadDelegate
    var body: some Scene {
        WindowGroup {
            IOSMainWindow()
        }
    }
}

final class DownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        RunLog.recordLaunch()
        PerformanceMonitor.shared.start()
        ShakeOrientationController.shared.activate()
        // Widgets: their AudioPlaybackIntents run here, in the app process.
        CodaWidgetBridge.handler = { command, index, trackID in
            await CodaWidgetCommands.perform(command, index: index, trackID: trackID)
        }
        // App Group resolved at runtime ("group." + bundle id, then the embedded
        // profile's groups, then the legacy id) — identical rules in the widget.
        let groupDirs = CodaWidgetStore.allDirectories
        let groupID = CodaWidgetStore.appGroup
        let diagnostic = CodaWidgetStore.diagnostic
        DispatchQueue.main.async {
            CodaWidgetCommands.start(appGroup: groupID, directories: groupDirs, diagnostic: diagnostic)
        }
        return true
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        CodaWidgetCommands.refresh()
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        OfflineDownloadEvents.handleBackgroundSession(identifier: identifier, completion: completionHandler)
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ShakeOrientationController.supportedOrientations
    }
}

// MARK: - CarPlay

import CarPlay
import UIKit

/// CarPlay template scene delegate — instantiated automatically by UIApplicationSceneManifest in Info.plist.
/// It just forwards the connect/disconnect callbacks into `CarPlayConnector` inside CodaCore;
/// the app target itself stays as a thin bridge and owns no CarPlay logic of its own.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {}

extension CarPlaySceneDelegate {
    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        CarPlayConnector.shared.didConnect(
            interfaceController: interfaceController,
            window: scene.carWindow
        )
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController
    ) {
        CarPlayConnector.shared.didDisconnect()
    }
}
