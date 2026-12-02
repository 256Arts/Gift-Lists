import Foundation
import SwiftData

/// Where a gift that came from someone's shared wishlist stands.
///
/// Stored, and synced to devices running older and newer builds alike, so every case is defined up
/// front: never add one after shipping.
enum SharedState: String, Codable, Sendable {
    /// Still shared with me.
    case live
    /// The wishlister removed it from a list that's still shared with me.
    case deletedByOwner
    /// The whole wishlist stopped being shared with me.
    case listUnshared
    /// The item was shared on its own and isn't any more.
    case itemUnshared
}

/// The fields the wishlister publishes for a gift — never status, and never anything a gifter owns.
struct SharedGiftFields: Equatable, Sendable {
    var title: String?
    var price: Double?
    var currencyCode: String?
    var notes: String?
    var url: URL?
    var imageData: Data?
}

extension Gift {

    /// Whether this gift came from someone else's wishlist, live or not.
    var isShared: Bool { sharedState != nil }

    /// Title, link, image and recipient belong to the wishlister while the gift is still shared.
    var isReadOnlyShared: Bool { sharedState == .live }

    /// The wishlister's fields as they stand on this, their own gift.
    func publishedFields(currencyCode: String) -> SharedGiftFields {
        SharedGiftFields(title: title, price: price, currencyCode: currencyCode, notes: notes, url: url, imageData: imageData)
    }

    /// Applies an update from the wishlister's shared `Gift` record, leaving everything the gifter
    /// owns alone.
    ///
    /// `price` starts as the listed price when the currencies match, and keeps following it until
    /// the gifter edits it; from then on it's theirs.
    func applySharedFields(_ fields: SharedGiftFields, localCurrencyCode: String, isNew: Bool) {
        let currenciesMatch = fields.currencyCode == localCurrencyCode
        if isNew {
            price = currenciesMatch ? fields.price : nil
            status = .idea
            sharedState = .live
        } else {
            let wasFollowing = sourceCurrencyCode == localCurrencyCode && price == sourcePrice
            if currenciesMatch && wasFollowing {
                price = fields.price
            }
        }
        title = fields.title
        url = fields.url
        imageData = fields.imageData
        sourceNotes = fields.notes
        sourcePrice = fields.price
        sourceCurrencyCode = fields.currencyCode
    }

    // MARK: Claims

    enum ClaimState: Equatable {
        case available
        case mine
        case taken(by: String, status: Status?)
    }

    var claimState: ClaimState {
        if let claimantName {
            .taken(by: claimantName, status: claimantStatus)
        } else if isClaimedByMe == true {
            .mine
        } else {
            .available
        }
    }

    /// Whether this gifter should hold the item's Claim: they said "I'm Getting This", or started
    /// on it from anywhere — the widget, the watch, Siri — and nobody else got there first.
    var wantsClaim: Bool {
        sharedState == .live && claimantName == nil && (isClaimedByMe == true || (status ?? .idea) != .idea)
    }

    /// Someone else claimed it after I'd already started on it.
    var wasClaimedFirstBySomeoneElse: Bool {
        claimantName != nil && (status ?? .idea) != .idea
    }

    /// The outcome of a Claim that already exists on the server when this device tries to create one.
    func resolveClaimConflict(creatorIsMe: Bool, claimantName name: String?, claimantStatus serverStatus: Status?) {
        if creatorIsMe {
            isClaimedByMe = true
            claimantName = nil
            claimantStatus = nil
        } else {
            isClaimedByMe = false
            claimantName = name ?? String(localized: "Someone")
            claimantStatus = serverStatus
        }
    }

    /// "I'm Getting This".
    func claim() {
        isClaimedByMe = true
    }

    /// Gives the item back. Its status returns to Idea, or the status alone would claim it again.
    func unclaim() {
        isClaimedByMe = false
        status = .idea
    }

    // MARK: Leaving and removal

    enum ExitOutcome: Equatable {
        case delete
        case keep
    }

    /// What happens to the gifter's copy when they leave: ideas go, anything they've started on
    /// becomes an ordinary gift.
    func applyLeave() -> ExitOutcome {
        guard (status ?? .idea) != .idea else { return .delete }
        convertToOrdinaryGift()
        return .keep
    }

    /// What happens when the wishlister takes the item away: kept, with the reason, if it's claimed
    /// by me or under way; otherwise it quietly goes.
    func applyRemoval(_ reason: SharedState) -> ExitOutcome {
        guard isClaimedByMe == true || (status ?? .idea) != .idea else { return .delete }
        sharedState = reason
        claimantName = nil
        claimantStatus = nil
        return .keep
    }

    func convertToOrdinaryGift() {
        sourceIdentifier = nil
        sharedState = nil
        sourceNotes = nil
        sourcePrice = nil
        sourceCurrencyCode = nil
        isClaimedByMe = nil
        claimantName = nil
        claimantStatus = nil
    }

    /// The label for a gift that's no longer live, naming the wishlister as the gifter knows them.
    func removalDescription(ownerName: String) -> String? {
        switch sharedState {
        case .deletedByOwner: String(localized: "\(ownerName) removed this from their wishlist")
        case .listUnshared: String(localized: "\(ownerName)'s wishlist is no longer shared with you")
        case .itemUnshared: String(localized: "No longer shared by \(ownerName)")
        case .live, nil: nil
        }
    }

}

/// Why an item zone was lost, from what the gifter's device can still see.
enum RemovalReason {

    static func derive(listStillReadable: Bool, listLostWithItems: Bool) -> SharedState {
        if listStillReadable {
            .deletedByOwner
        } else if listLostWithItems {
            .listUnshared
        } else {
            .itemUnshared
        }
    }

}

extension [Gift] {

    /// Gifts sharing one `sourceIdentifier`, as two devices can insert before SwiftData syncs: the
    /// one to keep (claimed, then furthest along, then a tie-break every device agrees on) and the
    /// rest to delete.
    func duplicateMerge() -> (keep: Gift, delete: [Gift])? {
        guard count > 1 else { return nil }
        let ranked = sorted { a, b in
            let claimedA = a.isClaimedByMe == true, claimedB = b.isClaimedByMe == true
            if claimedA != claimedB { return claimedA }
            let progressA = (a.status ?? .idea).sortPriority, progressB = (b.status ?? .idea).sortPriority
            if progressA != progressB { return progressA < progressB }
            return (a.identifier?.uuidString ?? "") < (b.identifier?.uuidString ?? "")
        }
        return (ranked[0], Array(ranked.dropFirst()))
    }

}

extension Recipient {

    /// Whether this recipient is linked to someone who shares their wishlist with me.
    var isLinkedToSharedWishlist: Bool { sharedOwnerID != nil }

}

extension [Recipient] {

    /// Recipients linked to the same wishlister: the one to keep and the ones to fold into it. The
    /// one the user had before the share arrived sorts first, and every device picks the same.
    func duplicateMerge() -> (keep: Recipient, delete: [Recipient])? {
        guard count > 1 else { return nil }
        let ranked = sorted {
            ($0.sortOrder ?? .max, $0.identifier?.uuidString ?? "") < ($1.sortOrder ?? .max, $1.identifier?.uuidString ?? "")
        }
        return (ranked[0], Array(ranked.dropFirst()))
    }

}
