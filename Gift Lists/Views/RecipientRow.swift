import SwiftUI

struct RecipientRow: View {
    
    let recipient: Recipient
    let showBirthday: Bool
    let filteredGifts: [Gift]
    
    private var spentTotal: Double {
        filteredGifts.filter({ $0.status != .idea && $0.status != .given }).reduce(0.0, { $0 + ($1.price ?? 0) })
    }
    
    @AppStorage(UserDefaults.Key.recipientSummaryInfo) private var recipientSummaryInfoRaw = ""
    
    private var recipientSummaryInfo: RecipientSummaryInfo {
        .init(rawValue: recipientSummaryInfoRaw) ?? .defaultInfo
    }
    
    @Environment(\.modelContext) private var modelContext
    
    @Binding var recipientName: String
    @Binding var editingRecipient: Recipient?
    
    @State private var confirmingDelete = false
    
    var body: some View {
        LabeledContent {
            HStack {
                if showBirthday, let daysUntil = recipient.daysUntilBirthday {
                    ViewThatFits {
                        Text("\(daysUntil) days left")
                        Text("\(daysUntil) days")
                        Text("\(daysUntil)d")
                    }
                }
                
                if recipientSummaryInfo == .giftCount {
                    Text("\(filteredGifts.count) Gifts")
                } else if let goal = recipient.spendGoal {
                    Text(
                        "\(spentTotal.formatted(.currency(code: Locale.current.currencyID).precision(.fractionLength(0...2)))) / \(goal.formatted(.currency(code: Locale.current.currencyID).precision(.fractionLength(0...2))))"
                    )
                        .accessibilityLabel("Spent")
                        .accessibilityValue(
                            "\(spentTotal.formatted(.currency(code: Locale.current.currencyID).precision(.fractionLength(0...2)))) of \(goal.formatted(.currency(code: Locale.current.currencyID).precision(.fractionLength(0...2)))) goal"
                        )
                        .privacySensitive()
                } else {
                    Text("\(spentTotal.formatted(.currency(code: Locale.current.currencyID).precision(.fractionLength(0...2)))) spent")
                        .accessibilityLabel("Spent")
                        .accessibilityValue(spentTotal.formatted(.currency(code: Locale.current.currencyID).precision(.fractionLength(0...2))))
                        .privacySensitive()
                }
            }
            .lineLimit(1)
            .font(.footnote)
            .foregroundStyle(.secondary)
        } label: {
            Label(recipient.name ?? "", systemImage: "person.fill")
                .fontWeight(.medium)
                .foregroundStyle(filteredGifts.isEmpty ? .secondary : .primary)
        }
        .accessibilityIdentifier("Recipient.\(recipient.name ?? "")")
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            #if os(watchOS)
            // Leaving a shared wishlist needs the phone, Mac or Vision Pro app.
            if !recipient.isLinkedToSharedWishlist {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    modelContext.delete(recipient)
                }
            }
            #else
            Button("Delete", systemImage: "trash", role: .destructive) {
                requestDelete()
            }
            #endif
        }
        #if !os(watchOS)
        .contextMenu {
            Button("Edit Recipient", systemImage: "pencil") {
                recipientName = recipient.name ?? ""
                editingRecipient = recipient
            }
            Button("Delete", systemImage: "trash", role: .destructive) {
                requestDelete()
            }
        }
        .onScreenEntity(RecipientEntity.self, id: recipient.identifier)
        .confirmationDialog("You're getting \(claimedCount) of their gifts.", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { delete() }
        } message: {
            Text("Deleting them leaves their shared wishlist, and lets others claim those gifts.")
        }
        #endif
    }
    
    #if !os(watchOS)
    private var claimedCount: Int {
        guard let owner = recipient.sharedOwnerID, SharingSync.isAvailable else { return 0 }
        return SharingSync.shared.claimedCount(of: SharingSync.shared.liveGifts(from: owner))
    }
    
    private func requestDelete() {
        if claimedCount > 0 {
            confirmingDelete = true
        } else {
            delete()
        }
    }
    
    /// A linked recipient leaves everything its wishlister shares before it goes.
    private func delete() {
        guard let owner = recipient.sharedOwnerID, SharingSync.isAvailable else {
            modelContext.delete(recipient)
            return
        }
        Task {
            await SharingSync.shared.leaveEverything(from: owner)
            modelContext.delete(recipient)
        }
    }
    #endif
}
