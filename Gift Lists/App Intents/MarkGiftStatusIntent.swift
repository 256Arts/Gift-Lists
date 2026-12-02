import AppIntents
import SwiftData

/// Updates a gift's status, e.g. marking it acquired, wrapped, or given.
///
/// Gifts on the user's own wishlist have no status to set — the people buying them track that —
/// so they're neither offered nor accepted.
struct MarkGiftStatusIntent: AppIntent {

    static var title: LocalizedStringResource = "Change Gift Status"
    static var description = IntentDescription("Updates the status of a gift, such as marking it acquired or wrapped.")

    @Parameter(title: "Gift", optionsProvider: StatusEditableGiftOptions())
    var gift: GiftEntity

    @Parameter(title: "Status")
    var status: Status

    static var parameterSummary: some ParameterSummary {
        Summary("Mark \(\.$gift) as \(\.$status)")
    }

    @MainActor
    func perform() throws -> some IntentResult & ReturnsValue<GiftEntity> & ProvidesDialog {
        let context = sharedModelContainer.mainContext
        guard let model = Gift.model(for: gift.id, in: context) else {
            throw IntentError.notFound
        }
        guard model.recipient?.isMe != true else {
            throw IntentError.wishlistGiftHasNoStatus
        }
        model.status = status
        try context.save()

        let statusName = Status.caseDisplayRepresentations[status]?.title ?? "\(status.title)"
        return .result(
            value: GiftEntity(model),
            dialog: "Marked \(model.title ?? "the gift") as \(statusName)."
        )
    }
}

/// Every gift whose status the user tracks: everything but their own wishlist.
struct StatusEditableGiftOptions: DynamicOptionsProvider {

    @MainActor
    func results() throws -> [GiftEntity] {
        let gifts = try sharedModelContainer.mainContext.fetch(FetchDescriptor<Gift>())
        return gifts.filter { $0.recipient?.isMe != true }.sorted().map(GiftEntity.init)
    }
}
