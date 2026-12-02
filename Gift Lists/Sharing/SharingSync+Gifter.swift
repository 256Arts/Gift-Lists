import CloudKit
import SwiftData
import SwiftUI

/// The gifter side: accepting shares, joining a list's items, importing gifts, claiming, leaving,
/// and what's left when a wishlister takes something away.
///
/// Gifter-private data — notes, price paid, status — never leaves SwiftData's private mirroring;
/// the only thing written into a wishlister's zone is a Claim, and its status only when progress
/// sharing is on.
extension SharingSync {

    private static let listLossWindow: TimeInterval = 60 * 60

    func owner(ofSharedGift id: UUID) -> String? {
        state.joinedItems.values.first { $0.gift == id }?.owner ?? state.claims[id]?.owner
    }

    /// My name on a wishlister's share, or the one I gave when none could be found.
    func myDisplayName(for owner: String) -> String? {
        state.myNames[owner] ?? UserDefaults.standard.string(forKey: UserDefaults.Key.sharingDisplayName)
    }

    func setFallbackDisplayName(_ name: String) {
        UserDefaults.standard.set(name, forKey: UserDefaults.Key.sharingDisplayName)
        needsDisplayName = false
        scheduleReconcile(delay: .zero, full: true)
    }

    // MARK: - Claims

    func reconcileClaims() {
        guard let engine = sharedEngine else { return }
        let sharesProgress = SharingPreferences.sharesProgress
        var wanted = Set<UUID>()

        let live = allGifts().filter { $0.sharedState == .live && $0.sourceIdentifier != nil }
        let toMark = live.filter { $0.wantsClaim && $0.isClaimedByMe != true }
        if !toMark.isEmpty {
            writeAsImport { toMark.forEach { $0.claim() } }
        }

        for gift in live {
            let id = gift.sourceIdentifier!
            guard let owner = owner(ofSharedGift: id) ?? gift.recipient?.sharedOwnerID else { continue }
            let zoneID = SharingSchema.itemZoneID(for: id, owner: owner)
            let recordID = SharingSchema.claimRecordID(in: zoneID)
            if gift.wantsClaim {
                wanted.insert(id)
                guard let name = myDisplayName(for: owner) else {
                    if !askedForDisplayName {
                        askedForDisplayName = true
                        needsDisplayName = true
                    }
                    continue
                }
                let fields = ClaimFields(name: name, status: gift.status, sharesProgress: sharesProgress)
                switch ClaimPlan.plan(wantsClaim: true, desiredHash: fields.fieldHash, publishedHash: state.claims[id]?.fieldHash) {
                case .save: engine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
                case .delete, .none: break
                }
            } else if state.claims[id] != nil {
                engine.state.add(pendingRecordZoneChanges: [.deleteRecord(recordID)])
            }
        }
        // Claims whose gift is gone or no longer live.
        for (id, claim) in state.claims where !wanted.contains(id) && !live.contains(where: { $0.sourceIdentifier == id }) {
            engine.state.add(pendingRecordZoneChanges: [.deleteRecord(SharingSchema.claimRecordID(in: SharingSchema.itemZoneID(for: id, owner: claim.owner)))])
        }
    }

    func claimRecord(for id: CKRecord.ID) -> CKRecord? {
        guard id.recordName == SharingSchema.claimRecordName,
              let giftID = SharingSchema.giftIdentifier(of: id.zoneID),
              let gift = sharedGifts(withSource: giftID).first(where: \.wantsClaim),
              let name = myDisplayName(for: id.zoneID.ownerName) else { return nil }
        let record = CKRecord.unarchivingSystemFields(state.claims[giftID]?.recordSystemFields)
            ?? CKRecord(recordType: SharingSchema.RecordType.claim, recordID: id)
        ClaimFields(name: name, status: gift.status, sharesProgress: SharingPreferences.sharesProgress).write(to: record)
        return record
    }

    private func applyIncomingClaim(_ record: CKRecord) {
        guard let id = SharingSchema.giftIdentifier(of: record.recordID.zoneID) else { return }
        let fields = ClaimFields(record: record)
        let mine = isCurrentUser(record.creatorUserRecordID)
        if mine {
            state.claims[id] = .init(fieldHash: fields.fieldHash, recordSystemFields: record.archivedSystemFields, owner: record.recordID.zoneID.ownerName)
        } else {
            state.claims[id] = nil
            sharedEngine?.state.remove(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
        }
        let gifts = sharedGifts(withSource: id)
        writeAsImport {
            for gift in gifts {
                gift.resolveClaimConflict(creatorIsMe: mine, claimantName: fields.claimantName, claimantStatus: fields.claimantStatus)
            }
        }
    }

    private func applyClaimDeleted(in zoneID: CKRecordZone.ID) {
        guard let id = SharingSchema.giftIdentifier(of: zoneID) else { return }
        // Mine, deleted by someone else while I still want it: the reconciler puts it back.
        state.claims[id] = nil
        let gifts = sharedGifts(withSource: id).filter { $0.claimantName != nil }
        if !gifts.isEmpty {
            writeAsImport {
                for gift in gifts {
                    gift.claimantName = nil
                    gift.claimantStatus = nil
                }
            }
        }
        scheduleReconcile(full: true)
    }

    // MARK: - Accepting

    /// The system's share-acceptance hook, from a tapped iCloud link.
    func accept(_ metadata: CKShare.Metadata) async {
        await start()
        guard isRunning else { return }
        let zoneID = metadata.share.recordID.zoneID
        let owner = zoneID.ownerName
        guard metadata.participantRole != .owner else { return }

        if let name = metadata.ownerIdentity.nameComponents?.formatted(.name(style: .short)), !name.isEmpty {
            state.ownerNames[owner] = name
        }
        ownersAwaitingLink.insert(owner)
        do {
            let share = try await container.accept(metadata)
            recordMyName(from: share)
            if SharingSchema.isWishlistZone(zoneID) {
                state.joinedLists[owner] = .init(owner: owner, shareURL: share.url)
                state.lostLists[owner] = nil
                await refreshList(owner: owner)
            } else if let gift = SharingSchema.giftIdentifier(of: zoneID) {
                recordJoined(share, owner: owner, gift: gift)
                if let url = share.url ?? metadata.share.url {
                    SharingPreferences.recordDirectJoin(url, owner: owner)
                }
            }
            persist()
            try await sharedEngine?.fetchChanges()
            // Nothing shared yet still gets its recipient, so the share has somewhere to land.
            _ = linkedRecipient(for: owner)
            ownersAwaitingLink.remove(owner)
        } catch {
            ownersAwaitingLink.remove(owner)
            report(error)
        }
        persist()
    }

    private func recordMyName(from share: CKShare) {
        let owner = share.recordID.zoneID.ownerName
        if let name = share.currentUserParticipant?.userIdentity.nameComponents?.formatted(.name(style: .short)), !name.isEmpty {
            state.myNames[owner] = name
        }
        if let ownerName = share.owner.userIdentity.nameComponents?.formatted(.name(style: .short)), !ownerName.isEmpty, state.ownerNames[owner] == nil {
            state.ownerNames[owner] = ownerName
        }
    }

    private func recordJoined(_ share: CKShare, owner: String, gift: UUID) {
        let key = SharingLocalState.JoinedItem.key(owner: owner, gift: gift)
        state.joinedItems[key] = .init(owner: owner, gift: gift, shareURL: share.url ?? state.joinedItems[key]?.shareURL)
    }

    /// Re-reads a joined list's `Wishlist` record and joins whatever it names that I haven't.
    /// Returns whether the list is still readable.
    @discardableResult
    func refreshList(owner: String) async -> Bool {
        do {
            let record = try await sharedDatabase.record(for: SharingSchema.wishlistRecordID(owner: owner))
            applyWishlist(record)
            await joinListedItems(owner: owner)
            return true
        } catch {
            return false
        }
    }

    private func applyWishlist(_ record: CKRecord) {
        let owner = record.recordID.zoneID.ownerName
        var list = state.joinedLists[owner] ?? .init(owner: owner)
        list.itemShareURLs = (record[SharingSchema.Field.itemShareURLs] as? [String] ?? []).compactMap(URL.init(string:))
        state.joinedLists[owner] = list
    }

    /// Keeps a list's items in step with its `itemShareURLs`: joins new ones silently, never rejoins
    /// one the list dropped, and never one I left.
    func joinListedItems(owner: String) async {
        guard let list = state.joinedLists[owner] else { return }
        let joined = Set(state.joinedItems.values.filter { $0.owner == owner }.compactMap(\.shareURL))
        let urls = ItemJoinPlan.urlsToJoin(listed: list.itemShareURLs, joined: joined, left: SharingPreferences.leftItems(for: owner))
        guard !urls.isEmpty else { return }

        for chunk in urls.chunked(into: 50) {
            guard let metadatas = try? await container.shareMetadatas(for: chunk) else { continue }
            var toAccept: [CKShare.Metadata] = []
            for case .success(let metadata) in metadatas.values {
                if metadata.participantStatus == .accepted, let gift = SharingSchema.giftIdentifier(of: metadata.share.recordID.zoneID) {
                    recordJoined(metadata.share, owner: owner, gift: gift)
                } else {
                    toAccept.append(metadata)
                }
            }
            guard !toAccept.isEmpty, let results = try? await container.accept(toAccept) else { continue }
            for case .success(let share) in results.values {
                if let gift = SharingSchema.giftIdentifier(of: share.recordID.zoneID) {
                    recordJoined(share, owner: owner, gift: gift)
                    recordMyName(from: share)
                }
            }
        }
        persist()
        try? await sharedEngine?.fetchChanges()
    }

    // MARK: - Importing

    /// The recipient a wishlister's gifts belong to, created — named from their iCloud identity —
    /// the first time they share anything. If this device just accepted the share, the user is
    /// asked who it is.
    func linkedRecipient(for owner: String) -> Recipient {
        if let existing = recipients(linkedTo: owner).duplicateMerge()?.keep ?? recipients(linkedTo: owner).first {
            return existing
        }
        let allRecipients = (try? context.fetch(FetchDescriptor<Recipient>())) ?? []
        let sortOrder = (allRecipients.compactMap(\.sortOrder).max() ?? 0) + 1
        let recipient = Recipient(name: state.ownerNames[owner] ?? String(localized: "Shared Wishlist"), sortOrder: sortOrder)
        recipient.sharedOwnerID = owner
        writeAsImport { context.insert(recipient) }
        if ownersAwaitingLink.remove(owner) != nil {
            recipientToLink = recipient
        }
        return recipient
    }

    private func importGift(_ record: CKRecord) {
        guard let id = UUID(uuidString: record.recordID.recordName) else { return }
        let owner = record.recordID.zoneID.ownerName
        let key = SharingLocalState.JoinedItem.key(owner: owner, gift: id)
        if state.joinedItems[key] == nil {
            state.joinedItems[key] = .init(owner: owner, gift: id)
        }
        let fields = SharedGiftFields(record: record)
        let currency = Locale.current.currencyID
        let recipient = linkedRecipient(for: owner)
        let existing = sharedGifts(withSource: id)

        writeAsImport {
            if existing.isEmpty {
                let sortOrder = (allGifts().compactMap(\.sortOrder).max() ?? 0) + 1
                let gift = Gift(title: fields.title ?? "", sortOrder: sortOrder, price: 0, recipient: recipient)
                gift.sourceIdentifier = id
                gift.applySharedFields(fields, localCurrencyCode: currency, isNew: true)
                context.insert(gift)
            } else {
                for gift in existing {
                    gift.applySharedFields(fields, localCurrencyCode: currency, isNew: false)
                    gift.sharedState = .live
                    gift.recipient = recipient
                }
            }
        }
    }

    // MARK: - Engine events

    func gifterFetchedDatabaseChanges(_ changes: CKSyncEngine.Event.FetchedDatabaseChanges) {
        for deletion in changes.deletions {
            // A reset of end-to-end encrypted data is not a removal: pause, mark nothing.
            guard deletion.reason != .encryptedDataReset else { continue }
            let zoneID = deletion.zoneID
            let owner = zoneID.ownerName
            if SharingSchema.isWishlistZone(zoneID) {
                if state.joinedLists.removeValue(forKey: owner) != nil {
                    state.lostLists[owner] = .now
                }
            } else if let gift = SharingSchema.giftIdentifier(of: zoneID) {
                let key = SharingLocalState.JoinedItem.key(owner: owner, gift: gift)
                let hasLiveGift = sharedGifts(withSource: gift).contains { $0.sharedState == .live }
                guard state.joinedItems[key] != nil || hasLiveGift else { continue } // Already left.
                Task { await itemZoneLost(owner: owner, gift: gift) }
            }
        }
    }

    func gifterFetchedRecordZoneChanges(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        var listsToRefresh = Set<String>()
        // Gifts first, so a Claim in the same batch finds the gift it belongs to.
        let records = changes.modifications.map(\.record).sorted {
            ($0.recordType == SharingSchema.RecordType.gift ? 0 : 1) < ($1.recordType == SharingSchema.RecordType.gift ? 0 : 1)
        }
        for record in records {
            switch record.recordType {
            case SharingSchema.RecordType.gift:
                importGift(record)
            case SharingSchema.RecordType.claim:
                applyIncomingClaim(record)
            case SharingSchema.RecordType.wishlist:
                applyWishlist(record)
                listsToRefresh.insert(record.recordID.zoneID.ownerName)
            case SharingSchema.RecordType.share:
                guard let share = record as? CKShare else { continue }
                recordMyName(from: share)
                let owner = share.recordID.zoneID.ownerName
                if SharingSchema.isWishlistZone(share.recordID.zoneID) {
                    var list = state.joinedLists[owner] ?? .init(owner: owner)
                    list.shareURL = share.url
                    state.joinedLists[owner] = list
                } else if let gift = SharingSchema.giftIdentifier(of: share.recordID.zoneID) {
                    recordJoined(share, owner: owner, gift: gift)
                }
            default:
                break
            }
        }
        for deletion in changes.deletions where deletion.recordType == SharingSchema.RecordType.claim {
            applyClaimDeleted(in: deletion.recordID.zoneID)
        }
        for owner in listsToRefresh {
            Task { await joinListedItems(owner: owner) }
        }
        mergeDuplicateGiftsAfterImport()
    }

    private func mergeDuplicateGiftsAfterImport() {
        scheduleReconcile(full: true)
    }

    func gifterSentRecordZoneChanges(_ sent: CKSyncEngine.Event.SentRecordZoneChanges) {
        for record in sent.savedRecords where record.recordType == SharingSchema.RecordType.claim {
            guard let id = SharingSchema.giftIdentifier(of: record.recordID.zoneID) else { continue }
            state.claims[id] = .init(
                fieldHash: ClaimFields(record: record).fieldHash,
                recordSystemFields: record.archivedSystemFields,
                owner: record.recordID.zoneID.ownerName
            )
            let gifts = sharedGifts(withSource: id).filter { $0.isClaimedByMe != true }
            if !gifts.isEmpty { writeAsImport { gifts.forEach { $0.claim() } } }
        }
        for id in sent.deletedRecordIDs {
            if let gift = SharingSchema.giftIdentifier(of: id.zoneID) { state.claims[gift] = nil }
        }
        for (id, error) in sent.failedRecordDeletes {
            guard let gift = SharingSchema.giftIdentifier(of: id.zoneID) else { continue }
            if error.code == .unknownItem || error.code == .zoneNotFound {
                state.claims[gift] = nil
            }
        }
        for failure in sent.failedRecordSaves {
            let recordID = failure.record.recordID
            let owner = recordID.zoneID.ownerName
            guard let id = SharingSchema.giftIdentifier(of: recordID.zoneID) else { continue }
            switch failure.error.code {
            case .serverRecordChanged:
                // Someone created the Claim first — perhaps another of my devices.
                guard let server = failure.error.serverRecord else { continue }
                applyIncomingClaim(server)
                if isCurrentUser(server.creatorUserRecordID) {
                    sharedEngine?.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
                }
            case .unknownItem:
                state.claims[id]?.recordSystemFields = nil
                sharedEngine?.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
            case .zoneNotFound, .userDeletedZone, .permissionFailure:
                sharedEngine?.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
                Task { await itemZoneLost(owner: owner, gift: id) }
            default:
                report(failure.error, owner: owner)
            }
        }
    }

    // MARK: - Removal

    /// An item zone went away. If the list is still readable, it might just be a reset link, so
    /// rejoin first; whatever's still missing is a removal, with the reason the client can see.
    func itemZoneLost(owner: String, gift id: UUID) async {
        let key = SharingLocalState.JoinedItem.key(owner: owner, gift: id)
        let previousURL = state.joinedItems[key]?.shareURL
        state.joinedItems[key] = nil

        var listReadable = false
        if state.joinedLists[owner] != nil {
            listReadable = await refreshList(owner: owner)
            if listReadable, let item = state.joinedItems[key], item.shareURL != previousURL {
                return // Rejoined through a new link.
            }
        }
        let listLost = state.lostLists[owner].map { Date.now.timeIntervalSince($0) < Self.listLossWindow } ?? false
        let reason = RemovalReason.derive(listStillReadable: listReadable, listLostWithItems: listLost)

        state.claims[id] = nil
        let gifts = sharedGifts(withSource: id).filter { $0.sharedState == .live }
        writeAsImport {
            for gift in gifts where gift.applyRemoval(reason) == .delete {
                context.delete(gift)
            }
        }
        persist()
    }

    // MARK: - Leaving

    /// How many of `gifts` I'm getting, for the "Leaving lets others claim them" confirmation.
    func claimedCount(of gifts: [Gift]) -> Int {
        gifts.filter { $0.isClaimedByMe == true && $0.sharedState == .live }.count
    }

    /// The live shared gifts from one wishlister.
    func liveGifts(from owner: String) -> [Gift] {
        allGifts().filter { $0.sharedState == .live && $0.recipient?.sharedOwnerID == owner }
    }

    /// Leaves one item. Ideas go; anything under way stays as an ordinary gift.
    func leave(_ gift: Gift) async {
        guard isRunning else {
            finishLeaving([gift])
            return
        }
        guard let id = gift.sourceIdentifier, let owner = owner(ofSharedGift: id) ?? gift.recipient?.sharedOwnerID else {
            finishLeaving([gift])
            return
        }
        // The gift changes first, so the zone's disappearance isn't also read as a removal.
        finishLeaving([gift])
        await leaveItems([id], owner: owner)
        persist()
    }

    /// Leaves a wishlister's list, and every item from it not sent to me directly.
    func leaveList(of owner: String) async {
        guard isRunning else { return }
        let direct = SharingPreferences.directItems(for: owner)
        let items = state.joinedItems.values.filter { $0.owner == owner && !($0.shareURL.map(direct.contains) ?? false) }
        finishLeaving(liveGifts(from: owner).filter { gift in items.contains { $0.gift == gift.sourceIdentifier } })
        await leaveItems(items.map(\.gift), owner: owner)
        await leaveListZone(owner: owner)
        persist()
    }

    /// Leaves everything a wishlister shares with me — before their linked recipient is deleted.
    func leaveEverything(from owner: String) async {
        guard isRunning else { return }
        let items = state.joinedItems.values.filter { $0.owner == owner }
        finishLeaving(liveGifts(from: owner))
        await leaveItems(items.map(\.gift), owner: owner)
        await leaveListZone(owner: owner)
        SharingPreferences.forget(owner: owner)
        persist()
    }

    private func leaveListZone(owner: String) async {
        guard state.joinedLists.removeValue(forKey: owner) != nil else { return }
        _ = try? await sharedDatabase.modifyRecordZones(saving: [], deleting: [SharingSchema.wishlistZoneID(owner: owner)])
    }

    /// Deletes my Claims first, then leaves the item shares (leaving a shared zone is deleting it
    /// from the shared database). Items that came from the list join the left-items set.
    private func leaveItems(_ ids: [UUID], owner: String) async {
        guard !ids.isEmpty else { return }
        let zoneIDs = ids.map { SharingSchema.itemZoneID(for: $0, owner: owner) }
        let claimIDs = ids.filter { state.claims[$0] != nil }.map { SharingSchema.claimRecordID(in: SharingSchema.itemZoneID(for: $0, owner: owner)) }
        sharedEngine?.state.remove(pendingRecordZoneChanges: zoneIDs.flatMap { zone -> [CKSyncEngine.PendingRecordZoneChange] in
            let claim = SharingSchema.claimRecordID(in: zone)
            return [.saveRecord(claim), .deleteRecord(claim)]
        })
        if !claimIDs.isEmpty {
            _ = try? await sharedDatabase.modifyRecords(saving: [], deleting: claimIDs, atomically: false)
        }
        ids.forEach { state.claims[$0] = nil }

        let listed = Set(state.joinedLists[owner]?.itemShareURLs ?? [])
        var leftURLs: [URL] = []
        for id in ids {
            let key = SharingLocalState.JoinedItem.key(owner: owner, gift: id)
            if let url = state.joinedItems.removeValue(forKey: key)?.shareURL, listed.contains(url) {
                leftURLs.append(url)
            }
        }
        if !leftURLs.isEmpty {
            SharingPreferences.recordLeft(leftURLs, owner: owner)
        }
        for chunk in zoneIDs.chunked(into: 100) {
            do {
                _ = try await sharedDatabase.modifyRecordZones(saving: [], deleting: chunk)
            } catch {
                report(error)
            }
        }
    }

    private func finishLeaving(_ gifts: [Gift]) {
        writeAsImport {
            for gift in gifts where gift.applyLeave() == .delete {
                context.delete(gift)
            }
        }
    }

    // MARK: - Linking a recipient

    /// Points a wishlister's shares at a recipient the user already had, folding in the one created
    /// for them.
    func link(_ created: Recipient, to existing: Recipient) {
        guard created != existing, let owner = created.sharedOwnerID else { return }
        writeAsImport {
            existing.sharedOwnerID = owner
            for gift in created.gifts ?? [] { gift.recipient = existing }
            context.delete(created)
        }
        recipientToLink = nil
    }

}
