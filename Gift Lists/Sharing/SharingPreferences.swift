import Foundation

/// The gifter's sharing settings and memberships that follow them across their devices, through
/// iCloud key-value storage.
///
/// - Progress sharing: one global switch, mirrored into `UserDefaults` so views can bind it with
///   `@AppStorage(UserDefaults.Key.shareGiftProgress)`.
/// - Direct items: item share URLs accepted from a link sent to me, per wishlister. Leaving their
///   list leaves everything else.
/// - Left items: list items I left, never to be rejoined automatically.
@MainActor
enum SharingPreferences {

    private static var store: NSUbiquitousKeyValueStore { .default }

    private static let progressKey = "sharing.shareProgress"
    private static func directKey(_ owner: String) -> String { "sharing.direct.\(owner)" }
    private static func leftKey(_ owner: String) -> String { "sharing.left.\(owner)" }

    private static var observer: NSObjectProtocol?

    /// Starts mirroring the iCloud values into `UserDefaults`, calling `onProgressChange` when the
    /// progress setting changes on another device.
    static func start(onProgressChange: @escaping @MainActor () -> Void) {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if pullProgress() { onProgressChange() }
            }
        }
        store.synchronize()
        _ = pullProgress()
    }

    /// Copies the iCloud value into `UserDefaults`; returns whether it changed.
    private static func pullProgress() -> Bool {
        guard store.object(forKey: progressKey) != nil else { return false }
        let value = store.bool(forKey: progressKey)
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: UserDefaults.Key.shareGiftProgress) != value else { return false }
        defaults.set(value, forKey: UserDefaults.Key.shareGiftProgress)
        return true
    }

    static var sharesProgress: Bool {
        UserDefaults.standard.bool(forKey: UserDefaults.Key.shareGiftProgress)
    }

    /// Called when the user flips the switch on this device.
    static func pushProgress() {
        store.set(sharesProgress, forKey: progressKey)
    }

    static func directItems(for owner: String) -> Set<URL> {
        urls(forKey: directKey(owner))
    }

    static func leftItems(for owner: String) -> Set<URL> {
        urls(forKey: leftKey(owner))
    }

    /// Accepting a link directly undoes having left it.
    static func recordDirectJoin(_ url: URL, owner: String) {
        set(directItems(for: owner).union([url]), forKey: directKey(owner))
        set(leftItems(for: owner).subtracting([url]), forKey: leftKey(owner))
    }

    static func recordLeft(_ urls: [URL], owner: String) {
        set(leftItems(for: owner).union(urls), forKey: leftKey(owner))
        set(directItems(for: owner).subtracting(urls), forKey: directKey(owner))
    }

    static func forget(owner: String) {
        store.removeObject(forKey: directKey(owner))
    }

    private static func urls(forKey key: String) -> Set<URL> {
        Set((store.array(forKey: key) as? [String] ?? []).compactMap(URL.init(string:)))
    }

    private static func set(_ urls: Set<URL>, forKey key: String) {
        store.set(urls.map(\.absoluteString).sorted(), forKey: key)
    }

}
