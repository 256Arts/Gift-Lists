import SwiftUI

/// What a gifter sees about a gift from someone's shared wishlist: who's getting it, the
/// wishlister's own note and listed price, or why it's no longer shared.
///
/// Claiming and unclaiming only change the gift; the app's sharing engine publishes the Claim, so
/// this works the same on the watch.
struct SharedGiftSection: View {

    @Bindable var gift: Gift

    private var ownerName: String {
        gift.recipient?.name ?? String(localized: "Their")
    }

    var body: some View {
        Section {
            if let removal = gift.removalDescription(ownerName: ownerName) {
                Label(removal, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            } else {
                claimRow
            }

            if let sourceNotes = gift.sourceNotes, !sourceNotes.isEmpty {
                LabeledContent("\(ownerName)'s Note") {
                    Text(sourceNotes)
                        .multilineTextAlignment(.trailing)
                }
                .privacySensitive()
            }

            if let listedPrice = gift.sourcePrice, let currency = gift.sourceCurrencyCode,
               currency != Locale.current.currencyID || listedPrice != gift.price {
                LabeledContent("Listed At") {
                    Text(listedPrice, format: .currency(code: currency).precision(.fractionLength(0...2)))
                }
                .privacySensitive()
            }
        } footer: {
            if gift.isReadOnlyShared {
                Text("From \(ownerName)'s wishlist")
            }
        }
    }

    @ViewBuilder
    private var claimRow: some View {
        switch gift.claimState {
        case .available:
            Button("I'm Getting This", systemImage: "hand.raised") {
                gift.claim()
            }
        case .mine:
            Label("You're getting this", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.tint)
            Button("Unclaim", systemImage: "arrow.uturn.backward") {
                gift.unclaim()
            }
        case .taken(let name, let status):
            Label {
                Text(gift.wasClaimedFirstBySomeoneElse ? "\(name) claimed this first" : "\(name) is getting this")
                if let status {
                    Text(status.localizedTitle)
                }
            } icon: {
                Image(systemName: "person.crop.circle.badge.checkmark")
            }
            .foregroundStyle(.secondary)
        }
    }

}

extension Gift {

    /// One line for a list row: "Available", "You're getting this", or "Taken by Mom · Wrapped".
    var claimSummary: String? {
        guard isReadOnlyShared else {
            return recipient.flatMap { $0.name }.flatMap { removalDescription(ownerName: $0) }
        }
        switch claimState {
        case .available:
            return String(localized: "Available")
        case .mine:
            return String(localized: "You're getting this")
        case .taken(let name, let status):
            if let status {
                return String(localized: "Taken by \(name) · \(status.title)")
            }
            return String(localized: "Taken by \(name)")
        }
    }

}
