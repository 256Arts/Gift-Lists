import CloudKit
import CoreData
import SwiftData
import SwiftUI

/// Live wishlist sharing: publishes the user's wishlist through per-item CloudKit zones, and brings
/// other people's shared wishlists and claims into the local store.
///
/// SwiftData can't share its mirrored zone, so this runs beside it: one `CKSyncEngine` on the
/// private database (the wishlister side) and one on the shared database (the gifter side). The
/// local SwiftData store stays the source of truth. A reconciler diffs it against what this device
/// last published, so edits from anywhere — the watch, widgets, App Intents, other devices — get
/// published, and SwiftData history only decides *when* to look.
///
/// Runs only in the iOS/iPadOS/macOS/visionOS app, against the real store: never in previews or a
/// screenshot run, and on the simulator only with `-useRealStore`.
@MainActor @Observable
final class SharingSync {

    static let shared = SharingSync()

    let container = CKContainer(identifier: SharingSchema.containerIdentifier)

    /// Persisted after every change through `persist()`.
    var state = SharingLocalState.load()

    private(set) var isRunning = false
    @ObservationIgnored var currentUserRecordName: String?

    /// The last sharing failure worth telling the user about.
    var error: SharingError?
    /// A recipient created for a wishlister whose share was just accepted, for the user to confirm.
    var recipientToLink: Recipient?
    /// Set when a claim needs a name to show other gifters and none could be found.
    var needsDisplayName = false
    @ObservationIgnored var askedForDisplayName = false

    @ObservationIgnored var privateEngine: CKSyncEngine?
    @ObservationIgnored var sharedEngine: CKSyncEngine?
    @ObservationIgnored private var reconcileTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var forceFullReconcile = true
    /// Owners whose share this device just accepted, so their new recipient asks to be confirmed.
    @ObservationIgnored var ownersAwaitingLink: Set<String> = []
    /// Field hashes of Gift records handed to the engine, by record name, recorded once saved.
    @ObservationIgnored var pendingHashes: [CKRecord.ID: String] = [:]
    @ObservationIgnored let launchDate = Date.now

    var context: ModelContext { sharedModelContainer.mainContext }
    var privateDatabase: CKDatabase { container.privateCloudDatabase }
    var sharedDatabase: CKDatabase { container.sharedCloudDatabase }

    /// Whether this launch uses the real, CloudKit-backed store.
    static var isAvailable: Bool {
        !ScreenshotMode.isActive && sharedModelContainer.configurations.contains { !$0.isStoredInMemoryOnly }
    }

    // MARK: - Lifecycle

    func start() async {
        guard Self.isAvailable, !isRunning else { return }
        isRunning = true

        SharingPreferences.start { [weak self] in self?.scheduleReconcile() }
        currentUserRecordName = try? await container.userRecordID().recordName

        privateEngine = CKSyncEngine(CKSyncEngine.Configuration(
            database: privateDatabase,
            stateSerialization: state.privateEngineState,
            delegate: self
        ))
        sharedEngine = CKSyncEngine(CKSyncEngine.Configuration(
            database: sharedDatabase,
            stateSerialization: state.sharedEngineState,
            delegate: self
        ))

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { self.scheduleReconcile() }
            },
            center.addObserver(forName: .NSPersistentStoreRemoteChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { self.scheduleReconcile() }
            },
        ]
        scheduleReconcile(delay: .zero)
    }

    /// Catches up when the app comes forward: widget writes, and anything missed while suspended.
    func becameActive() {
        guard isRunning else { return }
        scheduleReconcile()
        Task {
            try? await privateEngine?.fetchChanges()
            try? await sharedEngine?.fetchChanges()
        }
    }

    func persist() {
        state.save()
    }

    // MARK: - Reconciling

    /// Debounces bursts of saves (SwiftData autosaves as a sheet is filled in) into one pass.
    func scheduleReconcile(delay: Duration = .seconds(1), full: Bool = false) {
        guard isRunning else { return }
        if full { forceFullReconcile = true }
        reconcileTask?.cancel()
        reconcileTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await reconcileFromHistory()
        }
    }

    /// Reads SwiftData history since the last pass to decide whether anything relevant changed,
    /// then diffs the whole store against the published snapshot. An expired token, or no token at
    /// all, falls back to the full diff.
    private func reconcileFromHistory() async {
        var full = forceFullReconcile
        forceFullReconcile = false
        var deletedGifts = Set<UUID>()

        var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
        if let data = state.historyToken, let token = try? JSONDecoder().decode(DefaultHistoryToken.self, from: data) {
            descriptor.predicate = #Predicate { $0.token > token }
        } else {
            full = true
        }
        do {
            let transactions = try context.fetchHistory(descriptor)
            if let last = transactions.last {
                state.historyToken = try? JSONEncoder().encode(last.token)
            }
            for transaction in transactions {
                for change in transaction.changes {
                    if case .delete(let deletion) = change,
                       let id = (deletion as? DefaultHistoryDelete<Gift>)?.tombstone[\Gift.identifier] as? UUID {
                        deletedGifts.insert(id)
                    }
                }
            }
            if !full && !SnapshotDiff.needsReconcile(transactionAuthors: transactions.map(\.author)) {
                persist()
                return
            }
        } catch {
            state.historyToken = nil
        }
        await reconcile(deletedGifts: deletedGifts)
    }

    func reconcile(deletedGifts: Set<UUID> = []) async {
        mergeDuplicates()
        await reconcileWishlist(deletedGifts: deletedGifts)
        reconcileClaims()
        persist()
    }

    /// Writes the sharing engine's own changes under its author, so they don't trigger another pass.
    /// Anything the user had in flight is saved first, under its own author.
    func writeAsImport(_ body: () -> Void) {
        try? context.save()
        context.author = SharingSchema.importAuthor
        body()
        try? context.save()
        context.author = nil
    }

    // MARK: - Fetching

    func allGifts() -> [Gift] {
        (try? context.fetch(FetchDescriptor<Gift>())) ?? []
    }

    func gift(withIdentifier id: UUID) -> Gift? {
        var descriptor = FetchDescriptor<Gift>(predicate: #Predicate { $0.identifier == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    func sharedGifts(withSource id: UUID) -> [Gift] {
        (try? context.fetch(FetchDescriptor<Gift>(predicate: #Predicate { $0.sourceIdentifier == id }))) ?? []
    }

    func recipients(linkedTo owner: String) -> [Recipient] {
        (try? context.fetch(FetchDescriptor<Recipient>(predicate: #Predicate { $0.sharedOwnerID == owner }))) ?? []
    }

    // MARK: - Duplicates

    /// Two devices can each insert a shared gift, or a linked recipient, before SwiftData syncs.
    private func mergeDuplicates() {
        let shared = allGifts().filter { $0.sourceIdentifier != nil }
        let giftGroups = Dictionary(grouping: shared, by: { $0.sourceIdentifier! }).values.filter { $0.count > 1 }

        let linked = ((try? context.fetch(FetchDescriptor<Recipient>())) ?? []).filter { $0.sharedOwnerID != nil }
        let recipientGroups = Dictionary(grouping: linked, by: { $0.sharedOwnerID! }).values.filter { $0.count > 1 }

        guard !giftGroups.isEmpty || !recipientGroups.isEmpty else { return }
        writeAsImport {
            for group in recipientGroups {
                guard let merge = group.duplicateMerge() else { continue }
                for duplicate in merge.delete {
                    for gift in duplicate.gifts ?? [] { gift.recipient = merge.keep }
                    if recipientToLink == duplicate { recipientToLink = nil }
                    context.delete(duplicate)
                }
            }
            for group in giftGroups {
                guard let merge = group.duplicateMerge() else { continue }
                merge.delete.forEach(context.delete)
            }
        }
    }

    // MARK: - Account

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange) {
        switch change.changeType {
        case .signIn(let user):
            currentUserRecordName = user.recordName
        case .signOut, .switchAccounts:
            // Never a removal: shared gifts stay exactly as they are, the engine just forgets what it
            // published under the old account.
            let engineStates = (state.privateEngineState, state.sharedEngineState)
            state = SharingLocalState()
            state.privateEngineState = engineStates.0
            state.sharedEngineState = engineStates.1
            if case .switchAccounts(_, let user) = change.changeType {
                currentUserRecordName = user.recordName
            } else {
                currentUserRecordName = nil
            }
            persist()
        @unknown default:
            break
        }
    }

    func isCurrentUser(_ id: CKRecord.ID?) -> Bool {
        SharingSchema.isCurrentUser(id, currentUserRecordName: currentUserRecordName)
    }

    // MARK: - Errors

    func report(_ error: Error, owner: String? = nil) {
        let ckError = error as? CKError
        switch ckError?.code {
        case .quotaExceeded:
            if let owner {
                self.error = .ownerStorageFull(ownerName: ownerDisplayName(owner))
            } else {
                self.error = .storageFull
            }
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy:
            break // The engine retries these on its own.
        case .notAuthenticated:
            self.error = .notSignedIn
        default:
            self.error = .other(error.localizedDescription)
        }
    }

    func ownerDisplayName(_ owner: String) -> String {
        recipients(linkedTo: owner).first?.name ?? state.ownerNames[owner] ?? String(localized: "the wishlist owner")
    }

}

enum SharingError: Error, Identifiable, Equatable {
    case storageFull
    case ownerStorageFull(ownerName: String)
    case notSignedIn
    case other(String)

    var id: String { message }

    var message: String {
        switch self {
        case .storageFull:
            String(localized: "Your iCloud storage is full, so sharing changes can't be saved.")
        case .ownerStorageFull(let name):
            String(localized: "Couldn't save your claim — \(name)'s iCloud storage is full.")
        case .notSignedIn:
            String(localized: "Sign in to iCloud to share wishlists.")
        case .other(let description):
            description
        }
    }
}

// MARK: - CKSyncEngineDelegate

extension SharingSync: CKSyncEngineDelegate {

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        let isPrivate = syncEngine.database.databaseScope == .private
        switch event {
        case .stateUpdate(let update):
            if isPrivate {
                state.privateEngineState = update.stateSerialization
            } else {
                state.sharedEngineState = update.stateSerialization
            }
            persist()
        case .accountChange(let change):
            handleAccountChange(change)
        case .fetchedDatabaseChanges(let changes):
            if isPrivate {
                ownerFetchedDatabaseChanges(changes)
            } else {
                gifterFetchedDatabaseChanges(changes)
            }
            persist()
        case .fetchedRecordZoneChanges(let changes):
            if isPrivate {
                ownerFetchedRecordZoneChanges(changes)
            } else {
                gifterFetchedRecordZoneChanges(changes)
            }
            persist()
        case .sentRecordZoneChanges(let sent):
            if isPrivate {
                ownerSentRecordZoneChanges(sent)
            } else {
                gifterSentRecordZoneChanges(sent)
            }
            persist()
        case .sentDatabaseChanges, .willFetchChanges, .willFetchRecordZoneChanges, .didFetchRecordZoneChanges,
             .didFetchChanges, .willSendChanges, .didSendChanges:
            break
        @unknown default:
            break
        }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let isPrivate = syncEngine.database.databaseScope == .private
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        var toSave: [CKRecord] = []
        var toDelete: [CKRecord.ID] = []
        var unbuildable: [CKSyncEngine.PendingRecordZoneChange] = []

        for change in pending.prefix(200) {
            switch change {
            case .saveRecord(let id):
                let record = isPrivate ? ownerRecord(for: id) : claimRecord(for: id)
                if let record {
                    toSave.append(record)
                } else {
                    unbuildable.append(change)
                }
            case .deleteRecord(let id):
                toDelete.append(id)
            @unknown default:
                break
            }
        }
        syncEngine.state.remove(pendingRecordZoneChanges: unbuildable)
        guard !toSave.isEmpty || !toDelete.isEmpty else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: toSave, recordIDsToDelete: toDelete, atomicByZone: false)
    }

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        guard syncEngine.database.databaseScope == .private else { return context.options }
        // SwiftData's mirrored zone lives in the same database; it's none of this engine's business.
        var options = context.options
        options.scope = .allExcluding([CKRecordZone.ID(zoneName: SharingSchema.coreDataZoneName, ownerName: CKCurrentUserDefaultName)])
        return options
    }

}
