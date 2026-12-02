#if DEBUG
import SwiftData
import Foundation

@MainActor
let previewContainer: ModelContainer = {
    // `cloudKitDatabase: .none` is not optional. In-memory only keeps the demo data off disk;
    // without it SwiftData picks up the CloudKit container from the app's entitlements and pushes
    // every gift below into the real iCloud account. This container backs the whole app on the
    // simulator and in macOS Debug builds, not just previews.
    let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
    let container = try! ModelContainer(for: Gift.self, configurations: config)
    let calendar = Calendar.current
    
    let birth = Event(name: "Birthday", date: .distantPast)
    let holly = Event(name: "Holidays", date: calendar.date(from: DateComponents(month: 12, day: 25)))
    for event in [birth, holly] {
        container.mainContext.insert(event)
    }
    
    let chris = Recipient(name: "Chris", sortOrder: 2, birthday: calendar.date(from: DateComponents(month: 12, day: 25)))
    let noelle = Recipient(name: "Noelle", sortOrder: 1, birthday: calendar.date(from: DateComponents(month: 7, day: 14)))
    let nick = Recipient(name: "Nicholas", sortOrder: 0, birthday: calendar.date(from: DateComponents(month: 3, day: 6)))
    for recip in [chris, noelle, nick] {
        container.mainContext.insert(recip)
    }
    
    let gifts = [
        Gift(title: "Door Mat", sortOrder: 0, price: 25, status: .wrapped, recipient: nick, event: birth),
        Gift(title: "Throw Pillow", sortOrder: 1, price: 25, status: .acquired, recipient: nick, event: birth),
        Gift(title: "Picnic Set", sortOrder: 2, price: 75, status: .idea, recipient: nick, event: birth),
        Gift(title: "AirTags", sortOrder: 3, price: 100, status: .wrapped, recipient: noelle, event: birth),
        Gift(title: "Frying Pans", sortOrder: 4, price: 100, status: .inTransit, recipient: noelle, event: birth),
        Gift(title: "Beach Shorts", sortOrder: 5, price: 50, status: .idea, recipient: noelle, event: birth),
        Gift(title: "Cake", sortOrder: 6, price: 25, status: .inTransit, recipient: chris, event: birth),
        Gift(title: "Chocolate Bar", sortOrder: 7, price: 10, status: .idea, recipient: chris, event: birth),
        
        Gift(title: "Yoga Mat", sortOrder: 0, price: 25, status: .wrapped, recipient: nick, event: holly),
        Gift(title: "Blanket", sortOrder: 1, price: 25, status: .acquired, recipient: nick, event: holly),
        Gift(title: "Candle", sortOrder: 2, price: 25, status: .idea, recipient: nick, event: holly),
        Gift(title: "iPad", sortOrder: 3, price: 500, status: .wrapped, recipient: noelle, event: holly),
        Gift(title: "Baking Pans", sortOrder: 4, price: 100, status: .inTransit, recipient: noelle, event: holly),
        Gift(title: "Winter Sweater", sortOrder: 5, price: 100, status: .idea, recipient: noelle, event: holly),
        Gift(title: "LEGO Death Star", sortOrder: 6, price: 1000, status: .inTransit, recipient: chris, event: holly),
        Gift(title: "Hot Chocolate", sortOrder: 7, price: 20, status: .idea, recipient: chris, event: holly)
    ]
    gifts.first { $0.title == "iPad" }?.url = URL(string: "https://www.apple.com/ipad/")
    for gift in gifts {
        container.mainContext.insert(gift)
    }
    
    // A wishlist shared with the user, in each claim state, plus one the wishlister removed.
    let dad = Recipient(name: "Dad", sortOrder: 3)
    dad.sharedOwnerID = "_previewOwner"
    container.mainContext.insert(dad)
    let shared: [(String, Double, Status, Gift.ClaimState, SharedState)] = [
        ("Cordless Drill", 129, .idea, .available, .live),
        ("Golf Balls", 40, .acquired, .mine, .live),
        ("Coffee Grinder", 90, .idea, .taken(by: "Mom", status: .wrapped), .live),
        ("Fishing Hat", 25, .inTransit, .mine, .deletedByOwner),
    ]
    for (index, item) in shared.enumerated() {
        let gift = Gift(title: item.0, sortOrder: 20 + index, price: item.1, status: item.2, recipient: dad, event: holly)
        gift.sourceIdentifier = UUID()
        gift.sharedState = item.4
        gift.sourcePrice = item.1
        gift.sourceCurrencyCode = Locale.current.currencyID
        gift.sourceNotes = index == 0 ? "The 18V one, not the 12V." : nil
        switch item.3 {
        case .available: break
        case .mine: gift.isClaimedByMe = true
        case .taken(let name, let status):
            gift.claimantName = name
            gift.claimantStatus = status
        }
        container.mainContext.insert(gift)
    }
    
    return container
}()
#endif
