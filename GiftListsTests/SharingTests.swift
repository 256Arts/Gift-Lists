import CloudKit
import Foundation
import SwiftData
import Testing

@MainActor
struct SharedGiftFieldTests {

    let container: ModelContainer

    init() throws {
        container = try makeContainer()
    }

    @Test func recordRoundTripCarriesOnlyWishlisterFields() throws {
        let fields = SharedGiftFields(title: "Kettle", price: 80, currencyCode: "CAD", notes: "Black", url: URL(string: "https://example.com/k"), imageData: nil)
        let record = CKRecord(recordType: SharingSchema.RecordType.gift, recordID: SharingSchema.giftRecordID(for: UUID()))
        fields.write(to: record, imageFileURL: nil)

        #expect(SharedGiftFields(record: record) == fields)
        #expect(Set(record.allKeys()) == ["title", "price", "currencyCode", "notes", "url"])
        #expect(record["status"] == nil)
    }

    @Test func hashChangesWithEveryField() {
        let base = SharedGiftFields(title: "A", price: 1, currencyCode: "USD", notes: nil, url: nil, imageData: nil)
        var variants = [base]
        variants.append({ var f = base; f.title = "B"; return f }())
        variants.append({ var f = base; f.price = 2; return f }())
        variants.append({ var f = base; f.currencyCode = "CAD"; return f }())
        variants.append({ var f = base; f.notes = "n"; return f }())
        variants.append({ var f = base; f.url = URL(string: "https://a.co"); return f }())
        variants.append({ var f = base; f.imageData = Data([1]); return f }())
        #expect(Set(variants.map(\.fieldHash)).count == variants.count)
        #expect(base.fieldHash == base.fieldHash)
    }

    @Test func importSetsPriceWhenCurrenciesMatchAndFollowsUntilEdited() {
        let gift = Gift(title: "", sortOrder: 0, price: 0)
        container.mainContext.insert(gift)
        gift.applySharedFields(.init(title: "Kettle", price: 80, currencyCode: "CAD", notes: "Black"), localCurrencyCode: "CAD", isNew: true)
        #expect(gift.price == 80)
        #expect(gift.status == .idea)
        #expect(gift.sharedState == .live)
        #expect(gift.sourceNotes == "Black")
        #expect(gift.notes == nil)

        gift.applySharedFields(.init(title: "Kettle", price: 90, currencyCode: "CAD"), localCurrencyCode: "CAD", isNew: false)
        #expect(gift.price == 90)

        gift.price = 70
        gift.applySharedFields(.init(title: "Kettle", price: 95, currencyCode: "CAD"), localCurrencyCode: "CAD", isNew: false)
        #expect(gift.price == 70)
        #expect(gift.sourcePrice == 95)
    }

    @Test func importLeavesPriceEmptyForAnotherCurrency() {
        let gift = Gift(title: "", sortOrder: 0, price: 0)
        container.mainContext.insert(gift)
        gift.applySharedFields(.init(title: "Kettle", price: 80, currencyCode: "EUR"), localCurrencyCode: "CAD", isNew: true)
        #expect(gift.price == nil)
        gift.applySharedFields(.init(title: "Kettle", price: 85, currencyCode: "EUR"), localCurrencyCode: "CAD", isNew: false)
        #expect(gift.price == nil)
        #expect(gift.sourcePrice == 85)
        #expect(gift.sourceCurrencyCode == "EUR")
    }

    @Test func importNeverTouchesGifterFields() {
        let event = Event(name: "Holidays", date: nil, specialCase: .holidays)
        let gift = Gift(title: "", sortOrder: 7, price: 0, notes: "Mine", status: .wrapped, event: event)
        container.mainContext.insert(gift)
        gift.sharedState = .live
        gift.applySharedFields(.init(title: "New", price: 1, currencyCode: "USD", notes: "Theirs"), localCurrencyCode: "USD", isNew: false)
        #expect(gift.notes == "Mine")
        #expect(gift.status == .wrapped)
        #expect(gift.event == event)
        #expect(gift.sortOrder == 7)
    }

}

@MainActor
struct ClaimTests {

    let container: ModelContainer

    init() throws {
        container = try makeContainer()
    }

    private func sharedGift(status: Status = .idea) -> Gift {
        let gift = Gift(title: "Kettle", sortOrder: 0, price: 0, status: status)
        gift.sharedState = .live
        gift.sourceIdentifier = UUID()
        container.mainContext.insert(gift)
        return gift
    }

    @Test func claimStateDerivation() {
        let gift = sharedGift()
        #expect(gift.claimState == .available)
        #expect(!gift.wantsClaim)

        gift.claim()
        #expect(gift.claimState == .mine)
        #expect(gift.wantsClaim)

        gift.unclaim()
        #expect(gift.status == .idea)
        #expect(!gift.wantsClaim)

        gift.status = .acquired
        #expect(gift.wantsClaim)

        gift.claimantName = "Mom"
        gift.claimantStatus = .wrapped
        #expect(gift.claimState == .taken(by: "Mom", status: .wrapped))
        #expect(!gift.wantsClaim)
        #expect(gift.wasClaimedFirstBySomeoneElse)
    }

    @Test func conflictWithMyOtherDeviceAdoptsTheClaim() {
        let gift = sharedGift()
        gift.claim()
        gift.resolveClaimConflict(creatorIsMe: true, claimantName: "Me", claimantStatus: nil)
        #expect(gift.claimState == .mine)
        #expect(gift.wantsClaim)
    }

    @Test func conflictWithSomeoneElseKeepsMyStatus() {
        let gift = sharedGift(status: .acquired)
        gift.resolveClaimConflict(creatorIsMe: false, claimantName: "Mom", claimantStatus: nil)
        #expect(gift.claimState == .taken(by: "Mom", status: nil))
        #expect(gift.status == .acquired)
        #expect(gift.wasClaimedFirstBySomeoneElse)
        #expect(!gift.wantsClaim)
    }

    @Test func claimPlan() {
        #expect(ClaimPlan.plan(wantsClaim: true, desiredHash: "a", publishedHash: nil) == .save)
        #expect(ClaimPlan.plan(wantsClaim: true, desiredHash: "a", publishedHash: "b") == .save)
        #expect(ClaimPlan.plan(wantsClaim: true, desiredHash: "a", publishedHash: "a") == .none)
        #expect(ClaimPlan.plan(wantsClaim: false, desiredHash: "a", publishedHash: "a") == .delete)
        #expect(ClaimPlan.plan(wantsClaim: false, desiredHash: "a", publishedHash: nil) == .none)
    }

    @Test func claimFieldsHideStatusUnlessSharingProgress() {
        #expect(ClaimFields(name: "Sam", status: .wrapped, sharesProgress: false).claimantStatus == nil)
        #expect(ClaimFields(name: "Sam", status: .wrapped, sharesProgress: true).claimantStatus == .wrapped)
        let record = CKRecord(recordType: SharingSchema.RecordType.claim, recordID: SharingSchema.claimRecordID(in: SharingSchema.itemZoneID(for: UUID())))
        let fields = ClaimFields(claimantName: "Sam", claimantStatus: .given)
        fields.write(to: record)
        #expect(ClaimFields(record: record) == fields)
    }

    @Test func currentUserDetection() {
        #expect(SharingSchema.isCurrentUser(CKRecord.ID(recordName: CKCurrentUserDefaultName), currentUserRecordName: nil))
        #expect(SharingSchema.isCurrentUser(CKRecord.ID(recordName: "_abc"), currentUserRecordName: "_abc"))
        #expect(!SharingSchema.isCurrentUser(CKRecord.ID(recordName: "_other"), currentUserRecordName: "_abc"))
        #expect(!SharingSchema.isCurrentUser(nil, currentUserRecordName: "_abc"))
    }

}

@MainActor
struct LeaveAndRemovalTests {

    let container: ModelContainer

    init() throws {
        container = try makeContainer()
    }

    private func sharedGift(status: Status = .idea) -> Gift {
        let gift = Gift(title: "Kettle", sortOrder: 0, price: 10, notes: "Mine", status: status)
        gift.sharedState = .live
        gift.sourceIdentifier = UUID()
        gift.sourceNotes = "Theirs"
        gift.sourcePrice = 12
        gift.sourceCurrencyCode = "USD"
        container.mainContext.insert(gift)
        return gift
    }

    @Test func leavingDeletesIdeasAndKeepsProgressAsOrdinaryGifts() {
        #expect(sharedGift().applyLeave() == .delete)

        let started = sharedGift(status: .acquired)
        started.isClaimedByMe = true
        #expect(started.applyLeave() == .keep)
        #expect(started.sourceIdentifier == nil)
        #expect(started.sharedState == nil)
        #expect(started.sourceNotes == nil)
        #expect(started.isClaimedByMe == nil)
        #expect(started.notes == "Mine")
        #expect(started.price == 10)
        #expect(started.status == .acquired)
    }

    @Test func removalKeepsClaimedOrStartedGiftsWithTheReason() {
        #expect(sharedGift().applyRemoval(.itemUnshared) == .delete)

        let claimed = sharedGift()
        claimed.isClaimedByMe = true
        #expect(claimed.applyRemoval(.deletedByOwner) == .keep)
        #expect(claimed.sharedState == .deletedByOwner)
        #expect(!claimed.isReadOnlyShared)
        #expect(claimed.removalDescription(ownerName: "Dad") == "Dad removed this from their wishlist")

        let started = sharedGift(status: .wrapped)
        started.claimantName = "Mom"
        #expect(started.applyRemoval(.listUnshared) == .keep)
        #expect(started.claimantName == nil)
    }

    @Test func removalReason() {
        #expect(RemovalReason.derive(listStillReadable: true, listLostWithItems: false) == .deletedByOwner)
        #expect(RemovalReason.derive(listStillReadable: false, listLostWithItems: true) == .listUnshared)
        #expect(RemovalReason.derive(listStillReadable: false, listLostWithItems: false) == .itemUnshared)
    }

    @Test func duplicateMergeKeepsMostProgress() throws {
        let idea = sharedGift()
        let wrapped = sharedGift(status: .wrapped)
        let claimed = sharedGift()
        claimed.isClaimedByMe = true

        let merge = try #require([idea, wrapped, claimed].duplicateMerge())
        #expect(merge.keep === claimed)
        #expect(Set(merge.delete.map(\.persistentModelID)) == [idea.persistentModelID, wrapped.persistentModelID])
        #expect([idea, wrapped].duplicateMerge()?.keep === wrapped)
        #expect([idea].duplicateMerge() == nil)
    }

    @Test func recipientDuplicateMergeKeepsTheOneTheUserHad() throws {
        let existing = Recipient(name: "Father", sortOrder: 1)
        let created = Recipient(name: "Dad", sortOrder: 9)
        [existing, created].forEach(container.mainContext.insert)
        #expect([created, existing].duplicateMerge()?.keep === existing)
    }

    @Test func shoppingListSkipsGiftsSomeoneElseClaimed() {
        let friend = Recipient(name: "Dad", sortOrder: 0)
        container.mainContext.insert(friend)
        let available = sharedGift()
        let taken = sharedGift()
        let mine = sharedGift()
        [available, taken, mine].forEach { $0.recipient = friend }
        available.title = "Available"
        taken.title = "Taken"
        taken.claimantName = "Mom"
        mine.title = "Mine"
        mine.isClaimedByMe = true
        #expect(Set([available, taken, mine].shoppingList().compactMap(\.title)) == ["Available", "Mine"])
    }

}

struct SharingPlanTests {

    let a = URL(string: "https://www.icloud.com/share/a")!
    let b = URL(string: "https://www.icloud.com/share/b")!
    let c = URL(string: "https://www.icloud.com/share/c")!

    @Test func joinPlanSkipsJoinedAndLeftItems() {
        #expect(ItemJoinPlan.urlsToJoin(listed: [a, b, c, a], joined: [a], left: [c]) == [b])
        #expect(ItemJoinPlan.urlsToJoin(listed: [], joined: [a], left: []) == [])
        #expect(ItemJoinPlan.itemsToLeaveWithList(joined: [a, b], direct: [b]) == [a])
    }

    @Test func participantDiff() {
        let dad = ParticipantSnapshot(userRecordName: "_dad", name: "Dad")
        let mom = ParticipantSnapshot(userRecordName: "_mom", name: "Mom")
        let linked = ParticipantDiff.diff(previous: [dad, mom], current: [mom], isLinkBased: true)
        #expect(linked.removed == [dad])
        #expect(linked.suggestsReset)
        #expect(!ParticipantDiff.diff(previous: [dad, mom], current: [mom], isLinkBased: false).suggestsReset)
        #expect(!ParticipantDiff.diff(previous: [mom], current: [mom, dad], isLinkBased: true).suggestsReset)
    }

    @Test func stoppingListSharingKeepsClaims() {
        let dad = ParticipantSnapshot(userRecordName: "_dad", name: "Dad")
        let mom = ParticipantSnapshot(userRecordName: "_mom", name: "Mom")
        #expect(!ParticipantDiff.deletesClaims(removedFromItemShare: dad, lastListParticipants: [dad], listShareExists: false))
        #expect(ParticipantDiff.deletesClaims(removedFromItemShare: dad, lastListParticipants: [dad], listShareExists: true))
        #expect(ParticipantDiff.deletesClaims(removedFromItemShare: mom, lastListParticipants: [dad], listShareExists: false))
    }

    @Test func snapshotDiff() {
        let new = UUID(), edited = UUID(), same = UUID(), gone = UUID(), suppressed = UUID()
        let result = SnapshotDiff.diff(
            current: [new: "1", edited: "2", same: "3", suppressed: "4"],
            published: [edited: "old", same: "3", gone: "5"],
            publishAll: true,
            suppressed: [suppressed]
        )
        #expect(result.create == [new])
        #expect(result.update == [edited])
        #expect(result.delete == [gone])

        let unshared = SnapshotDiff.diff(current: [new: "1"], published: [:], publishAll: false)
        #expect(unshared.create.isEmpty)
    }

    @Test func importTransactionsDontTriggerReconcile() {
        #expect(!SnapshotDiff.needsReconcile(transactionAuthors: [SharingSchema.importAuthor, SharingSchema.importAuthor]))
        #expect(SnapshotDiff.needsReconcile(transactionAuthors: [SharingSchema.importAuthor, nil]))
        #expect(SnapshotDiff.needsReconcile(transactionAuthors: ["widget"]))
        #expect(!SnapshotDiff.needsReconcile(transactionAuthors: []))
    }

    @Test func zoneNaming() {
        let id = UUID()
        let zone = SharingSchema.itemZoneID(for: id, owner: "_dad")
        #expect(SharingSchema.giftIdentifier(of: zone) == id)
        #expect(SharingSchema.giftIdentifier(of: SharingSchema.wishlistZoneID()) == nil)
        #expect(SharingSchema.isWishlistZone(SharingSchema.wishlistZoneID(owner: "_dad")))
    }

}
