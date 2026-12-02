import SwiftUI
import SwiftData

struct GiftView: View {
    
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    
    @Query(sort: \Recipient.name) var recipients: [Recipient]
    @Query(sort: \Event.name) var events: [Event]
    
    @Bindable var gift: Gift
    
    @State var title: String
    @State var price: Double
    @State var status: Status
    @State var notes: String
    
    init(gift: Gift) {
        self.gift = gift
        self._title = State(initialValue: gift.title ?? "")
        self._price = State(initialValue: gift.price ?? 0)
        self._status = State(initialValue: gift.status ?? .idea)
        self._notes = State(initialValue: gift.notes ?? "")
    }
    
    var body: some View {
        List {
            Section {
                if gift.isReadOnlyShared {
                    // The wishlister's title; theirs to change.
                    Text(gift.title ?? "")
                        #if !os(watchOS)
                        .font(.largeTitle)
                        #endif
                        .privacySensitive()
                } else {
                    TextField("Title", text: $title)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif
                        #if !os(watchOS)
                        .font(.largeTitle)
                        #endif
                        .privacySensitive()
                }
                
                TextField("Price", value: $price, format: .currency(code: Locale.current.currencyID).precision(.fractionLength(0...2)))
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                    .privacySensitive()
                
                // The people giving a wishlist gift track its status, not the wishlister.
                if gift.recipient?.isMe != true {
                    StatusPicker(status: $status)
                }
                
                #if !os(watchOS)
                NotesAndLinkFields(notes: $notes, url: $gift.url, imageData: $gift.imageData, title: $title, showsLinkField: !gift.isReadOnlyShared)
                #else
                if !notes.isEmpty {
                    Text(notes)
                }
                #endif
            }
            
            if gift.isShared {
                SharedGiftSection(gift: gift)
            }
            
            Section {
                // A shared gift belongs to its wishlister's recipient for as long as it's shared.
                if !gift.isReadOnlyShared {
                    Picker("Recipient", selection: $gift.recipient) {
                        Text("None")
                            .tag(nil as Recipient?)
                        
                        Divider()
                        
                        ForEach(recipients) { recipient in
                            Label(recipient.isMe ? "Me" : recipient.name ?? "", systemImage: recipient.isMe ? "person.crop.circle" : "")
                                .tag(recipient as Recipient?)
                        }
                    }
                }
                
                Picker("Event", selection: $gift.event) {
                    Text("None")
                        .tag(nil as Event?)
                    
                    Divider()
                    
                    ForEach(events) { event in
                        Label {
                            Text(event.name ?? "")
                        } icon: {
                            event.specialCase?.icon ?? Image("")
                        }
                        .tag(event as Event?)
                    }
                }
            }
            #if !os(watchOS)
            if gift.recipient?.isMe == true, SharingSync.isAvailable {
                ItemSharingSection(gift: gift)
            }
            
            Section {
                ShoppingLink(gift: gift)
            }
            #endif
            Section {
                if gift.isReadOnlyShared {
                    #if !os(watchOS)
                    LeaveSharedGiftButton(gift: gift) {
                        dismiss()
                    }
                    #endif
                } else {
                    Button("Delete", role: .destructive) {
                        modelContext.delete(gift)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle("Details")
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") {
                    dismiss()
                }
            }
        }
        .onChange(of: title) { _, newValue in
            gift.title = newValue
        }
        .onChange(of: price) { _, newValue in
            // A shared gift's empty price (another currency) stays empty until it's actually edited.
            if gift.price != nil || newValue != 0 {
                gift.price = newValue
            }
        }
        .onChange(of: gift.price) { _, newValue in
            // A shared gift's price follows the wishlister's until the gifter edits it.
            if let newValue, newValue != price { price = newValue }
        }
        .onChange(of: status) { _, newValue in
            gift.status = newValue
        }
        .onChange(of: gift.status) { _, newValue in
            // Unclaiming resets the status from outside the picker.
            status = newValue ?? .idea
        }
        .onChange(of: notes) { _, newValue in
            gift.notes = newValue
        }
        #if !os(watchOS)
        .advertisesOnScreen(GiftEntity(gift), as: OnScreenActivity.viewingGift, title: gift.title ?? "Gift")
        #endif
    }
}
