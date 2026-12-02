import CloudKit
import SwiftUI

/// The system hands an accepted iCloud share link to a scene delegate on iOS and visionOS, and to
/// the application delegate on macOS. Both forward to `SharingSync.accept(_:)`, which does nothing
/// in previews or a screenshot run.
#if os(macOS)
final class SharingAppDelegate: NSObject, NSApplicationDelegate {

    func application(_ application: NSApplication, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        Task { @MainActor in await SharingSync.shared.accept(metadata) }
    }

}
#else
final class SharingAppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        // A cold launch from a share link carries the metadata here rather than to the scene.
        if let metadata = options.cloudKitShareMetadata {
            Task { @MainActor in await SharingSync.shared.accept(metadata) }
        }
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SharingSceneDelegate.self
        return configuration
    }

}

final class SharingSceneDelegate: NSObject, UIWindowSceneDelegate {

    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        Task { @MainActor in await SharingSync.shared.accept(cloudKitShareMetadata) }
    }

}
#endif
