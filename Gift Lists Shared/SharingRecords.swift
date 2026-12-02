import CloudKit
import CryptoKit
import Foundation

/// The CloudKit side of wishlist sharing: names, record ↔ value mapping, and the pure decisions the
/// sync engine makes. Kept free of engine state so `GiftListsTests` can cover all of it.
///
/// Schema (owner's private DB; gifters see it through their shared DB):
/// - zone `wishlist` — `Wishlist` record `wishlist` { title, itemShareURLs }, zone-wide read-only share
/// - zone `item-<giftUUID>` — `Gift` record `<giftUUID>` { title, price, currencyCode, notes, url,
///   image } and at most one `Claim` record `claim` { claimantName, claimantStatus }, zone-wide
///   read/write link share
enum SharingSchema {

    static let containerIdentifier = "iCloud.com.jaydenirwin.holidaygiftslist"

    static let wishlistZoneName = "wishlist"
    static let itemZonePrefix = "item-"
    static let wishlistRecordName = "wishlist"
    static let claimRecordName = "claim"
    /// SwiftData's own mirrored zone, which the sharing engine must never touch.
    static let coreDataZoneName = "com.apple.coredata.cloudkit.zone"

    enum RecordType {
        static let wishlist = "Wishlist"
        static let gift = "Gift"
        static let claim = "Claim"
        static let share = "cloudkit.share"
    }

    enum Field {
        static let title = "title"
        static let itemShareURLs = "itemShareURLs"
        static let price = "price"
        static let currencyCode = "currencyCode"
        static let notes = "notes"
        static let url = "url"
        static let image = "image"
        static let claimantName = "claimantName"
        static let claimantStatus = "claimantStatus"
    }

    /// The `modelContext.author` of every transaction the sharing engine writes, so its own imports
    /// don't trigger another publish.
    static let importAuthor = "sharing-import"

    static func wishlistZoneID(owner: String = CKCurrentUserDefaultName) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: wishlistZoneName, ownerName: owner)
    }

    static func itemZoneID(for gift: UUID, owner: String = CKCurrentUserDefaultName) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: itemZonePrefix + gift.uuidString, ownerName: owner)
    }

    /// The gift a zone belongs to, or nil for any zone that isn't an item zone.
    static func giftIdentifier(of zoneID: CKRecordZone.ID) -> UUID? {
        guard zoneID.zoneName.hasPrefix(itemZonePrefix) else { return nil }
        return UUID(uuidString: String(zoneID.zoneName.dropFirst(itemZonePrefix.count)))
    }

    static func isWishlistZone(_ zoneID: CKRecordZone.ID) -> Bool {
        zoneID.zoneName == wishlistZoneName
    }

    static func giftRecordID(for gift: UUID, owner: String = CKCurrentUserDefaultName) -> CKRecord.ID {
        CKRecord.ID(recordName: gift.uuidString, zoneID: itemZoneID(for: gift, owner: owner))
    }

    static func claimRecordID(in zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: claimRecordName, zoneID: zoneID)
    }

    static func wishlistRecordID(owner: String = CKCurrentUserDefaultName) -> CKRecord.ID {
        CKRecord.ID(recordName: wishlistRecordName, zoneID: wishlistZoneID(owner: owner))
    }

    static func shareRecordID(in zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
    }

    /// Whether the current user wrote a record: CloudKit reports the current user under a fixed
    /// placeholder name, and under their real record name in some contexts.
    static func isCurrentUser(_ id: CKRecord.ID?, currentUserRecordName: String?) -> Bool {
        guard let name = id?.recordName else { return false }
        return name == CKCurrentUserDefaultName || (currentUserRecordName != nil && name == currentUserRecordName)
    }

}

// MARK: - Gift record

extension SharedGiftFields {

    /// A stable digest of the fields, compared against the published snapshot.
    var fieldHash: String {
        var hasher = SHA256()
        func add(_ string: String?) {
            hasher.update(data: Data((string ?? "\u{0}").utf8))
            hasher.update(data: Data([0x1F]))
        }
        add(title)
        add(price.map { String($0) })
        add(currencyCode)
        add(notes)
        add(url?.absoluteString)
        hasher.update(data: imageData ?? Data())
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Writes the fields onto `record`. The image goes as an asset from `imageFileURL`, written by
    /// the caller, because `CKAsset` only takes files.
    func write(to record: CKRecord, imageFileURL: URL?) {
        record[SharingSchema.Field.title] = title as CKRecordValue?
        record[SharingSchema.Field.price] = price as CKRecordValue?
        record[SharingSchema.Field.currencyCode] = currencyCode as CKRecordValue?
        record[SharingSchema.Field.notes] = notes as CKRecordValue?
        record[SharingSchema.Field.url] = url?.absoluteString as CKRecordValue?
        record[SharingSchema.Field.image] = imageFileURL.map { CKAsset(fileURL: $0) }
    }

    init(record: CKRecord) {
        self.init(
            title: record[SharingSchema.Field.title] as? String,
            price: record[SharingSchema.Field.price] as? Double,
            currencyCode: record[SharingSchema.Field.currencyCode] as? String,
            notes: record[SharingSchema.Field.notes] as? String,
            url: (record[SharingSchema.Field.url] as? String).flatMap(URL.init(string:)),
            imageData: (record[SharingSchema.Field.image] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
        )
    }

}

// MARK: - Claim record

struct ClaimFields: Equatable, Sendable {
    var claimantName: String
    /// Nil unless the claimer shares their progress.
    var claimantStatus: Status?

    var fieldHash: String {
        "\(claimantName)\u{1F}\(claimantStatus?.rawValue ?? "")"
    }

    func write(to record: CKRecord) {
        record[SharingSchema.Field.claimantName] = claimantName as CKRecordValue
        record[SharingSchema.Field.claimantStatus] = claimantStatus?.rawValue as CKRecordValue?
    }

    init(claimantName: String, claimantStatus: Status?) {
        self.claimantName = claimantName
        self.claimantStatus = claimantStatus
    }

    init(record: CKRecord) {
        claimantName = record[SharingSchema.Field.claimantName] as? String ?? ""
        claimantStatus = (record[SharingSchema.Field.claimantStatus] as? String).flatMap(Status.init(rawValue:))
    }

    /// What my Claim should say about a gift I'm getting.
    init(name: String, status: Status?, sharesProgress: Bool) {
        self.init(claimantName: name, claimantStatus: sharesProgress ? status : nil)
    }
}

// MARK: - Joining a shared list's items

enum ItemJoinPlan {

    /// The item share URLs a gifter's device should accept for one wishlister: everything the list
    /// names that isn't joined yet and that the gifter hasn't left. URLs the list no longer names
    /// are never rejoined.
    static func urlsToJoin(listed: [URL], joined: Set<URL>, left: Set<URL>) -> [URL] {
        var seen = Set<URL>()
        return listed.filter { url in
            !joined.contains(url) && !left.contains(url) && seen.insert(url).inserted
        }
    }

    /// The item zones to leave alongside a list: every joined item except those sent to me directly.
    static func itemsToLeaveWithList(joined: [URL], direct: Set<URL>) -> [URL] {
        joined.filter { !direct.contains($0) }
    }

}

// MARK: - Participants

struct ParticipantSnapshot: Codable, Hashable, Sendable {
    var userRecordName: String
    var name: String?
}

enum ParticipantDiff {

    struct Result: Equatable {
        /// Participants who were accepted and no longer are.
        var removed: [ParticipantSnapshot]
        /// Whether to suggest resetting the link, because a removed person could rejoin with it.
        var suggestsReset: Bool
    }

    static func diff(previous: [ParticipantSnapshot], current: [ParticipantSnapshot], isLinkBased: Bool) -> Result {
        let currentNames = Set(current.map(\.userRecordName))
        let removed = previous.filter { !currentNames.contains($0.userRecordName) }
        return Result(removed: removed, suggestsReset: isLinkBased && !removed.isEmpty)
    }

    /// Whether a removed participant's Claims should be deleted. Stopping list sharing keeps them,
    /// so items still shared directly are never bought twice; that shows up as an item-share removal
    /// of a list member after the list share itself is gone.
    static func deletesClaims(removedFromItemShare participant: ParticipantSnapshot, lastListParticipants: [ParticipantSnapshot], listShareExists: Bool) -> Bool {
        let wasListMember = lastListParticipants.contains { $0.userRecordName == participant.userRecordName }
        return !(wasListMember && !listShareExists)
    }

}

// MARK: - Publishing

enum SnapshotDiff {

    struct Result: Equatable {
        /// Gifts that should be published but have no item zone yet.
        var create: [UUID] = []
        /// Published gifts whose fields changed.
        var update: [UUID] = []
        /// Published gifts that are gone from the wishlist.
        var delete: [UUID] = []
    }

    /// Compares the wishlist as it stands with what was last published.
    ///
    /// - Parameters:
    ///   - current: every wishlist gift's field hash.
    ///   - published: the published snapshot's field hash per gift (nil when unknown).
    ///   - publishAll: whether the list is shared, so every wishlist gift needs a zone.
    ///   - suppressed: gifts not to recreate yet (a zone another device just took down).
    static func diff(current: [UUID: String], published: [UUID: String?], publishAll: Bool, suppressed: Set<UUID> = []) -> Result {
        var result = Result()
        for (id, hash) in current {
            if let publishedHash = published[id] {
                if publishedHash != hash { result.update.append(id) }
            } else if publishAll && !suppressed.contains(id) {
                result.create.append(id)
            }
        }
        result.delete = published.keys.filter { current[$0] == nil }
        result.create.sort { $0.uuidString < $1.uuidString }
        result.update.sort { $0.uuidString < $1.uuidString }
        result.delete.sort { $0.uuidString < $1.uuidString }
        return result
    }

    /// Whether a run of history transactions needs a reconcile: any not written by the sharing
    /// engine's own imports.
    static func needsReconcile(transactionAuthors: [String?]) -> Bool {
        transactionAuthors.contains { $0 != SharingSchema.importAuthor }
    }

}

// MARK: - Claims to publish

enum ClaimPlan: Equatable {
    case none
    case save
    case delete

    /// What to do with a gift's Claim record, given what this device last published.
    static func plan(wantsClaim: Bool, desiredHash: String, publishedHash: String?) -> ClaimPlan {
        if wantsClaim {
            publishedHash == desiredHash ? .none : .save
        } else {
            publishedHash == nil ? .none : .delete
        }
    }
}
