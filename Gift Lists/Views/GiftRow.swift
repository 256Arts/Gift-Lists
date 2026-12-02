import SwiftUI

struct GiftRow: View {
    
    @Environment(\.modelContext) private var modelContext
    
    @Bindable var gift: Gift
    
    @State var showingDetails = false
    
    let showStatus: Bool
    
    var body: some View {
        HStack {
            #if !os(watchOS)
            if let imageData = gift.imageData {
                GiftThumbnail(data: imageData, size: 28)
            }
            #endif
            
            VStack(alignment: .leading) {
                Text(gift.title ?? "")
                    .privacySensitive()
                
                if let claimSummary = gift.claimSummary {
                    Text(claimSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            
            Spacer()
            
            #if !os(watchOS)
            if gift.recipient?.isMe == true {
                DirectShareIndicator(gift: gift)
            }
            #endif
            
            Text(gift.price ?? .nan, format: .currency(code: Locale.current.currencyID).precision(.fractionLength(0...2)))
                .foregroundStyle(.secondary)
                .privacySensitive()
            
            if showStatus {
                Group {
                    if let status = gift.status {
                        status.icon
                            .foregroundStyle(status.color)
                            .accessibilityRepresentation {
                                Text(status.localizedTitle)
                            }
                    } else {
                        Image(systemName: "questionmark.square.dashed")
                            .foregroundStyle(.secondary)
                            .accessibilityRepresentation {
                                Text("Unknown Status")
                            }
                    }
                }
                .symbolVariant(.fill)
                .imageScale(.small)
                .frame(width: 20)
            }
        }
        .accessibilityRemoveTraits(.isSelected)
        .accessibilityIdentifier("Gift.\(gift.title ?? "")")
        .contentShape(Rectangle())
        .onTapGesture {
            showingDetails = true
        }
        #if os(watchOS)
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                GiftView(gift: gift)
            }
        }
        #else
        #if os(macOS)
        .popover(isPresented: $showingDetails, arrowEdge: .trailing) {
            GiftView(gift: gift)
                .frame(idealWidth: 300, idealHeight: 440)
        }
        #else
        .popover(isPresented: $showingDetails, arrowEdge: .leading) {
            NavigationStack {
                GiftView(gift: gift)
            }
            .frame(idealWidth: 400, idealHeight: 640)
        }
        #endif
        #endif
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            // A shared gift can only be left, never deleted, while it's still shared.
            if !gift.isReadOnlyShared {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    modelContext.delete(gift)
                }
            }
        }
        #if !os(watchOS)
        .contextMenu {
            ShoppingLink(gift: gift)
            if gift.recipient?.isMe == true, SharingSync.isAvailable {
                ItemShareButton(gift: gift)
            }
            if gift.isReadOnlyShared {
                LeaveSharedGiftButton(gift: gift)
            } else {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    modelContext.delete(gift)
                }
            }
        }
        .onScreenEntity(GiftEntity.self, id: gift.identifier)
        #endif
    }
}
