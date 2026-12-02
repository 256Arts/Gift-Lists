import CloudKit
import SwiftData
import SwiftUI

/// The wishlister side: item zones and shares, the `Wishlist` pointer record, participants.
///
/// `Wishlist` and `Gift` records are written only by the wishlister's devices; anything else that
/// writes them is repaired from SwiftData. Claims are never read here beyond deleting a removed
/// participant's, and never persisted or logged.
extension SharingSync {

    private static let orphanGracePeriod: TimeInterval = 24 * 60 * 60
    private static let tombstoneLifetime: TimeInterval = 24 * 60 * 60

    var wishlistGifts: [Gift] {
        allGifts().filter { $0.recipient?.isMe == true }
    }

    var isWishlistShared: Bool { state.list != nil }

    /// The people the whole wishlist is shared with, accepted only.
    var listParticipants: [ParticipantSnapshot] { state.list?.participants ?? [] }

    /// Accepted participants of an item's own share who aren't on the list share — people the item
    /// was sent to directly.
    func directParticipants(of gift: UUID) -> [ParticipantSnapshot] {
        let listMembers = Set(listParticipants.map(\.userRecordName))
        return (state.items[gift]?.participants ?? []).filter { !listMembers.contains($0.userRecordName) }
    }

    // MARK: - Reconciling

    func reconcileWishlist(deletedGifts: Set<UUID>) async {
        guard let engine = privateEngine else { return }
        let wishlist = wishlistGifts
        let currency = Locale.current.currencyID

        var current: [UUID: String] = [:]
        var giftsByID: [UUID: Gift] = [:]
        for gift in wishlist {
            guard let id = gift.identifier else { continue }
            current[id] = gift.publishedFields(currencyCode: currency).fieldHash
            giftsByID[id] = gift
        }

        let now = Date.now
        state.tombstones = state.tombstones.filter { current[$0.key] != nil && now.timeIntervalSince($0.value) < Self.tombstoneLifetime }
        let diff = SnapshotDiff.diff(
            current: current,
            published: state.items.mapValues(\.fieldHash),
            publishAll: isWishlistShared,
            suppressed: Set(state.tombstones.keys)
        )

        // A published gift that's gone: certainly deleted if history says so or it's now someone
        // else's gift; otherwise maybe just not synced down yet, so it waits out a grace period.
        var zonesToDelete: [UUID] = []
        for id in diff.delete {
            if deletedGifts.contains(id) || gift(withIdentifier: id) != nil {
                zonesToDelete.append(id)
            } else if let firstSeen = state.orphansFirstSeen[id] {
                let synced = (CloudSync.shared.lastSynced ?? .distantPast) > launchDate
                if synced && now.timeIntervalSince(firstSeen) > Self.orphanGracePeriod {
                    zonesToDelete.append(id)
                }
            } else {
                state.orphansFirstSeen[id] = now
            }
        }
        state.orphansFirstSeen = state.orphansFirstSeen.filter { state.items[$0.key] != nil && current[$0.key] == nil }

        for id in zonesToDelete {
            engine.state.add(pendingDatabaseChanges: [.deleteZone(SharingSchema.itemZoneID(for: id))])
            state.items[id] = nil
            state.orphansFirstSeen[id] = nil
            state.resetSuggestions.removeAll { $0.gift == id }
        }
        engine.state.add(pendingRecordZoneChanges: diff.update.map { .saveRecord(SharingSchema.giftRecordID(for: $0)) })

        if !diff.create.isEmpty {
            do {
                try await createItems(diff.create.compactMap { giftsByID[$0] })
            } catch {
                report(error)
            }
        }
        if !zonesToDelete.isEmpty || !diff.create.isEmpty {
            queueWishlistSave()
        }
    }

    func queueWishlistSave() {
        guard isWishlistShared else { return }
        privateEngine?.state.add(pendingRecordZoneChanges: [.saveRecord(SharingSchema.wishlistRecordID())])
    }

    /// Gives every wishlist gift its UUID in one saved pass, before anything is shared, so two
    /// devices can't each pick a different one and create two zones for one gift.
    func assignWishlistIdentifiers() {
        let missing = wishlistGifts.filter { $0.identifier == nil }
        guard !missing.isEmpty else { return }
        for gift in missing { gift.identifier = UUID() }
        try? context.save()
    }

    // MARK: - Records

    /// The record the engine should save for `id`, built from SwiftData, or nil if it no longer
    /// should exist.
    func ownerRecord(for id: CKRecord.ID) -> CKRecord? {
        if id == SharingSchema.wishlistRecordID() {
            guard let list = state.list else { return nil }
            let record = CKRecord.unarchivingSystemFields(list.recordSystemFields)
                ?? CKRecord(recordType: SharingSchema.RecordType.wishlist, recordID: id)
            record[SharingSchema.Field.title] = String(localized: "Wishlist") as CKRecordValue
            record[SharingSchema.Field.itemShareURLs] = currentItemShareURLs().map(\.absoluteString) as CKRecordValue
            return record
        }
        guard let giftID = UUID(uuidString: id.recordName),
              let item = state.items[giftID],
              let gift = gift(withIdentifier: giftID), gift.recipient?.isMe == true else { return nil }
        let record = CKRecord.unarchivingSystemFields(item.recordSystemFields)
            ?? CKRecord(recordType: SharingSchema.RecordType.gift, recordID: id)
        let fields = gift.publishedFields(currencyCode: Locale.current.currencyID)
        fields.write(to: record, imageFileURL: Self.assetFile(for: giftID, data: fields.imageData))
        pendingHashes[id] = fields.fieldHash
        return record
    }

    /// Item share URLs for every published gift still on the wishlist. Rebuilt every time, never
    /// appended to, so a conflict can't duplicate or resurrect one.
    private func currentItemShareURLs() -> [URL] {
        let onWishlist = Set(wishlistGifts.compactMap(\.identifier))
        return state.items
            .filter { onWishlist.contains($0.key) }
            .compactMap(\.value.shareURL)
            .sorted { $0.absoluteString < $1.absoluteString }
    }

    /// `CKAsset` only takes files, so the thumbnail is written to a per-gift scratch file.
    static func assetFile(for gift: UUID, data: Data?) -> URL? {
        guard let data else { return nil }
        let directory = FileManager.default.temporaryDirectory.appending(path: "SharingAssets", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "\(gift.uuidString).jpg")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func makeItemShare(for gift: Gift, zoneID: CKRecordZone.ID) -> CKShare {
        let share = CKShare(recordZoneID: zoneID)
        // Link-based and read/write: list members' apps join it automatically, and anyone with the
        // item can create its Claim.
        share.publicPermission = .readWrite
        share[CKShare.SystemFieldKey.title] = (gift.title ?? "") as CKRecordValue
        if let imageData = gift.imageData {
            share[CKShare.SystemFieldKey.thumbnailImageData] = imageData as CKRecordValue
        }
        return share
    }

    /// Creates the zone, share and `Gift` record for each gift that has none yet. Zone IDs and
    /// record names are deterministic, so when another of my devices got there first this adopts
    /// what's on the server.
    func createItems(_ gifts: [Gift]) async throws {
        let gifts = gifts.filter { $0.identifier != nil }
        guard !gifts.isEmpty else { return }
        let currency = Locale.current.currencyID

        for chunk in gifts.chunked(into: 100) {
            let zones = chunk.map { CKRecordZone(zoneID: SharingSchema.itemZoneID(for: $0.identifier!)) }
            _ = try await privateDatabase.modifyRecordZones(saving: zones, deleting: [])

            var records: [CKRecord] = []
            var hashes: [UUID: String] = [:]
            for gift in chunk {
                let id = gift.identifier!
                let zoneID = SharingSchema.itemZoneID(for: id)
                let record = CKRecord(recordType: SharingSchema.RecordType.gift, recordID: SharingSchema.giftRecordID(for: id))
                let fields = gift.publishedFields(currencyCode: currency)
                fields.write(to: record, imageFileURL: Self.assetFile(for: id, data: fields.imageData))
                hashes[id] = fields.fieldHash
                records.append(record)
                records.append(makeItemShare(for: gift, zoneID: zoneID))
            }

            let (results, _) = try await privateDatabase.modifyRecords(saving: records, deleting: [], atomically: false)
            for gift in chunk {
                let id = gift.identifier!
                var item = state.items[id] ?? SharingLocalState.PublishedItem()
                let zoneID = SharingSchema.itemZoneID(for: id)

                switch results[SharingSchema.giftRecordID(for: id)] {
                case .success(let saved):
                    item.recordSystemFields = saved.archivedSystemFields
                    item.fieldHash = hashes[id]
                case .failure(let error as CKError) where error.code == .serverRecordChanged:
                    item.recordSystemFields = error.serverRecord?.archivedSystemFields
                    privateEngine?.state.add(pendingRecordZoneChanges: [.saveRecord(SharingSchema.giftRecordID(for: id))])
                case .failure(let error):
                    report(error)
                case nil:
                    break
                }

                switch results[SharingSchema.shareRecordID(in: zoneID)] {
                case .success(let saved as CKShare):
                    item.shareURL = saved.url
                    item.shareArchive = saved.archived
                    item.participants = saved.acceptedParticipantSnapshots
                case .failure(let error as CKError) where error.code == .serverRecordChanged:
                    if let server = error.serverRecord as? CKShare {
                        item.shareURL = server.url
                        item.shareArchive = server.archived
                        item.participants = server.acceptedParticipantSnapshots
                    }
                default:
                    break
                }
                state.items[id] = item
            }
        }
        persist()
    }

    // MARK: - Sharing actions

    func fetchShare(in zoneID: CKRecordZone.ID, database: CKDatabase? = nil) async throws -> CKShare? {
        do {
            return try await (database ?? privateDatabase).record(for: SharingSchema.shareRecordID(in: zoneID)) as? CKShare
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return nil
        }
    }

    /// The list share for the system sharing UI, creating the list — every item zone, then the
    /// `Wishlist` pointer and its share — the first time.
    func prepareWishlistShare() async throws -> CKShare {
        guard isRunning else { throw CKError(.notAuthenticated) }
        if let share = try await fetchShare(in: SharingSchema.wishlistZoneID()) {
            adoptListShare(share)
            return share
        }
        assignWishlistIdentifiers()
        let unpublished = wishlistGifts.filter { $0.identifier.map { state.items[$0]?.shareURL == nil } ?? false }
        try await createItems(unpublished)

        let zoneID = SharingSchema.wishlistZoneID()
        _ = try await privateDatabase.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        let share = CKShare(recordZoneID: zoneID)
        share.publicPermission = .none
        share[CKShare.SystemFieldKey.title] = String(localized: "My Wishlist") as CKRecordValue
        state.list = SharingLocalState.PublishedList()
        let record = CKRecord(recordType: SharingSchema.RecordType.wishlist, recordID: SharingSchema.wishlistRecordID())
        record[SharingSchema.Field.title] = String(localized: "Wishlist") as CKRecordValue
        record[SharingSchema.Field.itemShareURLs] = currentItemShareURLs().map(\.absoluteString) as CKRecordValue

        let (results, _) = try await privateDatabase.modifyRecords(saving: [record, share], deleting: [], atomically: true)
        if case .success(let saved) = results[record.recordID] {
            state.list?.recordSystemFields = saved.archivedSystemFields
        }
        let savedShare: CKShare
        switch results[share.recordID] {
        case .success(let saved as CKShare):
            savedShare = saved
        case .failure(let error as CKError) where error.code == .serverRecordChanged:
            guard let server = error.serverRecord as? CKShare else { throw error }
            savedShare = server
            queueWishlistSave()
        case .failure(let error):
            state.list = nil
            throw error
        default:
            savedShare = share
        }
        adoptListShare(savedShare)
        persist()
        return savedShare
    }

    /// One item's share for the system sharing UI, creating its zone the first time.
    func prepareItemShare(for gift: Gift) async throws -> CKShare {
        guard isRunning else { throw CKError(.notAuthenticated) }
        assignWishlistIdentifiers()
        guard let id = gift.identifier else { throw CKError(.unknownItem) }
        if let share = try await fetchShare(in: SharingSchema.itemZoneID(for: id)) {
            adoptItemShare(share, gift: id)
            return share
        }
        try await createItems([gift])
        queueWishlistSave()
        guard let share = try await fetchShare(in: SharingSchema.itemZoneID(for: id)) else { throw CKError(.unknownItem) }
        adoptItemShare(share, gift: id)
        return share
    }

    /// Takes down the list share. Its members leave every item share too, but Claims are kept, so
    /// an item still shared directly isn't bought twice. The list zone goes first, so every device
    /// sees the list gone before the item removals that follow.
    func stopSharingWishlist() async {
        guard isRunning else { return }
        let members = Set(listParticipants.map(\.userRecordName))
        state.lastListParticipants = listParticipants
        do {
            _ = try await privateDatabase.modifyRecordZones(saving: [], deleting: [SharingSchema.wishlistZoneID()])
            state.list = nil
            state.resetSuggestions.removeAll { $0.gift == nil }
            privateEngine?.state.remove(pendingRecordZoneChanges: [.saveRecord(SharingSchema.wishlistRecordID())])
            persist()
            for id in state.items.keys {
                try await removeParticipants(members, fromShareIn: SharingSchema.itemZoneID(for: id))
            }
        } catch {
            report(error)
        }
        persist()
    }

    /// Removes someone from the list (and so every item) or from one item's share. Their Claims
    /// are deleted once they're out, by the participant diff the saved share triggers.
    func removeParticipant(_ participant: ParticipantSnapshot, fromGift gift: UUID?) async {
        guard isRunning else { return }
        do {
            let zoneID = gift.map { SharingSchema.itemZoneID(for: $0) } ?? SharingSchema.wishlistZoneID()
            try await removeParticipants([participant.userRecordName], fromShareIn: zoneID)
        } catch {
            report(error)
        }
        persist()
    }

    /// Edits a share against the server's latest copy, retrying when a participant change raced it.
    func removeParticipants(_ names: Set<String>, fromShareIn zoneID: CKRecordZone.ID) async throws {
        guard !names.isEmpty else { return }
        for _ in 0..<3 {
            guard let share = try await fetchShare(in: zoneID) else { return }
            let targets = share.participants.filter {
                $0.role != .owner && names.contains($0.userIdentity.userRecordID?.recordName ?? "")
            }
            guard !targets.isEmpty else {
                adoptShare(share)
                return
            }
            targets.forEach(share.removeParticipant)
            do {
                let (results, _) = try await privateDatabase.modifyRecords(saving: [share], deleting: [])
                if case .success(let saved as CKShare) = results[share.recordID] {
                    adoptShare(saved)
                }
                return
            } catch let error as CKError where error.code == .serverRecordChanged {
                continue
            }
        }
    }

    /// Stops a link admitting anyone new. For an item, a new share replaces the old one and list
    /// members move across through `itemShareURLs`; anyone sent the old link directly needs the new
    /// one. For the list, the share turns invite-only, so current members keep access.
    func resetLink(forGift gift: UUID?) async {
        guard isRunning else { return }
        do {
            if let gift {
                let zoneID = SharingSchema.itemZoneID(for: gift)
                _ = try await privateDatabase.modifyRecords(saving: [], deleting: [SharingSchema.shareRecordID(in: zoneID)])
                guard let model = self.gift(withIdentifier: gift) else { return }
                let share = makeItemShare(for: model, zoneID: zoneID)
                let (results, _) = try await privateDatabase.modifyRecords(saving: [share], deleting: [])
                if case .success(let saved as CKShare) = results[share.recordID] {
                    state.items[gift]?.participants = []
                    adoptItemShare(saved, gift: gift)
                }
                queueWishlistSave()
            } else if let share = try await fetchShare(in: SharingSchema.wishlistZoneID()) {
                share.publicPermission = .none
                let (results, _) = try await privateDatabase.modifyRecords(saving: [share], deleting: [], savePolicy: .changedKeys)
                if case .success(let saved as CKShare) = results[share.recordID] {
                    adoptListShare(saved)
                }
            }
            state.resetSuggestions.removeAll { $0.gift == gift }
        } catch {
            report(error)
        }
        persist()
    }

    func dismiss(_ suggestion: SharingLocalState.ResetSuggestion) {
        state.resetSuggestions.removeAll { $0 == suggestion }
        persist()
    }

    // MARK: - Shares and participants

    func adoptShare(_ share: CKShare) {
        let zoneID = share.recordID.zoneID
        if SharingSchema.isWishlistZone(zoneID) {
            adoptListShare(share)
        } else if let gift = SharingSchema.giftIdentifier(of: zoneID) {
            adoptItemShare(share, gift: gift)
        }
    }

    /// Records the list share and acts on anyone who's no longer on it: they come off every item
    /// share as well, which in turn deletes their Claims.
    func adoptListShare(_ share: CKShare) {
        var list = state.list ?? SharingLocalState.PublishedList()
        let previous = list.participants
        let current = share.acceptedParticipantSnapshots
        list.shareURL = share.url
        list.shareArchive = share.archived
        list.participants = current
        list.isLinkBased = share.isLinkBased
        state.list = list
        state.lastListParticipants = current

        let diff = ParticipantDiff.diff(previous: previous, current: current, isLinkBased: share.isLinkBased)
        guard !diff.removed.isEmpty else { return }
        if diff.suggestsReset {
            for participant in diff.removed {
                state.resetSuggestions.append(.init(gift: nil, participantName: participant.name ?? String(localized: "Someone")))
            }
        }
        let names = Set(diff.removed.map(\.userRecordName))
        let items = Array(state.items.keys)
        Task {
            for id in items {
                try? await removeParticipants(names, fromShareIn: SharingSchema.itemZoneID(for: id))
            }
            persist()
        }
    }

    /// Records an item share and deletes the Claims of anyone removed from it — unless they came
    /// off because the list stopped being shared.
    func adoptItemShare(_ share: CKShare, gift: UUID) {
        var item = state.items[gift] ?? SharingLocalState.PublishedItem()
        let previous = item.participants
        let current = share.acceptedParticipantSnapshots
        item.shareURL = share.url
        item.shareArchive = share.archived
        item.participants = current
        state.items[gift] = item

        let diff = ParticipantDiff.diff(previous: previous, current: current, isLinkBased: share.isLinkBased)
        let listMembers = state.lastListParticipants
        let claimsToDelete = diff.removed.filter {
            ParticipantDiff.deletesClaims(removedFromItemShare: $0, lastListParticipants: listMembers, listShareExists: isWishlistShared)
        }
        if diff.suggestsReset {
            for participant in diff.removed where !listMembers.contains(where: { $0.userRecordName == participant.userRecordName }) {
                state.resetSuggestions.append(.init(gift: gift, participantName: participant.name ?? String(localized: "Someone")))
            }
        }
        guard !claimsToDelete.isEmpty else { return }
        let zoneID = SharingSchema.itemZoneID(for: gift)
        Task {
            await deleteClaims(createdBy: Set(claimsToDelete.map(\.userRecordName)), in: [zoneID])
        }
    }

    /// Deletes removed participants' Claims. Fetched in memory only, matched on the creator, and
    /// safe for every device to repeat.
    private func deleteClaims(createdBy names: Set<String>, in zoneIDs: [CKRecordZone.ID]) async {
        let ids = zoneIDs.map(SharingSchema.claimRecordID(in:))
        guard let results = try? await privateDatabase.records(for: ids, desiredKeys: []) else { return }
        let doomed = results.compactMap { id, result -> CKRecord.ID? in
            guard let creator = (try? result.get())?.creatorUserRecordID?.recordName, names.contains(creator) else { return nil }
            return id
        }
        guard !doomed.isEmpty else { return }
        _ = try? await privateDatabase.modifyRecords(saving: [], deleting: doomed, atomically: false)
    }

    // MARK: - Engine events

    func ownerFetchedDatabaseChanges(_ changes: CKSyncEngine.Event.FetchedDatabaseChanges) {
        for deletion in changes.deletions {
            let zoneID = deletion.zoneID
            if SharingSchema.isWishlistZone(zoneID) {
                if state.list != nil { state.lastListParticipants = listParticipants }
                state.list = nil
                state.resetSuggestions.removeAll { $0.gift == nil }
            } else if let id = SharingSchema.giftIdentifier(of: zoneID) {
                state.items[id] = nil
                state.resetSuggestions.removeAll { $0.gift == id }
                // Another of my devices took it down; don't put it back before its reason syncs.
                if deletion.reason != .encryptedDataReset {
                    state.tombstones[id] = .now
                }
            }
        }
        if !changes.deletions.isEmpty { scheduleReconcile(full: true) }
    }

    func ownerFetchedRecordZoneChanges(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        var needsReconcile = false
        for modification in changes.modifications {
            let record = modification.record
            let zoneID = record.recordID.zoneID
            switch record.recordType {
            case SharingSchema.RecordType.gift:
                guard let id = SharingSchema.giftIdentifier(of: zoneID) else { continue }
                var item = state.items[id] ?? SharingLocalState.PublishedItem()
                item.recordSystemFields = record.archivedSystemFields
                if isCurrentUser(record.lastModifiedUserRecordID) {
                    item.fieldHash = SharedGiftFields(record: record).fieldHash
                    needsReconcile = true
                } else {
                    // Only the wishlister's devices write Gift records; put back what SwiftData says.
                    privateEngine?.state.add(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
                }
                state.items[id] = item
            case SharingSchema.RecordType.wishlist:
                if state.list == nil { state.list = SharingLocalState.PublishedList() }
                state.list?.recordSystemFields = record.archivedSystemFields
                if !isCurrentUser(record.lastModifiedUserRecordID) { queueWishlistSave() }
            case SharingSchema.RecordType.share:
                if let share = record as? CKShare { adoptShare(share) }
            default:
                break // Claims: never read, persisted or logged on the wishlister's side.
            }
        }
        for deletion in changes.deletions where deletion.recordType == SharingSchema.RecordType.gift {
            guard let id = SharingSchema.giftIdentifier(of: deletion.recordID.zoneID), state.items[id] != nil,
                  gift(withIdentifier: id)?.recipient?.isMe == true else { continue }
            // Someone deleted a live gift's record out from under it; recreate it.
            state.items[id]?.recordSystemFields = nil
            privateEngine?.state.add(pendingRecordZoneChanges: [.saveRecord(deletion.recordID)])
        }
        if needsReconcile { scheduleReconcile(full: true) }
    }

    func ownerSentRecordZoneChanges(_ sent: CKSyncEngine.Event.SentRecordZoneChanges) {
        for record in sent.savedRecords {
            if record.recordType == SharingSchema.RecordType.wishlist {
                state.list?.recordSystemFields = record.archivedSystemFields
            } else if let id = SharingSchema.giftIdentifier(of: record.recordID.zoneID), state.items[id] != nil {
                state.items[id]?.recordSystemFields = record.archivedSystemFields
                state.items[id]?.fieldHash = pendingHashes.removeValue(forKey: record.recordID)
            }
        }
        for failure in sent.failedRecordSaves {
            let recordID = failure.record.recordID
            let giftID = SharingSchema.giftIdentifier(of: recordID.zoneID)
            switch failure.error.code {
            case .serverRecordChanged:
                // Take the server's change tag and reapply SwiftData's fields on top.
                let systemFields = failure.error.serverRecord?.archivedSystemFields
                if let giftID {
                    state.items[giftID]?.recordSystemFields = systemFields
                } else {
                    state.list?.recordSystemFields = systemFields
                }
                privateEngine?.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
            case .unknownItem:
                if let giftID {
                    state.items[giftID]?.recordSystemFields = nil
                } else {
                    state.list?.recordSystemFields = nil
                }
                privateEngine?.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
            case .zoneNotFound, .userDeletedZone:
                if let giftID {
                    state.items[giftID] = nil
                } else {
                    state.list = nil
                }
                scheduleReconcile(full: true)
            default:
                report(failure.error)
            }
        }
    }

}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
