import CloudKit
import SwiftData
import SwiftUI
#if os(iOS) || os(visionOS)
import Contacts
#endif

// MARK: - Share buttons

/// The whole wishlist, handed to the system sharing UI: read-only, invite-only or by link.
struct WishlistShareItem: Transferable {

    static var transferRepresentation: some TransferRepresentation {
        CKShareTransferRepresentation { _ in
            .prepareShare(
                container: CKContainer(identifier: SharingSchema.containerIdentifier),
                allowedSharingOptions: CKAllowedSharingOptions(allowedParticipantPermissionOptions: .readOnly, allowedParticipantAccessOptions: .any)
            ) {
                try await prepare()
            }
        }
    }

    @MainActor
    private static func prepare() async throws -> CKShare {
        try await SharingSync.shared.prepareWishlistShare()
    }
}

/// One wishlist gift, handed to the system sharing UI. Only link + read/write is offered, so the
/// wishlister can't switch off what list members' apps rely on to join it automatically.
struct ItemShareItem: Transferable {

    let gift: PersistentIdentifier

    static var transferRepresentation: some TransferRepresentation {
        CKShareTransferRepresentation { item in
            .prepareShare(
                container: CKContainer(identifier: SharingSchema.containerIdentifier),
                allowedSharingOptions: CKAllowedSharingOptions(allowedParticipantPermissionOptions: .readWrite, allowedParticipantAccessOptions: .anyoneWithLink)
            ) {
                try await prepare(item.gift)
            }
        }
    }

    @MainActor
    private static func prepare(_ id: PersistentIdentifier) async throws -> CKShare {
        guard let gift = sharedModelContainer.mainContext.model(for: id) as? Gift else { throw CKError(.unknownItem) }
        return try await SharingSync.shared.prepareItemShare(for: gift)
    }
}

struct WishlistShareButton: View {

    var body: some View {
        ShareLink(item: WishlistShareItem(), preview: SharePreview("My Wishlist", image: Image(systemName: "heart"))) {
            Label("Share Wishlist", systemImage: "square.and.arrow.up")
        }
    }
}

struct ItemShareButton: View {

    let gift: Gift

    var body: some View {
        ShareLink(item: ItemShareItem(gift: gift.persistentModelID), preview: SharePreview(gift.title ?? "Gift", image: Image(systemName: "gift"))) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
    }
}

// MARK: - Wishlister: My Wishlist

/// "Shared with …" at the top of My Wishlist, with Manage Sharing and any link-reset suggestion.
/// Never anything about claims or status.
struct WishlistSharingHeader: View {

    private var sync: SharingSync { .shared }
    @State private var showingManage = false

    var body: some View {
        if SharingSync.isAvailable, sync.isWishlistShared {
            Section {
                Button {
                    showingManage = true
                } label: {
                    LabeledContent {
                        Image(systemName: "chevron.forward")
                    } label: {
                        Label(sharedWithText, systemImage: "person.2.fill")
                    }
                }
                .buttonStyle(.plain)

                ForEach(sync.state.resetSuggestions.filter { $0.gift == nil }) { suggestion in
                    ResetSuggestionRow(suggestion: suggestion)
                }
            }
            .sheet(isPresented: $showingManage) {
                NavigationStack {
                    ManageSharingView()
                }
            }
        }
    }

    private var sharedWithText: String {
        let names = sync.listParticipants.compactMap(\.name)
        if names.isEmpty {
            return String(localized: "Shared — waiting for people to join")
        }
        return String(localized: "Shared with \(names.formatted(.list(type: .and)))")
    }
}

/// The list share's participants, its link, and the way to stop sharing.
struct ManageSharingView: View {

    @Environment(\.dismiss) private var dismiss
    private var sync: SharingSync { .shared }
    @State private var confirmingStop = false

    var body: some View {
        Form {
            Section("People") {
                if sync.listParticipants.isEmpty {
                    Text("Nobody has joined yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(sync.listParticipants, id: \.userRecordName) { participant in
                    ParticipantRow(participant: participant, gift: nil)
                }
                ForEach(sync.state.resetSuggestions.filter { $0.gift == nil }) { suggestion in
                    ResetSuggestionRow(suggestion: suggestion)
                }
            }

            if let url = sync.state.list?.shareURL, sync.state.list?.isLinkBased == true {
                Section {
                    ShareLink(item: url) {
                        Label("Send Link", systemImage: "link")
                    }
                } footer: {
                    Text("Anyone with the link can see your wishlist in Gift Lists.")
                }
            }

            Section {
                Button("Stop Sharing", role: .destructive) {
                    confirmingStop = true
                }
            } footer: {
                Text("Gifts shared on their own stay shared.")
            }
        }
        .navigationTitle("Manage Sharing")
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") { dismiss() }
            }
        }
        .confirmationDialog("Stop sharing your wishlist?", isPresented: $confirmingStop) {
            Button("Stop Sharing", role: .destructive) {
                Task {
                    await sync.stopSharingWishlist()
                    dismiss()
                }
            }
        } message: {
            Text("People you shared it with will no longer see it.")
        }
    }
}

struct ParticipantRow: View {

    let participant: ParticipantSnapshot
    /// Nil for the list share.
    let gift: UUID?

    var body: some View {
        Label(participant.name ?? String(localized: "Someone"), systemImage: "person.crop.circle")
            .swipeActions {
                removeButton
            }
            .contextMenu {
                removeButton
            }
    }

    private var removeButton: some View {
        Button("Remove", systemImage: "person.badge.minus", role: .destructive) {
            Task { await SharingSync.shared.removeParticipant(participant, fromGift: gift) }
        }
    }
}

/// "Dad can still rejoin using the link you sent. Reset Link…" — dismissible, never a modal alert.
struct ResetSuggestionRow: View {

    let suggestion: SharingLocalState.ResetSuggestion
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(suggestion.participantName) can still rejoin using the link you sent.")
                .font(.callout)
            HStack {
                Button("Reset Link…") { confirming = true }
                Spacer()
                Button("Dismiss") { SharingSync.shared.dismiss(suggestion) }
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .confirmationDialog("Reset the link?", isPresented: $confirming) {
            Button("Reset Link", role: .destructive) {
                Task { await SharingSync.shared.resetLink(forGift: suggestion.gift) }
            }
        } message: {
            Text("Anyone else you sent it to will need the new one.")
        }
    }
}

/// Sharing for one wishlist gift in `GiftView`: the share button and the people it was sent to
/// directly.
struct ItemSharingSection: View {

    let gift: Gift
    private var sync: SharingSync { .shared }

    var body: some View {
        Section {
            ItemShareButton(gift: gift)
            if let id = gift.identifier {
                ForEach(sync.directParticipants(of: id), id: \.userRecordName) { participant in
                    ParticipantRow(participant: participant, gift: id)
                }
                ForEach(sync.state.resetSuggestions.filter { $0.gift == id }) { suggestion in
                    ResetSuggestionRow(suggestion: suggestion)
                }
            }
        } footer: {
            Text("People you share with can see this gift, but never who's getting it.")
        }
    }
}

/// Marks a wishlist row whose own share has someone the list isn't shared with.
struct DirectShareIndicator: View {

    let gift: Gift

    var body: some View {
        if SharingSync.isAvailable, let id = gift.identifier, !SharingSync.shared.directParticipants(of: id).isEmpty {
            Image(systemName: "person.fill")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Shared")
        }
    }
}

// MARK: - Gifter

/// The only way out of a shared gift: leave it.
struct LeaveSharedGiftButton: View {

    let gift: Gift
    var onLeave: () -> Void = {}
    @State private var confirming = false

    var body: some View {
        Button("Leave", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
            if gift.isClaimedByMe == true {
                confirming = true
            } else {
                leave()
            }
        }
        .confirmationDialog("You're getting this.", isPresented: $confirming) {
            Button("Leave", role: .destructive) { leave() }
        } message: {
            Text("Leaving lets others claim it.")
        }
    }

    private func leave() {
        onLeave()
        Task { await SharingSync.shared.leave(gift) }
    }
}

/// Leaves a linked recipient's shared wishlist, from `RecipientView`.
struct LeaveSharedWishlistButton: View {

    let recipient: Recipient
    @State private var confirming = false

    private var claimedCount: Int {
        guard let owner = recipient.sharedOwnerID else { return 0 }
        return SharingSync.shared.claimedCount(of: SharingSync.shared.liveGifts(from: owner))
    }

    var body: some View {
        if let owner = recipient.sharedOwnerID, SharingSync.shared.state.joinedLists[owner] != nil {
            Button("Leave Wishlist", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                if claimedCount > 0 {
                    confirming = true
                } else {
                    Task { await SharingSync.shared.leaveList(of: owner) }
                }
            }
            .confirmationDialog("You're getting \(claimedCount) of these.", isPresented: $confirming) {
                Button("Leave Wishlist", role: .destructive) {
                    Task { await SharingSync.shared.leaveList(of: owner) }
                }
            } message: {
                Text("Leaving lets others claim them.")
            }
        }
    }
}

/// Whether others see how far along my claimed gifts are. One setting for every wishlist, synced
/// across my devices.
struct ShareProgressToggle: View {

    @AppStorage(UserDefaults.Key.shareGiftProgress) private var shareGiftProgress = false

    var body: some View {
        Toggle("Share Gift Progress", systemImage: "eye", isOn: $shareGiftProgress)
            .onChange(of: shareGiftProgress) {
                SharingPreferences.pushProgress()
                SharingSync.shared.scheduleReconcile(delay: .zero, full: true)
            }
    }
}

/// Asks who a wishlister is, the first time something of theirs is shared with me.
struct LinkSharedRecipientView: View {

    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Recipient.name) private var recipients: [Recipient]

    @Bindable var recipient: Recipient
    @State private var name: String

    #if os(iOS) || os(visionOS)
    @State private var contact: CNContact?
    #endif

    init(recipient: Recipient) {
        self.recipient = recipient
        _name = State(initialValue: recipient.name ?? "")
    }

    private var others: [Recipient] {
        recipients.filter { $0 != recipient && !$0.isMe && $0.sharedOwnerID == nil }
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                    .font(.title2)
            } header: {
                Text("New Recipient")
            } footer: {
                Text("Everything they share with you will go here.")
            }

            if !others.isEmpty {
                Section("Or Add to an Existing Recipient") {
                    ForEach(others) { existing in
                        Button(existing.name ?? "") {
                            SharingSync.shared.link(recipient, to: existing)
                            dismiss()
                        }
                    }
                }
            }
        }
        .navigationTitle("Who Is This?")
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, trimmed != Recipient.userName {
                        recipient.name = trimmed
                    }
                    SharingSync.shared.recipientToLink = nil
                    dismiss()
                }
            }
        }
        #if os(iOS) || os(visionOS)
        .safeAreaInset(edge: .bottom) {
            ContactPickerButton(contact: $contact) {
                Label("Choose from Contacts", systemImage: "person.crop.circle")
                    .fixedSize()
            }
            .fixedSize()
            .padding()
        }
        .onChange(of: contact) { _, newValue in
            if let newValue {
                name = "\(newValue.givenName) \(newValue.familyName)".trimmingCharacters(in: .whitespaces)
            }
        }
        #endif
    }
}


// MARK: - App-wide presentation

extension View {

    /// The sharing engine's alerts and sheets: errors, linking a new wishlister to a recipient, and
    /// asking once for a name to show on claims.
    func sharingPresentation() -> some View {
        modifier(SharingPresentation())
    }
}

private struct SharingPresentation: ViewModifier {

    @Bindable private var sync = SharingSync.shared
    @State private var displayName = ""

    func body(content: Content) -> some View {
        content
            .alert(
                "Sharing",
                isPresented: Binding(get: { sync.error != nil }, set: { if !$0 { sync.error = nil } }),
                presenting: sync.error
            ) { _ in
                Button("OK") { }
            } message: { error in
                Text(error.message)
            }
            .sheet(item: $sync.recipientToLink) { recipient in
                NavigationStack {
                    LinkSharedRecipientView(recipient: recipient)
                }
            }
            .alert("Your Name", isPresented: $sync.needsDisplayName) {
                TextField("Name", text: $displayName)
                Button("Save") {
                    let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { sync.setFallbackDisplayName(trimmed) }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Others sharing the wishlist see this name on gifts you're getting.")
            }
    }
}
